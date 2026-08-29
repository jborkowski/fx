const std = @import("std");
const image_attachments = @import("../core/images/image_attachments.zig");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const model_provider = @import("../core/config/model_provider.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const secret = @import("../core/auth/secret.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const io_mod = @import("../core/shared/io.zig");
const types = @import("../core/shared/types.zig");
const gateway_client = @import("client.zig");

const Allocator = std.mem.Allocator;

pub const default_endpoint = "https://api.z.ai/api/coding/paas/v4/chat/completions";
pub const fallback_endpoint = "https://api.z.ai/api/paas/v4/chat/completions";
pub const e2e_endpoint_env = "FX_E2E_ZAI_STREAM_URL";
pub const base_url_env = "FX_ZAI_BASE_URL";

const max_error_body_bytes: usize = 256 * 1024;
const max_sse_line_bytes: usize = 1024 * 1024;
const max_sse_aggregate_bytes: usize = 64 * 1024 * 1024;
const max_sse_events: usize = 100_000;
const max_tool_calls: usize = 128;
const max_tool_identity_bytes: usize = 1024;
const max_tool_arguments_bytes: usize = 4 * 1024 * 1024;
const transfer_buffer_bytes: usize = 256 * 1024;
const connect_timeout_ms: i64 = 30_000;

pub const agent_stream_provider = stream_provider.Provider{
    .stream_fn = streamCompletion,
};

pub fn resolveEndpoint(alloc: Allocator) ![]u8 {
    if (io_mod.getenv(e2e_endpoint_env)) |override| {
        if (!gateway_client.isLoopbackHttpUrl(override)) {
            return error.InvalidE2EZaiEndpoint;
        }
        return try alloc.dupe(u8, override);
    }
    if (io_mod.getenv(base_url_env)) |base| {
        if (base.len > 0) {
            const trimmed = std.mem.trimEnd(u8, base, "/");
            if (std.mem.endsWith(u8, trimmed, "/chat/completions")) {
                return try alloc.dupe(u8, trimmed);
            }
            return try std.fmt.allocPrint(alloc, "{s}/chat/completions", .{trimmed});
        }
    }
    return try alloc.dupe(u8, default_endpoint);
}

fn validateModel(model: []const u8) !void {
    if (model.len == 0 or model.len > 256) return error.InvalidZaiModel;
    for (model) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return error.InvalidZaiModel;
    }
}

fn roleName(role: types.ChatRole) []const u8 {
    return switch (role) {
        .system => "system",
        .user => "user",
        .assistant => "assistant",
        .tool => "tool",
    };
}

pub fn buildRequest(
    alloc: Allocator,
    request: stream_provider.RequestData,
) ![]u8 {
    try validateModel(request.model);
    if (request.budget) |budget| {
        if (budget.cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
        _ = budget.deadline;
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;

    try writer.writeAll("{\"model\":");
    try std.json.Stringify.value(request.model, .{}, writer);
    try writer.writeAll(",\"stream\":true");

    try writer.writeAll(",\"messages\":[");
    try writeMessages(writer, alloc, request.messages, request.verified_images);
    try writer.writeByte(']');

    _ = try writeTools(writer, alloc, request.tools);

    if (request.tool_choice != .none) {
        try writer.writeAll(",\"tool_choice\":");
        try writeToolChoice(writer, request.tool_choice);
    } else {
        try writer.writeAll(",\"tool_choice\":\"none\"");
    }

    if (request.max_output_tokens) |limit| {
        try writer.print(",\"max_tokens\":{d}", .{limit});
    }

    if (request.provider_options.reasoning) |effort| {
        if (effort == .named) {
            try writer.writeAll(",\"thinking\":{\"type\":\"enabled\"}");
            try writer.print(",\"reasoning_effort\":\"{s}\"", .{effort.label()});
        }
    }

    if (request.response_format) |format| {
        if (format.schema != .object) return error.InvalidStructuredResponseSchema;
        try writer.writeAll(",\"response_format\":{\"type\":\"json_schema\",\"json_schema\":{\"name\":");
        try std.json.Stringify.value(format.name, .{}, writer);
        try writer.writeAll(",\"description\":");
        try std.json.Stringify.value(format.description, .{}, writer);
        try writer.writeAll(",\"schema\":");
        try std.json.Stringify.value(format.schema, .{}, writer);
        try writer.writeAll(",\"strict\":true}}");
    }

    try writer.writeByte('}');
    return out.toOwnedSlice();
}

fn writeMessages(
    writer: *std.Io.Writer,
    alloc: Allocator,
    messages: []const types.ChatMessage,
    verified_images: ?[]const image_attachments.VerifiedSnapshot,
) !void {
    var first = true;
    for (messages, 0..) |message, message_index| {
        if (!first) try writer.writeByte(',');
        first = false;
        try writer.writeAll("{\"role\":");
        try std.json.Stringify.value(roleName(message.role), .{}, writer);

        switch (message.role) {
            .system => {
                try writer.writeAll(",\"content\":");
                if (message.content) |content| {
                    try std.json.Stringify.value(content, .{}, writer);
                } else {
                    try writer.writeAll("\"\"");
                }
            },
            .user => {
                const is_last = message_index == messages.len - 1;
                const has_verified_images = verified_images != null and verified_images.?.len > 0 and is_last;

                if (!has_verified_images) {
                    try writer.writeAll(",\"content\":");
                    if (message.content) |content| {
                        try std.json.Stringify.value(content, .{}, writer);
                    } else {
                        try writer.writeAll("\"\"");
                    }
                } else {
                    try writer.writeAll(",\"content\":[");
                    var wrote_part = false;
                    if (message.content) |content| {
                        if (content.len > 0) {
                            try writer.writeAll("{\"type\":\"text\",\"text\":");
                            try std.json.Stringify.value(content, .{}, writer);
                            try writer.writeByte('}');
                            wrote_part = true;
                        }
                    }
                    if (verified_images) |snapshots| {
                        if (is_last) {
                            for (snapshots) |snapshot| {
                                if (wrote_part) try writer.writeByte(',');
                                try writeImagePart(writer, alloc, snapshot);
                                wrote_part = true;
                            }
                        }
                    }
                    try writer.writeByte(']');
                }
            },
            .assistant => {
                try writer.writeAll(",\"content\":");
                if (message.content) |content| {
                    try std.json.Stringify.value(content, .{}, writer);
                } else {
                    try writer.writeAll("null");
                }
                if (message.tool_calls.len > 0) {
                    try writer.writeAll(",\"tool_calls\":[");
                    for (message.tool_calls, 0..) |call, call_idx| {
                        if (call_idx > 0) try writer.writeByte(',');
                        try writer.writeAll("{\"id\":");
                        try std.json.Stringify.value(call.id, .{}, writer);
                        try writer.writeAll(",\"type\":\"function\",\"function\":{\"name\":");
                        try std.json.Stringify.value(call.name, .{}, writer);
                        try writer.writeAll(",\"arguments\":");
                        try std.json.Stringify.value(call.arguments_json, .{}, writer);
                        try writer.writeAll("}}");
                    }
                    try writer.writeByte(']');
                }
            },
            .tool => {
                try writer.writeAll(",\"tool_call_id\":");
                if (message.tool_call_id) |tool_call_id| {
                    try std.json.Stringify.value(tool_call_id, .{}, writer);
                } else {
                    try writer.writeAll("\"\"");
                }
                try writer.writeAll(",\"content\":");
                if (message.content) |content| {
                    try std.json.Stringify.value(content, .{}, writer);
                } else {
                    try writer.writeAll("\"\"");
                }
            },
        }
        try writer.writeByte('}');
    }
}

fn writeImagePart(writer: *std.Io.Writer, alloc: Allocator, image: image_attachments.VerifiedSnapshot) !void {
    const encoded_len = std.base64.standard.Encoder.calcSize(image.bytes.len);
    const encoded = try alloc.alloc(u8, encoded_len);
    defer alloc.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, image.bytes);
    try writer.writeAll("{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:");
    try writer.writeAll(image.media_type);
    try writer.writeAll(";base64,");
    try writer.writeAll(encoded);
    try writer.writeAll("\"}}");
}

fn writeTools(
    writer: *std.Io.Writer,
    alloc: Allocator,
    tools: stream_provider.ToolSelection,
) !usize {
    var count: usize = 0;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll(",\"tools\":[");

    for (tools.advertised_names) |name| {
        const tool = tools.advertisedFunction(name) orelse continue;
        if (count > 0) try out.writer.writeByte(',');
        try writeFunctionTool(&out.writer, alloc, tool.name, tool.description, .{ .static = tool.input_schema });
        count += 1;
    }
    for (tools.additional_functions) |tool| {
        if (containsName(tools.advertised_names, tool.name)) continue;
        if (count > 0) try out.writer.writeByte(',');
        try writeFunctionTool(&out.writer, alloc, tool.name, tool.description, .{ .static = tool.input_schema });
        count += 1;
    }
    for (tools.selected_dynamic) |tool| {
        if (containsName(tools.advertised_names, tool.name)) continue;
        if (count > 0) try out.writer.writeByte(',');
        try writeFunctionTool(&out.writer, alloc, tool.name, tool.description, .{ .dynamic = tool.input_schema });
        count += 1;
    }
    try out.writer.writeByte(']');
    if (count > 0) try writer.writeAll(out.written());
    return count;
}

const InputSchema = union(enum) {
    static: model_tool_schema.ObjectSchema,
    dynamic: std.json.Value,
};

fn writeFunctionTool(
    writer: *std.Io.Writer,
    alloc: Allocator,
    name: []const u8,
    description: []const u8,
    input_schema: InputSchema,
) !void {
    if (name.len == 0) return error.InvalidToolSchema;
    try writer.writeAll("{\"type\":\"function\",\"function\":{\"name\":");
    try std.json.Stringify.value(name, .{}, writer);
    if (description.len > 0) {
        try writer.writeAll(",\"description\":");
        try model_tool_schema.writeCappedDescriptionJsonString(alloc, writer, description);
    }
    try writer.writeAll(",\"parameters\":");
    switch (input_schema) {
        .static => |schema| try model_tool_schema.writeObjectSchema(alloc, writer, schema),
        .dynamic => |schema| {
            if (schema != .object) return error.InvalidToolSchema;
            try std.json.Stringify.value(schema, .{}, writer);
        },
    }
    try writer.writeAll("}}");
}

fn containsName(names: []const []const u8, expected: []const u8) bool {
    for (names) |name| if (std.mem.eql(u8, name, expected)) return true;
    return false;
}

fn writeToolChoice(writer: *std.Io.Writer, choice: types.ToolChoice) !void {
    switch (choice) {
        .auto => try writer.writeAll("\"auto\""),
        .none => try writer.writeAll("\"none\""),
        .required => try writer.writeAll("\"required\""),
    }
}

const SseReader = struct {
    pending_line: std.ArrayList(u8) = .empty,
    aggregate_bytes: usize = 0,
    events: usize = 0,

    const Line = struct {
        bytes: []const u8,
        wire_bytes: usize,
    };

    fn deinit(self: *SseReader, alloc: Allocator) void {
        self.pending_line.deinit(alloc);
    }

    fn release(self: *SseReader) void {
        self.pending_line.clearRetainingCapacity();
    }

    fn next(self: *SseReader, alloc: Allocator, reader: anytype) !?[]const u8 {
        while (true) {
            const line = try self.readLine(alloc, reader) orelse return null;
            self.aggregate_bytes = std.math.add(usize, self.aggregate_bytes, line.wire_bytes) catch
                return error.ZaiResourceLimitExceeded;
            if (self.aggregate_bytes > max_sse_aggregate_bytes) return error.ZaiResourceLimitExceeded;

            const trimmed = std.mem.trim(u8, line.bytes, " \t\r");
            if (trimmed.len == 0 or trimmed[0] == ':') {
                self.release();
                continue;
            }
            if (!std.mem.startsWith(u8, trimmed, "data:")) {
                self.release();
                continue;
            }
            const data = std.mem.trim(u8, trimmed["data:".len..], " \t");
            if (std.mem.eql(u8, data, "[DONE]")) return null;
            self.events += 1;
            if (self.events > max_sse_events) return error.ZaiResourceLimitExceeded;
            return data;
        }
    }

    fn readLine(self: *SseReader, alloc: Allocator, reader: anytype) !?Line {
        while (true) {
            const fragment = reader.takeDelimiter('\n') catch |err| switch (err) {
                error.StreamTooLong => {
                    const buffered = reader.buffered();
                    if (buffered.len == 0) return error.ZaiSseReadStalled;
                    if (buffered.len > max_sse_line_bytes - self.pending_line.items.len) {
                        return error.ZaiSseEventTooLarge;
                    }
                    try self.pending_line.appendSlice(alloc, buffered);
                    reader.tossBuffered();
                    continue;
                },
                error.ReadFailed => return error.ReadFailed,
            } orelse {
                if (self.pending_line.items.len > 0) {
                    return .{
                        .bytes = self.pending_line.items,
                        .wire_bytes = self.pending_line.items.len,
                    };
                }
                return null;
            };
            if (fragment.len > max_sse_line_bytes - self.pending_line.items.len) {
                return error.ZaiSseEventTooLarge;
            }
            if (self.pending_line.items.len == 0) {
                return .{
                    .bytes = fragment,
                    .wire_bytes = fragment.len + 1,
                };
            }
            try self.pending_line.appendSlice(alloc, fragment);
            return .{
                .bytes = self.pending_line.items,
                .wire_bytes = self.pending_line.items.len + 1,
            };
        }
    }
};

const InFlightToolCall = struct {
    id: std.ArrayList(u8),
    name: std.ArrayList(u8),
    arguments_json: std.ArrayList(u8),
    started_emitted: bool = false,

    fn init() InFlightToolCall {
        return .{
            .id = .empty,
            .name = .empty,
            .arguments_json = .empty,
            .started_emitted = false,
        };
    }

    fn deinit(self: *InFlightToolCall, alloc: Allocator) void {
        self.id.deinit(alloc);
        self.name.deinit(alloc);
        self.arguments_json.deinit(alloc);
    }
};

const Reducer = struct {
    content: std.ArrayList(u8) = .empty,
    generation_id: std.ArrayList(u8) = .empty,
    in_flight_tools: std.ArrayList(InFlightToolCall) = .empty,
    finish_reason: ?types.ProviderFinishReason = null,
    usage: types.Usage = .{},

    fn init() Reducer {
        return .{};
    }

    fn deinit(self: *Reducer, alloc: Allocator) void {
        self.content.deinit(alloc);
        self.generation_id.deinit(alloc);
        for (self.in_flight_tools.items) |*tool| tool.deinit(alloc);
        self.in_flight_tools.deinit(alloc);
    }

    fn applyJson(
        self: *Reducer,
        alloc: Allocator,
        json_text: []const u8,
        events: stream_provider.EventSink,
        cancel_flag: *std.atomic.Value(bool),
        capture_limit: ?usize,
    ) !bool {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, json_text, .{}) catch
            return error.InvalidZaiSseEvent;
        defer parsed.deinit();

        if (parsed.value != .object) return error.InvalidZaiSseEvent;

        if (parsed.value.object.get("error")) |err_val| {
            if (err_val == .object or err_val == .string) {
                return error.ZaiResponseFailed;
            }
        }

        if (parsed.value.object.get("id")) |id_val| {
            if (id_val == .string and self.generation_id.items.len == 0) {
                try self.generation_id.appendSlice(alloc, id_val.string);
            }
        }

        if (parsed.value.object.get("usage")) |usage_val| {
            if (usage_val == .object) {
                if (usage_val.object.get("prompt_tokens")) |pt| {
                    if (pt == .integer and pt.integer >= 0) self.usage.input_tokens = @intCast(pt.integer);
                }
                if (usage_val.object.get("completion_tokens")) |ct| {
                    if (ct == .integer and ct.integer >= 0) self.usage.output_tokens = @intCast(ct.integer);
                }
                if (usage_val.object.get("completion_tokens_details")) |details| {
                    if (details == .object) {
                        if (details.object.get("reasoning_tokens")) |rt| {
                            if (rt == .integer and rt.integer >= 0) self.usage.reasoning_tokens = @intCast(rt.integer);
                        }
                    }
                }
                if (usage_val.object.get("prompt_tokens_details")) |details| {
                    if (details == .object) {
                        if (details.object.get("cached_tokens")) |ct| {
                            if (ct == .integer and ct.integer >= 0) self.usage.cache_read_tokens = @intCast(ct.integer);
                        }
                    }
                }
            }
        }

        var finished = false;
        if (parsed.value.object.get("choices")) |choices_val| {
            if (choices_val == .array) {
                for (choices_val.array.items) |choice| {
                    if (choice != .object) continue;

                    if (choice.object.get("finish_reason")) |fr_val| {
                        if (fr_val == .string and fr_val.string.len > 0) {
                            self.finish_reason = mapFinishReason(fr_val.string);
                            finished = true;
                        }
                    }

                    if (choice.object.get("delta")) |delta| {
                        if (delta != .object) continue;

                        if (delta.object.get("reasoning_content")) |rc_val| {
                            if (rc_val == .string and rc_val.string.len > 0) {
                                events.emit(.{ .reasoning_delta = rc_val.string });
                            }
                        } else if (delta.object.get("reasoning")) |rc_val| {
                            if (rc_val == .string and rc_val.string.len > 0) {
                                events.emit(.{ .reasoning_delta = rc_val.string });
                            }
                        } else if (delta.object.get("thinking")) |rc_val| {
                            if (rc_val == .string and rc_val.string.len > 0) {
                                events.emit(.{ .reasoning_delta = rc_val.string });
                            }
                        }

                        if (delta.object.get("content")) |c_val| {
                            if (c_val == .string and c_val.string.len > 0) {
                                events.emit(.{ .content_delta = c_val.string });
                                if (capture_limit) |limit| {
                                    const remaining = limit -| self.content.items.len;
                                    const to_append = @min(remaining, c_val.string.len);
                                    if (to_append > 0) try self.content.appendSlice(alloc, c_val.string[0..to_append]);
                                } else {
                                    try self.content.appendSlice(alloc, c_val.string);
                                }
                            }
                        }

                        if (delta.object.get("tool_calls")) |tc_val| {
                            if (tc_val == .array) {
                                for (tc_val.array.items) |tc_item| {
                                    try self.applyToolCallDelta(alloc, tc_item, events);
                                }
                            }
                        }
                    }
                }
            }
        }

        return finished;
    }

    fn applyToolCallDelta(
        self: *Reducer,
        alloc: Allocator,
        tool_call: std.json.Value,
        events: stream_provider.EventSink,
    ) !void {
        if (tool_call != .object) return;
        const index: usize = if (tool_call.object.get("index")) |idx_val|
            if (idx_val == .integer and idx_val.integer >= 0) @intCast(idx_val.integer) else self.in_flight_tools.items.len
        else
            self.in_flight_tools.items.len;

        while (self.in_flight_tools.items.len <= index) {
            if (self.in_flight_tools.items.len >= max_tool_calls) return error.ZaiToolCallLimitExceeded;
            try self.in_flight_tools.append(alloc, InFlightToolCall.init());
        }

        const tool = &self.in_flight_tools.items[index];
        if (tool_call.object.get("id")) |id_val| {
            if (id_val == .string and id_val.string.len > 0) {
                if (tool.id.items.len + id_val.string.len > max_tool_identity_bytes) {
                    return error.ZaiToolIdentityTooLarge;
                }
                try tool.id.appendSlice(alloc, id_val.string);
            }
        }

        if (tool_call.object.get("function")) |func_val| {
            if (func_val == .object) {
                if (func_val.object.get("name")) |name_val| {
                    if (name_val == .string and name_val.string.len > 0) {
                        if (tool.name.items.len + name_val.string.len > max_tool_identity_bytes) {
                            return error.ZaiToolIdentityTooLarge;
                        }
                        try tool.name.appendSlice(alloc, name_val.string);
                    }
                }

                if (tool.name.items.len > 0 and !tool.started_emitted) {
                    events.emit(.{
                        .tool_started = .{
                            .id = tool.id.items,
                            .name = tool.name.items,
                            .label = null,
                        },
                    });
                    tool.started_emitted = true;
                }

                if (func_val.object.get("arguments")) |args_val| {
                    if (args_val == .string and args_val.string.len > 0) {
                        if (tool.arguments_json.items.len + args_val.string.len > max_tool_arguments_bytes) {
                            return error.ZaiToolArgumentsTooLarge;
                        }
                        try tool.arguments_json.appendSlice(alloc, args_val.string);
                        events.emit(.{ .tool_input_delta = args_val.string });
                    }
                }
            }
        }

        if (tool.name.items.len > 0 and !tool.started_emitted) {
            events.emit(.{
                .tool_started = .{
                    .id = tool.id.items,
                    .name = tool.name.items,
                    .label = null,
                },
            });
            tool.started_emitted = true;
        }
    }

    fn finish(self: *Reducer, alloc: Allocator, cancel_flag: *std.atomic.Value(bool)) !types.ModelCompletion {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        var tool_calls: std.ArrayList(types.ToolCall) = .empty;
        errdefer {
            for (tool_calls.items) |call| types.freeToolCall(alloc, call);
            tool_calls.deinit(alloc);
        }
        try tool_calls.ensureTotalCapacity(alloc, self.in_flight_tools.items.len);
        for (self.in_flight_tools.items) |*tool| {
            const id = try alloc.dupe(u8, tool.id.items);
            errdefer alloc.free(id);
            const name = try alloc.dupe(u8, tool.name.items);
            errdefer alloc.free(name);
            const args = if (tool.arguments_json.items.len == 0)
                try alloc.dupe(u8, "{}")
            else
                try alloc.dupe(u8, tool.arguments_json.items);
            errdefer alloc.free(args);

            tool_calls.appendAssumeCapacity(.{
                .id = id,
                .name = name,
                .arguments_json = args,
                .argument_integrity = .valid,
                .provisional_id = null,
                .provider_result = null,
                .final_identity = .valid,
                .provenance = .fx_local,
            });
        }

        const content_str = if (self.content.items.len > 0)
            try alloc.dupe(u8, self.content.items)
        else
            null;
        errdefer if (content_str) |c| alloc.free(c);

        const gen_id = if (self.generation_id.items.len > 0)
            try alloc.dupe(u8, self.generation_id.items)
        else
            null;
        errdefer if (gen_id) |g| alloc.free(g);

        const finish_reason: types.ProviderFinishReason = self.finish_reason orelse if (tool_calls.items.len > 0)
            .tool_calls
        else
            .stop;

        return types.ModelCompletion{
            .content = content_str,
            .tool_calls = try tool_calls.toOwnedSlice(alloc),
            .generation_id = gen_id,
            .finish_reason = finish_reason,
            .usage = self.usage,
        };
    }
};

fn mapFinishReason(reason: []const u8) types.ProviderFinishReason {
    if (std.mem.eql(u8, reason, "stop")) return .stop;
    if (std.mem.eql(u8, reason, "tool_calls") or std.mem.eql(u8, reason, "function_call")) return .tool_calls;
    if (std.mem.eql(u8, reason, "length")) return .length;
    if (std.mem.eql(u8, reason, "content_filter")) return .content_filter;
    return .other;
}

pub fn consumeSse(
    alloc: Allocator,
    reader: anytype,
    events: stream_provider.EventSink,
    cancel_flag: *std.atomic.Value(bool),
    content_capture_limit: ?usize,
) !types.ModelCompletion {
    var reducer = Reducer.init();
    defer reducer.deinit(alloc);
    var sse: SseReader = .{};
    defer sse.deinit(alloc);

    while (try sse.next(alloc, reader)) |json_text| {
        defer sse.release();
        if (try reducer.applyJson(alloc, json_text, events, cancel_flag, content_capture_limit)) {
            break;
        }
    }
    return try reducer.finish(alloc, cancel_flag);
}

const OpenedRequest = struct {
    request: ?std.http.Client.Request,

    pub fn deinit(self: *OpenedRequest, _: Allocator) void {
        if (self.request) |*request| request.deinit();
        self.request = null;
    }

    pub fn take(self: *OpenedRequest) std.http.Client.Request {
        const request = self.request.?;
        self.request = null;
        return request;
    }
};

const OpenRequestOperation = struct {
    client: *std.http.Client,
    uri: std.Uri,
    auth_header: []const u8,
    extra_headers: []const std.http.Header,

    pub fn run(self: *@This()) !OpenedRequest {
        return .{ .request = try self.client.request(.POST, self.uri, .{
            .headers = .{
                .content_type = .{ .override = "application/json" },
                .authorization = .{ .override = self.auth_header },
                .accept_encoding = .omit,
                .user_agent = .{ .override = gateway_client.user_agent },
            },
            .extra_headers = self.extra_headers,
            .keep_alive = false,
            .redirect_behavior = .unhandled,
        }) };
    }
};

pub fn streamPrepared(
    alloc: Allocator,
    request: stream_provider.ModelRequest,
    payload: []const u8,
) !stream_provider.Result {
    if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
    const auth_header = try std.fmt.allocPrint(alloc, "Bearer {s}", .{request.credential.secret});
    defer secret.zeroAndFree(alloc, auth_header);

    const request_endpoint = try resolveEndpoint(alloc);
    defer alloc.free(request_endpoint);
    const uri = try std.Uri.parse(request_endpoint);

    var extra_headers_buf: [4]std.http.Header = undefined;
    var extra_count: usize = 0;
    extra_headers_buf[extra_count] = .{ .name = "accept", .value = "text/event-stream" };
    extra_count += 1;

    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();
    var open_operation = OpenRequestOperation{
        .client = &client,
        .uri = uri,
        .auth_header = auth_header,
        .extra_headers = extra_headers_buf[0..extra_count],
    };
    var connect_deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(connect_timeout_ms),
    });
    if (request.deadline) |deadline| {
        if (std.Io.Clock.Timestamp.compare(deadline, .lt, connect_deadline)) {
            connect_deadline = deadline;
        }
    }
    try request.admission.admit();
    var opened = try gateway_client.runBoundedHttpOperation(
        OpenedRequest,
        alloc,
        request.cancel_flag,
        connect_deadline,
        &open_operation,
    );
    var http_request = opened.take();
    defer http_request.deinit();

    var cancel_watch_done = std.atomic.Value(bool).init(false);
    const cancel_watcher = if (http_request.connection) |connection|
        if (request.deadline) |deadline|
            try gateway_client.spawnHttpCancelWatcherBounded(
                &cancel_watch_done,
                request.cancel_flag,
                deadline,
                connection.stream_writer.stream,
            )
        else
            try gateway_client.spawnHttpCancelWatcher(
                &cancel_watch_done,
                request.cancel_flag,
                connection.stream_writer.stream,
            )
    else
        null;
    defer {
        cancel_watch_done.store(true, .seq_cst);
        if (cancel_watcher) |thread| thread.join();
    }
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;

    http_request.transfer_encoding = .{ .content_length = payload.len };
    var send_buffer: [8192]u8 = undefined;
    request.delivery.markPossiblySent();
    var body_writer = try http_request.sendBodyUnflushed(&send_buffer);
    try body_writer.writer.writeAll(payload);
    try body_writer.end();
    if (http_request.connection) |connection| try connection.flush();
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;

    var response = try http_request.receiveHead(&.{});
    if (response.head.status != .ok) {
        var transfer: [16 * 1024]u8 = undefined;
        const reader = response.reader(&transfer);
        const bounded_body = reader.allocRemaining(alloc, .limited(max_error_body_bytes + 1)) catch |err| switch (err) {
            error.StreamTooLong => try alloc.dupe(u8, "Z.ai error response exceeded the local limit"),
            else => return err,
        };
        const body = if (bounded_body.len > max_error_body_bytes) body: {
            alloc.free(bounded_body);
            break :body try alloc.dupe(u8, "Z.ai error response exceeded the local limit");
        } else bounded_body;
        return .{ .failed = .{
            .kind = stream_provider.failureKindForHttpStatus(response.head.status),
            .detail = body,
            .ownership = .owned,
        } };
    }

    var transfer_buffer: [transfer_buffer_bytes]u8 = undefined;
    const reader = response.reader(&transfer_buffer);
    const completion = try consumeSse(
        alloc,
        reader,
        request.events,
        request.cancel_flag,
        request.content_capture_limit,
    );

    const usage_outcome: stream_provider.UsageOutcome = if (comptime @hasField(model_provider.ProviderId, "zai"))
        .{ .exact = .zai }
    else
        .{ .unavailable = .unbilled };

    return .{ .completed = .{
        .completion = completion,
        .usage = usage_outcome,
        .ownership = .owned,
    } };
}

fn streamCompletion(
    _: ?*anyopaque,
    alloc: Allocator,
    request: stream_provider.ModelRequest,
) !stream_provider.Result {
    if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
    if (request.credential.secret.len == 0) {
        return stream_provider.failResult(error.ZaiCredentialRequired);
    }
    try validateModel(request.model);
    const payload = try buildRequest(alloc, request.data());
    defer alloc.free(payload);
    var result = streamPrepared(alloc, request, payload) catch |err| {
        if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
        if (requestDeadlineExpired(request)) return stream_provider.failResult(error.Timeout);
        request.attempt_evidence.network_failure = gateway_client.networkFailureEvidence(err, request.delivery.load());
        return err;
    };
    if (requestDeadlineExpired(request)) {
        result.deinit(alloc);
        return stream_provider.failResult(error.Timeout);
    }
    return result;
}

fn requestDeadlineExpired(request: stream_provider.ModelRequest) bool {
    const deadline = request.deadline orelse return false;
    const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    return !std.Io.Clock.Timestamp.compare(now, .lt, deadline);
}

// -----------------------------------------------------------------------------
// Unit Tests
// -----------------------------------------------------------------------------

test "Z.ai request serializes OpenAI-compatible JSON messages, tools, and options" {
    const read_file_schema = model_tool_schema.FunctionSchema{
        .name = "read_file",
        .description = "Read a file.",
        .input_schema = .{},
    };
    const messages = [_]types.ChatMessage{
        .{ .role = .system, .content = "You are an expert coder." },
        .{ .role = .user, .content = "Inspect codebase" },
        .{
            .role = .assistant,
            .tool_calls = &.{.{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"main.zig\"}" }},
        },
        .{ .role = .tool, .tool_call_id = "call_1", .tool_name = "read_file", .content = "fn main() void {}" },
    };
    const body = try buildRequest(std.testing.allocator, .{
        .model = "glm-5.3",
        .messages = &messages,
        .tools = .{ .additional_functions = &.{read_file_schema} },
        .tool_choice = .auto,
        .provider_options = .{ .reasoning = types.ReasoningEffort.literal("high") },
        .max_output_tokens = 8192,
    });
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.find(u8, body, "\"model\":\"glm-5.3\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"stream\":true") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"role\":\"system\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"content\":\"You are an expert coder.\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"role\":\"assistant\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"tool_calls\":[{\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"main.zig\\\"}\"}}]") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"role\":\"tool\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"tool_call_id\":\"call_1\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"thinking\":{\"type\":\"enabled\"}") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"max_tokens\":8192") != null);
}

test "Z.ai request omits thinking fields when effort is the provider default" {
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "hi" }};
    const body = try buildRequest(std.testing.allocator, .{
        .model = "glm-5.2",
        .messages = &messages,
        .tool_choice = .auto,
        .provider_options = .{ .reasoning = types.ReasoningEffort.auto },
    });
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.find(u8, body, "thinking") == null);
    try std.testing.expect(std.mem.find(u8, body, "reasoning_effort") == null);
}

test "Z.ai request serializes image attachments in OpenAI format" {
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Look at this" }};
    var fake_bytes = [_]u8{ 1, 2, 3, 4 };
    const images = [_]image_attachments.VerifiedSnapshot{.{
        .media_type = "image/png",
        .bytes = &fake_bytes,
    }};
    const body = try buildRequest(std.testing.allocator, .{
        .model = "glm-5.3",
        .messages = &messages,
        .tool_choice = .none,
        .provider_options = .{},
        .verified_images = &images,
    });
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.find(u8, body, "\"type\":\"image_url\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "data:image/png;base64,") != null);
}

test "Z.ai endpoint resolution defaults to coding endpoint and handles env overrides" {
    const endpoint = try resolveEndpoint(std.testing.allocator);
    defer std.testing.allocator.free(endpoint);
    try std.testing.expectEqualStrings(default_endpoint, endpoint);
}

const EventCollector = struct {
    contents: std.ArrayList([]const u8),
    reasonings: std.ArrayList([]const u8),
    tools: std.ArrayList([]const u8),
    tool_inputs: std.ArrayList([]const u8),

    fn init() EventCollector {
        return .{
            .contents = .empty,
            .reasonings = .empty,
            .tools = .empty,
            .tool_inputs = .empty,
        };
    }

    fn deinit(self: *EventCollector, alloc: Allocator) void {
        for (self.contents.items) |item| alloc.free(item);
        self.contents.deinit(alloc);
        for (self.reasonings.items) |item| alloc.free(item);
        self.reasonings.deinit(alloc);
        for (self.tools.items) |item| alloc.free(item);
        self.tools.deinit(alloc);
        for (self.tool_inputs.items) |item| alloc.free(item);
        self.tool_inputs.deinit(alloc);
    }

    fn emitFn(context: *anyopaque, event: stream_provider.Event) void {
        const self: *EventCollector = @ptrCast(@alignCast(context));
        const alloc = std.testing.allocator;
        switch (event) {
            .content_delta => |delta| self.contents.append(alloc, alloc.dupe(u8, delta) catch unreachable) catch unreachable,
            .reasoning_delta => |delta| self.reasonings.append(alloc, alloc.dupe(u8, delta) catch unreachable) catch unreachable,
            .tool_started => |tool| self.tools.append(alloc, alloc.dupe(u8, tool.name) catch unreachable) catch unreachable,
            .tool_input_delta => |delta| self.tool_inputs.append(alloc, alloc.dupe(u8, delta) catch unreachable) catch unreachable,
        }
    }

    fn sink(self: *EventCollector) stream_provider.EventSink {
        return .{
            .context = self,
            .emit_fn = emitFn,
        };
    }
};

test "Z.ai SSE stream parses text, reasoning content, tool calls, and usage" {
    const raw_sse =
        "data: {\"id\":\"chatcmpl-1\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"reasoning_content\":\"Thinking step 1...\"}}]}\n\n" ++
        "data: {\"id\":\"chatcmpl-1\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hello \"}}]}\n\n" ++
        "data: {\"id\":\"chatcmpl-1\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"world!\"}}]}\n\n" ++
        "data: {\"id\":\"chatcmpl-1\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_01\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\"}}]}}]}\n\n" ++
        "data: {\"id\":\"chatcmpl-1\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"ls\\\"}\"}}]}}]}\n\n" ++
        "data: {\"id\":\"chatcmpl-1\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":15,\"completion_tokens\":25,\"total_tokens\":40,\"completion_tokens_details\":{\"reasoning_tokens\":8}}}\n\n" ++
        "data: [DONE]\n\n";

    var reader: std.Io.Reader = .fixed(raw_sse);
    var collector = EventCollector.init();
    defer collector.deinit(std.testing.allocator);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const completion = try consumeSse(
        std.testing.allocator,
        &reader,
        collector.sink(),
        &cancel_flag,
        null,
    );
    defer {
        var res = stream_provider.Result{ .completed = .{ .completion = completion, .ownership = .owned } };
        res.deinit(std.testing.allocator);
    }

    try std.testing.expectEqualStrings("chatcmpl-1", completion.generation_id.?);
    try std.testing.expectEqualStrings("Hello world!", completion.content.?);
    try std.testing.expectEqual(types.ProviderFinishReason.tool_calls, completion.finish_reason.?);
    try std.testing.expectEqual(@as(?u64, 15), completion.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 25), completion.usage.output_tokens);
    try std.testing.expectEqual(@as(?u64, 8), completion.usage.reasoning_tokens);

    try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
    try std.testing.expectEqualStrings("call_01", completion.tool_calls[0].id);
    try std.testing.expectEqualStrings("bash", completion.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"command\":\"ls\"}", completion.tool_calls[0].arguments_json);

    try std.testing.expect(collector.reasonings.items.len > 0);
    try std.testing.expectEqualStrings("Thinking step 1...", collector.reasonings.items[0]);
    try std.testing.expect(collector.tools.items.len > 0);
    try std.testing.expectEqualStrings("bash", collector.tools.items[0]);
}

test "Z.ai SSE stream detects error events" {
    const raw_sse =
        "data: {\"error\":{\"message\":\"Invalid API key\",\"type\":\"invalid_request_error\"}}\n\n";

    var reader: std.Io.Reader = .fixed(raw_sse);
    var collector = EventCollector.init();
    defer collector.deinit(std.testing.allocator);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const err = consumeSse(
        std.testing.allocator,
        &reader,
        collector.sink(),
        &cancel_flag,
        null,
    );
    try std.testing.expectError(error.ZaiResponseFailed, err);
}

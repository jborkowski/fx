const std = @import("std");
const image_attachments = @import("../core/images/image_attachments.zig");
const io_mod = @import("../core/shared/io.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const secret = @import("../core/auth/secret.zig");
const antigravity_identity = @import("../core/auth/antigravity_identity.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const types = @import("../core/shared/types.zig");
const gateway_client = @import("client.zig");

const Allocator = std.mem.Allocator;
const endpoint = "https://cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse";
const endpoint_fallback = "https://daily-cloudcode-pa.sandbox.googleapis.com/v1internal:streamGenerateContent?alt=sse";
const e2e_endpoint_env = "FX_E2E_ANTIGRAVITY_STREAM_URL";
const max_error_body_bytes: usize = 256 * 1024;
const max_sse_line_bytes: usize = 1024 * 1024;
const max_sse_aggregate_bytes: usize = 64 * 1024 * 1024;
const max_sse_events: usize = 100_000;
const max_tool_calls: usize = 128;
const max_thought_signature_bytes: usize = 64 * 1024;
const max_tool_identity_bytes: usize = 1024;
const max_tool_arguments_bytes: usize = 4 * 1024 * 1024;
const transfer_buffer_bytes: usize = 256 * 1024;
const connect_timeout_ms: i64 = 30_000;

pub const agent_stream_provider = stream_provider.Provider{
    .stream_fn = streamCompletion,
};

pub fn routeModel(model: []const u8, effort: ?types.ReasoningEffort) []const u8 {
    const label = if (effort) |*value| value.label() else "off";
    if (std.mem.eql(u8, model, "gemini-3.7-flash")) return "gemini-3.7-flash-tiered";
    if (std.mem.eql(u8, model, "gemini-3.6-flash")) {
        if (std.mem.eql(u8, label, "medium")) return "gemini-3.6-flash-medium";
        if (std.mem.eql(u8, label, "high") or std.mem.eql(u8, label, "xhigh")) return "gemini-3.6-flash-high";
        return "gemini-3.6-flash-low";
    }
    if (std.mem.eql(u8, model, "claude-opus-4-6")) return "claude-opus-4-6-thinking";
    if (std.mem.eql(u8, model, "claude-sonnet-4-6")) return "claude-sonnet-4-6";
    if (std.mem.eql(u8, model, "gemini-3.1-pro")) {
        if (std.mem.eql(u8, label, "high") or std.mem.eql(u8, label, "xhigh")) return "gemini-pro-agent";
        return "gemini-3.1-pro-low";
    }
    if (std.mem.eql(u8, model, "gemini-3.5-flash")) {
        if (std.mem.eql(u8, label, "high") or std.mem.eql(u8, label, "xhigh")) return "gemini-3-flash-agent";
        if (std.mem.eql(u8, label, "low") or std.mem.eql(u8, label, "medium")) return "gemini-3.5-flash-low";
        return "gemini-3.5-flash-extra-low";
    }
    if (std.mem.eql(u8, model, "gpt-oss-120b")) return "gpt-oss-120b-medium";
    return model;
}

fn validateIdentity(value: []const u8) !void {
    if (value.len == 0 or value.len > 256) return error.InvalidAntigravityIdentity;
    for (value) |byte| if (byte <= 0x20 or byte == 0x7f) return error.InvalidAntigravityIdentity;
}

pub fn buildRequest(alloc: Allocator, request: stream_provider.RequestData, project: []const u8) ![]u8 {
    return buildRequestWithRuntimeModel(alloc, request, project, routeModel(request.model, request.provider_options.reasoning));
}

fn buildRequestWithRuntimeModel(alloc: Allocator, request: stream_provider.RequestData, project: []const u8, runtime_model: []const u8) ![]u8 {
    try validateIdentity(request.model);
    try validateIdentity(project);
    if (request.budget) |budget| if (budget.cancel_flag) |flag| {
        if (flag.load(.seq_cst)) return error.Cancelled;
    };

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("{\"project\":");
    try std.json.Stringify.value(project, .{}, writer);
    try writer.writeAll(",\"model\":");
    try std.json.Stringify.value(runtime_model, .{}, writer);
    try writer.writeAll(",\"request\":{\"contents\":[");
    try writeMessages(writer, alloc, request, runtime_model);
    try writer.writeAll("],\"systemInstruction\":{\"role\":\"user\",\"parts\":[{\"text\":\"You are Antigravity, a powerful agentic AI coding assistant designed by Google DeepMind. You are pair programming with a user to solve coding tasks. Be concise, practical, and tool-aware.\"}");
    for (request.messages) |message| {
        if (message.role != .system) continue;
        const content = message.content orelse continue;
        if (content.len == 0) continue;
        try writer.writeAll(",{\"text\":");
        try std.json.Stringify.value(content, .{}, writer);
        try writer.writeByte('}');
    }
    try writer.writeAll("]},\"generationConfig\":{");
    var wrote_config = false;
    if (std.mem.eql(u8, runtime_model, "gemini-3.7-flash-tiered")) {
        const level = thinkingLevel(request.provider_options.reasoning);
        try writer.writeAll("\"thinkingConfig\":{\"thinkingLevel\":");
        try std.json.Stringify.value(level, .{}, writer);
        try writer.writeByte('}');
        wrote_config = true;
    }
    const max_tokens = @min(request.max_output_tokens orelse maxOutputTokens(runtime_model), maxOutputTokens(runtime_model));
    if (wrote_config) try writer.writeByte(',');
    try writer.print("\"maxOutputTokens\":{d}", .{max_tokens});
    try writer.writeByte('}');
    if (hasTools(request.tools)) {
        try writer.writeAll(",\"tools\":[{\"functionDeclarations\":[");
        try writeTools(writer, alloc, request.tools, request.model);
        try writer.writeAll("]}],\"toolConfig\":{\"functionCallingConfig\":{\"mode\":");
        try std.json.Stringify.value(toolChoiceMode(request.tool_choice, request.model), .{}, writer);
        try writer.writeAll("}}");
    }
    try writer.writeByte('}');
    try writer.writeAll(",\"requestType\":\"agent\",\"userAgent\":\"antigravity\",\"requestId\":");
    const request_id = try std.fmt.allocPrint(alloc, "antigravity-{d}", .{@max(io_mod.milliTimestamp(), 0)});
    defer alloc.free(request_id);
    try std.json.Stringify.value(request_id, .{}, writer);
    try writer.writeByte('}');
    return out.toOwnedSlice();
}

fn thinkingLevel(effort: ?types.ReasoningEffort) []const u8 {
    const label = if (effort) |*value| value.label() else return "LOW";
    if (std.mem.eql(u8, label, "high") or std.mem.eql(u8, label, "xhigh")) return "HIGH";
    if (std.mem.eql(u8, label, "medium")) return "MEDIUM";
    return "LOW";
}

fn maxOutputTokens(runtime_model: []const u8) u32 {
    if (std.mem.startsWith(u8, runtime_model, "claude-")) return 64_000;
    if (std.mem.startsWith(u8, runtime_model, "gpt-oss-")) return 32_768;
    if (std.mem.startsWith(u8, runtime_model, "gemini-3.1-pro") or std.mem.eql(u8, runtime_model, "gemini-pro-agent")) return 65_535;
    if (std.mem.startsWith(u8, runtime_model, "gemini-")) return 65_536;
    return 8_192;
}

fn writeMessages(writer: *std.Io.Writer, alloc: Allocator, request: stream_provider.RequestData, runtime_model: []const u8) !void {
    var first = true;
    var first_non_system: ?types.ChatRole = null;
    for (request.messages) |message| if (message.role != .system) {
        first_non_system = message.role;
        break;
    };
    if (first_non_system == .assistant) {
        try writer.writeAll("{\"role\":\"user\",\"parts\":[{\"text\":\"Hello\"}]}");
        first = false;
    }
    for (request.messages, 0..) |message, message_index| {
        if (message.role == .system) continue;
        if (!first) try writer.writeByte(',');
        first = false;
        const role = if (message.role == .assistant) "model" else "user";
        try writer.writeAll("{\"role\":");
        try std.json.Stringify.value(role, .{}, writer);
        try writer.writeAll(",\"parts\":[");
        var first_part = true;
        if (message.role == .tool) {
            try writeToolResult(writer, message, needsToolIds(request.model, runtime_model));
            first_part = false;
        } else {
            if (message.content) |content| if (content.len > 0) {
                try writer.writeAll("{\"text\":");
                try std.json.Stringify.value(content, .{}, writer);
                try writer.writeByte('}');
                first_part = false;
            };
            if (message.role == .assistant) {
                var state_parsed: ?std.json.Parsed(std.json.Value) = null;
                defer if (state_parsed) |*parsed| parsed.deinit();
                if (message.provider_state_json) |state_json| {
                    if (std.json.parseFromSlice(std.json.Value, alloc, state_json, .{})) |parsed| {
                        state_parsed = parsed;
                    } else |_| {}
                }
                for (message.tool_calls) |call| {
                    if (!first_part) try writer.writeByte(',');
                    const thought_signature = if (state_parsed) |parsed| thoughtSignatureFor(parsed.value, call.id) else null;
                    try writeFunctionCall(writer, call, needsToolIds(request.model, runtime_model), thought_signature);
                    first_part = false;
                }
            }
            if (request.verified_images) |images| if (message_index == request.messages.len - 1 and message.role == .user) {
                for (images) |image| {
                    if (!first_part) try writer.writeByte(',');
                    try writeImage(writer, alloc, image);
                    first_part = false;
                }
            };
        }
        if (first_part) try writer.writeAll("{\"text\":\"\"}");
        try writer.writeAll("]}");
    }
}

fn needsToolIds(model: []const u8, runtime_model: []const u8) bool {
    return std.mem.startsWith(u8, model, "claude-") or std.mem.startsWith(u8, model, "gpt-oss-") or
        std.mem.startsWith(u8, runtime_model, "claude-") or std.mem.startsWith(u8, runtime_model, "gpt-oss-");
}

fn thoughtSignatureFor(state: std.json.Value, call_id: []const u8) ?[]const u8 {
    if (state != .array) return null;
    for (state.array.items) |item| {
        if (item != .object) continue;
        const id = item.object.get("id") orelse continue;
        if (id != .string or !std.mem.eql(u8, id.string, call_id)) continue;
        const signature = item.object.get("thoughtSignature") orelse return null;
        if (signature != .string or signature.string.len == 0) return null;
        return signature.string;
    }
    return null;
}

fn writeFunctionCall(writer: *std.Io.Writer, call: types.ToolCall, include_id: bool, thought_signature: ?[]const u8) !void {
    try writer.writeAll("{\"functionCall\":{");
    if (include_id) {
        try writer.writeAll("\"id\":");
        try std.json.Stringify.value(call.id, .{}, writer);
        try writer.writeByte(',');
    }
    try writer.writeAll("\"name\":");
    try std.json.Stringify.value(call.name, .{}, writer);
    try writer.writeAll(",\"args\":");
    var parsed = try std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, call.arguments_json, .{});
    defer parsed.deinit();
    try std.json.Stringify.value(parsed.value, .{}, writer);
    try writer.writeByte('}');
    if (thought_signature) |signature| {
        try writer.writeAll(",\"thoughtSignature\":");
        try std.json.Stringify.value(signature, .{}, writer);
    }
    try writer.writeByte('}');
}

fn writeToolResult(writer: *std.Io.Writer, message: types.ChatMessage, include_id: bool) !void {
    const name = message.tool_name orelse "tool";
    try writer.writeAll("{\"functionResponse\":{");
    if (include_id) {
        try writer.writeAll("\"id\":");
        try std.json.Stringify.value(message.tool_call_id orelse "tool", .{}, writer);
        try writer.writeByte(',');
    }
    try writer.writeAll("\"name\":");
    try std.json.Stringify.value(name, .{}, writer);
    try writer.writeAll(",\"response\":{\"output\":");
    try std.json.Stringify.value(message.content orelse "", .{}, writer);
    try writer.writeAll("}}}");
}

fn writeImage(writer: *std.Io.Writer, alloc: Allocator, image: image_attachments.VerifiedSnapshot) !void {
    const encoded_len = std.base64.standard.Encoder.calcSize(image.bytes.len);
    const encoded = try alloc.alloc(u8, encoded_len);
    defer alloc.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, image.bytes);
    try writer.writeAll("{\"inlineData\":{\"mimeType\":");
    try std.json.Stringify.value(image.media_type, .{}, writer);
    try writer.writeAll(",\"data\":");
    try std.json.Stringify.value(encoded, .{}, writer);
    try writer.writeAll("}}");
}

fn hasTools(tools: stream_provider.ToolSelection) bool {
    return tools.advertised_functions.len + tools.additional_functions.len + tools.selected_dynamic.len > 0;
}

fn writeTools(writer: *std.Io.Writer, alloc: Allocator, tools: stream_provider.ToolSelection, model: []const u8) !void {
    var first = true;
    for (tools.advertised_functions) |tool| {
        if (!first) try writer.writeByte(',');
        try writeStaticTool(writer, alloc, tool, model);
        first = false;
    }
    for (tools.additional_functions) |tool| {
        if (!first) try writer.writeByte(',');
        try writeStaticTool(writer, alloc, tool, model);
        first = false;
    }
    for (tools.selected_dynamic) |tool| {
        if (!first) try writer.writeByte(',');
        try writer.writeAll("{\"name\":");
        try std.json.Stringify.value(tool.name, .{}, writer);
        try writer.writeAll(",\"description\":");
        try std.json.Stringify.value(tool.description, .{}, writer);
        if (legacyToolSchema(model)) {
            try writer.writeAll(",\"parameters\":");
            try writeNormalizedCustomSchema(writer, alloc, tool.input_schema);
        } else {
            try writer.writeAll(",\"parametersJsonSchema\":");
            try std.json.Stringify.value(tool.input_schema, .{}, writer);
        }
        try writer.writeByte('}');
        first = false;
    }
}

fn writeNormalizedCustomSchema(writer: *std.Io.Writer, alloc: Allocator, schema: std.json.Value) !void {
    try writeNormalizedCustomSchemaValue(writer, alloc, schema, true);
}

fn writeNormalizedCustomSchemaValue(
    writer: *std.Io.Writer,
    alloc: Allocator,
    schema: std.json.Value,
    force_object: bool,
) !void {
    const schema_type = customSchemaType(schema, force_object);
    try writer.writeAll("{\"type\":");
    try std.json.Stringify.value(schema_type, .{}, writer);

    if (schema == .object) {
        const properties = schema.object.get("properties");
        const required = schema.object.get("required");
        const items = schema.object.get("items");
        const description = schema.object.get("description");
        const enum_values = schema.object.get("enum");

        if (description) |description_value| {
            if (description_value == .string) {
                try writer.writeAll(",\"description\":");
                try model_tool_schema.writeCappedDescriptionJsonString(alloc, writer, description_value.string);
            }
        }

        if (std.mem.eql(u8, schema_type, "object")) {
            try writer.writeAll(",\"properties\":");
            try writer.writeByte('{');
            if (properties) |value| {
                if (value == .object) {
                    var iterator = value.object.iterator();
                    var first = true;
                    while (iterator.next()) |entry| {
                        if (!first) try writer.writeByte(',');
                        first = false;
                        try std.json.Stringify.value(entry.key_ptr.*, .{}, writer);
                        try writer.writeByte(':');
                        try writeNormalizedCustomSchemaValue(writer, alloc, entry.value_ptr.*, false);
                    }
                }
            }
            try writer.writeByte('}');

            if (required) |required_value| {
                if (required_value == .array and required_value.array.items.len > 0) {
                    var required_count: usize = 0;
                    for (required_value.array.items) |required_item| {
                        if (required_item == .string) required_count += 1;
                    }
                    if (required_count > 0) {
                        try writer.writeAll(",\"required\":");
                        try writer.writeByte('[');
                        var index: usize = 0;
                        for (required_value.array.items) |required_item| {
                            if (required_item != .string) continue;
                            if (index > 0) try writer.writeByte(',');
                            index += 1;
                            try std.json.Stringify.value(required_item.string, .{}, writer);
                        }
                        try writer.writeByte(']');
                    }
                }
            }
        } else if (std.mem.eql(u8, schema_type, "array")) {
            if (items) |items_value| {
                if (items_value == .object or items_value == .array) {
                    try writer.writeAll(",\"items\":");
                    if (items_value == .object) {
                        try writeNormalizedCustomSchemaValue(writer, alloc, items_value, false);
                    } else {
                        if (items_value.array.items.len == 1) {
                            try writeNormalizedCustomSchemaValue(writer, alloc, items_value.array.items[0], false);
                        }
                    }
                }
            }
        }

        if (enum_values) |array| {
            if (array == .array) try writeLegacyEnum(writer, array);
        }
    }

    try writer.writeByte('}');
}

fn writeLegacyEnum(writer: *std.Io.Writer, value: std.json.Value) !void {
    if (value != .array) return;
    try writer.writeAll(",\"enum\":");
    try writer.writeByte('[');
    var first = true;
    for (value.array.items) |item| {
        switch (item) {
            .string, .integer, .float, .number_string, .bool, .null => {
                if (!first) try writer.writeByte(',');
                try std.json.Stringify.value(item, .{}, writer);
                first = false;
            },
            else => {},
        }
    }
    try writer.writeByte(']');
}

fn customSchemaType(schema: std.json.Value, force_object: bool) []const u8 {
    switch (schema) {
        .string => return "string",
        .integer => return "integer",
        .float, .number_string => return "number",
        .bool => return "boolean",
        .null => return "null",
        .array => return "array",
        .object => {
            if (schema.object.get("type")) |type_value| {
                if (type_value == .string) return type_value.string;
            }
            if (schema.object.get("properties") != null) return "object";
            if (schema.object.get("items") != null) return "array";
            return if (force_object) "object" else "string";
        },
    }
}

fn writeStaticTool(writer: *std.Io.Writer, alloc: Allocator, tool: model_tool_schema.FunctionSchema, model: []const u8) !void {
    try writer.writeAll("{\"name\":");
    try std.json.Stringify.value(tool.name, .{}, writer);
    try writer.writeAll(",\"description\":");
    try model_tool_schema.writeCappedDescriptionJsonString(alloc, writer, tool.description);
    if (legacyToolSchema(model)) {
        try writer.writeAll(",\"parameters\":");
        try model_tool_schema.writeCustomBridgeObjectSchema(alloc, writer, tool.input_schema);
    } else {
        try writer.writeAll(",\"parametersJsonSchema\":");
        try model_tool_schema.writeObjectSchema(alloc, writer, tool.input_schema);
    }
    try writer.writeByte('}');
}

fn legacyToolSchema(model: []const u8) bool {
    return std.mem.startsWith(u8, model, "claude-") or std.mem.startsWith(u8, model, "gpt-oss-");
}

fn toolChoiceMode(choice: types.ToolChoice, model: []const u8) []const u8 {
    return switch (choice) {
        .none => "NONE",
        .required => "ANY",
        .auto => if (std.mem.startsWith(u8, model, "claude-")) "VALIDATED" else "AUTO",
    };
}

fn streamCompletion(_: ?*anyopaque, alloc: Allocator, request: stream_provider.ModelRequest) !stream_provider.Result {
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
    if (request.credential.source != .antigravity_subscription) return error.AntigravitySubscriptionCredentialRequired;
    const project = request.credential.account_id orelse return error.AntigravitySubscriptionProjectRequired;
    try validateIdentity(project);
    const endpoint_plan = try resolveEndpointPlan();
    return streamWithFallback(alloc, request, project, endpoint_plan) catch |err| {
        if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
        request.attempt_evidence.network_failure = gateway_client.networkFailureEvidence(err, request.delivery.load());
        return err;
    };
}

const EndpointPlan = struct {
    primary: []const u8,
    fallback: ?[]const u8,
};

fn resolveEndpointPlan() !EndpointPlan {
    if (io_mod.getenv(e2e_endpoint_env)) |override| {
        if (!gateway_client.isLoopbackHttpUrl(override)) return error.InvalidE2EAntigravityEndpoint;
        return .{ .primary = override, .fallback = null };
    }
    return .{ .primary = endpoint, .fallback = endpoint_fallback };
}

/// Mirrors the reference client's resilience: a request that the primary
/// endpoint rejects with a retryable status (429/403/404/5xx) is re-sent on
/// the sandbox endpoint, and Gemini 3.7 requests additionally fall back to
/// the 3.6 pool before the failure is surfaced. Definitive rejections
/// (400/401/413/...) fail fast instead of burning retries.
fn streamWithFallback(alloc: Allocator, request: stream_provider.ModelRequest, project: []const u8, endpoint_plan: EndpointPlan) !stream_provider.Result {
    const primary_runtime = routeModel(request.model, request.provider_options.reasoning);
    const fallback_runtime = fallbackRuntimeModel(primary_runtime, request.provider_options.reasoning);
    const has_model_fallback = fallback_runtime != null and !std.mem.eql(u8, fallback_runtime.?, primary_runtime);
    const has_endpoint_fallback = endpoint_plan.fallback != null;

    try request.admission.admit();

    var last_failure: ?AttemptFailure = null;
    errdefer if (last_failure) |*failure| failure.deinit(alloc);
    var last_transport_error: ?anyerror = null;

    var model_index: usize = 0;
    while (model_index <= @intFromBool(has_model_fallback)) : (model_index += 1) {
        const runtime_model = if (model_index == 0) primary_runtime else fallback_runtime.?;
        const payload = try buildRequestWithRuntimeModel(alloc, request.data(), project, runtime_model);
        defer alloc.free(payload);

        var endpoint_index: usize = 0;
        while (endpoint_index <= @intFromBool(has_endpoint_fallback)) : (endpoint_index += 1) {
            if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
            const endpoint_url = if (endpoint_index == 0) endpoint_plan.primary else endpoint_plan.fallback.?;
            const attempt = attemptOnce(alloc, request, payload, endpoint_url) catch |err| {
                last_transport_error = err;
                continue;
            };
            switch (attempt) {
                .completed => |completed| {
                    if (last_failure) |*failure| failure.deinit(alloc);
                    return .{ .completed = completed };
                },
                .failed => |failure| {
                    if (last_failure) |*prior| prior.deinit(alloc);
                    last_failure = failure;
                    if (!fallbackEligibleStatus(failure.status)) return failureToResult(failure);
                    continue;
                },
            }
        }
    }
    if (last_failure) |failure| return failureToResult(failure);
    return last_transport_error orelse error.AntigravityStreamUnavailable;
}

fn failureToResult(failure: AttemptFailure) stream_provider.Result {
    return .{ .failed = .{
        .kind = failure.kind,
        .detail = failure.detail,
        .retry_after_seconds = failure.retry_after_seconds,
        .ownership = .owned,
    } };
}

fn fallbackEligibleStatus(status: std.http.Status) bool {
    return switch (status) {
        .forbidden, .not_found, .too_many_requests, .internal_server_error, .bad_gateway, .service_unavailable, .gateway_timeout => true,
        else => false,
    };
}

/// Gemini 3.7 requests fall back to the 3.6 pool at the same effort, matching
/// the reference client. Other families have no fallback.
pub fn fallbackRuntimeModel(runtime_model: []const u8, effort: ?types.ReasoningEffort) ?[]const u8 {
    if (std.mem.eql(u8, runtime_model, "gemini-3.7-flash-tiered")) {
        return routeModel("gemini-3.6-flash", effort);
    }
    return null;
}

const AttemptFailure = struct {
    status: std.http.Status,
    kind: stream_provider.FailureKind,
    detail: []u8,
    retry_after_seconds: ?u64 = null,

    fn deinit(self: *AttemptFailure, alloc: Allocator) void {
        alloc.free(self.detail);
        self.* = undefined;
    }
};

const AttemptResult = union(enum) {
    completed: stream_provider.Completed,
    failed: AttemptFailure,
};

fn attemptOnce(alloc: Allocator, request: stream_provider.ModelRequest, payload: []const u8, endpoint_url: []const u8) !AttemptResult {
    const auth_header = try std.fmt.allocPrint(alloc, "Bearer {s}", .{request.credential.secret});
    defer secret.zeroAndFree(alloc, auth_header);
    const uri = try std.Uri.parse(endpoint_url);
    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();
    var operation = OpenRequestOperation{ .client = &client, .uri = uri, .auth_header = auth_header };
    var deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{ .clock = .awake, .raw = .fromMilliseconds(connect_timeout_ms) });
    if (request.deadline) |requested| if (std.Io.Clock.Timestamp.compare(requested, .lt, deadline)) {
        deadline = requested;
    };
    var opened = try gateway_client.runBoundedHttpOperation(OpenedRequest, alloc, request.cancel_flag, deadline, &operation);
    var http_request = opened.take();
    defer http_request.deinit();
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
    http_request.transfer_encoding = .{ .content_length = payload.len };
    var send_buffer: [8192]u8 = undefined;
    request.delivery.markPossiblySent();
    var body_writer = try http_request.sendBodyUnflushed(&send_buffer);
    try body_writer.writer.writeAll(payload);
    try body_writer.end();
    if (http_request.connection) |connection| try connection.flush();
    var response = try http_request.receiveHead(&.{});
    if (response.head.status != .ok) {
        var transfer: [16 * 1024]u8 = undefined;
        const reader = response.reader(&transfer);
        const body = reader.allocRemaining(alloc, .limited(max_error_body_bytes)) catch |err| switch (err) {
            error.StreamTooLong => try alloc.dupe(u8, "Antigravity error response exceeded the local limit"),
            else => return err,
        };
        // Surface the backend's own message (for example quota reset windows)
        // instead of the raw JSON envelope.
        const detail = antigravityErrorDetail(alloc, body) catch null;
        const final_detail = detail orelse body;
        if (detail != null) alloc.free(body);
        return .{ .failed = .{
            .status = response.head.status,
            .kind = stream_provider.failureKindForHttpStatus(response.head.status),
            .detail = final_detail,
            .retry_after_seconds = resetsInSeconds(final_detail),
        } };
    }
    var transfer: [transfer_buffer_bytes]u8 = undefined;
    const reader = response.reader(&transfer);
    const completion = try consumeSse(alloc, reader, request.events, request.cancel_flag, request.content_capture_limit);
    errdefer {
        var result = stream_provider.Result{ .completed = .{ .completion = completion, .ownership = .owned } };
        result.deinit(alloc);
    }
    return .{ .completed = .{
        .completion = completion,
        .usage = .{ .exact = .antigravity },
        .ownership = .owned,
    } };
}

const OpenedRequest = struct {
    request: ?std.http.Client.Request,
    pub fn deinit(self: *OpenedRequest, _: Allocator) void {
        if (self.request) |*value| value.deinit();
        self.request = null;
    }
    pub fn take(self: *OpenedRequest) std.http.Client.Request {
        const value = self.request.?;
        self.request = null;
        return value;
    }
};

const OpenRequestOperation = struct {
    client: *std.http.Client,
    uri: std.Uri,
    auth_header: []const u8,
    pub fn run(self: *@This()) !OpenedRequest {
        return .{ .request = try self.client.request(.POST, self.uri, .{
            .headers = .{
                .content_type = .{ .override = "application/json" },
                .authorization = .{ .override = self.auth_header },
                .accept_encoding = .omit,
                .user_agent = .{ .override = antigravity_identity.user_agent },
            },
            .extra_headers = &antigravity_identity.api_headers,
            .keep_alive = false,
            .redirect_behavior = .unhandled,
        }) };
    }
};

const SseReader = struct {
    pending: std.ArrayList(u8) = .empty,
    aggregate: usize = 0,
    events: usize = 0,

    fn deinit(self: *@This(), alloc: Allocator) void {
        self.pending.deinit(alloc);
    }
    fn release(self: *@This()) void {
        self.pending.clearRetainingCapacity();
    }
    fn next(self: *@This(), alloc: Allocator, reader: anytype) !?[]const u8 {
        while (true) {
            const line = try self.readLine(alloc, reader) orelse return null;
            self.aggregate = std.math.add(usize, self.aggregate, line.wire_bytes) catch return error.AntigravityResourceLimitExceeded;
            if (self.aggregate > max_sse_aggregate_bytes) return error.AntigravityResourceLimitExceeded;
            const trimmed = std.mem.trim(u8, line.bytes, " \t\r");
            if (trimmed.len == 0 or trimmed[0] == ':' or !std.mem.startsWith(u8, trimmed, "data:")) {
                self.release();
                continue;
            }
            const data = std.mem.trim(u8, trimmed["data:".len..], " \t");
            if (std.mem.eql(u8, data, "[DONE]")) return null;
            self.events += 1;
            if (self.events > max_sse_events) return error.AntigravityResourceLimitExceeded;
            return data;
        }
    }
    const Line = struct { bytes: []const u8, wire_bytes: usize };
    fn readLine(self: *@This(), alloc: Allocator, reader: anytype) !?Line {
        while (true) {
            const fragment = reader.takeDelimiter('\n') catch |err| switch (err) {
                error.StreamTooLong => {
                    const buffered = reader.buffered();
                    if (buffered.len == 0) return error.AntigravitySseReadStalled;
                    if (buffered.len > max_sse_line_bytes - self.pending.items.len) return error.AntigravitySseEventTooLarge;
                    try self.pending.appendSlice(alloc, buffered);
                    reader.tossBuffered();
                    continue;
                },
                error.ReadFailed => return error.ReadFailed,
            } orelse {
                if (self.pending.items.len > 0) return .{ .bytes = self.pending.items, .wire_bytes = self.pending.items.len };
                return null;
            };
            if (fragment.len > max_sse_line_bytes - self.pending.items.len) return error.AntigravitySseEventTooLarge;
            if (self.pending.items.len == 0) return .{ .bytes = fragment, .wire_bytes = fragment.len + 1 };
            try self.pending.appendSlice(alloc, fragment);
            return .{ .bytes = self.pending.items, .wire_bytes = self.pending.items.len + 1 };
        }
    }
};

const ThoughtSignatureEntry = struct {
    call_id: []u8,
    signature: []u8,
};

const Reducer = struct {
    content: std.ArrayList(u8) = .empty,
    tool_calls: std.ArrayList(types.ToolCall) = .empty,
    signatures: std.ArrayList(ThoughtSignatureEntry) = .empty,
    finish_reason: ?types.ProviderFinishReason = null,
    usage: types.Usage = .{},

    fn deinit(self: *@This(), alloc: Allocator) void {
        self.content.deinit(alloc);
        types.freeToolCallSlice(alloc, self.tool_calls.items);
        self.tool_calls = .empty;
        for (self.signatures.items) |entry| {
            alloc.free(entry.call_id);
            alloc.free(entry.signature);
        }
        self.signatures.deinit(alloc);
    }

    fn apply(self: *@This(), alloc: Allocator, json_text: []const u8, events: stream_provider.EventSink, capture_limit: ?usize) !void {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_text, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidAntigravitySseEvent;
        if (parsed.value.object.get("error")) |_| return error.AntigravityResponseFailed;
        const response = parsed.value.object.get("response") orelse parsed.value;
        if (response != .object) return error.InvalidAntigravitySseEvent;
        if (response.object.get("candidates")) |candidates| if (candidates == .array and candidates.array.items.len > 0) {
            const candidate = candidates.array.items[0];
            if (candidate != .object) return error.InvalidAntigravitySseEvent;
            if (candidate.object.get("content")) |content| if (content == .object) {
                if (content.object.get("parts")) |parts| if (parts == .array) for (parts.array.items) |part| {
                    try self.applyPart(alloc, part, events, capture_limit);
                };
            };
            if (candidate.object.get("finishReason")) |reason| if (reason == .string) {
                self.finish_reason = mapFinishReason(reason.string, self.tool_calls.items.len > 0);
            };
        };
        if (response.object.get("usageMetadata")) |usage| if (usage == .object) {
            const prompt = jsonU64(usage.object.get("promptTokenCount")) orelse 0;
            const cached = jsonU64(usage.object.get("cachedContentTokenCount")) orelse 0;
            self.usage.input_tokens = prompt -| cached;
            self.usage.cache_read_tokens = cached;
            self.usage.output_tokens = jsonU64(usage.object.get("candidatesTokenCount"));
            self.usage.reasoning_tokens = jsonU64(usage.object.get("thoughtsTokenCount"));
        };
    }

    fn applyPart(self: *@This(), alloc: Allocator, part: std.json.Value, events: stream_provider.EventSink, capture_limit: ?usize) !void {
        if (part != .object) return error.InvalidAntigravitySseEvent;
        if (part.object.get("text")) |text| if (text == .string) {
            const thought = if (part.object.get("thought")) |value| value == .bool and value.bool else false;
            if (thought) {
                events.emit(.{ .reasoning_delta = text.string });
            } else {
                events.emit(.{ .content_delta = text.string });
                const remaining = if (capture_limit) |limit| limit -| self.content.items.len else text.string.len;
                try self.content.appendSlice(alloc, text.string[0..@min(remaining, text.string.len)]);
            }
        };
        if (part.object.get("functionCall")) |call| if (call == .object) {
            if (self.tool_calls.items.len >= max_tool_calls) return error.AntigravityToolCallLimitExceeded;
            const name_value = call.object.get("name") orelse return error.InvalidAntigravitySseEvent;
            if (name_value != .string or name_value.string.len == 0 or name_value.string.len > max_tool_identity_bytes) return error.InvalidAntigravitySseEvent;
            const supplied_id = if (call.object.get("id")) |value| if (value == .string) value.string else null else null;
            const id = if (supplied_id) |value| try alloc.dupe(u8, value) else try std.fmt.allocPrint(alloc, "call_{d}", .{self.tool_calls.items.len + 1});
            errdefer alloc.free(id);
            if (id.len > max_tool_identity_bytes) return error.InvalidAntigravitySseEvent;
            const name = try alloc.dupe(u8, name_value.string);
            errdefer alloc.free(name);
            const arguments = if (call.object.get("args")) |args| try stringifyValue(alloc, args) else try alloc.dupe(u8, "{}");
            errdefer alloc.free(arguments);
            if (arguments.len > max_tool_arguments_bytes) return error.AntigravityToolArgumentsTooLarge;
            events.emit(.{ .tool_started = .{ .id = id, .name = name } });
            events.emit(.{ .tool_input_delta = arguments });
            try self.tool_calls.append(alloc, .{ .id = id, .name = name, .arguments_json = arguments });
            // Gemini 3 attaches a thought signature to function-call parts; the
            // backend rejects follow-up requests that omit it, so capture it for
            // replay through the assistant message's provider state.
            if (part.object.get("thoughtSignature")) |signature_value| {
                if (signature_value == .string and signature_value.string.len > 0 and signature_value.string.len <= max_thought_signature_bytes) {
                    const owned_id = try alloc.dupe(u8, id);
                    errdefer alloc.free(owned_id);
                    const signature = try alloc.dupe(u8, signature_value.string);
                    errdefer alloc.free(signature);
                    try self.signatures.append(alloc, .{ .call_id = owned_id, .signature = signature });
                }
            }
        };
    }

    fn finish(self: *@This(), alloc: Allocator) !types.ModelCompletion {
        const content = if (self.content.items.len > 0) try self.content.toOwnedSlice(alloc) else null;
        errdefer if (content) |value| alloc.free(value);
        const calls = try self.tool_calls.toOwnedSlice(alloc);
        return .{
            .content = content,
            .tool_calls = calls,
            .provider_state_json = try self.stringifySignatures(alloc),
            .finish_reason = self.finish_reason orelse if (calls.len > 0) .tool_calls else .stop,
            .usage = self.usage,
        };
    }

    fn stringifySignatures(self: *@This(), alloc: Allocator) !?[]const u8 {
        if (self.signatures.items.len == 0) return null;
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        try out.writer.writeByte('[');
        for (self.signatures.items, 0..) |entry, index| {
            if (index > 0) try out.writer.writeByte(',');
            try out.writer.writeAll("{\"id\":");
            try std.json.Stringify.value(entry.call_id, .{}, &out.writer);
            try out.writer.writeAll(",\"thoughtSignature\":");
            try std.json.Stringify.value(entry.signature, .{}, &out.writer);
            try out.writer.writeByte('}');
        }
        try out.writer.writeByte(']');
        return try out.toOwnedSlice();
    }
};

fn consumeSse(alloc: Allocator, reader: anytype, events: stream_provider.EventSink, cancel_flag: *std.atomic.Value(bool), capture_limit: ?usize) !types.ModelCompletion {
    var sse: SseReader = .{};
    defer sse.deinit(alloc);
    var reducer: Reducer = .{};
    defer reducer.deinit(alloc);
    while (try sse.next(alloc, reader)) |json_text| {
        defer sse.release();
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        try reducer.apply(alloc, json_text, events, capture_limit);
    }
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    return reducer.finish(alloc);
}

fn stringifyValue(alloc: Allocator, value: std.json.Value) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try std.json.Stringify.value(value, .{}, &out.writer);
    return out.toOwnedSlice();
}

fn jsonU64(value: ?std.json.Value) ?u64 {
    const actual = value orelse return null;
    return switch (actual) {
        .integer => |integer| if (integer >= 0) @intCast(integer) else null,
        else => null,
    };
}

/// Antigravity wraps failures in a `{"error":{"message":...}}` envelope;
/// extract the human-readable message so quota resets and similar details
/// reach the failure diagnostics instead of raw JSON.
fn antigravityErrorDetail(alloc: Allocator, body: []const u8) anyerror!?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const error_value = parsed.value.object.get("error") orelse return null;
    if (error_value != .object) return null;
    const message = error_value.object.get("message") orelse return null;
    if (message != .string or message.string.len == 0) return null;
    return try alloc.dupe(u8, message.string);
}

/// Parses reset windows that Antigravity appends to quota rejections, for
/// example "... Resets in 1h 57m." or "... resets in 3d 2h". Returns null for
/// the generic transient 429 ("Resource has been exhausted"), which carries
/// no window and is expected to clear under normal retry backoff.
fn resetsInSeconds(detail: []const u8) ?u64 {
    const marker = "resets in";
    var begin: ?usize = null;
    var scan: usize = 0;
    while (scan + marker.len <= detail.len) : (scan += 1) {
        if (std.ascii.eqlIgnoreCase(detail[scan..][0..marker.len], marker)) {
            begin = scan + marker.len;
            break;
        }
    }
    var index = begin orelse return null;
    var total: u64 = 0;
    var found = false;
    while (index < detail.len) {
        while (index < detail.len and !std.ascii.isDigit(detail[index])) : (index += 1) {
            if (detail[index] == '.' or detail[index] == '\n' or detail[index] == ';') return if (found) total else null;
        }
        if (index >= detail.len) break;
        var value: u64 = 0;
        while (index < detail.len and std.ascii.isDigit(detail[index])) : (index += 1) {
            value = (value *| 10) +| (detail[index] - '0');
        }
        while (index < detail.len and (detail[index] == ' ' or detail[index] == '\t')) index += 1;
        var unit_end = index;
        while (unit_end < detail.len and std.ascii.isAlphabetic(detail[unit_end])) unit_end += 1;
        const unit = detail[index..unit_end];
        if (unit.len == 0) break;
        const multiplier: u64 = if (matchesUnit(unit, "d", "day", "days"))
            std.time.s_per_day
        else if (matchesUnit(unit, "h", "hr", "hours"))
            std.time.s_per_hour
        else if (matchesUnit(unit, "m", "min", "minutes"))
            std.time.s_per_min
        else if (matchesUnit(unit, "s", "sec", "seconds"))
            1
        else
            break;
        index = unit_end;
        total +|= value *| multiplier;
        found = true;
    }
    return if (found) total else null;
}

fn matchesUnit(unit: []const u8, short: []const u8, long_a: []const u8, long_b: []const u8) bool {
    return std.mem.eql(u8, unit, short) or std.mem.eql(u8, unit, long_a) or std.mem.eql(u8, unit, long_b);
}

fn mapFinishReason(reason: []const u8, has_tools: bool) types.ProviderFinishReason {
    if (has_tools) return .tool_calls;
    if (std.mem.eql(u8, reason, "STOP")) return .stop;
    if (std.mem.eql(u8, reason, "MAX_TOKENS")) return .length;
    if (std.mem.eql(u8, reason, "SAFETY") or std.mem.eql(u8, reason, "PROHIBITED_CONTENT")) return .content_filter;
    return .other;
}

const TestEvents = struct {
    content: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    tools: usize = 0,
    inputs: std.ArrayList(u8) = .empty,

    fn deinit(self: *@This()) void {
        self.content.deinit(std.testing.allocator);
        self.reasoning.deinit(std.testing.allocator);
        self.inputs.deinit(std.testing.allocator);
    }
    fn emit(raw: *anyopaque, event: stream_provider.Event) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        switch (event) {
            .content_delta => |value| self.content.appendSlice(std.testing.allocator, value) catch unreachable,
            .reasoning_delta => |value| self.reasoning.appendSlice(std.testing.allocator, value) catch unreachable,
            .tool_started => self.tools += 1,
            .tool_input_delta => |value| self.inputs.appendSlice(std.testing.allocator, value) catch unreachable,
        }
    }
};

test "Antigravity error detail extracts the backend message" {
    const quota = try antigravityErrorDetail(std.testing.allocator, "{\"error\":{\"code\":429,\"message\":\"Individual quota reached. Resets in 1h 57m.\",\"status\":\"RESOURCE_EXHAUSTED\"}}");
    defer std.testing.allocator.free(quota.?);
    try std.testing.expectEqualStrings("Individual quota reached. Resets in 1h 57m.", quota.?);
    try std.testing.expect((try antigravityErrorDetail(std.testing.allocator, "not json")) == null);
    try std.testing.expect((try antigravityErrorDetail(std.testing.allocator, "{}")) == null);
    try std.testing.expect((try antigravityErrorDetail(std.testing.allocator, "{\"error\":{\"code\":429}}")) == null);
}

test "Antigravity reset windows parse into retry pacing seconds" {
    try std.testing.expectEqual(@as(?u64, 7020), resetsInSeconds("Individual quota reached. Please try again after the reset time. Resets in 1h 57m."));
    try std.testing.expectEqual(@as(?u64, 266400), resetsInSeconds("Quota exhausted. resets in 3d 2h"));
    try std.testing.expectEqual(@as(?u64, 45), resetsInSeconds("Resets in 45s"));
    try std.testing.expectEqual(@as(?u64, 300), resetsInSeconds("Resets in 5 minutes."));
    // The generic transient 429 carries no reset window.
    try std.testing.expectEqual(@as(?u64, null), resetsInSeconds("Resource has been exhausted (e.g. check quota)."));
    try std.testing.expectEqual(@as(?u64, null), resetsInSeconds(""));
}

test "Antigravity routes public models by reasoning effort" {
    try std.testing.expectEqualStrings("gemini-3.7-flash-tiered", routeModel("gemini-3.7-flash", types.ReasoningEffort.literal("high")));
    try std.testing.expectEqualStrings("gemini-3.6-flash-medium", routeModel("gemini-3.6-flash", types.ReasoningEffort.literal("medium")));
    try std.testing.expectEqualStrings("gemini-pro-agent", routeModel("gemini-3.1-pro", types.ReasoningEffort.literal("high")));
    try std.testing.expectEqualStrings("gemini-3.5-flash-extra-low", routeModel("gemini-3.5-flash", null));
    try std.testing.expectEqualStrings("gpt-oss-120b-medium", routeModel("gpt-oss-120b", types.ReasoningEffort.literal("medium")));
}

test "Antigravity request uses Cloud Code Assist message and tool shape" {
    const tool = model_tool_schema.FunctionSchema{ .name = "read_file", .description = "Read a file", .input_schema = .{} };
    const messages = [_]types.ChatMessage{
        .{ .role = .system, .content = "Be concise." },
        .{ .role = .user, .content = "Read it." },
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"README.md\"}" }} },
        .{ .role = .tool, .tool_call_id = "call_1", .tool_name = "read_file", .content = "contents" },
    };
    const body = try buildRequest(std.testing.allocator, .{
        .model = "gemini-3.7-flash",
        .messages = &messages,
        .tools = .{ .additional_functions = &.{tool} },
        .tool_choice = .auto,
        .provider_options = .{ .reasoning = types.ReasoningEffort.literal("high") },
        .max_output_tokens = 100_000,
    }, "project-1");
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.find(u8, body, "\"project\":\"project-1\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"model\":\"gemini-3.7-flash-tiered\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"thinkingLevel\":\"HIGH\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"maxOutputTokens\":65536") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"functionDeclarations\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"functionResponse\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"requestType\":\"agent\"") != null);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("request") != null);
    try std.testing.expectEqualStrings("agent", parsed.value.object.get("requestType").?.string);
}

test "Antigravity normalizes legacy dynamic tool schemas" {
    const schema_json =
        "{\"type\":\"object\"," ++
        "\"properties\":{\"command\":{\"type\":\"string\",\"description\":\"Run command\",\"oneOf\":[{\"type\":\"string\"}],\"default\":\"ls\"},\"count\":{\"type\":\"integer\",\"minimum\":1}}," ++
        "\"required\":[\"command\",1],\"additionalProperties\":false}";
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, schema_json, .{});
    defer parsed.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeNormalizedCustomSchema(&out.writer, std.testing.allocator, parsed.value);
    const normalized = try out.toOwnedSlice();
    defer std.testing.allocator.free(normalized);
    var parsed_norm = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, normalized, .{});
    defer parsed_norm.deinit();

    const properties = parsed_norm.value.object.get("properties").?.object;
    const command = properties.get("command").?.object;
    try std.testing.expect(command.get("oneOf") == null);
    try std.testing.expect(command.get("default") == null);
    try std.testing.expectEqualStrings("string", command.get("type").?.string);
    const required = parsed_norm.value.object.get("required").?.array.items;
    const has_command_required = for (required) |entry| {
        if (entry == .string and std.mem.eql(u8, entry.string, "command")) break true;
    } else false;
    try std.testing.expect(has_command_required);
}

test "Antigravity normalizes legacy tool schemas with primitive fields" {
    const schema_json =
        "{\"properties\":{\"id\":{\"type\":\"string\",\"description\":\"Read by id\"},\"sections\":{\"type\":\"array\",\"items\":{\"type\":\"integer\"}},\"cursor\":{\"type\":\"string\",\"description\":\"Paging cursor\"},\"limit\":{\"type\":\"integer\",\"minimum\":1},\"wait\":{\"type\":\"object\",\"properties\":{\"timeout_ms\":{\"type\":\"integer\",\"minimum\":1}}}},\"required\":[\"id\",\"sections\"]}";
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, schema_json, .{});
    defer parsed.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeNormalizedCustomSchema(&out.writer, std.testing.allocator, parsed.value);
    const normalized = try out.toOwnedSlice();
    defer std.testing.allocator.free(normalized);
    var parsed_norm = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, normalized, .{});
    defer parsed_norm.deinit();

    const properties = parsed_norm.value.object.get("properties").?.object;
    try std.testing.expect(properties.get("cursor") != null);
    const cursor = properties.get("cursor").?.object;
    try std.testing.expectEqualStrings("string", cursor.get("type").?.string);
    const required = parsed_norm.value.object.get("required").?.array.items;
    var has_id = false;
    var has_sections = false;
    for (required) |entry| {
        if (entry == .string and std.mem.eql(u8, entry.string, "id")) has_id = true;
        if (entry == .string and std.mem.eql(u8, entry.string, "sections")) has_sections = true;
    }
    try std.testing.expect(has_id);
    try std.testing.expect(has_sections);
}

const IdentityProbe = struct {
    io_backend: std.Io.Threaded = .init_single_threaded,
    server: std.Io.net.Server,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    /// Scripted status replies, served in order before the final SSE response.
    /// Each entry accepts one connection and replies with that HTTP status.
    scripted_statuses: []const std.http.Status = &.{},
    accepted_count: std.atomic.Value(usize) = .init(0),
    last_body: [8192]u8 = undefined,
    last_body_len: std.atomic.Value(usize) = .init(0),
    captured: [8192]u8 = undefined,
    captured_len: std.atomic.Value(usize) = .init(0),
    failure: ?anyerror = null,

    fn init() !@This() {
        var probe: @This() = .{ .server = undefined };
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        probe.server = try address.listen(probe.io(), .{ .reuse_address = true });
        return probe;
    }

    fn start(self: *@This()) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn deinit(self: *@This()) void {
        self.stopping.store(true, .seq_cst);
        if (self.thread) |thread| {
            self.wake();
            thread.join();
            self.thread = null;
        }
        self.server.deinit(self.io());
    }

    fn port(self: *@This()) u16 {
        return self.server.socket.address.getPort();
    }

    fn io(self: *@This()) std.Io {
        return self.io_backend.io();
    }

    fn wake(self: *@This()) void {
        var wake_backend: std.Io.Threaded = .init_single_threaded;
        const zio = wake_backend.io();
        const address = std.Io.net.IpAddress{ .ip4 = .loopback(self.port()) };
        var stream = address.connect(zio, .{ .mode = .stream }) catch return;
        stream.close(zio);
    }

    fn run(self: *@This()) void {
        while (!self.stopping.load(.seq_cst)) {
            self.serve() catch |err| {
                if (self.stopping.load(.seq_cst) and err == error.SocketNotListening) return;
                self.failure = err;
                return;
            };
        }
    }

    fn serve(self: *@This()) !void {
        const zio = self.io();
        var stream = try self.server.accept(zio);
        defer stream.close(zio);
        if (self.stopping.load(.seq_cst)) return;
        const served = self.accepted_count.fetchAdd(1, .seq_cst);
        var socket_buffer: [4096]u8 = undefined;
        var reader = stream.reader(zio, &socket_buffer);
        var head: [8192]u8 = undefined;
        var head_len: usize = 0;
        while (head_len < head.len) {
            head[head_len] = reader.interface.takeByte() catch return error.IdentityProbeClosedEarly;
            head_len += 1;
            if (!std.mem.endsWith(u8, head[0..head_len], "\r\n\r\n")) continue;
            if (served == 0) {
                @memcpy(self.captured[0..head_len], head[0..head_len]);
                self.captured_len.store(head_len, .seq_cst);
            }
            if (probeContentLength(head[0..head_len])) |body_len| {
                const keep = @min(body_len, self.last_body.len);
                var body_index: usize = 0;
                while (body_index < keep) : (body_index += 1) {
                    self.last_body[body_index] = reader.interface.takeByte() catch break;
                }
                self.last_body_len.store(body_index, .seq_cst);
                if (body_len > body_index) reader.interface.discardAll(body_len - body_index) catch {};
            }
            var out_buffer: [4096]u8 = undefined;
            var writer = stream.writer(zio, &out_buffer);
            if (served < self.scripted_statuses.len) {
                const status = self.scripted_statuses[served];
                const body = "{\"error\":{\"code\":429,\"message\":\"Resource has been exhausted (e.g. check quota).\",\"status\":\"RESOURCE_EXHAUSTED\"}}";
                try writer.interface.print("HTTP/1.1 {d} {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{ @intFromEnum(status), status.phrase() orelse "Error", body.len });
                try writer.interface.writeAll(body);
                try writer.interface.flush();
                return;
            }
            const body = "data: {\"response\":{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"ok\"}],\"role\":\"model\"},\"finishReason\":\"STOP\"}]}}\n\ndata: [DONE]\n\n";
            try writer.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\n\r\n", .{body.len});
            try writer.interface.writeAll(body);
            try writer.interface.flush();
            return;
        }
        return error.IdentityProbeHeadTooLarge;
    }

    fn headerValue(self: *@This(), name: []const u8) ?[]const u8 {
        const head = self.captured[0..self.captured_len.load(.seq_cst)];
        if (head.len == 0) return null;
        return probeHeaderValue(head, name);
    }
};

fn probeContentLength(head: []const u8) ?usize {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    while (lines.next()) |line| {
        const marker = "content-length:";
        if (line.len < marker.len or !std.ascii.eqlIgnoreCase(line[0..marker.len], marker)) continue;
        return std.fmt.parseInt(usize, std.mem.trim(u8, line[marker.len..], " \t"), 10) catch null;
    }
    return null;
}

fn probeHeaderValue(head: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), name)) continue;
        return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return null;
}

const NoopAdmission = struct {
    fn admit(_: ?*anyopaque) anyerror!void {}
};

test "Antigravity stream falls back to the 3.6 pool after a rate limit" {
    const alloc = std.testing.allocator;
    var probe = try IdentityProbe.init();
    probe.scripted_statuses = &.{.too_many_requests};
    try probe.start();
    const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/v1internal:streamGenerateContent?alt=sse", .{probe.port()});
    defer alloc.free(url);

    var cancel_flag = std.atomic.Value(bool).init(false);
    var delivery = stream_provider.DeliveryCertainty.init();
    var evidence = stream_provider.AttemptEvidence{};
    var captured: TestEvents = .{};
    defer captured.deinit();
    var admission_ctx: u8 = 0;
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "hi" }};
    const request: stream_provider.ModelRequest = .{
        .credential = .{ .secret = "probe-token", .source = .antigravity_subscription, .account_id = "probe-project" },
        .model = "gemini-3.7-flash",
        .retry_count = 1,
        .messages = &messages,
        .tool_choice = .auto,
        .provider_options = .{ .reasoning = types.ReasoningEffort.literal("high") },
        .trace_ctx = .{},
        .content_capture_limit = null,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = &captured, .emit_fn = TestEvents.emit },
        .admission = .{ .context = &admission_ctx, .admit_fn = NoopAdmission.admit },
        .cancel_flag = &cancel_flag,
    };
    var result = try streamWithFallback(alloc, request, "probe-project", .{ .primary = url, .fallback = null });
    defer result.deinit(alloc);
    probe.deinit();
    try std.testing.expect(probe.failure == null);
    try std.testing.expectEqual(@as(usize, 2), probe.accepted_count.load(.seq_cst));
    switch (result) {
        .completed => |completed| try std.testing.expectEqualStrings("ok", completed.completion.content orelse ""),
        .failed => |failure| {
            debugDetail(failure.detail);
            return error.TestUnexpectedResult;
        },
    }
    // The retried request must target the 3.6 pool at the same effort.
    const body = probe.last_body[0..probe.last_body_len.load(.seq_cst)];
    try std.testing.expect(std.mem.indexOf(u8, body, "\"model\":\"gemini-3.6-flash-high\"") != null);
}

fn debugDetail(detail: ?[]u8) void {
    if (detail) |text| std.debug.print("unexpected failure: {s}\n", .{text});
}

test "Antigravity model fallback maps the 3.7 tiered pool to 3.6 at the same effort" {
    try std.testing.expectEqualStrings("gemini-3.6-flash-high", fallbackRuntimeModel("gemini-3.7-flash-tiered", types.ReasoningEffort.literal("high")).?);
    try std.testing.expectEqualStrings("gemini-3.6-flash-low", fallbackRuntimeModel("gemini-3.7-flash-tiered", null).?);
    try std.testing.expect(fallbackRuntimeModel("claude-opus-4-6-thinking", types.ReasoningEffort.literal("high")) == null);
    try std.testing.expect(fallbackEligibleStatus(.too_many_requests));
    try std.testing.expect(fallbackEligibleStatus(.service_unavailable));
    try std.testing.expect(!fallbackEligibleStatus(.bad_request));
    try std.testing.expect(!fallbackEligibleStatus(.unauthorized));
}

test "Antigravity stream request presents the desktop client identity" {
    const alloc = std.testing.allocator;
    var probe = try IdentityProbe.init();
    try probe.start();
    const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/v1internal:streamGenerateContent?alt=sse", .{probe.port()});
    defer alloc.free(url);
    const uri = try std.Uri.parse(url);
    const payload = "{\"project\":\"identity-probe\",\"model\":\"gemini-3.7-flash-tiered\",\"request\":{\"contents\":[]}}";
    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();
    var operation = OpenRequestOperation{ .client = &client, .uri = uri, .auth_header = "Bearer identity-probe" };
    var opened = try operation.run();
    var http_request = opened.take();
    defer http_request.deinit();
    http_request.transfer_encoding = .{ .content_length = payload.len };
    var send_buffer: [8192]u8 = undefined;
    var body_writer = try http_request.sendBodyUnflushed(&send_buffer);
    try body_writer.writer.writeAll(payload);
    try body_writer.end();
    if (http_request.connection) |connection| try connection.flush();
    var response = try http_request.receiveHead(&.{});
    try std.testing.expectEqual(std.http.Status.ok, response.head.status);
    var transfer: [4096]u8 = undefined;
    const reader = response.reader(&transfer);
    const body = try reader.allocRemaining(alloc, .limited(64 * 1024));
    defer alloc.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "[DONE]") != null);
    probe.deinit();
    try std.testing.expect(probe.failure == null);
    try std.testing.expectEqualStrings(antigravity_identity.user_agent, probe.headerValue("user-agent").?);
    try std.testing.expect(!std.mem.eql(u8, probe.headerValue("user-agent").?, gateway_client.user_agent));
    try std.testing.expectEqualStrings("google-cloud-sdk vscode_cloudshelleditor/0.1", probe.headerValue("x-goog-api-client").?);
    try std.testing.expectEqualStrings("text/event-stream", probe.headerValue("accept").?);
    try std.testing.expectEqualStrings("Bearer identity-probe", probe.headerValue("authorization").?);
    const metadata = probe.headerValue("client-metadata").?;
    try std.testing.expect(std.mem.indexOf(u8, metadata, "PLATFORM_UNSPECIFIED") == null);
    try std.testing.expect(std.mem.indexOf(u8, metadata, "\"ideType\":\"ANTIGRAVITY\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, metadata, "\"pluginType\":\"GEMINI\"") != null);
}

test "Antigravity SSE reduces wrapped candidates into neutral events and completion" {
    const text =
        "data: {\"response\":{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"plan\",\"thought\":true},{\"text\":\"done\"},{\"functionCall\":{\"id\":\"call_1\",\"name\":\"read_file\",\"args\":{\"path\":\"README.md\"}},\"thoughtSignature\":\"c2lnLWNhbGwx\"}],\"role\":\"model\"},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":10,\"cachedContentTokenCount\":2,\"candidatesTokenCount\":3,\"thoughtsTokenCount\":4}}}\n\n" ++
        "data: [DONE]\n\n";
    var reader: std.Io.Reader = .fixed(text);
    var cancelled = std.atomic.Value(bool).init(false);
    var captured: TestEvents = .{};
    defer captured.deinit();
    const completion = try consumeSse(std.testing.allocator, &reader, .{ .context = &captured, .emit_fn = TestEvents.emit }, &cancelled, null);
    defer {
        if (completion.content) |value| std.testing.allocator.free(@constCast(value));
        types.freeToolCallSlice(std.testing.allocator, @constCast(completion.tool_calls));
        if (completion.provider_state_json) |value| std.testing.allocator.free(@constCast(value));
    }
    try std.testing.expectEqualStrings("plan", captured.reasoning.items);
    try std.testing.expectEqualStrings("done", captured.content.items);
    try std.testing.expectEqual(@as(usize, 1), captured.tools);
    try std.testing.expectEqualStrings("{\"path\":\"README.md\"}", captured.inputs.items);
    try std.testing.expectEqualStrings("done", completion.content.?);
    try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
    try std.testing.expectEqual(types.ProviderFinishReason.tool_calls, completion.finish_reason.?);
    try std.testing.expectEqual(@as(?u64, 8), completion.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 3), completion.usage.output_tokens);
    try std.testing.expectEqual(@as(?u64, 4), completion.usage.reasoning_tokens);
    // The captured thought signature round-trips through the provider state.
    const state = completion.provider_state_json.?;
    try std.testing.expect(std.mem.indexOf(u8, state, "\"id\":\"call_1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, state, "\"thoughtSignature\":\"c2lnLWNhbGwx\"") != null);
}

test "Antigravity replay attaches stored thought signatures to function calls" {
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "Read it." },
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"README.md\"}" }}, .provider_state_json = "[{\"id\":\"call_1\",\"thoughtSignature\":\"c2lnLWNhbGwx\"}]" },
        .{ .role = .tool, .tool_call_id = "call_1", .tool_name = "read_file", .content = "contents" },
    };
    const body = try buildRequest(std.testing.allocator, .{
        .model = "gemini-3.7-flash",
        .messages = &messages,
        .tool_choice = .auto,
        .provider_options = .{},
    }, "project-1");
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"functionCall\":{\"name\":\"read_file\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, ",\"thoughtSignature\":\"c2lnLWNhbGwx\"}") != null);

    // Without stored state the function-call part carries no signature.
    const bare = [_]types.ChatMessage{
        .{ .role = .user, .content = "Read it." },
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "call_9", .name = "read_file", .arguments_json = "{}" }} },
    };
    const bare_body = try buildRequest(std.testing.allocator, .{
        .model = "gemini-3.7-flash",
        .messages = &bare,
        .tool_choice = .auto,
        .provider_options = .{},
    }, "project-1");
    defer std.testing.allocator.free(bare_body);
    try std.testing.expect(std.mem.indexOf(u8, bare_body, "thoughtSignature") == null);
}

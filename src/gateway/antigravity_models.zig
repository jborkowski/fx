const std = @import("std");
const gateway_provider = @import("../core/gateway/gateway_provider.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const types = @import("../core/shared/types.zig");

const Model = struct {
    id: []const u8,
    vision: bool,
    context_window: u32,
    max_tokens: u32,
    efforts: []const types.ReasoningEffort,
};

const low_medium_high = [_]types.ReasoningEffort{
    types.ReasoningEffort.literal("low"),
    types.ReasoningEffort.literal("medium"),
    types.ReasoningEffort.literal("high"),
};
const high_only = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
const low_high = [_]types.ReasoningEffort{
    types.ReasoningEffort.literal("low"),
    types.ReasoningEffort.literal("high"),
};
const medium_only = [_]types.ReasoningEffort{types.ReasoningEffort.literal("medium")};

pub const models = [_]Model{
    .{ .id = "gemini-3.7-flash", .vision = true, .context_window = 1_048_576, .max_tokens = 65_536, .efforts = &low_medium_high },
    .{ .id = "gemini-3.6-flash", .vision = true, .context_window = 1_048_576, .max_tokens = 65_536, .efforts = &low_medium_high },
    .{ .id = "claude-opus-4-6", .vision = true, .context_window = 250_000, .max_tokens = 64_000, .efforts = &high_only },
    .{ .id = "claude-sonnet-4-6", .vision = true, .context_window = 200_000, .max_tokens = 64_000, .efforts = &high_only },
    .{ .id = "gemini-3.1-pro", .vision = true, .context_window = 1_048_576, .max_tokens = 65_535, .efforts = &low_high },
    .{ .id = "gemini-3.5-flash", .vision = true, .context_window = 1_048_576, .max_tokens = 65_536, .efforts = &low_medium_high },
    .{ .id = "gpt-oss-120b", .vision = false, .context_window = 131_072, .max_tokens = 32_768, .efforts = &medium_only },
};

pub const model_catalog_provider = model_catalog.Provider{
    .fetch_fn = fetchCatalog,
};

pub const cli_model_catalog_provider = gateway_provider.CliModelCatalogProvider{
    .fetch_fn = fetchCliCatalog,
};

fn fetchCatalog(
    _: ?*anyopaque,
    alloc: std.mem.Allocator,
    input: model_catalog.FetchInput,
) std.mem.Allocator.Error!model_catalog.ProviderResult {
    if (input.access.authorizationCredential() != null and
        input.access.credentialSource() != .antigravity_subscription)
    {
        return .{ .failure = .{ .category = .authentication, .http_status = .unauthorized } };
    }
    if (input.cancel_flag) |flag| {
        if (flag.load(.seq_cst)) return .{ .failure = .{ .category = .cancellation } };
    }

    var catalog: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
    errdefer model_catalog.freeModelCatalog(alloc, &catalog);
    try catalog.ensureTotalCapacity(alloc, models.len);
    for (models) |model| {
        const id = try alloc.dupe(u8, model.id);
        errdefer alloc.free(id);
        const model_type = try alloc.dupe(u8, "language");
        errdefer alloc.free(model_type);
        var efforts: std.ArrayList(types.ReasoningEffort) = .empty;
        errdefer efforts.deinit(alloc);
        try efforts.appendSlice(alloc, model.efforts);
        catalog.appendAssumeCapacity(.{
            .id = id,
            .model_type = model_type,
            .has_tool_use = true,
            .has_reasoning = true,
            .reasoning_efforts = efforts,
            .has_vision = model.vision,
            .has_file_input = model.vision,
            .has_implicit_caching = true,
            .context_window = model.context_window,
            .max_tokens = model.max_tokens,
        });
    }
    return .{ .catalog = catalog };
}

fn fetchCliCatalog(
    _: ?*anyopaque,
    alloc: std.mem.Allocator,
    input: gateway_provider.CliModelCatalogInput,
) gateway_provider.CliModelCatalogResult {
    return gateway_provider.projectCliModelCatalog(model_catalog_provider, alloc, input);
}

test "Antigravity catalog preserves the public model order and metadata" {
    const result = try model_catalog_provider.fetch(std.testing.allocator, .{
        .endpoint = "unused",
    });
    var catalog = switch (result) {
        .catalog => |value| value,
        .failure => return error.UnexpectedCatalogFailure,
    };
    defer model_catalog.freeModelCatalog(std.testing.allocator, &catalog);

    try std.testing.expectEqual(models.len, catalog.items.len);
    for (models, catalog.items) |expected, actual| {
        try std.testing.expectEqualStrings(expected.id, actual.id);
        try std.testing.expect(actual.has_tool_use);
        try std.testing.expect(actual.has_reasoning);
        try std.testing.expectEqual(expected.vision, actual.has_vision);
        try std.testing.expectEqual(expected.context_window, actual.context_window);
        try std.testing.expectEqual(expected.max_tokens, actual.max_tokens);
        try std.testing.expectEqual(expected.efforts.len, actual.reasoning_efforts.items.len);
    }
}

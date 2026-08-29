const std = @import("std");
const collections = @import("../core/shared/collections.zig");
const gateway_provider = @import("../core/gateway/gateway_provider.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const types = @import("../core/shared/types.zig");

pub const Model = struct {
    id: []const u8,
    vision: bool,
    reasoning: bool,
    context_window: u32,
    max_tokens: u32,
    efforts: []const types.ReasoningEffort,
};

const low_medium_high = [_]types.ReasoningEffort{
    types.ReasoningEffort.literal("low"),
    types.ReasoningEffort.literal("medium"),
    types.ReasoningEffort.literal("high"),
};
const high_max = [_]types.ReasoningEffort{
    types.ReasoningEffort.literal("high"),
    types.ReasoningEffort.literal("max"),
};
const empty_efforts = [_]types.ReasoningEffort{};

pub const default_model = "glm-5.3";

pub const models = [_]Model{
    .{ .id = "glm-5.3", .vision = true, .reasoning = true, .context_window = 1_048_576, .max_tokens = 65_536, .efforts = &low_medium_high },
    .{ .id = "glm-5.3-flash", .vision = true, .reasoning = true, .context_window = 1_048_576, .max_tokens = 65_536, .efforts = &low_medium_high },
    .{ .id = "glm-5.2", .vision = false, .reasoning = true, .context_window = 1_048_576, .max_tokens = 131_072, .efforts = &high_max },
    .{ .id = "glm-5", .vision = true, .reasoning = true, .context_window = 131_072, .max_tokens = 65_536, .efforts = &low_medium_high },
    .{ .id = "glm-4.7", .vision = true, .reasoning = true, .context_window = 131_072, .max_tokens = 32_768, .efforts = &low_medium_high },
    .{ .id = "glm-4-plus", .vision = true, .reasoning = false, .context_window = 131_072, .max_tokens = 32_768, .efforts = &empty_efforts },
    .{ .id = "codegeex-4", .vision = false, .reasoning = false, .context_window = 131_072, .max_tokens = 16_384, .efforts = &empty_efforts },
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
            .has_reasoning = model.reasoning,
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

test "Z.ai catalog preserves public model order and metadata" {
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
        try std.testing.expectEqual(expected.reasoning, actual.has_reasoning);
        try std.testing.expectEqual(expected.vision, actual.has_vision);
        try std.testing.expectEqual(expected.context_window, actual.context_window);
        try std.testing.expectEqual(expected.max_tokens, actual.max_tokens);
        try std.testing.expectEqual(expected.efforts.len, actual.reasoning_efforts.items.len);
    }
}

test "Z.ai CLI catalog projects default model" {
    const result = cli_model_catalog_provider.fetch(std.testing.allocator, .{
        .endpoint = "unused",
    });
    var loaded = switch (result) {
        .loaded => |value| value,
        .failure => return error.UnexpectedCatalogFailure,
    };
    defer collections.freeStringList(std.testing.allocator, &loaded.ids);
    try std.testing.expect(loaded.ids.items.len > 0);
    try std.testing.expectEqualStrings("glm-5.3", loaded.ids.items[0]);
}

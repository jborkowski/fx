const std = @import("std");
const model_provider = @import("../config/model_provider.zig");

pub const Entry = struct {
    id: model_provider.ProviderId,
    slug: []const u8,
    aliases: []const []const u8 = &.{},
    name: []const u8,
    route_name: []const u8,
    description: []const u8,
    subscription: bool,
};

pub const entries = [_]Entry{
    .{
        .id = .gateway,
        .slug = "vercel",
        .aliases = &.{ "gateway", "ai-gateway" },
        .name = "Vercel AI Gateway",
        .route_name = "Vercel AI Gateway",
        .description = "Vercel account or AI Gateway billing",
        .subscription = false,
    },
    .{
        .id = .codex,
        .slug = "codex",
        .name = "Codex",
        .route_name = "Codex subscription",
        .description = "ChatGPT Plus, Pro, Business, Enterprise, or Edu subscription",
        .subscription = true,
    },
    .{
        .id = .grok,
        .slug = "grok",
        .name = "Grok",
        .route_name = "Grok subscription",
        .description = "SuperGrok or X Premium subscription",
        .subscription = true,
    },
    .{
        .id = .antigravity,
        .slug = "antigravity",
        .aliases = &.{"google"},
        .name = "Antigravity",
        .route_name = "Antigravity",
        .description = "Google Antigravity / Cloud Code Assist account",
        .subscription = true,
    },
    .{
        .id = .zai,
        .slug = "zai",
        .aliases = &.{ "z-ai", "zhipu", "glm" },
        .name = "Z.ai",
        .route_name = "Z.ai subscription",
        .description = "Z.ai Coding Plan / GLM models (GLM-5.3, GLM-4.7)",
        .subscription = true,
    },
};

pub fn parse(value: []const u8) ?model_provider.ProviderId {
    for (&entries) |*entry| {
        if (std.ascii.eqlIgnoreCase(value, entry.slug)) return entry.id;
        for (entry.aliases) |alias| if (std.ascii.eqlIgnoreCase(value, alias)) return entry.id;
    }
    return null;
}

pub fn find(id: model_provider.ProviderId) *const Entry {
    for (&entries) |*entry| if (entry.id == id) return entry;
    unreachable;
}

pub fn label(id: model_provider.ProviderId) []const u8 {
    return find(id).route_name;
}

test "auth provider catalog uses the model provider identity and explicit aliases" {
    try std.testing.expectEqual(model_provider.ProviderId.gateway, parse("vercel").?);
    try std.testing.expectEqual(model_provider.ProviderId.gateway, parse("gateway").?);
    try std.testing.expectEqual(model_provider.ProviderId.codex, parse("codex").?);
    try std.testing.expectEqual(model_provider.ProviderId.grok, parse("grok").?);
    try std.testing.expectEqual(model_provider.ProviderId.antigravity, parse("antigravity").?);
    try std.testing.expectEqual(model_provider.ProviderId.antigravity, parse("google").?);
    try std.testing.expectEqual(model_provider.ProviderId.zai, parse("zai").?);
    try std.testing.expectEqual(model_provider.ProviderId.zai, parse("z-ai").?);
    try std.testing.expectEqual(model_provider.ProviderId.zai, parse("zhipu").?);
    try std.testing.expectEqual(model_provider.ProviderId.zai, parse("glm").?);
    try std.testing.expect(parse("openai-codex") == null);
    try std.testing.expect(parse("chatgpt") == null);
    try std.testing.expect(parse("unknown") == null);
    try std.testing.expect(find(.codex).subscription);
    try std.testing.expect(find(.grok).subscription);
    try std.testing.expect(find(.antigravity).subscription);
    try std.testing.expect(find(.zai).subscription);
}

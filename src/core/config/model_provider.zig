const std = @import("std");
const types = @import("../shared/types.zig");

pub const ProviderId = enum {
    gateway,
    codex,
    grok,
    antigravity,
    zai,
};

pub const ProviderSelection = struct {
    provider: ProviderId,
    model: []const u8,
};

pub fn parse(value: []const u8) ?ProviderId {
    if (std.ascii.eqlIgnoreCase(value, "gateway")) return .gateway;
    if (std.ascii.eqlIgnoreCase(value, "codex")) return .codex;
    if (std.ascii.eqlIgnoreCase(value, "grok")) return .grok;
    if (std.ascii.eqlIgnoreCase(value, "antigravity")) return .antigravity;
    if (std.ascii.eqlIgnoreCase(value, "zai")) return .zai;
    if (std.ascii.eqlIgnoreCase(value, "z-ai")) return .zai;
    if (std.ascii.eqlIgnoreCase(value, "zhipu")) return .zai;
    if (std.ascii.eqlIgnoreCase(value, "glm")) return .zai;
    return null;
}

pub fn authorizesCredential(provider: ProviderId, source: ?types.CredentialSource) bool {
    const selected = source orelse return false;
    return switch (provider) {
        .gateway => selected != .chatgpt_subscription and selected != .grok_subscription and selected != .antigravity_subscription and selected != .zai_subscription and selected != .zai_api_key,
        .codex => selected == .chatgpt_subscription,
        .grok => selected == .grok_subscription,
        .antigravity => selected == .antigravity_subscription,
        .zai => selected == .zai_subscription or selected == .zai_api_key,
    };
}

test "explicit providers authorize only their own credential origins" {
    try std.testing.expect(authorizesCredential(.gateway, .ai_gateway_api_key));
    try std.testing.expect(authorizesCredential(.gateway, .fx_login));
    try std.testing.expect(!authorizesCredential(.gateway, .chatgpt_subscription));
    try std.testing.expect(authorizesCredential(.codex, .chatgpt_subscription));
    try std.testing.expect(!authorizesCredential(.codex, .ai_gateway_api_key));
    try std.testing.expect(!authorizesCredential(.codex, null));
    try std.testing.expect(authorizesCredential(.grok, .grok_subscription));
    try std.testing.expect(!authorizesCredential(.grok, .chatgpt_subscription));
    try std.testing.expect(!authorizesCredential(.gateway, .grok_subscription));
    try std.testing.expect(authorizesCredential(.zai, .zai_subscription));
    try std.testing.expect(authorizesCredential(.zai, .zai_api_key));
    try std.testing.expect(!authorizesCredential(.zai, .chatgpt_subscription));
    try std.testing.expect(!authorizesCredential(.gateway, .zai_subscription));
    try std.testing.expect(!authorizesCredential(.gateway, .zai_api_key));
}

test "provider parsing exposes gateway codex and grok" {
    try std.testing.expectEqual(ProviderId.gateway, parse("gateway").?);
    try std.testing.expectEqual(ProviderId.codex, parse("CODEX").?);
    try std.testing.expectEqual(ProviderId.grok, parse("GROK").?);
    try std.testing.expectEqual(ProviderId.zai, parse("ZAI").?);
    try std.testing.expectEqual(ProviderId.zai, parse("z-ai").?);
    try std.testing.expectEqual(ProviderId.zai, parse("zhipu").?);
    try std.testing.expectEqual(ProviderId.zai, parse("glm").?);
    try std.testing.expect(parse("openai-codex") == null);
    try std.testing.expect(parse("") == null);
}

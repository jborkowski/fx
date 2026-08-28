const std = @import("std");
const builtin = @import("builtin");

/// Client identity presented to Google's Antigravity Code Assist endpoints.
///
/// The backend only serves requests that look like the public Antigravity
/// desktop editor: the user agent must carry the `antigravity/<version>
/// <os>/<arch>` shape and `client-metadata` must name a concrete platform.
/// A generic CLI user agent or `PLATFORM_UNSPECIFIED` metadata is rejected
/// with HTTP 403 before the request reaches the model backend.
const client_version = "1.15.8";

const os_label = switch (builtin.os.tag) {
    .macos => "darwin",
    .windows => "windows",
    else => "linux",
};

const arch_label = switch (builtin.cpu.arch) {
    .x86_64 => "amd64",
    .aarch64 => "arm64",
    else => @tagName(builtin.cpu.arch),
};

const platform_label = switch (builtin.os.tag) {
    .macos => "MACOS",
    .windows => "WINDOWS",
    else => "LINUX",
};

pub const user_agent = "antigravity/" ++ client_version ++ " " ++ os_label ++ "/" ++ arch_label;

pub const client_metadata_json =
    "{\"ideType\":\"ANTIGRAVITY\",\"platform\":\"" ++ platform_label ++ "\",\"pluginType\":\"GEMINI\"}";

pub const api_headers = [_]std.http.Header{
    .{ .name = "accept", .value = "text/event-stream" },
    .{ .name = "x-goog-api-client", .value = "google-cloud-sdk vscode_cloudshelleditor/0.1" },
    .{ .name = "client-metadata", .value = client_metadata_json },
};

test "Antigravity identity reports the desktop editor user agent" {
    const prefix = "antigravity/" ++ client_version ++ " ";
    try std.testing.expect(std.mem.startsWith(u8, user_agent, prefix));
    const os_arch = user_agent[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, os_arch, '/') orelse return error.TestUnexpectedResult;
    const os = os_arch[0..slash];
    const arch = os_arch[slash + 1 ..];
    try std.testing.expect(os.len > 0 and arch.len > 0);
    try std.testing.expect(std.mem.eql(u8, os, os_label));
    try std.testing.expect(std.mem.eql(u8, arch, arch_label));
    try std.testing.expect(
        std.mem.eql(u8, os, "darwin") or std.mem.eql(u8, os, "windows") or std.mem.eql(u8, os, "linux"),
    );
}

test "Antigravity client metadata names a concrete platform" {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, client_metadata_json, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("ANTIGRAVITY", object.get("ideType").?.string);
    try std.testing.expectEqualStrings("GEMINI", object.get("pluginType").?.string);
    const platform = object.get("platform").?.string;
    try std.testing.expect(
        std.mem.eql(u8, platform, "MACOS") or
            std.mem.eql(u8, platform, "WINDOWS") or
            std.mem.eql(u8, platform, "LINUX"),
    );
    try std.testing.expect(!std.mem.eql(u8, platform, "PLATFORM_UNSPECIFIED"));
    try std.testing.expectEqualStrings("text/event-stream", api_headers[0].value);
    try std.testing.expectEqualStrings("google-cloud-sdk vscode_cloudshelleditor/0.1", api_headers[1].value);
    try std.testing.expectEqualStrings(client_metadata_json, api_headers[2].value);
}

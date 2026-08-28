const std = @import("std");
const antigravity_session = @import("antigravity_session.zig");
const browser_callback = @import("browser_callback.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const host = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const io_mod = @import("../shared/io.zig");
const login_flow = @import("login_flow.zig");
const oauth = @import("oauth.zig");
const oauth_transport = @import("oauth_transport.zig");
const secret = @import("secret.zig");

const Allocator = std.mem.Allocator;
const antigravity_identity = @import("antigravity_identity.zig");
const client_id = blk: {
    const encoded = "MTA3MTAwNjA2MDU5MS10bWhzc2luMmgyMWxjcmUyMzV2dG9sb2poNGc0MDNlcC5hcHBzLmdvb2dsZXVzZXJjb250ZW50LmNvbQ==";
    var out: [std.base64.standard.Decoder.calcSizeForSlice(encoded) catch unreachable]u8 = undefined;
    _ = std.base64.standard.Decoder.decode(&out, encoded) catch unreachable;
    const final_val = out;
    break :blk &final_val;
};
const client_secret = blk: {
    const encoded = "R09DU1BYLUs1OEZXUjQ4Nk1kTEoxbUxCOHNYQzR6NnFEQWY=";
    var out: [std.base64.standard.Decoder.calcSizeForSlice(encoded) catch unreachable]u8 = undefined;
    _ = std.base64.standard.Decoder.decode(&out, encoded) catch unreachable;
    const final_val = out;
    break :blk &final_val;
};
const auth_url = "https://accounts.google.com/o/oauth2/v2/auth";
const token_url = "https://oauth2.googleapis.com/token";
const cloud_code_endpoint = "https://daily-cloudcode-pa.googleapis.com";
const callback_path = "/oauth-callback";
const callback_port: u16 = 51121;
const browser_login_timeout_seconds: i64 = 5 * 60;
const onboard_timeout_ms: i64 = 30_000;
const onboard_poll_interval_ms: u64 = 1000;
const free_tier_id = "free-tier";
const browser_scope = "https://www.googleapis.com/auth/aicode https://www.googleapis.com/auth/cloud-platform https://www.googleapis.com/auth/userinfo.email https://www.googleapis.com/auth/userinfo.profile https://www.googleapis.com/auth/cclog https://www.googleapis.com/auth/experimentsandconfigs";
const e2e_auth_url_env = "FX_E2E_ANTIGRAVITY_AUTH_URL";
const e2e_token_url_env = "FX_E2E_ANTIGRAVITY_TOKEN_URL";
const e2e_cloud_code_url_env = "FX_E2E_ANTIGRAVITY_CLOUD_CODE_URL";

pub const Access = struct {
    access_token: []u8,
    project_id: []u8,
    refresh_after_ms: i64,

    pub fn deinit(self: *Access, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.access_token);
        alloc.free(self.project_id);
        self.* = undefined;
    }
};

/// Mirrors the chatgpt/grok refresh semantics: `.stored` loads the session
/// read-only and never touches the network, so diagnostic paths that pass the
/// unavailable transport cannot surface `OAuthTransportUnavailable` for an
/// expired session.
pub const RefreshMode = enum {
    if_needed,
    force,
    stored,
};

const BrowserLoginContext = struct {
    listener: std.Io.net.Server,
    redirect_uri: []u8,
    state: []u8,
    transport: oauth_transport.Provider,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    manual_code_mutex: std.Io.Mutex = .init,
    manual_code: ?[]u8 = null,

    fn deinit(self: *BrowserLoginContext, alloc: Allocator) void {
        self.listener.deinit(io_mod.getIo());
        alloc.free(self.redirect_uri);
        secret.zeroAndFree(alloc, self.state);
        if (self.manual_code) |code| secret.zeroAndFree(alloc, code);
        self.* = undefined;
    }

    fn submitManualCode(self: *BrowserLoginContext, alloc: Allocator, input: []const u8) !void {
        const code = std.mem.trim(u8, input, " \t\r\n");
        if (code.len == 0 or code.len > login_flow.max_manual_code_bytes) return error.InvalidAntigravityAuthorizationCode;
        const owned = if (std.mem.find(u8, code, callback_path ++ "?")) |start| blk: {
            var callback = try parseBrowserCallbackTarget(alloc, code[start..], self.state);
            const callback_code = callback.code;
            callback.code = &.{};
            break :blk callback_code;
        } else blk: {
            for (code) |byte| if (byte < 0x21 or byte > 0x7e) return error.InvalidAntigravityAuthorizationCode;
            break :blk try alloc.dupe(u8, code);
        };
        errdefer secret.zeroAndFree(alloc, owned);
        self.manual_code_mutex.lockUncancelable(io_mod.getIo());
        defer self.manual_code_mutex.unlock(io_mod.getIo());
        if (self.manual_code) |pending| secret.zeroAndFree(alloc, pending);
        self.manual_code = owned;
    }

    fn takeManualCode(self: *BrowserLoginContext) ?[]u8 {
        self.manual_code_mutex.lockUncancelable(io_mod.getIo());
        defer self.manual_code_mutex.unlock(io_mod.getIo());
        const code = self.manual_code;
        self.manual_code = null;
        return code;
    }
};

const PreparedBrowserLogin = struct {
    prepared: login_flow.PreparedLogin,
    context: *BrowserLoginContext,
};

pub fn startSignIn(runtime: *login_flow.SignInRuntime, alloc: Allocator, transport: oauth_transport.Provider) !bool {
    const browser = try prepareBrowserSignIn(alloc, transport);
    browser.context.cancel_flag = &runtime.cancel_requested;
    return runtime.startPrepared(alloc, browser.prepared, .{
        .ctx = browser.context,
        .deinit_ctx = deinitBrowserLoginContext,
        .oauth_transport = transport,
        .poll = .{ .ctx = browser.context, .poll_device_token = pollBrowserToken },
        .complete = completeSignIn,
        .save = saveSignIn,
        .submit_manual_code = submitBrowserManualCode,
    });
}

fn submitBrowserManualCode(raw: ?*anyopaque, alloc: Allocator, code: []const u8) !void {
    const context: *BrowserLoginContext = @ptrCast(@alignCast(raw.?));
    try context.submitManualCode(alloc, code);
}

fn prepareBrowserSignIn(alloc: Allocator, transport: oauth_transport.Provider) !PreparedBrowserLogin {
    const configured_auth_url = try configuredEndpoint(alloc, e2e_auth_url_env, auth_url);
    errdefer alloc.free(configured_auth_url);
    const configured_token_url = try configuredEndpoint(alloc, e2e_token_url_env, token_url);
    errdefer alloc.free(configured_token_url);
    var listener = try bindBrowserCallback();
    var listener_owned = true;
    errdefer if (listener_owned) listener.deinit(io_mod.getIo());
    const port = listener.socket.address.getPort();
    const redirect_uri = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}{s}", .{ port, callback_path });
    errdefer alloc.free(redirect_uri);
    const state = try randomUrlSafeSecret(alloc);
    errdefer secret.zeroAndFree(alloc, state);
    const authorization_url = try buildBrowserAuthorizationUrl(alloc, configured_auth_url, redirect_uri, state);
    errdefer alloc.free(authorization_url);
    const context = try alloc.create(BrowserLoginContext);
    errdefer alloc.destroy(context);
    context.* = .{ .listener = listener, .redirect_uri = redirect_uri, .state = state, .transport = transport };
    listener_owned = false;
    const issuer = try alloc.dupe(u8, "https://accounts.google.com");
    errdefer alloc.free(issuer);
    const device_code = try alloc.dupe(u8, "");
    errdefer secret.zeroAndFree(alloc, device_code);
    const user_code = try alloc.dupe(u8, "");
    errdefer alloc.free(user_code);
    const owned_client_id = try alloc.dupe(u8, client_id);
    errdefer alloc.free(owned_client_id);
    return .{
        .prepared = .{
            .metadata = .{ .issuer = issuer, .device_authorization_endpoint = configured_auth_url, .token_endpoint = configured_token_url },
            .device = .{ .device_code = device_code, .user_code = user_code, .verification_uri = authorization_url, .expires_in = browser_login_timeout_seconds, .interval = 1 },
            .client_id = owned_client_id,
        },
        .context = context,
    };
}

fn deinitBrowserLoginContext(raw: ?*anyopaque, alloc: Allocator) void {
    const context: *BrowserLoginContext = @ptrCast(@alignCast(raw.?));
    context.deinit(alloc);
    alloc.destroy(context);
}

fn bindBrowserCallback() !std.Io.net.Server {
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", callback_port);
    return address.listen(io_mod.getIo(), .{ .reuse_address = true });
}

fn randomUrlSafeSecret(alloc: Allocator) ![]u8 {
    var entropy: [32]u8 = undefined;
    try io_mod.getIo().randomSecure(&entropy);
    const len = std.base64.url_safe_no_pad.Encoder.calcSize(entropy.len);
    const encoded = try alloc.alloc(u8, len);
    _ = std.base64.url_safe_no_pad.Encoder.encode(encoded, &entropy);
    return encoded;
}

fn pollBrowserToken(raw: ?*anyopaque, alloc: Allocator, transport: oauth_transport.Provider, metadata: oauth.Metadata, _: []const u8, _: []const u8, cancel_flag: *std.atomic.Value(bool), deadline: std.Io.Clock.Timestamp) !oauth.PollResult {
    if (comptime host_target.is_wasm) return error.AntigravityOAuthUnavailable;
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    const context: *BrowserLoginContext = @ptrCast(@alignCast(raw.?));
    const manual_code = context.takeManualCode();
    defer if (manual_code) |code| secret.zeroAndFree(alloc, code);
    var accepted: ?browser_callback.Accepted(BrowserCallback) = null;
    defer if (accepted) |*callback| {
        callback.callback.deinit(alloc);
        callback.deinit();
    };
    const code = manual_code orelse code: {
        accepted = (try awaitBrowserCallback(alloc, &context.listener, context.state, cancel_flag)) orelse return .pending;
        break :code accepted.?.callback.code;
    };
    var token = exchangeAuthorizationCode(alloc, transport, metadata.token_endpoint, code, context.redirect_uri, cancel_flag, deadline) catch |err| {
        if (accepted) |*callback| callback.respond(.failed) catch {};
        return err;
    };
    errdefer token.deinit(alloc);
    if (accepted) |*callback| try callback.respond(.ok);
    const scope = try alloc.dupe(u8, "");
    errdefer if (scope.len > 0) alloc.free(scope);
    const token_type = try alloc.dupe(u8, "Bearer");
    errdefer alloc.free(token_type);
    const access_token = token.access_token;
    token.access_token = &.{};
    const refresh_token = token.refresh_token;
    token.refresh_token = &.{};
    return .{ .success = .{ .access_token = access_token, .refresh_token = refresh_token, .expires_in = token.expires_in, .scope = scope, .token_type = token_type } };
}

const TokenSet = struct {
    access_token: []u8,
    refresh_token: []u8,
    expires_in: i64,

    fn deinit(self: *TokenSet, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.access_token);
        secret.zeroAndFree(alloc, self.refresh_token);
        self.* = undefined;
    }
};

fn exchangeAuthorizationCode(alloc: Allocator, transport: oauth_transport.Provider, endpoint: []const u8, code: []const u8, redirect_uri: []const u8, cancel_flag: *std.atomic.Value(bool), deadline: std.Io.Clock.Timestamp) !TokenSet {
    var body: std.Io.Writer.Allocating = .init(alloc);
    defer body.deinit();
    var form: FormBody = .{};
    try form.append(&body.writer, "client_id", client_id);
    try form.append(&body.writer, "client_secret", client_secret);
    try form.append(&body.writer, "code", code);
    try form.append(&body.writer, "grant_type", "authorization_code");
    try form.append(&body.writer, "redirect_uri", redirect_uri);
    const bytes = try requestAccepted(alloc, transport, .post_form, endpoint, body.written(), null, cancel_flag, deadline);
    defer secret.zeroAndFree(alloc, bytes);
    return parseTokenSet(alloc, bytes, true);
}

fn completeSignIn(raw: ?*anyopaque, alloc: Allocator, _: []const u8, _: []const u8, token: *oauth.TokenSet) !login_flow.SignInCompletion {
    const context: *BrowserLoginContext = @ptrCast(@alignCast(raw.?));
    const refresh_token = token.refresh_token orelse return error.AntigravityRefreshTokenMissing;
    const project_id = try discoverProject(alloc, context.transport, token.access_token, context.cancel_flag, null);
    errdefer alloc.free(project_id);
    const expires_at_ms = try oauth.expiry_timestamp_ms(io_mod.milliTimestamp(), token.expires_in);
    const completion: login_flow.SignInCompletion = .{ .antigravity = .{
        .access_token = token.access_token,
        .refresh_token = refresh_token,
        .expires_at_ms = expires_at_ms,
        .project_id = project_id,
    } };
    token.access_token = &.{};
    token.refresh_token = null;
    return completion;
}

fn saveSignIn(_: ?*anyopaque, alloc: Allocator, completion: login_flow.SignInCompletion) !void {
    const session = switch (completion) {
        .antigravity => |session| session,
        .vercel, .chatgpt, .grok => return error.InvalidSignInCompletion,
    };
    try antigravity_session.saveNewSession(alloc, session);
}

pub fn logout() !antigravity_session.DeleteOutcome {
    var mutation = (try antigravity_session.beginExistingMutation()) orelse return .missing;
    defer mutation.deinit();
    return mutation.delete();
}

pub fn sourceExists(alloc: Allocator) !bool {
    var session = (try antigravity_session.load(alloc)) orelse return false;
    defer session.deinit(alloc);
    return true;
}

/// Headless CLI sign-in: prints the Google authorization URL, optionally opens
/// the browser, and waits for the loopback callback (or a pasted callback URL
/// on machines where the browser cannot reach localhost:51121).
pub fn runLogin(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    url_opener: host.UrlOpener,
) !void {
    var runtime: login_flow.SignInRuntime = .{};
    defer runtime.deinit(alloc);
    if (!try startSignIn(&runtime, alloc, transport)) return error.AntigravityLoginBusy;

    const authorization_url = (try runtime.browserUrlAlloc(alloc)) orelse
        return error.AntigravityAuthorizationUrlMissing;
    defer alloc.free(authorization_url);
    try writeStdout("Open this URL to sign in with Antigravity (Google):\n");
    try writeStdout(authorization_url);
    try writeStdout("\n\nWaiting for browser authorization...\n");
    try writeStdout("On a remote machine, paste the full callback URL (http://localhost:51121/oauth-callback?...) and press Enter.\n");
    if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) {
        _ = url_opener.open(alloc, authorization_url) catch false;
    }

    var stdin_code: login_flow.StdinManualCodeReader = .{};
    defer stdin_code.deinit();
    while (true) {
        if (try stdin_code.poll()) |code| {
            _ = try runtime.submitManualCode(alloc, code);
            stdin_code.clear();
        }
        switch (runtime.pollTransition(alloc)) {
            .none => try io_mod.getIo().sleep(.fromMilliseconds(50), .awake),
            .succeeded => |completion| {
                var owned = completion;
                defer owned.deinit(alloc);
                return;
            },
            .failed => |err| return err,
            .cancelled => return error.Cancelled,
        }
    }
}

fn writeStdout(text: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), text);
}

pub fn loadAccess(alloc: Allocator, transport: oauth_transport.Provider, mode: RefreshMode) !?Access {
    if (mode == .stored) {
        var session = (try antigravity_session.load(alloc)) orelse return null;
        defer session.deinit(alloc);
        return takeAccess(&session);
    }

    var mutation = (try antigravity_session.beginExistingMutation()) orelse return null;
    defer mutation.deinit();
    var session = (try mutation.load(alloc)) orelse return null;
    defer session.deinit(alloc);
    if (mode == .force or session.expired(io_mod.milliTimestamp())) try refreshSession(alloc, transport, &mutation, &session);
    return takeAccess(&session);
}

fn takeAccess(session: *antigravity_session.Session) Access {
    const access_token = session.access_token;
    session.access_token = &.{};
    const project_id = session.project_id;
    session.project_id = &.{};
    return .{
        .access_token = access_token,
        .project_id = project_id,
        .refresh_after_ms = antigravity_session.refreshDeadlineMs(session.expires_at_ms),
    };
}

fn refreshSession(alloc: Allocator, transport: oauth_transport.Provider, mutation: *antigravity_session.Mutation, session: *antigravity_session.Session) !void {
    const endpoint = try configuredEndpoint(alloc, e2e_token_url_env, token_url);
    defer alloc.free(endpoint);
    var body: std.Io.Writer.Allocating = .init(alloc);
    defer body.deinit();
    var form: FormBody = .{};
    try form.append(&body.writer, "client_id", client_id);
    try form.append(&body.writer, "client_secret", client_secret);
    try form.append(&body.writer, "refresh_token", session.refresh_token);
    try form.append(&body.writer, "grant_type", "refresh_token");
    const bytes = try requestAccepted(alloc, transport, .post_form, endpoint, body.written(), null, null, null);
    defer secret.zeroAndFree(alloc, bytes);
    var token = try parseTokenSet(alloc, bytes, false);
    defer token.deinit(alloc);
    const rotated = if (token.refresh_token.len > 0) try alloc.dupe(u8, token.refresh_token) else try alloc.dupe(u8, session.refresh_token);
    errdefer secret.zeroAndFree(alloc, rotated);
    var replacement = antigravity_session.Session{
        .access_token = token.access_token,
        .refresh_token = rotated,
        .expires_at_ms = try oauth.expiry_timestamp_ms(io_mod.milliTimestamp(), token.expires_in),
        .project_id = try alloc.dupe(u8, session.project_id),
    };
    token.access_token = &.{};
    errdefer replacement.deinit(alloc);
    try mutation.save(alloc, replacement);
    session.deinit(alloc);
    session.* = replacement;
    replacement.access_token = &.{};
    replacement.refresh_token = &.{};
    replacement.project_id = &.{};
}

fn parseTokenSet(alloc: Allocator, bytes: []const u8, require_refresh: bool) !TokenSet {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidAntigravityOAuthResponse;
    const object = parsed.value.object;
    const access_token = try dupeRequiredString(alloc, object, "access_token");
    errdefer secret.zeroAndFree(alloc, access_token);
    const refresh_token = if (object.get("refresh_token")) |value| blk: {
        if (value != .string or value.string.len == 0) return error.InvalidAntigravityOAuthResponse;
        break :blk try alloc.dupe(u8, value.string);
    } else if (require_refresh) return error.AntigravityRefreshTokenMissing else try alloc.dupe(u8, "");
    errdefer secret.zeroAndFree(alloc, refresh_token);
    return .{ .access_token = access_token, .refresh_token = refresh_token, .expires_in = try requiredPositiveInteger(object, "expires_in") };
}

fn discoverProject(alloc: Allocator, transport: oauth_transport.Provider, access_token: []const u8, cancel_flag: ?*std.atomic.Value(bool), deadline: ?std.Io.Clock.Timestamp) ![]u8 {
    const base = try configuredEndpoint(alloc, e2e_cloud_code_url_env, cloud_code_endpoint);
    defer alloc.free(base);
    const load_url = try std.fmt.allocPrint(alloc, "{s}/v1internal:loadCodeAssist", .{std.mem.trimEnd(u8, base, "/")});
    defer alloc.free(load_url);
    const onboard_url = try std.fmt.allocPrint(alloc, "{s}/v1internal:onboardUser", .{std.mem.trimEnd(u8, base, "/")});
    defer alloc.free(onboard_url);
    const operations_base = try std.fmt.allocPrint(alloc, "{s}/v1internal", .{std.mem.trimEnd(u8, base, "/")});
    defer alloc.free(operations_base);
    const authorization = try std.fmt.allocPrint(alloc, "Bearer {s}", .{access_token});
    defer secret.zeroAndFree(alloc, authorization);

    var initial = try loadCodeAssist(alloc, transport, load_url, authorization, null, cancel_flag, requestDeadline(deadline));
    defer initial.deinit();
    try assertFreeTierEligible(initial.value);
    if (!hasObjectField(initial.value, "currentTier")) try onboardUser(alloc, transport, onboard_url, operations_base, authorization, cancel_flag, requestDeadline(deadline));
    var refreshed = try loadCodeAssist(alloc, transport, load_url, authorization, null, cancel_flag, requestDeadline(deadline));
    defer refreshed.deinit();
    return projectIdAlloc(alloc, refreshed.value);
}

fn requestDeadline(outer: ?std.Io.Clock.Timestamp) std.Io.Clock.Timestamp {
    var deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(onboard_timeout_ms),
    });
    if (outer) |outer_deadline| {
        if (std.Io.Clock.Timestamp.compare(outer_deadline, .lt, deadline)) deadline = outer_deadline;
    }
    return deadline;
}

fn loadCodeAssist(alloc: Allocator, transport: oauth_transport.Provider, url: []const u8, authorization: []const u8, project_id: ?[]const u8, cancel_flag: ?*std.atomic.Value(bool), deadline: ?std.Io.Clock.Timestamp) !std.json.Parsed(std.json.Value) {
    const body = if (project_id) |project| try std.fmt.allocPrint(alloc, "{{\"cloudaicompanionProject\":{f},\"metadata\":{{\"ideType\":\"ANTIGRAVITY\"}}}}", .{std.json.fmt(project, .{})}) else try alloc.dupe(u8, "{\"metadata\":{\"ideType\":\"ANTIGRAVITY\"}}");
    defer alloc.free(body);
    const bytes = try requestAccepted(alloc, transport, .post_json, url, body, authorization, cancel_flag, deadline);
    defer secret.zeroAndFree(alloc, bytes);
    var parsed = try parseObject(alloc, bytes);
    const project = projectIdAlloc(alloc, parsed.value) catch null;
    defer if (project) |value| alloc.free(value);
    if (!hasObjectField(parsed.value, "paidTier") and project != null and project_id == null) {
        parsed.deinit();
        return loadCodeAssist(alloc, transport, url, authorization, project.?, cancel_flag, deadline);
    }
    return parsed;
}

fn onboardUser(alloc: Allocator, transport: oauth_transport.Provider, url: []const u8, operations_base: []const u8, authorization: []const u8, cancel_flag: ?*std.atomic.Value(bool), outer_deadline: ?std.Io.Clock.Timestamp) !void {
    const deadline_ms = io_mod.milliTimestamp() + onboard_timeout_ms;
    const body = "{\"tierId\":\"free-tier\",\"metadata\":{\"ideType\":\"ANTIGRAVITY\"}}";
    var operation = try requestJsonObject(alloc, transport, .post_json, url, body, authorization, cancel_flag, outer_deadline);
    defer operation.deinit();
    while (true) {
        if (hasBooleanField(operation.value, "done", true)) {
            if (hasObjectField(operation.value, "error")) return error.AntigravityOnboardingFailed;
            if (!hasObjectField(operation.value, "response")) return error.InvalidAntigravityOnboardingResponse;
            return;
        }
        if (io_mod.milliTimestamp() >= deadline_ms) return error.AntigravityOnboardingTimedOut;
        if (cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
        try io_mod.getIo().sleep(.fromMilliseconds(onboard_poll_interval_ms), .awake);
        const name = try objectString(operation.value, "name");
        const poll_url = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ operations_base, name });
        defer alloc.free(poll_url);
        operation.deinit();
        operation = try requestJsonObject(alloc, transport, .get, poll_url, null, authorization, cancel_flag, outer_deadline);
    }
}

fn requestJsonObject(alloc: Allocator, transport: oauth_transport.Provider, method: oauth_transport.Method, url: []const u8, payload: ?[]const u8, authorization: []const u8, cancel_flag: ?*std.atomic.Value(bool), deadline: ?std.Io.Clock.Timestamp) !std.json.Parsed(std.json.Value) {
    const bytes = try requestAccepted(alloc, transport, method, url, payload, authorization, cancel_flag, deadline);
    defer secret.zeroAndFree(alloc, bytes);
    return parseObject(alloc, bytes);
}

fn requestAccepted(alloc: Allocator, transport: oauth_transport.Provider, method: oauth_transport.Method, url: []const u8, payload: ?[]const u8, authorization: ?[]const u8, cancel_flag: ?*std.atomic.Value(bool), deadline: ?std.Io.Clock.Timestamp) ![]u8 {
    if (cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
    var response = try transport.execute(alloc, .{
        .method = method,
        .url = url,
        .payload = payload,
        .authorization = authorization,
        .user_agent = if (authorization != null) antigravity_identity.user_agent else null,
        .extra_headers = if (authorization != null) &antigravity_identity.api_headers else &.{},
        .cancel_flag = cancel_flag,
        .deadline = deadline,
    });
    defer response.deinit(alloc);
    if (response.disposition != .accepted) {
        logRejectedOAuthResponse(alloc, url, response.body);
        return error.AntigravityOAuthRequestFailed;
    }
    return response.takeBody();
}

fn logRejectedOAuthResponse(alloc: Allocator, url: []const u8, body: []const u8) void {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch {
        debug_trace.logf("auth", "Antigravity OAuth request rejected url={s} error=unparseable_response", .{url});
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        debug_trace.logf("auth", "Antigravity OAuth request rejected url={s} error=invalid_response", .{url});
        return;
    }
    const error_name = parsed.value.object.get("error") orelse {
        debug_trace.logf("auth", "Antigravity OAuth request rejected url={s} error=unspecified", .{url});
        return;
    };
    if (error_name != .string) {
        debug_trace.logf("auth", "Antigravity OAuth request rejected url={s} error=unspecified", .{url});
        return;
    }
    const description = parsed.value.object.get("error_description");
    if (description != null and description.? == .string) {
        debug_trace.logf("auth", "Antigravity OAuth request rejected url={s} error={s} description={s}", .{ url, error_name.string, description.?.string });
    } else {
        debug_trace.logf("auth", "Antigravity OAuth request rejected url={s} error={s}", .{ url, error_name.string });
    }
}

fn parseObject(alloc: Allocator, bytes: []const u8) !std.json.Parsed(std.json.Value) {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    if (parsed.value != .object) {
        var owned = parsed;
        owned.deinit();
        return error.InvalidAntigravityOAuthResponse;
    }
    return parsed;
}

fn projectIdAlloc(alloc: Allocator, value: std.json.Value) ![]u8 {
    const project = try objectString(value, "cloudaicompanionProject");
    if (!antigravity_session.validProjectId(project)) return error.InvalidAntigravityProjectId;
    return alloc.dupe(u8, project);
}

fn assertFreeTierEligible(value: std.json.Value) !void {
    if (value.object.get("allowedTiers")) |allowed| {
        if (allowed == .array) for (allowed.array.items) |tier| {
            if (tier != .object) continue;
            const id = tier.object.get("id") orelse continue;
            if (id == .string and std.mem.eql(u8, id.string, free_tier_id)) return;
        };
    }
    const tiers = value.object.get("ineligibleTiers") orelse return;
    if (tiers != .array) return;
    for (tiers.array.items) |tier| {
        if (tier != .object) continue;
        const id = tier.object.get("tierId") orelse continue;
        if (id != .string or !std.mem.eql(u8, id.string, free_tier_id)) continue;
        return error.AntigravityFreeTierIneligible;
    }
}

fn hasObjectField(value: std.json.Value, key: []const u8) bool {
    const field = value.object.get(key) orelse return false;
    return field != .null;
}

fn hasBooleanField(value: std.json.Value, key: []const u8, expected: bool) bool {
    const field = value.object.get(key) orelse return false;
    return field == .bool and field.bool == expected;
}

fn objectString(value: std.json.Value, key: []const u8) ![]const u8 {
    const field = value.object.get(key) orelse return error.InvalidAntigravityOAuthResponse;
    if (field != .string or field.string.len == 0) return error.InvalidAntigravityOAuthResponse;
    return field.string;
}

fn dupeRequiredString(alloc: Allocator, object: std.json.ObjectMap, key: []const u8) ![]u8 {
    const value = object.get(key) orelse return error.InvalidAntigravityOAuthResponse;
    if (value != .string or value.string.len == 0) return error.InvalidAntigravityOAuthResponse;
    return alloc.dupe(u8, value.string);
}

fn requiredPositiveInteger(object: std.json.ObjectMap, key: []const u8) !i64 {
    const value = object.get(key) orelse return error.InvalidAntigravityOAuthResponse;
    if (value != .integer or value.integer <= 0) return error.InvalidAntigravityOAuthResponse;
    return value.integer;
}

const BrowserCallback = struct {
    code: []u8,
    fn deinit(self: *BrowserCallback, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.code);
        self.* = undefined;
    }
};

const BrowserCallbackParserContext = struct { expected_state: []const u8 };

fn awaitBrowserCallback(alloc: Allocator, listener: *std.Io.net.Server, expected_state: []const u8, cancel_flag: *std.atomic.Value(bool)) !?browser_callback.Accepted(BrowserCallback) {
    var context = BrowserCallbackParserContext{ .expected_state = expected_state };
    return browser_callback.await(BrowserCallback, classifyBrowserCallback, alloc, listener, &context, cancel_flag, "https://accounts.google.com") catch |err| switch (err) {
        error.OAuthCallbackListenerFailed => error.AntigravityOAuthCallbackListenerFailed,
        else => err,
    };
}

fn classifyBrowserCallback(raw: ?*anyopaque, alloc: Allocator, target: []const u8) browser_callback.ParseResult(BrowserCallback) {
    const context: *BrowserCallbackParserContext = @ptrCast(@alignCast(raw.?));
    const callback = parseBrowserCallbackTarget(alloc, target, context.expected_state) catch |err| switch (err) {
        error.InvalidAntigravityOAuthCallback => return .unrelated,
        else => return .{ .failed = err },
    };
    return .{ .accepted = callback };
}

fn buildBrowserAuthorizationUrl(alloc: Allocator, endpoint: []const u8, redirect_uri: []const u8, state: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.print("{s}?", .{endpoint});
    var form: FormBody = .{};
    try form.append(&out.writer, "client_id", client_id);
    try form.append(&out.writer, "response_type", "code");
    try form.append(&out.writer, "redirect_uri", redirect_uri);
    try form.append(&out.writer, "scope", browser_scope);
    try form.append(&out.writer, "state", state);
    try form.append(&out.writer, "access_type", "offline");
    try form.append(&out.writer, "prompt", "consent");
    return out.toOwnedSlice();
}

fn parseBrowserCallbackTarget(alloc: Allocator, target: []const u8, expected_state: []const u8) !BrowserCallback {
    const prefix = callback_path ++ "?";
    if (!std.mem.startsWith(u8, target, prefix) or std.mem.findScalar(u8, target, '#') != null) return error.InvalidAntigravityOAuthCallback;
    const query = target[prefix.len..];
    if (queryValueAlloc(alloc, query, "error")) |denial| {
        alloc.free(denial);
        const state = queryValueAlloc(alloc, query, "state") catch return error.InvalidAntigravityOAuthCallback;
        defer secret.zeroAndFree(alloc, state);
        if (!std.mem.eql(u8, state, expected_state)) return error.AntigravityOAuthStateMismatch;
        return error.AntigravityAuthorizationFailed;
    } else |_| {}
    const code = try queryValueAlloc(alloc, query, "code");
    errdefer secret.zeroAndFree(alloc, code);
    const state = try queryValueAlloc(alloc, query, "state");
    defer secret.zeroAndFree(alloc, state);
    if (!std.mem.eql(u8, state, expected_state)) return error.AntigravityOAuthStateMismatch;
    return .{ .code = code };
}

fn queryValueAlloc(alloc: Allocator, query: []const u8, key: []const u8) ![]u8 {
    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        const equals = std.mem.findScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..equals], key)) return percentDecodeAlloc(alloc, pair[equals + 1 ..]);
    }
    return error.InvalidAntigravityOAuthCallback;
}

fn percentDecodeAlloc(alloc: Allocator, value: []const u8) ![]u8 {
    var out = try alloc.alloc(u8, value.len);
    errdefer alloc.free(out);
    var read: usize = 0;
    var write: usize = 0;
    while (read < value.len) {
        if (value[read] == '%') {
            if (read + 2 >= value.len) return error.InvalidAntigravityOAuthCallback;
            const high = std.fmt.charToDigit(value[read + 1], 16) catch return error.InvalidAntigravityOAuthCallback;
            const low = std.fmt.charToDigit(value[read + 2], 16) catch return error.InvalidAntigravityOAuthCallback;
            out[write] = @intCast(high * 16 + low);
            read += 3;
        } else {
            out[write] = if (value[read] == '+') ' ' else value[read];
            read += 1;
        }
        write += 1;
    }
    if (write == 0) return error.InvalidAntigravityOAuthCallback;
    return alloc.realloc(out, write);
}

fn configuredEndpoint(alloc: Allocator, env_name: []const u8, default_url: []const u8) ![]u8 {
    const candidate = io_mod.getenv(env_name) orelse default_url;
    if (io_mod.getenv(env_name) != null and !isLoopbackHttpUrl(candidate)) return error.InvalidE2EAntigravityEndpoint;
    return alloc.dupe(u8, candidate);
}

fn isLoopbackHttpUrl(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") or uri.user != null or uri.password != null or uri.port == null) return false;
    const uri_host = uri.host orelse return false;
    var buffer: [std.Io.net.HostName.max_len]u8 = undefined;
    const raw = uri_host.toRaw(&buffer) catch return false;
    return std.mem.eql(u8, raw, "127.0.0.1") or std.ascii.eqlIgnoreCase(raw, "localhost") or std.mem.eql(u8, raw, "[::1]");
}

const FormBody = struct {
    first: bool = true,
    fn append(self: *FormBody, writer: *std.Io.Writer, key: []const u8, value: []const u8) !void {
        if (!self.first) try writer.writeByte('&');
        self.first = false;
        try percentEncode(writer, key);
        try writer.writeByte('=');
        try percentEncode(writer, value);
    }
};

fn percentEncode(writer: *std.Io.Writer, value: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (value) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.' or byte == '~') try writer.writeByte(byte) else {
            try writer.writeByte('%');
            try writer.writeByte(hex[byte >> 4]);
            try writer.writeByte(hex[byte & 0x0f]);
        }
    }
}

test "Antigravity OAuth credentials match the registered Google client" {
    try std.testing.expectEqual(@as(usize, 73), client_id.len);
    try std.testing.expectEqual(@as(usize, 35), client_secret.len);
    try std.testing.expect(std.mem.startsWith(u8, client_id, "1071006060591"));
    try std.testing.expect(std.mem.endsWith(u8, client_id, ".com"));
}

test "Antigravity authorization URL requests offline Google consent" {
    const url = try buildBrowserAuthorizationUrl(std.testing.allocator, auth_url, "http://127.0.0.1:51121/oauth-callback", "state");
    defer std.testing.allocator.free(url);
    try std.testing.expect(std.mem.find(u8, url, "access_type=offline") != null);
    try std.testing.expect(std.mem.find(u8, url, "prompt=consent") != null);
    try std.testing.expect(std.mem.find(u8, url, "aicode") != null);
    try std.testing.expect(std.mem.find(u8, url, "cloud-platform") != null);
}

test "Antigravity callback requires exact path and state" {
    var callback = try parseBrowserCallbackTarget(std.testing.allocator, "/oauth-callback?code=auth%20code&state=expected", "expected");
    defer callback.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("auth code", callback.code);
    try std.testing.expectError(error.AntigravityOAuthStateMismatch, parseBrowserCallbackTarget(std.testing.allocator, "/oauth-callback?code=auth&state=other", "expected"));
    try std.testing.expectError(error.InvalidAntigravityOAuthCallback, parseBrowserCallbackTarget(std.testing.allocator, "/callback?code=auth&state=expected", "expected"));
}

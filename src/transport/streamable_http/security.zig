const std = @import("std");
const server_mod = @import("../../server.zig");

pub const AuthResult = union(enum) {
    ok: []const u8,
    unauthorized: []const u8,
    unauthorized_challenge: struct {
        message: []const u8,
        www_authenticate: []const u8,
    },
    forbidden: []const u8,
};

pub const AuthCallback = struct {
    userdata: ?*anyopaque = null,
    /// Legacy/simple callback receiving only `Authorization` header.
    verify_fn: ?*const fn (
        userdata: ?*anyopaque,
        authorization_header: ?[]const u8,
    ) AuthResult = null,
    /// Extended callback receiving request-scoped `arena` and `Host` header (takes precedence over `verify_fn`).
    verify_request_fn: ?*const fn (
        userdata: ?*anyopaque,
        arena: std.mem.Allocator,
        host: ?[]const u8,
        authorization_header: ?[]const u8,
    ) AuthResult = null,

    pub fn verify(
        self: AuthCallback,
        arena: std.mem.Allocator,
        host: ?[]const u8,
        authorization_header: ?[]const u8,
    ) AuthResult {
        if (self.verify_request_fn) |vrf| {
            return vrf(self.userdata, arena, host, authorization_header);
        }
        if (self.verify_fn) |vf| {
            return vf(self.userdata, authorization_header);
        }
        return .{ .unauthorized = "auth callback unconfigured" };
    }
};

pub const WellKnownResponse = struct {
    status: std.http.Status = .ok,
    content_type: []const u8 = "application/json",
    body: []const u8,
};

pub const WellKnownHandler = struct {
    userdata: ?*anyopaque = null,
    handle_fn: *const fn (
        userdata: ?*anyopaque,
        arena: std.mem.Allocator,
        path: []const u8,
        host: ?[]const u8,
    ) ?WellKnownResponse,
};

pub const RateLimitDecision = union(enum) {
    allow,
    limited: struct {
        retry_after_s: ?u32 = null,
        message: []const u8 = "rate limit exceeded",
    },
};

pub const RateLimitHook = struct {
    userdata: ?*anyopaque = null,
    check_fn: *const fn (
        userdata: ?*anyopaque,
        principal: []const u8,
        method: std.http.Method,
        path: []const u8,
    ) RateLimitDecision,
};

pub const ServerFactory = struct {
    userdata: ?*anyopaque = null,
    create_fn: *const fn (
        userdata: ?*anyopaque,
        session_id: []const u8,
        principal: []const u8,
    ) anyerror!*server_mod.Server,
    destroy_fn: *const fn (
        userdata: ?*anyopaque,
        server: *server_mod.Server,
    ) void,
};

pub const StreamableHttpConfig = struct {
    listen_address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) },
    endpoint_path: []const u8 = "/mcp",
    max_body_bytes: usize = 256 * 1024,
    /// When null, defaults to exact loopback origins (`http://127.0.0.1[:port]`,
    /// `http://localhost[:port]`, `http://[::1][:port]`).
    allowed_origins: ?[]const []const u8 = null,
    /// When null, defaults to exact loopback hosts (`127.0.0.1[:port]`,
    /// `localhost[:port]`, `[::1][:port]`).
    allowed_hosts: ?[]const []const u8 = null,
    /// Mandatory for any non-loopback `listen_address`.
    auth_callback: ?AuthCallback = null,
    /// Bounded ring buffer capacity per session for `Last-Event-ID` SSE resumption.
    sse_ring_capacity: usize = 256,
    /// Maximum concurrent active HTTP sessions (prevents unbounded session-creation DoS).
    max_sessions: usize = 256,
    /// Maximum concurrent TCP connection handler threads.
    max_connections: usize = 128,
    /// Maximum concurrent `GET /mcp` SSE streams per session (0 disables per-session cap).
    max_sse_streams_per_session: usize = 4,
    /// If true, forces SSE streaming on POST requests when client sends `Accept: text/event-stream`.
    prefer_sse_when_accepted: bool = false,
    /// Periodic SSE keepalive interval in milliseconds for detecting silent client disconnects (0 uses 15s).
    sse_keepalive_ms: u64 = 15_000,
    /// Idle session TTL in milliseconds; expired sessions are evicted automatically (0 disables TTL).
    session_ttl_ms: u64 = 30 * 60 * 1000,
    /// When true and `max_sessions` is full of non-expired sessions, evict the least-recently-used idle session.
    evict_lru_on_full: bool = false,
    /// Per-request read deadline in milliseconds to defend against Slowloris stalls (0 disables).
    /// Enforced via the POSIX connection deadline watchdog. On Windows, Zig 0.17 `std.Io.Threaded`
    /// uses raw NT AFD without `SO_RCVTIMEO` and marks cross-thread `STATUS_CANCELLED` unreachable,
    /// so socket-abort watchdogs are disabled on Windows.
    read_timeout_ms: u64 = 30_000,
    /// Per-write/flush send deadline in milliseconds to defend against Slow-Read DoS (0 disables).
    /// Enforced via the POSIX connection deadline watchdog around HTTP responses, POST SSE chunks,
    /// GET SSE event flushes, and keepalives (POSIX-only due to Zig 0.17 Windows NT AFD limitations).
    write_timeout_ms: u64 = 30_000,
    /// Optional handler for unauthenticated `GET /.well-known/...` discovery endpoints (e.g. RFC 9728).
    well_known_handler: ?WellKnownHandler = null,
    /// Optional per-request rate-limiting hook invoked after authentication.
    rate_limit_hook: ?RateLimitHook = null,
    /// Optional factory producing an isolated `*mcp.Server` instance per HTTP session.
    server_factory: ?ServerFactory = null,
};

pub const InitError = error{
    AuthRequiredForNonLoopback,
} || std.Io.net.IpAddress.ListenError || std.mem.Allocator.Error;

/// Returns true iff `addr` is a loopback address (`127.0.0.0/8`, `::1`, or `::ffff:127.0.0.0/104`).
pub fn isLoopbackAddress(addr: std.Io.net.IpAddress) bool {
    return switch (addr) {
        .ip4 => |v4| v4.bytes[0] == 127,
        .ip6 => |v6| blk: {
            const loopback6 = [16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
            if (std.mem.eql(u8, &v6.bytes, &loopback6)) break :blk true;
            // IPv4-mapped IPv6 ::ffff:127.x.x.x
            const v4_prefix = [12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
            if (std.mem.eql(u8, v6.bytes[0..12], &v4_prefix) and v6.bytes[12] == 127) break :blk true;
            break :blk false;
        },
    };
}

fn decodePercentKey(raw: []const u8, out: *[32]u8) ?[]const u8 {
    var wi: usize = 0;
    var ri: usize = 0;
    while (ri < raw.len) {
        if (wi >= out.len) return null;
        if (raw[ri] == '%' and ri + 2 < raw.len) {
            const hi = std.fmt.charToDigit(raw[ri + 1], 16) catch return null;
            const lo = std.fmt.charToDigit(raw[ri + 2], 16) catch return null;
            out[wi] = (hi << 4) | lo;
            wi += 1;
            ri += 3;
        } else {
            out[wi] = raw[ri];
            wi += 1;
            ri += 1;
        }
    }
    return out[0..wi];
}

pub fn hasQueryTokenParam(target: []const u8) bool {
    const qmark = std.mem.indexOfScalar(u8, target, '?') orelse return false;
    const raw_query = target[qmark + 1 ..];
    const query = if (std.mem.indexOfScalar(u8, raw_query, '#')) |hash| raw_query[0..hash] else raw_query;
    var it = std.mem.splitScalar(u8, query, '&');
    var decoded_buf: [32]u8 = undefined;
    while (it.next()) |pair| {
        const key_raw = if (std.mem.indexOfScalar(u8, pair, '=')) |eq| pair[0..eq] else pair;
        const key = decodePercentKey(key_raw, &decoded_buf) orelse key_raw;
        if (std.ascii.eqlIgnoreCase(key, "token") or std.ascii.eqlIgnoreCase(key, "access_token")) return true;
    }
    return false;
}

pub fn stripQuery(target: []const u8) []const u8 {
    if (std.mem.indexOfAny(u8, target, "?#")) |idx| {
        return target[0..idx];
    }
    return target;
}

fn isStrictDecimalPort(port: []const u8) bool {
    if (port.len == 0 or port.len > 5) return false;
    if (port[0] == '0') return false;
    for (port) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    const parsed = std.fmt.parseInt(u16, port, 10) catch return false;
    return parsed > 0;
}

pub fn isJsonContentType(ct: []const u8) bool {
    const media = if (std.mem.indexOfScalar(u8, ct, ';')) |semi| ct[0..semi] else ct;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, media, " \t"), "application/json");
}

fn isDefaultAllowedHost(host: []const u8) bool {
    // Strip optional port from host (handling bracketed IPv6 [::1]:port).
    var host_only = host;
    if (host.len == 0) return false;
    if (host[0] == '[') {
        const end = std.mem.indexOfScalar(u8, host, ']') orelse return false;
        host_only = host[0 .. end + 1];
        if (end + 1 < host.len) {
            if (host[end + 1] != ':') return false;
            if (!isStrictDecimalPort(host[end + 2 ..])) return false;
        }
    } else if (std.mem.indexOfScalar(u8, host, ':')) |colon| {
        host_only = host[0..colon];
        if (!isStrictDecimalPort(host[colon + 1 ..])) return false;
    }
    return std.ascii.eqlIgnoreCase(host_only, "127.0.0.1") or
        std.ascii.eqlIgnoreCase(host_only, "localhost") or
        std.ascii.eqlIgnoreCase(host_only, "[::1]");
}

/// Default loopback Origin policy. Permits any valid loopback port on `127.0.0.1`, `localhost`,
/// or `[::1]` (safe because CORS `Access-Control-Allow-Origin` headers are never emitted;
/// configure `StreamableHttpConfig.allowed_origins` to pin exact scheme/host/port tuples).
fn isDefaultAllowedOrigin(origin: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(origin, "null")) return false;
    const prefix = if (std.ascii.startsWithIgnoreCase(origin, "http://"))
        origin["http://".len..]
    else if (std.ascii.startsWithIgnoreCase(origin, "https://"))
        origin["https://".len..]
    else
        return false;
    // Reject any path/userinfo/whitespace inside Origin.
    if (std.mem.indexOfAny(u8, prefix, "/?#@ \t\r\n") != null) return false;
    return isDefaultAllowedHost(prefix);
}

fn isZeroQValue(raw: []const u8) bool {
    const val = std.mem.trim(u8, raw, " \t");
    if (val.len == 0) return false;
    if (std.mem.eql(u8, val, "0")) return true;
    if (val.len >= 2 and val[0] == '0' and val[1] == '.') {
        for (val[2..]) |c| {
            if (c != '0') return false;
        }
        return true;
    }
    return false;
}

fn rangeIsZeroQ(params: *std.mem.SplitIterator(u8, .scalar)) bool {
    while (params.next()) |param| {
        const trimmed = std.mem.trim(u8, param, " \t");
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        const key = std.mem.trim(u8, trimmed[0..eq], " \t");
        if (std.ascii.eqlIgnoreCase(key, "q")) {
            if (isZeroQValue(trimmed[eq + 1 ..])) return true;
        }
    }
    return false;
}

/// Evaluates an RFC 9110 `Accept` header against concrete `needle` (e.g. `"application/json"`),
/// supporting exact media types, `type/*`, `*/*`, specificity precedence, and `q=0` exclusions.
/// An absent `Accept` header permits any media type per RFC 9110 §12.5.1.
pub fn acceptAllows(accept: ?[]const u8, needle: []const u8) bool {
    const a = accept orelse return true;
    const slash = std.mem.indexOfScalar(u8, needle, '/') orelse return false;
    const needle_type = needle[0..slash];

    var exact_seen = false;
    var exact_allowed = false;
    var type_wild_seen = false;
    var type_wild_allowed = false;
    var any_wild_seen = false;
    var any_wild_allowed = false;

    var ranges = std.mem.splitScalar(u8, a, ',');
    while (ranges.next()) |range| {
        var params = std.mem.splitScalar(u8, range, ';');
        const media = std.mem.trim(u8, params.next() orelse continue, " \t");
        if (media.len == 0) continue;
        const disallowed = rangeIsZeroQ(&params);

        if (std.ascii.eqlIgnoreCase(media, needle)) {
            exact_seen = true;
            if (!disallowed) exact_allowed = true;
        } else if (std.mem.eql(u8, media, "*/*")) {
            any_wild_seen = true;
            if (!disallowed) any_wild_allowed = true;
        } else if (std.mem.endsWith(u8, media, "/*")) {
            const mtype = media[0 .. media.len - 2];
            if (std.ascii.eqlIgnoreCase(mtype, needle_type)) {
                type_wild_seen = true;
                if (!disallowed) type_wild_allowed = true;
            }
        }
    }

    if (exact_seen) return exact_allowed;
    if (type_wild_seen) return type_wild_allowed;
    if (any_wild_seen) return any_wild_allowed;
    return false;
}

/// Parses an RFC 9110 `Accept` header (comma-separated media ranges) and returns
/// true iff `needle` (e.g. `"text/event-stream"`) appears as an exact media type
/// with a non-zero quality factor (`q` not equal to `0` / `0.000`).
pub fn acceptContains(accept: ?[]const u8, needle: []const u8) bool {
    const a = accept orelse return false;
    var ranges = std.mem.splitScalar(u8, a, ',');
    while (ranges.next()) |range| {
        var params = std.mem.splitScalar(u8, range, ';');
        const media = std.mem.trim(u8, params.next() orelse continue, " \t");
        if (!std.ascii.eqlIgnoreCase(media, needle)) continue;
        var disallowed = false;
        while (params.next()) |param| {
            const trimmed = std.mem.trim(u8, param, " \t");
            const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
            const key = std.mem.trim(u8, trimmed[0..eq], " \t");
            if (std.ascii.eqlIgnoreCase(key, "q")) {
                if (isZeroQValue(trimmed[eq + 1 ..])) {
                    disallowed = true;
                    break;
                }
            }
        }
        if (!disallowed) return true;
    }
    return false;
}

pub const HostValidation = enum { ok, missing, forbidden };

pub fn validateHost(config: *const StreamableHttpConfig, host_opt: ?[]const u8, version: std.http.Version) HostValidation {
    _ = version;
    const host = host_opt orelse return .missing;
    if (config.allowed_hosts) |allowed| {
        for (allowed) |a| {
            if (std.ascii.eqlIgnoreCase(host, a)) return .ok;
        }
        return .forbidden;
    }
    return if (isDefaultAllowedHost(host)) .ok else .forbidden;
}

pub fn validateOrigin(config: *const StreamableHttpConfig, origin_opt: ?[]const u8) bool {
    const origin = origin_opt orelse return true;
    if (std.ascii.eqlIgnoreCase(origin, "null")) return false;
    if (config.allowed_origins) |allowed| {
        for (allowed) |a| {
            if (std.ascii.eqlIgnoreCase(origin, a)) return true;
        }
        return false;
    }
    return isDefaultAllowedOrigin(origin);
}

pub fn parseLastEventId(header: ?[]const u8) error{InvalidLastEventId}!u64 {
    const lei = header orelse return 0;
    const trimmed = std.mem.trim(u8, lei, " \t");
    if (trimmed.len == 0) return error.InvalidLastEventId;
    for (trimmed) |c| {
        if (!std.ascii.isDigit(c)) return error.InvalidLastEventId;
    }
    return std.fmt.parseInt(u64, trimmed, 10) catch error.InvalidLastEventId;
}

pub const ExtractedHeaders = struct {
    target: []const u8,
    method: std.http.Method,
    version: std.http.Version,
    host: ?[]const u8 = null,
    duplicate_host: bool = false,
    origin: ?[]const u8 = null,
    duplicate_origin: bool = false,
    cross_site_fetch: bool = false,
    authorization: ?[]const u8 = null,
    duplicate_authorization: bool = false,
    accept: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    duplicate_content_type: bool = false,
    session_id: ?[]const u8 = null,
    duplicate_session_id: bool = false,
    protocol_version: ?[]const u8 = null,
    duplicate_protocol_version: bool = false,
    last_event_id: ?[]const u8 = null,
    duplicate_last_event_id: bool = false,
};

pub fn extractHeaders(arena: std.mem.Allocator, request: *const std.http.Server.Request) std.mem.Allocator.Error!ExtractedHeaders {
    var h: ExtractedHeaders = .{
        .target = try arena.dupe(u8, request.head.target),
        .method = request.head.method,
        .version = request.head.version,
        .content_type = if (request.head.content_type) |ct| try arena.dupe(u8, ct) else null,
    };
    var saw_content_type = false;
    var it = request.iterateHeaders();
    while (it.next()) |hdr| {
        if (std.ascii.eqlIgnoreCase(hdr.name, "host")) {
            if (h.host != null) h.duplicate_host = true else h.host = try arena.dupe(u8, hdr.value);
        } else if (std.ascii.eqlIgnoreCase(hdr.name, "origin")) {
            if (h.origin != null) h.duplicate_origin = true else h.origin = try arena.dupe(u8, hdr.value);
        } else if (std.ascii.eqlIgnoreCase(hdr.name, "sec-fetch-site")) {
            var sites = std.mem.splitScalar(u8, hdr.value, ',');
            while (sites.next()) |site| {
                if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, site, " \t"), "cross-site")) {
                    h.cross_site_fetch = true;
                }
            }
        } else if (std.ascii.eqlIgnoreCase(hdr.name, "content-type")) {
            if (saw_content_type) h.duplicate_content_type = true else saw_content_type = true;
        } else if (std.ascii.eqlIgnoreCase(hdr.name, "authorization")) {
            if (h.authorization != null) h.duplicate_authorization = true else h.authorization = try arena.dupe(u8, hdr.value);
        } else if (std.ascii.eqlIgnoreCase(hdr.name, "accept")) {
            if (h.accept) |prev| {
                h.accept = try std.fmt.allocPrint(arena, "{s}, {s}", .{ prev, hdr.value });
            } else {
                h.accept = try arena.dupe(u8, hdr.value);
            }
        } else if (std.ascii.eqlIgnoreCase(hdr.name, "mcp-session-id")) {
            if (h.session_id != null) h.duplicate_session_id = true else h.session_id = try arena.dupe(u8, hdr.value);
        } else if (std.ascii.eqlIgnoreCase(hdr.name, "mcp-protocol-version")) {
            if (h.protocol_version != null) h.duplicate_protocol_version = true else h.protocol_version = try arena.dupe(u8, hdr.value);
        } else if (std.ascii.eqlIgnoreCase(hdr.name, "last-event-id")) {
            if (h.last_event_id != null) h.duplicate_last_event_id = true else h.last_event_id = try arena.dupe(u8, hdr.value);
        }
    }
    return h;
}

test "deterministic PRNG fuzz: HTTP security parsers handle arbitrary inputs cleanly" {
    var prng = std.Random.DefaultPrng.init(0x5E5E_A11D_0001);
    const rand = prng.random();
    const cfg = StreamableHttpConfig{};

    const alpha = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789:/?&#%=,;.[ ]-_\t\r\n";
    var buf: [128]u8 = undefined;
    for (0..1000) |_| {
        const n = rand.intRangeAtMost(usize, 0, buf.len);
        for (buf[0..n]) |*c| {
            c.* = if (rand.intRangeAtMost(u8, 0, 7) == 0)
                rand.int(u8)
            else
                alpha[rand.intRangeLessThan(usize, 0, alpha.len)];
        }
        const s = buf[0..n];
        _ = hasQueryTokenParam(s);
        _ = stripQuery(s);
        _ = isJsonContentType(s);
        _ = acceptContains(s, "text/event-stream");
        _ = validateHost(&cfg, s, .@"HTTP/1.1");
        _ = validateHost(&cfg, s, .@"HTTP/1.0");
        _ = validateOrigin(&cfg, s);
        _ = parseLastEventId(s) catch {};
    }

    // Specific RFC 9110 Accept edge cases.
    try std.testing.expect(acceptContains("application/json, text/event-stream; q=0.5", "text/event-stream"));
    try std.testing.expect(!acceptContains("text/event-stream; q=0", "text/event-stream"));
    try std.testing.expect(!acceptContains("text/event-stream;q=0.000", "text/event-stream"));
    try std.testing.expect(!acceptContains("text/event-stream2", "text/event-stream"));
    try std.testing.expect(acceptContains("text/event-stream; q=0, text/event-stream; q=0.1", "text/event-stream"));

    // RFC 9110 acceptAllows wildcard & specificity cases.
    try std.testing.expect(acceptAllows(null, "application/json"));
    try std.testing.expect(acceptAllows("*/*", "application/json"));
    try std.testing.expect(acceptAllows("application/*", "application/json"));
    try std.testing.expect(!acceptAllows("text/plain", "application/json"));
    try std.testing.expect(!acceptAllows("application/json; q=0", "application/json"));
    try std.testing.expect(!acceptAllows("application/json; q=0, */*; q=1", "application/json"));
    try std.testing.expect(acceptAllows("application/json; q=0, */*; q=1", "text/event-stream"));
    try std.testing.expect(acceptAllows("text/event-stream", "text/event-stream"));
    try std.testing.expect(!acceptAllows("text/event-stream", "application/json"));
}

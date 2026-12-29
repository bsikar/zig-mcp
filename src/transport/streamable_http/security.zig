const std = @import("std");

pub const AuthResult = union(enum) {
    ok: []const u8,
    unauthorized: []const u8,
    forbidden: []const u8,
};

pub const AuthCallback = struct {
    userdata: ?*anyopaque = null,
    verify_fn: *const fn (
        userdata: ?*anyopaque,
        authorization_header: ?[]const u8,
    ) AuthResult,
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
    /// If true, forces SSE streaming on POST requests when client sends `Accept: text/event-stream`.
    prefer_sse_when_accepted: bool = false,
    /// Periodic SSE keepalive interval in milliseconds for detecting silent client disconnects (0 uses 15s).
    sse_keepalive_ms: u64 = 15_000,
    /// Idle session TTL in milliseconds; expired sessions are evicted automatically (0 disables TTL).
    session_ttl_ms: u64 = 30 * 60 * 1000,
    /// When true and `max_sessions` is full of non-expired sessions, evict the least-recently-used idle session.
    evict_lru_on_full: bool = false,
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

fn isDefaultAllowedOrigin(origin: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(origin, "null")) return false;
    const prefix = if (std.mem.startsWith(u8, origin, "http://"))
        origin["http://".len..]
    else if (std.mem.startsWith(u8, origin, "https://"))
        origin["https://".len..]
    else
        return false;
    // Reject any path/userinfo/whitespace inside Origin.
    if (std.mem.indexOfAny(u8, prefix, "/?#@ \t\r\n") != null) return false;
    return isDefaultAllowedHost(prefix);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn acceptContains(accept: ?[]const u8, needle: []const u8) bool {
    const a = accept orelse return false;
    return containsIgnoreCase(a, needle);
}

pub const HostValidation = enum { ok, missing, forbidden };

pub fn validateHost(config: *const StreamableHttpConfig, host_opt: ?[]const u8, version: std.http.Version) HostValidation {
    const host = host_opt orelse {
        return if (version == .@"HTTP/1.1") .missing else .ok;
    };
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
    var it = request.iterateHeaders();
    while (it.next()) |hdr| {
        if (std.ascii.eqlIgnoreCase(hdr.name, "host")) {
            if (h.host != null) h.duplicate_host = true else h.host = try arena.dupe(u8, hdr.value);
        } else if (std.ascii.eqlIgnoreCase(hdr.name, "origin")) {
            if (h.origin != null) h.duplicate_origin = true else h.origin = try arena.dupe(u8, hdr.value);
        } else if (std.ascii.eqlIgnoreCase(hdr.name, "sec-fetch-site")) {
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, hdr.value, " \t"), "cross-site")) {
                h.cross_site_fetch = true;
            }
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

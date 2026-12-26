const std = @import("std");
const jsonrpc = @import("../jsonrpc.zig");
const protocol = @import("../protocol.zig");
const router_mod = @import("../router.zig");
const server_mod = @import("../server.zig");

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

const SseEvent = struct {
    id: u64,
    data: []u8,
};

fn nowMs(io: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
}

pub const Session = struct {
    id: [64]u8,
    principal: []u8,
    protocol_version: []const u8 = protocol.PROTOCOL_VERSION,
    ref_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),
    lifecycle: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(server_mod.LifecycleState.uninitialized)),
    min_log_level: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(protocol.LogLevel.info)),
    last_active_ms: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    next_event_id: u64 = 1,
    events: std.ArrayList(SseEvent) = .empty,
    ring_capacity: usize,

    fn touch(self: *Session, io: std.Io) void {
        self.last_active_ms.store(nowMs(io), .release);
    }

    fn retain(self: *Session) void {
        _ = self.ref_count.fetchAdd(1, .acq_rel);
    }

    fn release(self: *Session, gpa: std.mem.Allocator) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            self.deinit(gpa);
        }
    }

    fn deinit(self: *Session, gpa: std.mem.Allocator) void {
        gpa.free(self.principal);
        for (self.events.items) |ev| gpa.free(ev.data);
        self.events.deinit(gpa);
        gpa.destroy(self);
    }

    pub fn pushEvent(self: *Session, gpa: std.mem.Allocator, io: std.Io, raw_json: []const u8) std.mem.Allocator.Error!u64 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const eid = self.next_event_id;
        self.next_event_id +|= 1;

        if (self.ring_capacity == 0) {
            self.cond.broadcast(io);
            return eid;
        }
        const copy = try gpa.dupe(u8, raw_json);
        errdefer gpa.free(copy);

        if (self.events.items.len >= self.ring_capacity) {
            const oldest = self.events.orderedRemove(0);
            gpa.free(oldest.data);
        }
        try self.events.append(gpa, .{ .id = eid, .data = copy });
        self.cond.broadcast(io);
        return eid;
    }

    fn close(self: *Session, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closed.store(true, .release);
        self.cond.broadcast(io);
    }
};

fn generateSessionId(io: std.Io) ![64]u8 {
    var entropy: [32]u8 = undefined;
    try io.randomSecure(&entropy);
    return std.fmt.bytesToHex(entropy, .lower);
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

fn hasQueryTokenParam(target: []const u8) bool {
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

fn stripQuery(target: []const u8) []const u8 {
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

fn isJsonContentType(ct: []const u8) bool {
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

pub fn writeSseEvent(writer: anytype, id: u64, data: []const u8) !void {
    try writer.print("id: {d}\n", .{id});
    var start: usize = 0;
    var i: usize = 0;
    while (i < data.len) : (i += 1) {
        const b = data[i];
        if (b == '\n' or b == '\r') {
            try writer.print("data: {s}\n", .{data[start..i]});
            if (b == '\r' and i + 1 < data.len and data[i + 1] == '\n') {
                i += 1;
            }
            start = i + 1;
        }
    }
    try writer.print("data: {s}\n\n", .{data[start..]});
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

fn acceptContains(accept: ?[]const u8, needle: []const u8) bool {
    const a = accept orelse return false;
    return containsIgnoreCase(a, needle);
}

const ExtractedHeaders = struct {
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

fn extractHeaders(arena: std.mem.Allocator, request: *const std.http.Server.Request) std.mem.Allocator.Error!ExtractedHeaders {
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

/// MCP `2025-11-25` Streamable HTTP transport serving `/mcp` (`POST`, `GET` SSE + `Last-Event-ID`, `DELETE`).
pub const StreamableHttpServer = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    mcp_server: *server_mod.Server,
    config: StreamableHttpConfig,

    net_server: ?std.Io.net.Server = null,
    bound_port: u16 = 0,
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    sessions_mutex: std.Io.Mutex = .init,
    sessions: std.ArrayList(*Session) = .empty,
    reaped_connections: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    active_connections: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    /// Validates configuration (including mandatory auth on non-loopback binds) without binding yet.
    pub fn init(
        gpa: std.mem.Allocator,
        io: std.Io,
        mcp_server: *server_mod.Server,
        config: StreamableHttpConfig,
    ) error{AuthRequiredForNonLoopback}!StreamableHttpServer {
        if (!isLoopbackAddress(config.listen_address) and config.auth_callback == null) {
            return error.AuthRequiredForNonLoopback;
        }
        return .{
            .gpa = gpa,
            .io = io,
            .mcp_server = mcp_server,
            .config = config,
        };
    }

    /// Binds and listens on `config.listen_address`.
    pub fn listen(self: *StreamableHttpServer) InitError!void {
        if (!isLoopbackAddress(self.config.listen_address) and self.config.auth_callback == null) {
            return error.AuthRequiredForNonLoopback;
        }
        const srv = try self.config.listen_address.listen(self.io, .{
            .reuse_address = true,
        });
        self.net_server = srv;
        self.bound_port = srv.socket.address.getPort();
    }

    pub fn boundPort(self: *const StreamableHttpServer) u16 {
        return self.bound_port;
    }

    pub fn stop(self: *StreamableHttpServer) void {
        if (self.stopping.swap(true, .acq_rel)) return;

        // Wake all active SSE sessions so listener threads exit cleanly.
        self.sessions_mutex.lockUncancelable(self.io);
        for (self.sessions.items) |s| {
            s.close(self.io);
        }
        self.sessions_mutex.unlock(self.io);

        // Cross-platform wake-up for a thread blocked inside `accept()`:
        // connect briefly to the bound loopback port so `accept()` returns immediately
        // on Linux, macOS, and Windows without closing a descriptor out from under it.
        if (self.bound_port != 0) {
            const wake_addr: std.Io.net.IpAddress = switch (self.config.listen_address) {
                .ip4 => |v4| if (std.mem.eql(u8, &v4.bytes, &.{ 0, 0, 0, 0 }))
                    .{ .ip4 = .loopback(self.bound_port) }
                else
                    .{ .ip4 = .{ .bytes = v4.bytes, .port = self.bound_port } },
                .ip6 => |v6| if (std.mem.allEqual(u8, &v6.bytes, 0))
                    .{ .ip6 = .loopback(self.bound_port) }
                else
                    .{ .ip6 = .{ .bytes = v6.bytes, .port = self.bound_port, .interface = v6.interface } },
            };
            if (wake_addr.connect(self.io, .{ .mode = .stream })) |wake_stream| {
                wake_stream.close(self.io);
            } else |_| {}
        }
    }

    pub fn deinit(self: *StreamableHttpServer) void {
        self.stop();
        if (self.net_server) |*ns| {
            ns.deinit(self.io);
            self.net_server = null;
        }
        var to_release: std.ArrayList(*Session) = .empty;
        self.sessions_mutex.lockUncancelable(self.io);
        to_release = self.sessions;
        self.sessions = .empty;
        self.sessions_mutex.unlock(self.io);

        for (to_release.items) |s| {
            self.mcp_server.removeSessionSubscriptions(&s.id);
            s.release(self.gpa);
        }
        to_release.deinit(self.gpa);
    }

    /// Pushes a server-initiated JSON-RPC notification to a specific session's SSE ring buffer
    /// and wakes any connected `GET /mcp` SSE stream.
    pub fn pushSessionEvent(self: *StreamableHttpServer, session_id: []const u8, raw_json: []const u8) !u64 {
        if (session_id.len != 64) return error.SessionNotFound;
        var candidate: [64]u8 = undefined;
        @memcpy(&candidate, session_id);

        self.sessions_mutex.lockUncancelable(self.io);
        defer self.sessions_mutex.unlock(self.io);
        for (self.sessions.items) |s| {
            if (std.crypto.timing_safe.eql([64]u8, s.id, candidate)) {
                return try s.pushEvent(self.gpa, self.io, raw_json);
            }
        }
        return error.SessionNotFound;
    }

    const ConnSlot = struct {
        thread: std.Thread,
        done: *std.atomic.Value(bool),
    };

    fn reapFinishedConnections(self: *StreamableHttpServer, conns: *std.ArrayList(ConnSlot)) void {
        var i: usize = 0;
        while (i < conns.items.len) {
            if (conns.items[i].done.load(.acquire)) {
                const slot = conns.swapRemove(i);
                slot.thread.join();
                self.gpa.destroy(slot.done);
                _ = self.reaped_connections.fetchAdd(1, .monotonic);
            } else {
                i += 1;
            }
        }
    }

    /// Accepts and handles connections until `stop()` is called, reclaiming finished
    /// connection threads on each loop iteration so long-running servers never leak OS threads.
    pub fn serve(self: *StreamableHttpServer) !void {
        var conns: std.ArrayList(ConnSlot) = .empty;
        defer {
            for (conns.items) |slot| {
                slot.thread.join();
                self.gpa.destroy(slot.done);
            }
            conns.deinit(self.gpa);
        }

        while (!self.stopping.load(.acquire)) {
            self.reapFinishedConnections(&conns);
            const ns = &(self.net_server orelse break);
            const stream = ns.accept(self.io) catch {
                if (self.stopping.load(.acquire)) break;
                continue;
            };
            self.reapFinishedConnections(&conns);
            if (self.stopping.load(.acquire)) {
                stream.close(self.io);
                break;
            }
            if (self.config.max_connections > 0 and conns.items.len >= self.config.max_connections) {
                stream.close(self.io);
                continue;
            }
            const done = self.gpa.create(std.atomic.Value(bool)) catch {
                stream.close(self.io);
                continue;
            };
            done.* = std.atomic.Value(bool).init(false);
            const t = std.Thread.spawn(.{}, handleConnectionThread, .{ self, stream, done }) catch {
                self.gpa.destroy(done);
                stream.close(self.io);
                continue;
            };
            conns.append(self.gpa, .{ .thread = t, .done = done }) catch {
                t.join();
                self.gpa.destroy(done);
                continue;
            };
        }
    }

    fn handleConnectionThread(self: *StreamableHttpServer, stream: std.Io.net.Stream, done: *std.atomic.Value(bool)) void {
        _ = self.active_connections.fetchAdd(1, .monotonic);
        defer _ = self.active_connections.fetchSub(1, .monotonic);
        defer done.store(true, .release);
        defer stream.close(self.io);

        var read_buf: [8192]u8 = undefined;
        var write_buf: [8192]u8 = undefined;
        var net_reader = stream.reader(self.io, &read_buf);
        var net_writer = stream.writer(self.io, &write_buf);

        var http_server = std.http.Server.init(&net_reader.interface, &net_writer.interface);
        while (!self.stopping.load(.acquire)) {
            var request = http_server.receiveHead() catch break;
            const keep_going = self.handleHttpRequest(&request) catch false;
            if (!keep_going) break;
        }
    }

    fn validateHost(self: *const StreamableHttpServer, host_opt: ?[]const u8, version: std.http.Version) enum { ok, missing, forbidden } {
        const host = host_opt orelse {
            return if (version == .@"HTTP/1.1") .missing else .ok;
        };
        if (self.config.allowed_hosts) |allowed| {
            for (allowed) |a| {
                if (std.ascii.eqlIgnoreCase(host, a)) return .ok;
            }
            return .forbidden;
        }
        return if (isDefaultAllowedHost(host)) .ok else .forbidden;
    }

    fn validateOrigin(self: *const StreamableHttpServer, origin_opt: ?[]const u8) bool {
        const origin = origin_opt orelse return true;
        if (std.ascii.eqlIgnoreCase(origin, "null")) return false;
        if (self.config.allowed_origins) |allowed| {
            for (allowed) |a| {
                if (std.ascii.eqlIgnoreCase(origin, a)) return true;
            }
            return false;
        }
        return isDefaultAllowedOrigin(origin);
    }

    fn findSessionLocked(self: *StreamableHttpServer, sid: []const u8) ?*Session {
        if (sid.len != 64) return null;
        var candidate: [64]u8 = undefined;
        @memcpy(&candidate, sid);
        for (self.sessions.items) |s| {
            if (std.crypto.timing_safe.eql([64]u8, s.id, candidate)) {
                return s;
            }
        }
        return null;
    }

    fn isSessionExpired(self: *const StreamableHttpServer, s: *const Session, now_ms: i64) bool {
        if (self.config.session_ttl_ms == 0) return false;
        const last = s.last_active_ms.load(.acquire);
        if (now_ms <= last) return false;
        const age: u64 = @intCast(now_ms - last);
        return age >= self.config.session_ttl_ms;
    }

    fn teardownSession(self: *StreamableHttpServer, s: *Session, reason: []const u8) void {
        self.mcp_server.cancelSession(&s.id, reason);
        self.mcp_server.removeSessionSubscriptions(&s.id);
        s.close(self.io);
        s.release(self.gpa);
    }

    fn findAndRetainSession(self: *StreamableHttpServer, sid: []const u8) ?*Session {
        if (sid.len != 64) return null;
        var candidate: [64]u8 = undefined;
        @memcpy(&candidate, sid);
        const now_ms = nowMs(self.io);

        var expired: ?*Session = null;
        defer if (expired) |old| self.teardownSession(old, "session expired");

        self.sessions_mutex.lockUncancelable(self.io);
        defer self.sessions_mutex.unlock(self.io);
        for (self.sessions.items, 0..) |s, i| {
            if (std.crypto.timing_safe.eql([64]u8, s.id, candidate)) {
                if (self.isSessionExpired(s, now_ms)) {
                    expired = self.sessions.swapRemove(i);
                    return null;
                }
                s.last_active_ms.store(now_ms, .release);
                s.retain();
                return s;
            }
        }
        return null;
    }

    fn createSession(
        self: *StreamableHttpServer,
        principal: []const u8,
        protocol_version: []const u8,
        initial_lifecycle: server_mod.LifecycleState,
    ) !*Session {
        const sid = try generateSessionId(self.io);
        const now_ms = nowMs(self.io);
        const s = try self.gpa.create(Session);
        errdefer self.gpa.destroy(s);
        const owned_principal = try self.gpa.dupe(u8, principal);
        errdefer self.gpa.free(owned_principal);

        s.* = .{
            .id = sid,
            .principal = owned_principal,
            .protocol_version = protocol_version,
            .ref_count = std.atomic.Value(u32).init(2),
            .lifecycle = std.atomic.Value(u8).init(@backingInt(initial_lifecycle)),
            .last_active_ms = std.atomic.Value(i64).init(now_ms),
            .ring_capacity = self.config.sse_ring_capacity,
        };

        var evicted: std.ArrayList(*Session) = .empty;
        defer {
            for (evicted.items) |old| self.teardownSession(old, "session evicted");
            evicted.deinit(self.gpa);
        }

        {
            self.sessions_mutex.lockUncancelable(self.io);
            defer self.sessions_mutex.unlock(self.io);

            // Reclaim any TTL-expired sessions before checking capacity.
            if (self.config.session_ttl_ms > 0) {
                var i: usize = 0;
                while (i < self.sessions.items.len) {
                    if (self.isSessionExpired(self.sessions.items[i], now_ms)) {
                        const old = self.sessions.swapRemove(i);
                        evicted.append(self.gpa, old) catch {
                            self.sessions.append(self.gpa, old) catch {};
                            break;
                        };
                    } else {
                        i += 1;
                    }
                }
            }

            if (self.config.max_sessions > 0 and self.sessions.items.len >= self.config.max_sessions) {
                if (self.config.evict_lru_on_full) {
                    var lru_idx: ?usize = null;
                    var oldest_ms: i64 = std.math.maxInt(i64);
                    for (self.sessions.items, 0..) |existing, i| {
                        // Only evict idle sessions not currently referenced by an active request or SSE stream.
                        if (existing.ref_count.load(.acquire) == 1) {
                            const ts = existing.last_active_ms.load(.acquire);
                            if (ts < oldest_ms) {
                                oldest_ms = ts;
                                lru_idx = i;
                            }
                        }
                    }
                    if (lru_idx) |idx| {
                        const old = self.sessions.swapRemove(idx);
                        evicted.append(self.gpa, old) catch {
                            self.sessions.append(self.gpa, old) catch {};
                            return error.MaxSessionsReached;
                        };
                    } else {
                        return error.MaxSessionsReached;
                    }
                } else {
                    return error.MaxSessionsReached;
                }
            }

            try self.sessions.append(self.gpa, s);
        }
        return s;
    }

    fn removeSession(self: *StreamableHttpServer, sid: []const u8, principal: []const u8) enum { deleted, not_found, forbidden } {
        if (sid.len != 64) return .not_found;
        var candidate: [64]u8 = undefined;
        @memcpy(&candidate, sid);

        self.sessions_mutex.lockUncancelable(self.io);
        var removed: ?*Session = null;
        var i: usize = 0;
        while (i < self.sessions.items.len) : (i += 1) {
            const s = self.sessions.items[i];
            if (std.crypto.timing_safe.eql([64]u8, s.id, candidate)) {
                if (!std.mem.eql(u8, s.principal, principal)) {
                    self.sessions_mutex.unlock(self.io);
                    return .forbidden;
                }
                removed = self.sessions.swapRemove(i);
                break;
            }
        }
        self.sessions_mutex.unlock(self.io);

        if (removed) |s| {
            self.teardownSession(s, "session deleted");
            return .deleted;
        }
        return .not_found;
    }

    fn sendSimple(request: *std.http.Server.Request, status: std.http.Status, body: []const u8) !bool {
        try request.respond(body, .{
            .status = status,
            .keep_alive = false,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "application/json" },
            },
        });
        return false;
    }

    /// Handles a single parsed HTTP request (usable standalone or embedded in a multiplexed host).
    /// Returns true if the HTTP connection may be kept alive for another request.
    pub fn handleHttpRequest(self: *StreamableHttpServer, request: *std.http.Server.Request) !bool {
        var req_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer req_arena.deinit();
        const arena = req_arena.allocator();

        const hdrs = try extractHeaders(arena, request);

        // 1. Reject `?token=` query strings immediately.
        if (hasQueryTokenParam(hdrs.target)) {
            return try sendSimple(request, .bad_request, "{\"error\":\"token query parameter forbidden; use Authorization header\"}");
        }

        // 2. Endpoint path check.
        const path = stripQuery(hdrs.target);
        if (!std.mem.eql(u8, path, self.config.endpoint_path)) {
            return try sendSimple(request, .not_found, "{\"error\":\"not found\"}");
        }

        // 3. Strict Host validation (DNS-rebinding defense & RFC 9112 duplicate Host rejection).
        if (hdrs.duplicate_host) {
            return try sendSimple(request, .bad_request, "{\"error\":\"duplicate Host header\"}");
        }
        if (hdrs.duplicate_origin) {
            return try sendSimple(request, .forbidden, "{\"error\":\"duplicate Origin header\"}");
        }
        switch (self.validateHost(hdrs.host, hdrs.version)) {
            .ok => {},
            .missing => return try sendSimple(request, .bad_request, "{\"error\":\"missing Host header\"}"),
            .forbidden => return try sendSimple(request, .misdirected_request, "{\"error\":\"invalid Host header\"}"),
        }

        // 4. Strict Origin validation (always rejects Origin: null).
        if (!self.validateOrigin(hdrs.origin)) {
            return try sendSimple(request, .forbidden, "{\"error\":\"invalid Origin header\"}");
        }

        if (hdrs.duplicate_authorization or hdrs.duplicate_session_id or
            hdrs.duplicate_protocol_version or hdrs.duplicate_last_event_id)
        {
            return try sendSimple(request, .bad_request, "{\"error\":\"duplicate security or session header\"}");
        }

        // 5. Reject cross-site browser requests (any Sec-Fetch-Site: cross-site header).
        if (hdrs.cross_site_fetch) {
            return try sendSimple(request, .forbidden, "{\"error\":\"cross-site request rejected\"}");
        }

        // 6. MCP-Protocol-Version header check if present.
        if (hdrs.protocol_version) |pv| {
            if (!protocol.isSupportedProtocolVersion(pv)) {
                return try sendSimple(request, .bad_request, "{\"error\":\"unsupported MCP-Protocol-Version\"}");
            }
        }

        // 7. Authentication callback.
        const principal: []const u8 = if (self.config.auth_callback) |cb| switch (cb.verify_fn(cb.userdata, hdrs.authorization)) {
            .ok => |p| p,
            .unauthorized => |msg| {
                const body = try jsonrpc.stringifyAlloc(arena, .{ .@"error" = msg });
                return try sendSimple(request, .unauthorized, body);
            },
            .forbidden => |msg| {
                const body = try jsonrpc.stringifyAlloc(arena, .{ .@"error" = msg });
                return try sendSimple(request, .forbidden, body);
            },
        } else "loopback";

        return switch (hdrs.method) {
            .POST => try self.handlePost(arena, request, hdrs, principal),
            .GET => try self.handleGetSse(request, hdrs, principal),
            .DELETE => try self.handleDelete(request, hdrs, principal),
            else => try sendSimple(request, .method_not_allowed, "{\"error\":\"method not allowed\"}"),
        };
    }

    const PostSseSink = struct {
        bw: *std.http.BodyWriter,
        next_event_id: u64 = 1,

        fn send(ctx: *anyopaque, raw_json: []const u8) anyerror!void {
            const self: *PostSseSink = @ptrCast(@alignCast(ctx));
            const eid = self.next_event_id;
            self.next_event_id +|= 1;
            try writeSseEvent(&self.bw.writer, eid, raw_json);
            try self.bw.writer.flush();
            try self.bw.flush();
        }
    };

    fn handlePost(
        self: *StreamableHttpServer,
        arena: std.mem.Allocator,
        request: *std.http.Server.Request,
        hdrs: ExtractedHeaders,
        principal: []const u8,
    ) !bool {
        if (hdrs.content_type) |ct| {
            if (!isJsonContentType(ct)) {
                return try sendSimple(request, .unsupported_media_type, "{\"error\":\"expected application/json\"}");
            }
        }

        var body_read_buf: [4096]u8 = undefined;
        const body_reader = request.readerExpectContinue(&body_read_buf) catch {
            return try sendSimple(request, .bad_request, "{\"error\":\"expectation failed\"}");
        };

        const body = jsonrpc.readBodyBounded(body_reader, arena, self.config.max_body_bytes) catch |err| switch (err) {
            error.PayloadTooLarge => return try sendSimple(request, .payload_too_large, "{\"error\":\"payload too large\"}"),
            else => return try sendSimple(request, .bad_request, "{\"error\":\"failed to read request body\"}"),
        };

        if (body.len > 0 and hdrs.content_type == null) {
            return try sendSimple(request, .unsupported_media_type, "{\"error\":\"missing Content-Type: application/json\"}");
        }

        const parsed_msg = jsonrpc.parseMessageBounded(arena, body, self.mcp_server.config.parse_limits) catch |err| {
            const code: i32 = switch (err) {
                error.PayloadTooLarge => jsonrpc.ErrorCode.PAYLOAD_TOO_LARGE,
                error.InvalidJson => jsonrpc.ErrorCode.PARSE_ERROR,
                else => jsonrpc.ErrorCode.INVALID_REQUEST,
            };
            const err_body = try jsonrpc.formatErrorResponseAlloc(arena, null, code, @errorName(err), null);
            return try sendSimple(request, .bad_request, err_body);
        };

        const is_initialize = switch (parsed_msg) {
            .request => |r| std.mem.eql(u8, r.method, "initialize"),
            else => false,
        };

        if (is_initialize) {
            var temp_lifecycle = std.atomic.Value(u8).init(@backingInt(server_mod.LifecycleState.uninitialized));
            var negotiated_version: []const u8 = protocol.PROTOCOL_VERSION;
            const maybe_resp = try self.mcp_server.handleMessage(body, .{
                .principal = principal,
                .lifecycle_override = &temp_lifecycle,
                .negotiated_protocol_version = &negotiated_version,
            });
            const resp = maybe_resp orelse {
                return try sendSimple(request, .bad_request, "{\"error\":\"initialize produced no response\"}");
            };
            defer self.gpa.free(resp);

            // Only register a session if initialize succeeded.
            if (temp_lifecycle.load(.acquire) != @backingInt(server_mod.LifecycleState.initializing)) {
                try request.respond(resp, .{
                    .status = .ok,
                    .keep_alive = false,
                    .extra_headers = &.{
                        .{ .name = "content-type", .value = "application/json" },
                    },
                });
                return false;
            }

            const session = self.createSession(principal, negotiated_version, .initializing) catch |err| switch (err) {
                error.MaxSessionsReached => return try sendSimple(request, .service_unavailable, "{\"error\":\"maximum sessions reached\"}"),
                else => return err,
            };
            defer session.release(self.gpa);

            const sid_slice: []const u8 = &session.id;
            const wants_sse = acceptContains(hdrs.accept, "text/event-stream") and self.config.prefer_sse_when_accepted;
            if (wants_sse) {
                var stream_buf: [4096]u8 = undefined;
                var bw = try request.respondStreaming(&stream_buf, .{
                    .respond_options = .{
                        .status = .ok,
                        .keep_alive = false,
                        .extra_headers = &.{
                            .{ .name = "content-type", .value = "text/event-stream" },
                            .{ .name = "cache-control", .value = "no-cache" },
                            .{ .name = "x-accel-buffering", .value = "no" },
                            .{ .name = "mcp-session-id", .value = sid_slice },
                            .{ .name = "mcp-protocol-version", .value = session.protocol_version },
                        },
                    },
                });
                try writeSseEvent(&bw.writer, 1, resp);
                try bw.writer.flush();
                try bw.end();
                return false;
            }

            try request.respond(resp, .{
                .status = .ok,
                .keep_alive = false,
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "application/json" },
                    .{ .name = "mcp-session-id", .value = sid_slice },
                    .{ .name = "mcp-protocol-version", .value = session.protocol_version },
                },
            });
            return false;
        }

        const sid_hdr = hdrs.session_id orelse {
            return try sendSimple(request, .bad_request, "{\"error\":\"missing Mcp-Session-Id header\"}");
        };
        const session = self.findAndRetainSession(sid_hdr) orelse {
            return try sendSimple(request, .not_found, "{\"error\":\"unknown Mcp-Session-Id\"}");
        };
        defer session.release(self.gpa);
        if (!std.mem.eql(u8, session.principal, principal)) {
            return try sendSimple(request, .forbidden, "{\"error\":\"session bound to a different principal\"}");
        }

        const sid_slice: []const u8 = &session.id;

        switch (parsed_msg) {
            .notification, .response => {
                _ = try self.mcp_server.handleMessage(body, .{
                    .principal = principal,
                    .session_id = sid_slice,
                    .lifecycle_override = &session.lifecycle,
                    .min_log_level_override = &session.min_log_level,
                });
                try request.respond("", .{
                    .status = .accepted,
                    .keep_alive = false,
                    .extra_headers = &.{
                        .{ .name = "mcp-session-id", .value = sid_slice },
                        .{ .name = "mcp-protocol-version", .value = session.protocol_version },
                    },
                });
                return false;
            },
            .request => |req_msg| {
                const wants_sse = acceptContains(hdrs.accept, "text/event-stream") and
                    (protocol.extractProgressToken(req_msg.params) != null or self.config.prefer_sse_when_accepted);

                if (wants_sse) {
                    var stream_buf: [4096]u8 = undefined;
                    var bw = try request.respondStreaming(&stream_buf, .{
                        .respond_options = .{
                            .status = .ok,
                            .keep_alive = false,
                            .extra_headers = &.{
                                .{ .name = "content-type", .value = "text/event-stream" },
                                .{ .name = "cache-control", .value = "no-cache" },
                                .{ .name = "x-accel-buffering", .value = "no" },
                                .{ .name = "mcp-session-id", .value = sid_slice },
                                .{ .name = "mcp-protocol-version", .value = session.protocol_version },
                            },
                        },
                    });

                    var sse_sink = PostSseSink{ .bw = &bw };

                    const maybe_resp = try self.mcp_server.handleMessage(body, .{
                        .principal = principal,
                        .session_id = sid_slice,
                        .sink = .{ .ctx = &sse_sink, .send_fn = PostSseSink.send },
                        .lifecycle_override = &session.lifecycle,
                        .min_log_level_override = &session.min_log_level,
                    });
                    if (maybe_resp) |resp| {
                        defer self.gpa.free(resp);
                        const eid = sse_sink.next_event_id;
                        sse_sink.next_event_id +|= 1;
                        try writeSseEvent(&bw.writer, eid, resp);
                        try bw.writer.flush();
                    }
                    try bw.end();
                    return false;
                }

                const maybe_resp = try self.mcp_server.handleMessage(body, .{
                    .principal = principal,
                    .session_id = sid_slice,
                    .lifecycle_override = &session.lifecycle,
                    .min_log_level_override = &session.min_log_level,
                });
                if (maybe_resp) |resp| {
                    defer self.gpa.free(resp);
                    try request.respond(resp, .{
                        .status = .ok,
                        .keep_alive = false,
                        .extra_headers = &.{
                            .{ .name = "content-type", .value = "application/json" },
                            .{ .name = "mcp-session-id", .value = sid_slice },
                            .{ .name = "mcp-protocol-version", .value = session.protocol_version },
                        },
                    });
                } else {
                    try request.respond("", .{
                        .status = .accepted,
                        .keep_alive = false,
                        .extra_headers = &.{
                            .{ .name = "mcp-session-id", .value = sid_slice },
                            .{ .name = "mcp-protocol-version", .value = session.protocol_version },
                        },
                    });
                }
                return false;
            },
        }
    }

    fn handleGetSse(
        self: *StreamableHttpServer,
        request: *std.http.Server.Request,
        hdrs: ExtractedHeaders,
        principal: []const u8,
    ) !bool {
        if (!acceptContains(hdrs.accept, "text/event-stream")) {
            return try sendSimple(request, .not_acceptable, "{\"error\":\"GET /mcp requires Accept: text/event-stream\"}");
        }

        const sid_hdr = hdrs.session_id orelse {
            return try sendSimple(request, .bad_request, "{\"error\":\"missing Mcp-Session-Id header\"}");
        };

        const sess = self.findAndRetainSession(sid_hdr) orelse {
            return try sendSimple(request, .not_found, "{\"error\":\"unknown Mcp-Session-Id\"}");
        };
        defer sess.release(self.gpa);
        if (!std.mem.eql(u8, sess.principal, principal)) {
            return try sendSimple(request, .forbidden, "{\"error\":\"session bound to a different principal\"}");
        }

        var last_seen: u64 = 0;
        if (hdrs.last_event_id) |lei| {
            const trimmed = std.mem.trim(u8, lei, " \t");
            if (trimmed.len == 0) {
                return try sendSimple(request, .bad_request, "{\"error\":\"invalid Last-Event-ID header\"}");
            }
            for (trimmed) |c| {
                if (!std.ascii.isDigit(c)) {
                    return try sendSimple(request, .bad_request, "{\"error\":\"invalid Last-Event-ID header\"}");
                }
            }
            last_seen = std.fmt.parseInt(u64, trimmed, 10) catch {
                return try sendSimple(request, .bad_request, "{\"error\":\"invalid Last-Event-ID header\"}");
            };
        }

        const sid_slice: []const u8 = &sess.id;
        var stream_buf: [4096]u8 = undefined;
        var bw = try request.respondStreaming(&stream_buf, .{
            .respond_options = .{
                .status = .ok,
                .keep_alive = false,
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "text/event-stream" },
                    .{ .name = "cache-control", .value = "no-cache" },
                    .{ .name = "x-accel-buffering", .value = "no" },
                    .{ .name = "mcp-session-id", .value = sid_slice },
                    .{ .name = "mcp-protocol-version", .value = sess.protocol_version },
                },
            },
        });
        // Flush response headers immediately so client sees SSE stream open.
        try bw.flush();

        const keepalive_ms: i64 = @intCast(if (self.config.sse_keepalive_ms > 0) self.config.sse_keepalive_ms else 15_000);

        while (!self.stopping.load(.acquire) and !sess.closed.load(.acquire)) {
            var pending: std.ArrayList(SseEvent) = .empty;
            defer {
                for (pending.items) |ev| self.gpa.free(ev.data);
                pending.deinit(self.gpa);
            }

            sess.mutex.lockUncancelable(self.io);
            for (sess.events.items) |ev| {
                if (ev.id > last_seen) {
                    const copy = self.gpa.dupe(u8, ev.data) catch break;
                    pending.append(self.gpa, .{ .id = ev.id, .data = copy }) catch {
                        self.gpa.free(copy);
                        break;
                    };
                    last_seen = ev.id;
                }
            }
            if (pending.items.len == 0 and !sess.closed.load(.acquire) and !self.stopping.load(.acquire)) {
                const timed_out = if (sess.cond.waitTimeout(self.io, &sess.mutex, .{
                    .duration = .{ .raw = .fromMilliseconds(keepalive_ms), .clock = .awake },
                })) |_| false else |err| switch (err) {
                    error.Timeout => true,
                    error.Canceled => {
                        sess.mutex.unlock(self.io);
                        return false;
                    },
                };
                sess.mutex.unlock(self.io);
                if (timed_out and !sess.closed.load(.acquire) and !self.stopping.load(.acquire)) {
                    bw.writer.writeAll(": keepalive\n\n") catch return false;
                    bw.writer.flush() catch return false;
                    bw.flush() catch return false;
                    sess.touch(self.io);
                }
                continue;
            }
            sess.mutex.unlock(self.io);

            for (pending.items) |ev| {
                writeSseEvent(&bw.writer, ev.id, ev.data) catch return false;
            }
            bw.writer.flush() catch return false;
            bw.flush() catch return false;
            sess.touch(self.io);
        }

        bw.end() catch {};
        return false;
    }

    fn handleDelete(
        self: *StreamableHttpServer,
        request: *std.http.Server.Request,
        hdrs: ExtractedHeaders,
        principal: []const u8,
    ) !bool {
        const sid_hdr = hdrs.session_id orelse {
            return try sendSimple(request, .bad_request, "{\"error\":\"missing Mcp-Session-Id header\"}");
        };
        return switch (self.removeSession(sid_hdr, principal)) {
            .deleted => blk: {
                try request.respond("", .{
                    .status = .no_content,
                    .keep_alive = false,
                });
                break :blk false;
            },
            .not_found => try sendSimple(request, .not_found, "{\"error\":\"unknown Mcp-Session-Id\"}"),
            .forbidden => try sendSimple(request, .forbidden, "{\"error\":\"session bound to a different principal\"}"),
        };
    }
};

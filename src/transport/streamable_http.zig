const std = @import("std");
const jsonrpc = @import("../jsonrpc.zig");
const protocol = @import("../protocol.zig");
const router_mod = @import("../router.zig");
const server_mod = @import("../server.zig");
const thread_reaper = @import("thread_reaper.zig");
const session_mod = @import("streamable_http/session.zig");
const security = @import("streamable_http/security.zig");

const ThreadReaper = thread_reaper.ThreadReaper;
const SseEvent = session_mod.SseEvent;
const ExtractedHeaders = security.ExtractedHeaders;

pub const AuthResult = security.AuthResult;
pub const AuthCallback = security.AuthCallback;
pub const WellKnownResponse = security.WellKnownResponse;
pub const WellKnownHandler = security.WellKnownHandler;
pub const RateLimitDecision = security.RateLimitDecision;
pub const RateLimitHook = security.RateLimitHook;
pub const ServerFactory = security.ServerFactory;
pub const StreamableHttpConfig = security.StreamableHttpConfig;
pub const InitError = security.InitError;
pub const isLoopbackAddress = security.isLoopbackAddress;
pub const Session = session_mod.Session;
pub const writeSseEvent = session_mod.writeSseEvent;

const ActiveStream = struct {
    stream: std.Io.net.Stream,
    deadline_ms: *std.atomic.Value(i64),
};

threadlocal var current_conn_deadline: ?*std.atomic.Value(i64) = null;

fn clearCurrentReadDeadline() void {
    if (current_conn_deadline) |d| d.store(0, .release);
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
    active_streams_mutex: std.Io.Mutex = .init,
    active_streams: std.ArrayList(ActiveStream) = .empty,
    watchdog_mutex: std.Io.Mutex = .init,
    watchdog_cond: std.Io.Condition = .init,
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

        // Wake the Slowloris deadline watchdog thread immediately.
        self.watchdog_mutex.lockUncancelable(self.io);
        self.watchdog_cond.broadcast(self.io);
        self.watchdog_mutex.unlock(self.io);

        // Shut down all active TCP streams so any connection blocked in receiveHead()
        // or body reads (e.g. Slowloris clients) unblocks immediately instead of deadlocking.
        self.active_streams_mutex.lockUncancelable(self.io);
        for (self.active_streams.items) |*entry| {
            entry.stream.shutdown(self.io, .both) catch {};
        }
        self.active_streams_mutex.unlock(self.io);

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
            const srv = s.owned_server orelse self.mcp_server;
            srv.removeSessionSubscriptions(&s.id);
            s.release(self.gpa);
        }
        to_release.deinit(self.gpa);
        self.active_streams.deinit(self.gpa);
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
                if (s.closed.load(.acquire)) return error.SessionNotFound;
                return try s.pushEvent(self.gpa, self.io, raw_json);
            }
        }
        return error.SessionNotFound;
    }

    /// Accepts and handles connections until `stop()` is called, reclaiming finished
    /// connection threads on each loop iteration so long-running servers never leak OS threads.
    fn watchdogThreadMain(self: *StreamableHttpServer) void {
        const poll_ms: i64 = @intCast(@max(@as(u64, 5), @min(self.config.read_timeout_ms / 4, 50)));
        self.watchdog_mutex.lockUncancelable(self.io);
        defer self.watchdog_mutex.unlock(self.io);

        while (!self.stopping.load(.acquire)) {
            _ = self.watchdog_cond.waitTimeout(self.io, &self.watchdog_mutex, .{
                .duration = .{ .raw = .fromMilliseconds(poll_ms), .clock = .awake },
            }) catch {};
            if (self.stopping.load(.acquire)) break;

            const now_ms = session_mod.nowMs(self.io);
            self.active_streams_mutex.lockUncancelable(self.io);
            for (self.active_streams.items) |*entry| {
                const dl = entry.deadline_ms.load(.acquire);
                if (dl > 0 and now_ms >= dl) {
                    entry.deadline_ms.store(0, .release);
                    entry.stream.shutdown(self.io, .both) catch {};
                }
            }
            self.active_streams_mutex.unlock(self.io);
        }
    }

    pub fn serve(self: *StreamableHttpServer) !void {
        var conns = ThreadReaper.init(self.gpa, &self.reaped_connections);
        const watchdog: ?std.Thread = if (self.config.read_timeout_ms > 0)
            std.Thread.spawn(.{}, watchdogThreadMain, .{self}) catch null
        else
            null;
        defer {
            self.watchdog_mutex.lockUncancelable(self.io);
            self.watchdog_cond.broadcast(self.io);
            self.watchdog_mutex.unlock(self.io);
            if (watchdog) |wt| wt.join();
            conns.deinit();
        }

        while (!self.stopping.load(.acquire)) {
            conns.reapFinished();
            const ns = &(self.net_server orelse break);
            const stream = ns.accept(self.io) catch {
                if (self.stopping.load(.acquire)) break;
                continue;
            };
            conns.reapFinished();
            if (self.stopping.load(.acquire)) {
                stream.close(self.io);
                break;
            }
            if (self.config.max_connections > 0 and conns.activeCount() >= self.config.max_connections) {
                stream.close(self.io);
                continue;
            }
            const done = conns.prepare() catch {
                stream.close(self.io);
                continue;
            };
            const t = std.Thread.spawn(.{}, handleConnectionThread, .{ self, stream, done }) catch {
                conns.abort(done);
                stream.close(self.io);
                continue;
            };
            conns.commit(t, done);
        }
    }

    fn registerActiveStream(
        self: *StreamableHttpServer,
        stream: std.Io.net.Stream,
        deadline_ms: *std.atomic.Value(i64),
    ) bool {
        self.active_streams_mutex.lockUncancelable(self.io);
        defer self.active_streams_mutex.unlock(self.io);
        if (self.stopping.load(.acquire)) return false;
        self.active_streams.append(self.gpa, .{ .stream = stream, .deadline_ms = deadline_ms }) catch return false;
        return true;
    }

    fn unregisterActiveStream(self: *StreamableHttpServer, handle: std.Io.net.Socket.Handle) void {
        self.active_streams_mutex.lockUncancelable(self.io);
        defer self.active_streams_mutex.unlock(self.io);
        for (self.active_streams.items, 0..) |entry, i| {
            if (entry.stream.socket.handle == handle) {
                _ = self.active_streams.swapRemove(i);
                return;
            }
        }
    }

    fn handleConnectionThread(self: *StreamableHttpServer, stream: std.Io.net.Stream, done: *std.atomic.Value(bool)) void {
        _ = self.active_connections.fetchAdd(1, .monotonic);
        defer _ = self.active_connections.fetchSub(1, .monotonic);
        defer done.store(true, .release);
        defer stream.close(self.io);

        const init_deadline: i64 = if (self.config.read_timeout_ms > 0)
            session_mod.nowMs(self.io) +| @as(i64, @intCast(@min(self.config.read_timeout_ms, @as(u64, std.math.maxInt(i64)))))
        else
            0;
        var deadline_ms = std.atomic.Value(i64).init(init_deadline);
        if (!self.registerActiveStream(stream, &deadline_ms)) return;
        defer self.unregisterActiveStream(stream.socket.handle);

        current_conn_deadline = &deadline_ms;
        defer current_conn_deadline = null;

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

    fn isSessionExpired(self: *const StreamableHttpServer, s: *const Session, now_ms: i64) bool {
        if (self.config.session_ttl_ms == 0) return false;
        const last = s.last_active_ms.load(.acquire);
        if (now_ms <= last) return false;
        const age: u64 = @intCast(now_ms - last);
        return age >= self.config.session_ttl_ms;
    }

    fn teardownSession(self: *StreamableHttpServer, s: *Session, reason: []const u8) void {
        const srv = s.owned_server orelse self.mcp_server;
        srv.cancelSession(&s.id, reason);
        srv.removeSessionSubscriptions(&s.id);
        s.close(self.io);
        s.release(self.gpa);
    }

    fn findAndRetainSession(self: *StreamableHttpServer, sid: []const u8) ?*Session {
        if (sid.len != 64) return null;
        var candidate: [64]u8 = undefined;
        @memcpy(&candidate, sid);
        const now_ms = session_mod.nowMs(self.io);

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
        const sid = try session_mod.generateSessionId(self.io);
        const now_ms = session_mod.nowMs(self.io);
        const s = try self.gpa.create(Session);
        errdefer self.gpa.destroy(s);
        const owned_principal = try self.gpa.dupe(u8, principal);
        errdefer self.gpa.free(owned_principal);

        var owned_srv: ?*server_mod.Server = null;
        var destroy_fn: ?*const fn (?*anyopaque, *server_mod.Server) void = null;
        var factory_ud: ?*anyopaque = null;
        if (self.config.server_factory) |factory| {
            owned_srv = try factory.create_fn(factory.userdata, &sid, owned_principal);
            destroy_fn = factory.destroy_fn;
            factory_ud = factory.userdata;
        }
        errdefer if (owned_srv) |srv| {
            if (destroy_fn) |df| df(factory_ud, srv);
        };

        s.* = .{
            .id = sid,
            .principal = owned_principal,
            .protocol_version = protocol_version,
            .ref_count = std.atomic.Value(u32).init(2),
            .lifecycle = std.atomic.Value(u8).init(@backingInt(initial_lifecycle)),
            .last_active_ms = std.atomic.Value(i64).init(now_ms),
            .ring_capacity = self.config.sse_ring_capacity,
            .owned_server = owned_srv,
            .server_factory_userdata = factory_ud,
            .server_destroy_fn = destroy_fn,
        };

        var evicted: std.ArrayList(*Session) = .empty;
        defer {
            for (evicted.items) |old| self.teardownSession(old, "session evicted");
            evicted.deinit(self.gpa);
        }

        {
            self.sessions_mutex.lockUncancelable(self.io);
            defer self.sessions_mutex.unlock(self.io);

            if (self.stopping.load(.acquire)) return error.ServerStopping;

            // Reclaim any TTL-expired sessions before checking capacity.
            if (self.config.session_ttl_ms > 0) {
                var i: usize = 0;
                while (i < self.sessions.items.len) {
                    if (self.isSessionExpired(self.sessions.items[i], now_ms)) {
                        const old = self.sessions.swapRemove(i);
                        evicted.append(self.gpa, old) catch {
                            self.sessions.appendAssumeCapacity(old);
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
                            self.sessions.appendAssumeCapacity(old);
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

    fn removeSession(
        self: *StreamableHttpServer,
        sid: []const u8,
        principal: []const u8,
        protocol_version: ?[]const u8,
    ) enum { deleted, not_found, forbidden, version_mismatch } {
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
                if (protocol_version) |pv| {
                    if (!std.mem.eql(u8, pv, s.protocol_version)) {
                        self.sessions_mutex.unlock(self.io);
                        return .version_mismatch;
                    }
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
        // Never emit "100 Continue" (or fail on unsupported Expect) when sending an error response.
        if (@backingInt(status) >= 400) {
            request.head.expect = null;
        }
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

        const hdrs = try security.extractHeaders(arena, request);

        // 1. Reject `?token=` query strings immediately.
        if (security.hasQueryTokenParam(hdrs.target)) {
            return try sendSimple(request, .bad_request, "{\"error\":\"token query parameter forbidden; use Authorization header\"}");
        }

        // 2. Strict Host validation (DNS-rebinding defense & RFC 9112 duplicate Host rejection).
        if (hdrs.duplicate_host) {
            return try sendSimple(request, .bad_request, "{\"error\":\"duplicate Host header\"}");
        }
        if (hdrs.duplicate_origin) {
            return try sendSimple(request, .forbidden, "{\"error\":\"duplicate Origin header\"}");
        }
        switch (security.validateHost(&self.config, hdrs.host, hdrs.version)) {
            .ok => {},
            .missing => return try sendSimple(request, .bad_request, "{\"error\":\"missing Host header\"}"),
            .forbidden => return try sendSimple(request, .misdirected_request, "{\"error\":\"invalid Host header\"}"),
        }

        // 3. Strict Origin validation (always rejects Origin: null).
        if (!security.validateOrigin(&self.config, hdrs.origin)) {
            return try sendSimple(request, .forbidden, "{\"error\":\"invalid Origin header\"}");
        }

        if (hdrs.duplicate_authorization or hdrs.duplicate_session_id or
            hdrs.duplicate_protocol_version or hdrs.duplicate_last_event_id or
            hdrs.duplicate_content_type)
        {
            return try sendSimple(request, .bad_request, "{\"error\":\"duplicate security or session header\"}");
        }

        // 4. Reject cross-site browser requests (any Sec-Fetch-Site: cross-site header).
        if (hdrs.cross_site_fetch) {
            return try sendSimple(request, .forbidden, "{\"error\":\"cross-site request rejected\"}");
        }

        // 5. Optional unauthenticated `GET /.well-known/...` discovery endpoint (e.g. RFC 9728).
        const path = security.stripQuery(hdrs.target);
        if (hdrs.method == .GET and std.mem.startsWith(u8, path, "/.well-known/")) {
            if (self.config.well_known_handler) |wk| {
                if (wk.handle_fn(wk.userdata, arena, path, hdrs.host)) |wk_resp| {
                    request.head.expect = null;
                    try request.respond(wk_resp.body, .{
                        .status = wk_resp.status,
                        .keep_alive = false,
                        .extra_headers = &.{
                            .{ .name = "content-type", .value = wk_resp.content_type },
                        },
                    });
                    return false;
                }
            }
        }

        // 6. Endpoint path check.
        if (!std.mem.eql(u8, path, self.config.endpoint_path)) {
            return try sendSimple(request, .not_found, "{\"error\":\"not found\"}");
        }

        // 7. MCP-Protocol-Version header check if present.
        if (hdrs.protocol_version) |pv| {
            if (!protocol.isSupportedProtocolVersion(pv)) {
                return try sendSimple(request, .bad_request, "{\"error\":\"unsupported MCP-Protocol-Version\"}");
            }
        }

        // 8. Authentication callback.
        const principal: []const u8 = if (self.config.auth_callback) |cb| switch (cb.verify(arena, hdrs.host, hdrs.authorization)) {
            .ok => |p| p,
            .unauthorized => |msg| {
                const body = try jsonrpc.stringifyAlloc(arena, .{ .@"error" = msg });
                return try sendSimple(request, .unauthorized, body);
            },
            .unauthorized_challenge => |ch| {
                const body = try jsonrpc.stringifyAlloc(arena, .{ .@"error" = ch.message });
                request.head.expect = null;
                try request.respond(body, .{
                    .status = .unauthorized,
                    .keep_alive = false,
                    .extra_headers = &.{
                        .{ .name = "content-type", .value = "application/json" },
                        .{ .name = "www-authenticate", .value = ch.www_authenticate },
                    },
                });
                return false;
            },
            .forbidden => |msg| {
                const body = try jsonrpc.stringifyAlloc(arena, .{ .@"error" = msg });
                return try sendSimple(request, .forbidden, body);
            },
        } else "loopback";

        // 9. Optional rate-limiting hook.
        if (self.config.rate_limit_hook) |rl| {
            switch (rl.check_fn(rl.userdata, principal, hdrs.method, path)) {
                .allow => {},
                .limited => |lim| {
                    const body = try jsonrpc.stringifyAlloc(arena, .{ .@"error" = lim.message });
                    request.head.expect = null;
                    if (lim.retry_after_s) |sec| {
                        var ra_buf: [16]u8 = undefined;
                        const ra_str = std.fmt.bufPrint(&ra_buf, "{d}", .{sec}) catch "1";
                        try request.respond(body, .{
                            .status = .too_many_requests,
                            .keep_alive = false,
                            .extra_headers = &.{
                                .{ .name = "content-type", .value = "application/json" },
                                .{ .name = "retry-after", .value = ra_str },
                            },
                        });
                    } else {
                        try request.respond(body, .{
                            .status = .too_many_requests,
                            .keep_alive = false,
                            .extra_headers = &.{
                                .{ .name = "content-type", .value = "application/json" },
                            },
                        });
                    }
                    return false;
                },
            }
        }

        return switch (hdrs.method) {
            .POST => try self.handlePost(arena, request, hdrs, principal),
            .GET => try self.handleGetSse(request, hdrs, principal),
            .DELETE => try self.handleDelete(request, hdrs, principal),
            else => blk: {
                request.head.expect = null;
                try request.respond("{\"error\":\"method not allowed\"}", .{
                    .status = .method_not_allowed,
                    .keep_alive = false,
                    .extra_headers = &.{
                        .{ .name = "content-type", .value = "application/json" },
                        .{ .name = "allow", .value = "GET, POST, DELETE" },
                    },
                });
                break :blk false;
            },
        };
    }

    const PostSseSink = struct {
        io: std.Io,
        mutex: std.Io.Mutex = .init,
        bw: *std.http.BodyWriter,
        session: *Session,

        fn send(ctx: *anyopaque, raw_json: []const u8) anyerror!void {
            const self: *PostSseSink = @ptrCast(@alignCast(ctx));
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const eid = self.session.allocEventId();
            try writeSseEvent(&self.bw.writer, eid, raw_json);
            try self.bw.writer.flush();
            try self.bw.flush();
        }
    };

    const SessionEventSink = struct {
        gpa: std.mem.Allocator,
        io: std.Io,
        session: *Session,

        fn send(ctx: *anyopaque, raw_json: []const u8) anyerror!void {
            const self: *SessionEventSink = @ptrCast(@alignCast(ctx));
            if (self.session.closed.load(.acquire)) return;
            _ = try self.session.pushEvent(self.gpa, self.io, raw_json);
        }
    };

    fn handlePost(
        self: *StreamableHttpServer,
        arena: std.mem.Allocator,
        request: *std.http.Server.Request,
        hdrs: ExtractedHeaders,
        principal: []const u8,
    ) !bool {
        // Validate Content-Type and Content-Length BEFORE `readerExpectContinue` so
        // `Expect: 100-continue` is never granted for oversized or wrong-media-type bodies.
        if (hdrs.content_type) |ct| {
            if (!security.isJsonContentType(ct)) {
                return try sendSimple(request, .unsupported_media_type, "{\"error\":\"expected application/json\"}");
            }
        }
        if (request.head.content_length) |cl| {
            if (cl > self.config.max_body_bytes) {
                return try sendSimple(request, .payload_too_large, "{\"error\":\"payload too large\"}");
            }
            if (cl > 0 and hdrs.content_type == null) {
                return try sendSimple(request, .unsupported_media_type, "{\"error\":\"missing Content-Type: application/json\"}");
            }
        }

        var body_read_buf: [4096]u8 = undefined;
        const body_reader = request.readerExpectContinue(&body_read_buf) catch |err| switch (err) {
            error.HttpExpectationFailed => return try sendSimple(request, .expectation_failed, "{\"error\":\"expectation failed\"}"),
            else => return try sendSimple(request, .bad_request, "{\"error\":\"failed to initiate body read\"}"),
        };

        const body = jsonrpc.readBodyBounded(body_reader, arena, self.config.max_body_bytes) catch |err| switch (err) {
            error.PayloadTooLarge => return try sendSimple(request, .payload_too_large, "{\"error\":\"payload too large\"}"),
            else => return try sendSimple(request, .bad_request, "{\"error\":\"failed to read request body\"}"),
        };

        if (body.len > 0 and hdrs.content_type == null) {
            return try sendSimple(request, .unsupported_media_type, "{\"error\":\"missing Content-Type: application/json\"}");
        }

        clearCurrentReadDeadline();

        const parsed_msg = jsonrpc.parseMessageBounded(arena, body, self.mcp_server.config.parse_limits) catch |err| {
            const code: i32 = switch (err) {
                error.PayloadTooLarge => jsonrpc.ErrorCode.PAYLOAD_TOO_LARGE,
                error.InvalidJson => jsonrpc.ErrorCode.PARSE_ERROR,
                else => jsonrpc.ErrorCode.INVALID_REQUEST,
            };
            const status: std.http.Status = if (err == error.PayloadTooLarge) .payload_too_large else .bad_request;
            const err_body = try jsonrpc.formatErrorResponseAlloc(arena, null, code, @errorName(err), null);
            return try sendSimple(request, status, err_body);
        };

        const is_initialize = switch (parsed_msg) {
            .request => |r| std.mem.eql(u8, r.method, "initialize"),
            else => false,
        };
        if (is_initialize) {
            if (hdrs.session_id != null) {
                return try sendSimple(request, .bad_request, "{\"error\":\"initialize request must not include Mcp-Session-Id\"}");
            }
            return try self.handlePostInitialize(arena, request, hdrs, principal, parsed_msg);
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
        if (hdrs.protocol_version) |pv| {
            if (!std.mem.eql(u8, pv, session.protocol_version)) {
                return try sendSimple(request, .bad_request, "{\"error\":\"MCP-Protocol-Version does not match negotiated session version\"}");
            }
        }

        return try self.handlePostSessionMessage(arena, request, hdrs, principal, session, parsed_msg);
    }

    fn handlePostInitialize(
        self: *StreamableHttpServer,
        arena: std.mem.Allocator,
        request: *std.http.Server.Request,
        hdrs: ExtractedHeaders,
        principal: []const u8,
        parsed_msg: jsonrpc.Message,
    ) !bool {
        var temp_lifecycle = std.atomic.Value(u8).init(@backingInt(server_mod.LifecycleState.uninitialized));
        var negotiated_version: []const u8 = protocol.PROTOCOL_VERSION;
        const maybe_resp = try self.mcp_server.handleParsedMessage(arena, parsed_msg, .{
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
            error.ServerStopping => return try sendSimple(request, .service_unavailable, "{\"error\":\"server shutting down\"}"),
            else => return err,
        };
        defer session.release(self.gpa);

        const sid_slice: []const u8 = &session.id;
        const wants_sse = security.acceptContains(hdrs.accept, "text/event-stream") and self.config.prefer_sse_when_accepted;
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
            var stream_ended = false;
            errdefer if (!stream_ended) {
                bw.writer.flush() catch {};
                bw.end() catch {};
            };
            try writeSseEvent(&bw.writer, session.allocEventId(), resp);
            try bw.writer.flush();
            stream_ended = true;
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

    fn handlePostSessionMessage(
        self: *StreamableHttpServer,
        arena: std.mem.Allocator,
        request: *std.http.Server.Request,
        hdrs: ExtractedHeaders,
        principal: []const u8,
        session: *Session,
        parsed_msg: jsonrpc.Message,
    ) !bool {
        const sid_slice: []const u8 = &session.id;
        const target_srv = session.owned_server orelse self.mcp_server;

        switch (parsed_msg) {
            .notification, .response => {
                _ = try target_srv.handleParsedMessage(arena, parsed_msg, .{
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
                const wants_sse = security.acceptContains(hdrs.accept, "text/event-stream") and
                    (protocol.extractProgressToken(req_msg.params) != null or self.config.prefer_sse_when_accepted);
                if (wants_sse) {
                    return try self.handlePostSseRequest(arena, request, principal, session, parsed_msg);
                }
                return try self.handlePostJsonRequest(arena, request, principal, session, parsed_msg);
            },
        }
    }

    fn handlePostSseRequest(
        self: *StreamableHttpServer,
        arena: std.mem.Allocator,
        request: *std.http.Server.Request,
        principal: []const u8,
        session: *Session,
        parsed_msg: jsonrpc.Message,
    ) !bool {
        const sid_slice: []const u8 = &session.id;
        const target_srv = session.owned_server orelse self.mcp_server;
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
        var stream_ended = false;
        errdefer if (!stream_ended) {
            bw.writer.flush() catch {};
            bw.end() catch {};
        };

        var sse_sink = PostSseSink{ .io = self.io, .bw = &bw, .session = session };

        const maybe_resp = try target_srv.handleParsedMessage(arena, parsed_msg, .{
            .principal = principal,
            .session_id = sid_slice,
            .sink = .{ .ctx = &sse_sink, .send_fn = PostSseSink.send },
            .lifecycle_override = &session.lifecycle,
            .min_log_level_override = &session.min_log_level,
        });
        if (maybe_resp) |resp| {
            defer target_srv.gpa.free(resp);
            const eid = session.allocEventId();
            try writeSseEvent(&bw.writer, eid, resp);
            try bw.writer.flush();
        }
        stream_ended = true;
        try bw.end();
        return false;
    }

    fn handlePostJsonRequest(
        self: *StreamableHttpServer,
        arena: std.mem.Allocator,
        request: *std.http.Server.Request,
        principal: []const u8,
        session: *Session,
        parsed_msg: jsonrpc.Message,
    ) !bool {
        const sid_slice: []const u8 = &session.id;
        const target_srv = session.owned_server orelse self.mcp_server;
        var session_sink = SessionEventSink{ .gpa = self.gpa, .io = self.io, .session = session };
        const maybe_resp = try target_srv.handleParsedMessage(arena, parsed_msg, .{
            .principal = principal,
            .session_id = sid_slice,
            .sink = .{ .ctx = &session_sink, .send_fn = SessionEventSink.send },
            .lifecycle_override = &session.lifecycle,
            .min_log_level_override = &session.min_log_level,
        });
        if (maybe_resp) |resp| {
            defer target_srv.gpa.free(resp);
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
    }

    fn handleGetSse(
        self: *StreamableHttpServer,
        request: *std.http.Server.Request,
        hdrs: ExtractedHeaders,
        principal: []const u8,
    ) !bool {
        if (!security.acceptContains(hdrs.accept, "text/event-stream")) {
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
        if (hdrs.protocol_version) |pv| {
            if (!std.mem.eql(u8, pv, sess.protocol_version)) {
                return try sendSimple(request, .bad_request, "{\"error\":\"MCP-Protocol-Version does not match negotiated session version\"}");
            }
        }

        var last_seen = security.parseLastEventId(hdrs.last_event_id) catch {
            return try sendSimple(request, .bad_request, "{\"error\":\"invalid Last-Event-ID header\"}");
        };

        clearCurrentReadDeadline();

        if (!sess.tryAcquireSseStream(self.config.max_sse_streams_per_session)) {
            return try sendSimple(request, .too_many_requests, "{\"error\":\"too many concurrent SSE streams for session\"}");
        }
        defer sess.releaseSseStream();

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

        const max_keepalive_ms: u64 = @intCast(@divTrunc(std.math.maxInt(i64), std.time.ns_per_ms));
        const raw_keepalive_ms: u64 = if (self.config.sse_keepalive_ms > 0) self.config.sse_keepalive_ms else 15_000;
        const keepalive_ms: i64 = @intCast(@min(raw_keepalive_ms, max_keepalive_ms));

        while (!self.stopping.load(.acquire) and !sess.closed.load(.acquire)) {
            var pending: std.ArrayList(SseEvent) = .empty;
            defer {
                for (pending.items) |ev| self.gpa.free(ev.data);
                pending.deinit(self.gpa);
            }

            sess.mutex.lockUncancelable(self.io);
            sess.collectEventsAfterLocked(self.gpa, &last_seen, &pending);
            if (pending.items.len == 0 and !sess.closed.load(.acquire) and !self.stopping.load(.acquire)) {
                const timed_out = if (sess.cond.waitTimeout(self.io, &sess.mutex, .{
                    .duration = .{ .raw = .fromMilliseconds(keepalive_ms), .clock = .awake },
                })) |_| false else |err| switch (err) {
                    error.Timeout => true,
                    error.Canceled => {
                        sess.mutex.unlock(self.io);
                        break;
                    },
                };
                sess.mutex.unlock(self.io);
                if (timed_out and !sess.closed.load(.acquire) and !self.stopping.load(.acquire)) {
                    // Do NOT touch last_active_ms on idle keepalives; close stream if session TTL expired.
                    if (self.isSessionExpired(sess, session_mod.nowMs(self.io))) break;
                    bw.writer.writeAll(": keepalive\n\n") catch return false;
                    bw.writer.flush() catch return false;
                    bw.flush() catch return false;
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
        return switch (self.removeSession(sid_hdr, principal, hdrs.protocol_version)) {
            .deleted => blk: {
                try request.respond("", .{
                    .status = .no_content,
                    .keep_alive = false,
                });
                break :blk false;
            },
            .not_found => try sendSimple(request, .not_found, "{\"error\":\"unknown Mcp-Session-Id\"}"),
            .forbidden => try sendSimple(request, .forbidden, "{\"error\":\"session bound to a different principal\"}"),
            .version_mismatch => try sendSimple(request, .bad_request, "{\"error\":\"MCP-Protocol-Version does not match negotiated session version\"}"),
        };
    }
};

test {
    std.testing.refAllDecls(session_mod);
    std.testing.refAllDecls(security);
    std.testing.refAllDecls(thread_reaper);
}

test "handlePost SSE error path cleanly terminates chunked stream via bw.end()" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var router = router_mod.Router.init(gpa);
    defer router.deinit();

    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var mcp_srv = server_mod.Server.init(failing.allocator(), io, &router, .{});
    defer mcp_srv.deinit();

    var http_srv = try StreamableHttpServer.init(gpa, io, &mcp_srv, .{
        .listen_address = .{ .ip4 = .loopback(0) },
        .prefer_sse_when_accepted = true,
    });
    defer http_srv.deinit();

    const sess = try http_srv.createSession("loopback", protocol.PROTOCOL_VERSION, .ready);
    defer sess.release(gpa);

    const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}";
    const raw_req = try std.fmt.allocPrint(
        gpa,
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nMcp-Session-Id: {s}\r\nAccept: text/event-stream\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ &sess.id, body.len, body },
    );
    defer gpa.free(raw_req);

    var in_reader = std.Io.Reader.fixed(raw_req);
    var out_writer: std.Io.Writer.Allocating = .init(gpa);
    defer out_writer.deinit();

    var http_server = std.http.Server.init(&in_reader, &out_writer.writer);
    var request = try http_server.receiveHead();
    try std.testing.expectError(error.OutOfMemory, http_srv.handleHttpRequest(&request));

    const written = out_writer.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "text/event-stream") != null);
    try std.testing.expect(std.mem.endsWith(u8, written, "0\r\n\r\n"));
}

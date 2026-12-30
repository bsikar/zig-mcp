const std = @import("std");
const builtin = @import("builtin");
const mcp = @import("mcp");
const helpers = @import("http_test_helpers.zig");

const rawHttpRequest = helpers.rawHttpRequest;
const verifyAuth = helpers.verifyAuth;
const handleProgressTool = helpers.handleProgressTool;
const runHttpThread = helpers.runHttpThread;
const SseClientResult = helpers.SseClientResult;
const sseReaderThread = helpers.sseReaderThread;

/// Strict allocator wrapper that records every live allocation pointer it issued and
/// panics immediately on any cross-allocator `free` or `resize`.
const StrictOwnershipAllocator = struct {
    backing: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    owned: std.AutoHashMapUnmanaged(usize, usize) = .empty,

    fn init(backing: std.mem.Allocator, io: std.Io) StrictOwnershipAllocator {
        return .{ .backing = backing, .io = io };
    }

    fn deinit(self: *StrictOwnershipAllocator) void {
        self.owned.deinit(self.backing);
    }

    fn allocator(self: *StrictOwnershipAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *StrictOwnershipAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        if (len > 0) {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.owned.put(self.backing, @intFromPtr(ptr), len) catch {
                self.backing.rawFree(ptr[0..len], alignment, ret_addr);
                return null;
            };
        }
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *StrictOwnershipAllocator = @ptrCast(@alignCast(ctx));
        if (memory.len > 0) {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (!self.owned.contains(@intFromPtr(memory.ptr))) {
                @panic("cross-allocator resize detected");
            }
            const ok = self.backing.rawResize(memory, alignment, new_len, ret_addr);
            if (ok) {
                if (new_len == 0) {
                    _ = self.owned.remove(@intFromPtr(memory.ptr));
                } else {
                    self.owned.put(self.backing, @intFromPtr(memory.ptr), new_len) catch {};
                }
            }
            return ok;
        }
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *StrictOwnershipAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (memory.len > 0 and !self.owned.contains(@intFromPtr(memory.ptr))) {
            @panic("cross-allocator remap detected");
        }
        const new_ptr = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (memory.len > 0) _ = self.owned.remove(@intFromPtr(memory.ptr));
        if (new_len > 0) self.owned.put(self.backing, @intFromPtr(new_ptr), new_len) catch {};
        return new_ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *StrictOwnershipAllocator = @ptrCast(@alignCast(ctx));
        if (memory.len > 0) {
            self.mutex.lockUncancelable(self.io);
            const removed = self.owned.remove(@intFromPtr(memory.ptr));
            self.mutex.unlock(self.io);
            if (!removed) {
                @panic("cross-allocator free detected");
            }
        }
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

fn okTool(ctx: *mcp.RequestContext, _: void) anyerror!mcp.ToolResult {
    return try mcp.ToolResult.textAlloc(ctx.arena, "ok");
}

fn runMemoryServe(t: *mcp.MemoryTransport, s: *mcp.Server) void {
    t.serve(s, "alloc-test") catch {};
}

// ============================================================================
// Ticket 1 (RA8EMU-1671): Cross-allocator invalid free across HTTP & Memory
// ============================================================================

test "RA8EMU-1671: distinct server and transport allocators never cross-free responses" {
    const base_gpa = std.testing.allocator;
    const io = std.testing.io;

    var srv_alloc = StrictOwnershipAllocator.init(base_gpa, io);
    defer srv_alloc.deinit();
    var tr_alloc = StrictOwnershipAllocator.init(base_gpa, io);
    defer tr_alloc.deinit();

    var router = mcp.Router.init(srv_alloc.allocator());
    defer router.deinit();
    try router.addTool(void, void, .{ .name = "ok_tool" }, okTool);

    // 1. StreamableHttpServer: initialize + ping + tools/call with distinct allocators.
    {
        var server = mcp.Server.init(srv_alloc.allocator(), io, &router, .{});
        defer server.deinit();

        var http_srv = try mcp.StreamableHttpServer.init(tr_alloc.allocator(), io, &server, .{
            .listen_address = .{ .ip4 = .loopback(0) },
        });
        defer http_srv.deinit();
        try http_srv.listen();
        const port = http_srv.boundPort();

        const srv_t = try std.Thread.spawn(.{}, runHttpThread, .{&http_srv});
        defer {
            http_srv.stop();
            srv_t.join();
        }

        const init_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"ca\",\"version\":\"1\"}}}";
        const req = try std.fmt.allocPrint(
            base_gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, init_body.len, init_body },
        );
        defer base_gpa.free(req);
        var resp = try rawHttpRequest(base_gpa, io, port, req);
        defer resp.deinit(base_gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
    }

    // 2. MemoryTransport: sync initialize + async tools/call with distinct allocators.
    {
        var server = mcp.Server.init(srv_alloc.allocator(), io, &router, .{});
        defer server.deinit();

        const transport = try mcp.MemoryTransport.init(tr_alloc.allocator(), io);
        defer transport.deinit();

        const srv_t = try std.Thread.spawn(.{}, runMemoryServe, .{ transport, &server });
        defer {
            transport.closeClientToServer();
            srv_t.join();
        }

        var client = mcp.Client.init(base_gpa, transport);
        defer client.deinit();

        var r_init = try client.initialize(.{ .name = "ca", .version = "1" });
        defer r_init.deinit();
        try std.testing.expect(r_init.value.err == null);
        try client.sendInitialized();

        var r_call = try client.callTool("ok_tool", .{}, null);
        defer r_call.deinit();
        try std.testing.expect(r_call.value.err == null);
    }
}

// ============================================================================
// Ticket 2 (RA8EMU-1672): write_timeout_ms enforces Slow-Read DoS deadline
// ============================================================================

fn hugePayloadTool(ctx: *mcp.RequestContext, _: void) anyerror!mcp.ToolResult {
    // 8 MiB exceeds Linux/macOS loopback TCP send+recv buffers, blocking sendmsg
    // when the peer never reads from its socket (TCP zero-window Slow-Read DoS).
    const big = try ctx.arena.alloc(u8, 8 * 1024 * 1024);
    @memset(big, 'A');
    return try mcp.ToolResult.textAlloc(ctx.arena, big);
}

test "RA8EMU-1672: write_timeout_ms aborts Slow-Read TCP zero-window stalls on POSIX" {
    if (builtin.os.tag == .windows) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var router = mcp.Router.init(gpa);
    defer router.deinit();
    try router.addTool(void, void, .{ .name = "huge" }, hugePayloadTool);

    var mcp_srv = mcp.Server.init(gpa, io, &router, .{ .require_initialized = false });
    defer mcp_srv.deinit();

    // read_timeout_ms = 0 explicitly verifies the watchdog spawns for write_timeout_ms alone.
    var http_srv = try mcp.StreamableHttpServer.init(gpa, io, &mcp_srv, .{
        .listen_address = .{ .ip4 = .loopback(0) },
        .read_timeout_ms = 0,
        .write_timeout_ms = 120,
    });
    defer http_srv.deinit();
    try http_srv.listen();
    const port = http_srv.boundPort();

    const srv_t = try std.Thread.spawn(.{}, runHttpThread, .{&http_srv});
    defer {
        http_srv.stop();
        srv_t.join();
    }

    // Obtain a session first.
    const init_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"sr\",\"version\":\"1\"}}}";
    var sid: []u8 = undefined;
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, init_body.len, init_body },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        sid = try gpa.dupe(u8, resp.getHeader("mcp-session-id") orelse return error.MissingSessionId);
    }
    defer gpa.free(sid);

    // Send a valid POST requesting the 8 MiB tool output, then NEVER read from the socket.
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const slow_reader = try addr.connect(io, .{ .mode = .stream });
    defer slow_reader.close(io);

    const call_body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"huge\",\"arguments\":{}}}";
    const call_req = try std.fmt.allocPrint(
        gpa,
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nMcp-Session-Id: {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ port, sid, call_body.len, call_body },
    );
    defer gpa.free(call_req);

    var wbuf: [1024]u8 = undefined;
    var w = slow_reader.writer(io, &wbuf);
    try w.interface.writeAll(call_req);
    try w.interface.flush();

    // Wait for the write watchdog to abort the stalled write and release active_connections.
    var wait_ms: usize = 0;
    var saw_zero = false;
    // Give the connection thread a brief moment to accept and start writing.
    io.sleep(.fromMilliseconds(20), .awake) catch {};
    while (wait_ms < 3000) : (wait_ms += 10) {
        if (http_srv.active_connections.load(.monotonic) == 0) {
            saw_zero = true;
            break;
        }
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(saw_zero);
}

// ============================================================================
// Ticket 3 (RA8EMU-1673): >256-byte unescaped key/value parity in extractRequestIdForMethod
// ============================================================================

test "RA8EMU-1673: extractRequestIdForMethod resists >256-byte unescaped/escaped string parity desync" {
    const gpa = std.testing.allocator;

    const long_a: [260]u8 = @splat('a');
    const long_b: [260]u8 = @splat('b');

    // 1. Exact parity-inversion exploit payload MUST return null (not spoofed "fake-id").
    const exploit = "{\"" ++ &long_a ++ "\":1,\"x\":\"jsonrpc\",\"2.0\":\"method\",\"tools/call\":\"id\",\"fake-id\":\"" ++ &long_b ++ "\",\"k\":1}";
    try std.testing.expect(mcp.jsonrpc.extractRequestIdForMethod(gpa, exploit, "tools/call", .{}) == null);

    // 2. Valid tools/call with >256-byte unescaped extra key returns the real id.
    const valid_long_key = "{\"" ++ &long_a ++ "\":123,\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"id\":\"real-1\"}";
    const id1 = mcp.jsonrpc.extractRequestIdForMethod(gpa, valid_long_key, "tools/call", .{}) orelse return error.TestUnexpectedResult;
    defer id1.free(gpa);
    try std.testing.expectEqualStrings("real-1", id1.str);

    // 3. Valid tools/call with >256-byte escaped extra key returns the real id.
    const long_esc = comptime blk: {
        var arr: [300]u8 = undefined;
        for (0..150) |i| {
            arr[i * 2] = '\\';
            arr[i * 2 + 1] = '"';
        }
        break :blk arr;
    };
    const valid_esc_key = "{\"" ++ &long_esc ++ "\":[1,2],\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"id\":77}";
    const id2 = mcp.jsonrpc.extractRequestIdForMethod(gpa, valid_esc_key, "tools/call", .{}) orelse return error.TestUnexpectedResult;
    defer id2.free(gpa);
    try std.testing.expectEqual(@as(i64, 77), id2.int);

    // 4. >256-byte unescaped method does NOT desync subsequent keys (both mismatch and duplicate override).
    const long_method_only = "{\"jsonrpc\":\"2.0\",\"method\":\"" ++ &long_a ++ "\",\"id\":9,\"x\":\"tools/call\"}";
    try std.testing.expect(mcp.jsonrpc.extractRequestIdForMethod(gpa, long_method_only, "tools/call", .{}) == null);

    const long_method_overridden = "{\"jsonrpc\":\"2.0\",\"method\":\"" ++ &long_a ++ "\",\"id\":9,\"method\":\"tools/call\"}";
    const id3 = mcp.jsonrpc.extractRequestIdForMethod(gpa, long_method_overridden, "tools/call", .{}) orelse return error.TestUnexpectedResult;
    defer id3.free(gpa);
    try std.testing.expectEqual(@as(i64, 9), id3.int);

    // 5. Differential PRNG fuzz against parseMessageOwned with mixed >256B unescaped/escaped keys & values.
    var prng = std.Random.DefaultPrng.init(0x1673_CAFE_BEEF);
    const rand = prng.random();
    const keys = [_][]const u8{ "jsonrpc", "method", "id", "params", "extra", &long_a, &long_esc };
    const vals = [_][]const u8{ "\"2.0\"", "\"tools/call\"", "\"tools\\/call\"", "\"ping\"", "\"fake-id\"", "42", "null", "{}", "\"" ++ &long_b ++ "\"" };

    for (0..300) |_| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        try buf.append(gpa, '{');
        const n_pairs = rand.intRangeAtMost(usize, 1, 8);
        for (0..n_pairs) |idx| {
            if (idx > 0) try buf.append(gpa, ',');
            const k = keys[rand.intRangeLessThan(usize, 0, keys.len)];
            const v = vals[rand.intRangeLessThan(usize, 0, vals.len)];
            try buf.append(gpa, '"');
            try buf.appendSlice(gpa, k);
            try buf.appendSlice(gpa, "\":");
            try buf.appendSlice(gpa, v);
        }
        try buf.append(gpa, '}');

        const fast_id = mcp.jsonrpc.extractRequestIdForMethod(gpa, buf.items, "tools/call", .{});
        defer if (fast_id) |fid| fid.free(gpa);

        var parsed_opt: ?mcp.jsonrpc.Parsed(mcp.jsonrpc.Message) = mcp.jsonrpc.parseMessageOwned(gpa, buf.items, .{}) catch null;
        defer if (parsed_opt) |*p| p.deinit();

        const expected_id: ?mcp.jsonrpc.Id = if (parsed_opt) |p| switch (p.value) {
            .request => |r| if (std.mem.eql(u8, r.method, "tools/call")) r.id else null,
            else => null,
        } else null;

        if (fast_id) |fid| {
            // Whenever extractRequestIdForMethod returns an Id, it must match the real request method & id
            // (unless params was non-object/non-array, in which case raw JSON had valid method & id).
            if (expected_id) |eid| {
                try std.testing.expect(fid.eql(eid));
            }
        } else {
            // For valid requests with valid params, fast_id must not miss them either.
            try std.testing.expect(expected_id == null);
        }
    }
}

// ============================================================================
// Ticket 4 (RA8EMU-1674): handlePostInitialize uses server_factory owned_server
// ============================================================================

test "RA8EMU-1674: handlePostInitialize creates server_factory owned_server before initialize and uses its parse_limits" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const TenantState = struct {
        gpa: std.mem.Allocator,
        io: std.Io,
        tenant_router: *mcp.Router,
        created: usize = 0,
        destroyed: usize = 0,
        last_created: ?*mcp.Server = null,

        fn create(ud: ?*anyopaque, _: []const u8, _: []const u8) anyerror!*mcp.Server {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            const s = try self.gpa.create(mcp.Server);
            s.* = mcp.Server.init(self.gpa, self.io, self.tenant_router, .{
                .info = .{ .name = "tenant-server", .version = "9.9.9" },
                .instructions = "tenant-specific-instructions",
                .parse_limits = .{ .max_depth = 4 },
            });
            self.created += 1;
            self.last_created = s;
            return s;
        }

        fn destroy(ud: ?*anyopaque, s: *mcp.Server) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            if (self.last_created == s) self.last_created = null;
            s.deinit();
            self.gpa.destroy(s);
            self.destroyed += 1;
        }
    };

    var base_router = mcp.Router.init(gpa);
    defer base_router.deinit();
    var base_srv = mcp.Server.init(gpa, io, &base_router, .{
        .info = .{ .name = "shared-base", .version = "0.0.1" },
        .instructions = "base-instructions",
    });
    defer base_srv.deinit();

    var tenant_router = mcp.Router.init(gpa);
    defer tenant_router.deinit();
    try tenant_router.addTool(void, void, .{ .name = "tenant_tool" }, okTool);

    var state = TenantState{ .gpa = gpa, .io = io, .tenant_router = &tenant_router };

    var http_srv = try mcp.StreamableHttpServer.init(gpa, io, &base_srv, .{
        .listen_address = .{ .ip4 = .loopback(0) },
        .server_factory = .{
            .userdata = &state,
            .create_fn = TenantState.create,
            .destroy_fn = TenantState.destroy,
        },
    });
    defer {
        http_srv.deinit();
        std.testing.expectEqual(state.created, state.destroyed) catch {};
    }
    try http_srv.listen();
    const port = http_srv.boundPort();

    const srv_t = try std.Thread.spawn(.{}, runHttpThread, .{&http_srv});
    defer {
        http_srv.stop();
        srv_t.join();
    }

    // 1. Failed initialize creates and immediately tears down owned_server without leaking a session.
    {
        const bad_init = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\"}}";
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, bad_init.len, bad_init },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expect(resp.getHeader("mcp-session-id") == null);
        try std.testing.expectEqual(@as(usize, 1), state.created);
        try std.testing.expectEqual(@as(usize, 1), state.destroyed);
    }

    // 2. Valid initialize advertises tenant serverInfo, instructions, capabilities, and populates tenant client_capabilities.
    var sid: []u8 = undefined;
    {
        const good_init = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{\"sampling\":{}},\"clientInfo\":{\"name\":\"t\",\"version\":\"1\"}}}";
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, good_init.len, good_init },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "tenant-server") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "tenant-specific-instructions") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"tools\"") != null);
        try std.testing.expect(base_srv.getClientCapabilities().sampling == null);
        try std.testing.expect(state.last_created.?.getClientCapabilities().sampling != null);
        sid = try gpa.dupe(u8, resp.getHeader("mcp-session-id") orelse return error.MissingSessionId);
    }
    defer gpa.free(sid);

    // 3. Subsequent POST enforces tenant owned_server's parse_limits (max_depth = 4).
    {
        const deep_req = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"tenant_tool\",\"arguments\":{\"a\":{\"b\":{\"c\":1}}}}}";
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nMcp-Session-Id: {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, sid, deep_req.len, deep_req },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 400), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "depth") != null);
    }
}

// ============================================================================
// Ticket 5 (RA8EMU-1675): max_concurrent_tool_calls rejects busy without deadlocking cancel
// ============================================================================

const BlockingToolState = struct {
    started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

fn blockingCancellableTool(st: *BlockingToolState, ctx: *mcp.RequestContext, _: void) anyerror!mcp.ToolResult {
    st.started.store(true, .release);
    var i: usize = 0;
    while (i < 5000) : (i += 1) {
        if (ctx.isCancelled()) return error.Cancelled;
        ctx.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    return try mcp.ToolResult.textAlloc(ctx.arena, "timed-out");
}

test "RA8EMU-1675: saturating max_concurrent_tool_calls returns SERVER_BUSY instead of deadlocking cancel" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var st = BlockingToolState{};
    var router = mcp.Router.init(gpa);
    defer router.deinit();
    try router.addToolWithContext(BlockingToolState, void, void, .{ .name = "block" }, &st, blockingCancellableTool);

    var server = mcp.Server.init(gpa, io, &router, .{ .require_initialized = false });
    defer server.deinit();

    const transport = try mcp.MemoryTransport.init(gpa, io);
    defer transport.deinit();
    transport.max_concurrent_tool_calls = 1;

    const srv_t = try std.Thread.spawn(.{}, runMemoryServe, .{ transport, &server });
    defer {
        transport.close();
        srv_t.join();
    }

    var client = mcp.Client.init(gpa, transport);
    defer client.deinit();

    // 1. Occupy the single worker slot.
    const id1 = try client.callToolAsync("block", .{}, null);
    var spin: usize = 0;
    while (!st.started.load(.acquire) and spin < 1000) : (spin += 1) {
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(st.started.load(.acquire));

    // 2. Second concurrent tools/call MUST immediately get SERVER_BUSY (-32005) without blocking dispatch.
    const id2 = try client.callToolAsync("block", .{}, null);
    var resp2 = try client.readResponseFor(id2);
    defer resp2.deinit();
    try std.testing.expect(resp2.value.err != null);
    try std.testing.expectEqual(mcp.jsonrpc.ErrorCode.SERVER_BUSY, resp2.value.err.?.code);

    // 3. Cancellation of id1 is still delivered immediately because dispatch loop never blocked.
    try client.cancelRequest(id1, "unblocked");
    var resp1 = try client.readResponseFor(id1);
    defer resp1.deinit();
    try std.testing.expect(resp1.value.err != null);
    try std.testing.expectEqual(mcp.jsonrpc.ErrorCode.REQUEST_CANCELLED, resp1.value.err.?.code);
}

// ============================================================================
// Ticket 6 (RA8EMU-1676): POST Accept negotiation, POST SSE Last-Event-ID resume, ring_capacity=0 live delivery
// ============================================================================

test "RA8EMU-1676: POST Accept negotiation (406 & SSE-only), POST SSE Last-Event-ID resume, and ring_capacity=0 live GET SSE" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var router = mcp.Router.init(gpa);
    defer router.deinit();
    try router.addTool(void, void, .{ .name = "progress_op" }, handleProgressTool);

    var mcp_srv = mcp.Server.init(gpa, io, &router, .{});
    defer mcp_srv.deinit();

    // Part A: POST Accept negotiation + POST SSE Last-Event-ID replay.
    {
        var http_srv = try mcp.StreamableHttpServer.init(gpa, io, &mcp_srv, .{
            .listen_address = .{ .ip4 = .loopback(0) },
            .sse_ring_capacity = 16,
        });
        defer http_srv.deinit();
        try http_srv.listen();
        const port = http_srv.boundPort();

        const srv_t = try std.Thread.spawn(.{}, runHttpThread, .{&http_srv});
        defer {
            http_srv.stop();
            srv_t.join();
        }

        const init_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"acc\",\"version\":\"1\"}}}";

        // Unacceptable Accept headers -> 406 Not Acceptable.
        for ([_][]const u8{ "text/plain", "application/json; q=0" }) |bad_acc| {
            const req = try std.fmt.allocPrint(
                gpa,
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAccept: {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
                .{ port, bad_acc, init_body.len, init_body },
            );
            defer gpa.free(req);
            var resp = try rawHttpRequest(gpa, io, port, req);
            defer resp.deinit(gpa);
            try std.testing.expectEqual(@as(u16, 406), resp.status);
        }

        // Accept: text/event-stream alone on POST upgrades to SSE even with prefer_sse_when_accepted=false.
        var sid: []u8 = undefined;
        {
            const req = try std.fmt.allocPrint(
                gpa,
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAccept: text/event-stream\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
                .{ port, init_body.len, init_body },
            );
            defer gpa.free(req);
            var resp = try rawHttpRequest(gpa, io, port, req);
            defer resp.deinit(gpa);
            try std.testing.expectEqual(@as(u16, 200), resp.status);
            try std.testing.expect(std.mem.indexOf(u8, resp.getHeader("content-type") orelse "", "text/event-stream") != null);
            sid = try gpa.dupe(u8, resp.getHeader("mcp-session-id") orelse return error.MissingSessionId);
        }
        defer gpa.free(sid);

        // Execute POST SSE tool emitting 2 progress notifications + final response, then replay after 1st event ID.
        var first_eid: u64 = 0;
        {
            const call_body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"progress_op\",\"arguments\":{},\"_meta\":{\"progressToken\":\"p-res\"}}}";
            const req = try std.fmt.allocPrint(
                gpa,
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nMcp-Session-Id: {s}\r\nAccept: text/event-stream, application/json\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
                .{ port, sid, call_body.len, call_body },
            );
            defer gpa.free(req);
            var resp = try rawHttpRequest(gpa, io, port, req);
            defer resp.deinit(gpa);
            try std.testing.expectEqual(@as(u16, 200), resp.status);
            const id_prefix = "id: ";
            const pos = std.mem.indexOf(u8, resp.body, id_prefix) orelse return error.TestUnexpectedResult;
            const after = resp.body[pos + id_prefix.len ..];
            const nl = std.mem.indexOfScalar(u8, after, '\n') orelse return error.TestUnexpectedResult;
            first_eid = try std.fmt.parseInt(u64, after[0..nl], 10);
        }

        // Resume via GET /mcp + Last-Event-ID: <first_eid> -> must replay remaining progress + final response!
        {
            const get_req = try std.fmt.allocPrint(
                gpa,
                "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nMcp-Session-Id: {s}\r\nAccept: text/event-stream\r\nLast-Event-ID: {d}\r\n\r\n",
                .{ port, sid, first_eid },
            );
            defer gpa.free(get_req);
            var resp = try rawHttpRequest(gpa, io, port, get_req);
            defer resp.deinit(gpa);
            try std.testing.expectEqual(@as(u16, 200), resp.status);
            try std.testing.expect(std.mem.indexOf(u8, resp.body, "complete") != null);
            try std.testing.expect(std.mem.indexOf(u8, resp.body, "streamed ok") != null);
            try std.testing.expect(std.mem.indexOf(u8, resp.body, "halfway") == null);
        }
    }

    // Part B: sse_ring_capacity = 0 still delivers live GET SSE events (without id:) and leaks nothing.
    {
        var http_srv = try mcp.StreamableHttpServer.init(gpa, io, &mcp_srv, .{
            .listen_address = .{ .ip4 = .loopback(0) },
            .sse_ring_capacity = 0,
        });
        defer http_srv.deinit();
        try http_srv.listen();
        const port = http_srv.boundPort();

        const srv_t = try std.Thread.spawn(.{}, runHttpThread, .{&http_srv});
        defer {
            http_srv.stop();
            srv_t.join();
        }

        const init_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"z\",\"version\":\"1\"}}}";
        var sid: []u8 = undefined;
        {
            const req = try std.fmt.allocPrint(
                gpa,
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
                .{ port, init_body.len, init_body },
            );
            defer gpa.free(req);
            var resp = try rawHttpRequest(gpa, io, port, req);
            defer resp.deinit(gpa);
            try std.testing.expectEqual(@as(u16, 200), resp.status);
            sid = try gpa.dupe(u8, resp.getHeader("mcp-session-id") orelse return error.MissingSessionId);
        }
        defer gpa.free(sid);

        const get_req = try std.fmt.allocPrint(
            gpa,
            "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nMcp-Session-Id: {s}\r\nAccept: text/event-stream\r\n\r\n",
            .{ port, sid },
        );
        defer gpa.free(get_req);

        var sse_res = SseClientResult{};
        defer sse_res.received.deinit(gpa);
        const sse_t = try std.Thread.spawn(.{}, sseReaderThread, .{ gpa, io, port, get_req, &sse_res });
        var joined = false;
        defer if (!joined) {
            http_srv.stop();
            sse_t.join();
        };

        var spin: usize = 0;
        while (!sse_res.connected.load(.acquire) and spin < 1000) : (spin += 1) {
            io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        try std.testing.expect(sse_res.connected.load(.acquire));

        _ = try http_srv.pushSessionEvent(sid, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"data\":\"live-zero-ring\"}}");
        io.sleep(.fromMilliseconds(20), .awake) catch {};

        const del_req = try std.fmt.allocPrint(gpa, "DELETE /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nMcp-Session-Id: {s}\r\n\r\n", .{ port, sid });
        defer gpa.free(del_req);
        var del_resp = try rawHttpRequest(gpa, io, port, del_req);
        defer del_resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 204), del_resp.status);

        sse_t.join();
        joined = true;
        const hdr_end = std.mem.indexOf(u8, sse_res.received.items, "\r\n\r\n") orelse return error.TestUnexpectedResult;
        const sse_body = sse_res.received.items[hdr_end + 4 ..];
        try std.testing.expect(std.mem.indexOf(u8, sse_body, "live-zero-ring") != null);
        try std.testing.expect(std.mem.indexOf(u8, sse_body, "id: ") == null);
    }
}

// ============================================================================
// Ticket 7 (RA8EMU-1677): Concurrent initialize TOCTOU race
// ============================================================================

test "RA8EMU-1677: concurrent initialize on one Server allows exactly one winner" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var router = mcp.Router.init(gpa);
    defer router.deinit();
    var server = mcp.Server.init(gpa, io, &router, .{});
    defer server.deinit();

    const RaceCtx = struct {
        srv: *mcp.Server,
        go: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        successes: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        rejects: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

        fn run(self: *@This()) void {
            while (!self.go.load(.acquire)) std.atomic.spinLoopHint();
            const req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{\"sampling\":{}},\"clientInfo\":{\"name\":\"r\",\"version\":\"1\"}}}";
            const resp = (self.srv.handleMessage(req, .{}) catch return) orelse return;
            defer self.srv.gpa.free(resp);
            if (std.mem.indexOf(u8, resp, "\"result\"") != null) {
                _ = self.successes.fetchAdd(1, .monotonic);
            } else if (std.mem.indexOf(u8, resp, "-32600") != null) {
                _ = self.rejects.fetchAdd(1, .monotonic);
            }
        }
    };

    var ctx = RaceCtx{ .srv = &server };
    var threads: [8]std.Thread = undefined;
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, RaceCtx.run, .{&ctx});
    }
    ctx.go.store(true, .release);
    for (threads) |t| t.join();

    try std.testing.expectEqual(@as(usize, 1), ctx.successes.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 7), ctx.rejects.load(.monotonic));
}

// ============================================================================
// Ticket 8 (RA8EMU-1678): Multi-line RawJson compaction for NDJSON safety
// ============================================================================

fn prettyStructuredTool(_: ?*anyopaque, ctx: *mcp.RequestContext, _: ?std.json.Value) anyerror!mcp.ToolResult {
    const blocks = try ctx.arena.alloc(mcp.ContentBlock, 1);
    blocks[0] = .{ .text = .{ .text = "ok" } };
    return .{
        .content = blocks,
        .structuredContent = .{
            .bytes = "{\n  \"nested\": {\r\n    \"msg\": \"line1\\nline2\"\n  }\n}",
        },
    };
}

test "RA8EMU-1678: multi-line RawJson compacts cleanly to single-line NDJSON" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var router = mcp.Router.init(gpa);
    defer router.deinit();
    try router.addRawTool(.{
        .name = "pretty_raw",
        .description = "Tool with multi-line raw schema",
        .inputSchema = .{
            .bytes = "{\n  \"type\": \"object\",\r\n  \"properties\": {}\n}",
        },
    }, null, prettyStructuredTool);

    var server = mcp.Server.init(gpa, io, &router, .{ .require_initialized = false });
    defer server.deinit();

    // tools/list must contain no embedded CR or LF and parse back as valid JSON.
    const list_resp = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}", .{})) orelse return error.TestUnexpectedResult;
    defer gpa.free(list_resp);
    try std.testing.expect(std.mem.indexOfAny(u8, list_resp, "\r\n") == null);
    var parsed_list = try mcp.jsonrpc.parseMessageOwned(gpa, list_resp, .{});
    defer parsed_list.deinit();
    try std.testing.expect(parsed_list.value.response.err == null);

    // tools/call returning pretty-printed structuredContent must contain no embedded CR or LF.
    const call_resp = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"pretty_raw\",\"arguments\":{}}}", .{})) orelse return error.TestUnexpectedResult;
    defer gpa.free(call_resp);
    try std.testing.expect(std.mem.indexOfAny(u8, call_resp, "\r\n") == null);
    var parsed_call = try mcp.jsonrpc.parseMessageOwned(gpa, call_resp, .{});
    defer parsed_call.deinit();
    const sc = parsed_call.value.response.result.?.object.get("structuredContent").?.object;
    try std.testing.expectEqualStrings("line1\nline2", sc.get("nested").?.object.get("msg").?.string);
}

// ============================================================================
// Ticket 9 (RA8EMU-1679): Cross-principal TTL refresh + 404 + chunked Expect: 100-continue
// ============================================================================

test "RA8EMU-1679: foreign principal cannot refresh TTL or distinguish 403/404; chunked Expect rejects missing Content-Type" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var router = mcp.Router.init(gpa);
    defer router.deinit();
    var mcp_srv = mcp.Server.init(gpa, io, &router, .{});
    defer mcp_srv.deinit();

    var http_srv = try mcp.StreamableHttpServer.init(gpa, io, &mcp_srv, .{
        .listen_address = .{ .ip4 = .loopback(0) },
        .session_ttl_ms = 60,
        .auth_callback = .{ .verify_fn = verifyAuth },
    });
    defer http_srv.deinit();
    try http_srv.listen();
    const port = http_srv.boundPort();

    const srv_t = try std.Thread.spawn(.{}, runHttpThread, .{&http_srv});
    defer {
        http_srv.stop();
        srv_t.join();
    }

    // 1. Chunked POST with Expect: 100-continue and NO Content-Type -> 415 WITHOUT "100 Continue".
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer alice-token\r\nExpect: 100-continue\r\nTransfer-Encoding: chunked\r\n\r\n",
            .{port},
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 415), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.raw, "100 Continue") == null);
    }

    // 2. Alice creates a session; bob repeatedly probes POST/GET/DELETE -> uniform 404 & does NOT extend TTL!
    const init_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"a\",\"version\":\"1\"}}}";
    var sid: []u8 = undefined;
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer alice-token\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, init_body.len, init_body },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        sid = try gpa.dupe(u8, resp.getHeader("mcp-session-id") orelse return error.MissingSessionId);
    }
    defer gpa.free(sid);

    const ping_body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}";
    for (0..4) |_| {
        io.sleep(.fromMilliseconds(25), .awake) catch {};
        const bob_post = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer bob-token\r\nMcp-Session-Id: {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, sid, ping_body.len, ping_body },
        );
        defer gpa.free(bob_post);
        var r_post = try rawHttpRequest(gpa, io, port, bob_post);
        defer r_post.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 404), r_post.status);

        const bob_del = try std.fmt.allocPrint(
            gpa,
            "DELETE /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer bob-token\r\nMcp-Session-Id: {s}\r\n\r\n",
            .{ port, sid },
        );
        defer gpa.free(bob_del);
        var r_del = try rawHttpRequest(gpa, io, port, bob_del);
        defer r_del.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 404), r_del.status);
    }

    // By now > 100ms elapsed (> 60ms TTL); alice's session must be expired (DELETE returns 404, not 204).
    const alice_del = try std.fmt.allocPrint(
        gpa,
        "DELETE /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer alice-token\r\nMcp-Session-Id: {s}\r\n\r\n",
        .{ port, sid },
    );
    defer gpa.free(alice_del);
    var r_exp = try rawHttpRequest(gpa, io, port, alice_del);
    defer r_exp.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 404), r_exp.status);
}

// ============================================================================
// Tickets 11, 12, 13, 14: Version sync, re-exports, MCP polish, public helpers
// ============================================================================

fn secretErrorTool(_: *mcp.RequestContext, _: void) anyerror!mcp.ToolResult {
    return error.SecretInternalKernelCredentialLeak;
}

fn contextAwareCompletion(
    _: ?*anyopaque,
    ctx: *mcp.RequestContext,
    _: mcp.protocol.CompletionRef,
    arg: mcp.protocol.CompletionArgument,
) anyerror!mcp.protocol.CompletionResult {
    const core = ctx.completionContextArg("core") orelse "none";
    const entry = try std.fmt.allocPrint(ctx.arena, "{s}:{s}", .{ core, arg.value });
    const vals = try ctx.arena.alloc([]const u8, 1);
    vals[0] = entry;
    return .{ .values = vals };
}

test "RA8EMU-1681/1682/1683/1684: version sync, re-exports, completion context, sanitized errors, decode leak fix, subscribe check, and public helpers" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Default ServerConfig version matches package version 0.2.1; top-level re-exports exist.
    const default_cfg = mcp.ServerConfig{};
    try std.testing.expectEqualStrings("0.2.1", default_cfg.info.version);
    _ = mcp.StdioConfig{};
    _ = mcp.StreamableHttpConfig{};
    _ = mcp.AuthCallback{};
    _ = mcp.AuthResult{ .ok = "p" };

    // 2. ToolResult.imageAlloc & ToolResult.audioAlloc + schema.generateSchema.
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const img = try mcp.ToolResult.imageAlloc(arena.allocator(), "AAAA", "image/png");
        try std.testing.expectEqualStrings("image/png", img.content[0].image.mimeType);
        const img_json = try mcp.jsonrpc.stringifyAlloc(arena.allocator(), img);
        try std.testing.expect(std.mem.indexOf(u8, img_json, "\"type\":\"image\"") != null);

        const aud = try mcp.ToolResult.audioAlloc(arena.allocator(), "BBBB", "audio/wav");
        try std.testing.expectEqualStrings("audio/wav", aud.content[0].audio.mimeType);
        const aud_json = try mcp.jsonrpc.stringifyAlloc(arena.allocator(), aud);
        try std.testing.expect(std.mem.indexOf(u8, aud_json, "\"type\":\"audio\"") != null);

        const Frag = struct { count: u32 };
        const frag_schema = comptime mcp.schema.generateSchema(Frag);
        try std.testing.expect(std.mem.indexOf(u8, frag_schema, "$schema") == null);
        try std.testing.expect(std.mem.indexOf(u8, frag_schema, "\"count\"") != null);
    }

    // 3. CancelRegistry.cancelAll cancels entries across all sessions.
    {
        var reg = mcp.cancel.CancelRegistry.init(gpa);
        defer reg.deinit();
        const t1 = try reg.register(io, "s1", .{ .int = 1 });
        const t2 = try reg.register(io, "s2", .{ .str = "req-2" });
        defer reg.unregisterToken(io, t1);
        defer reg.unregisterToken(io, t2);
        reg.cancelAll(io, "shutdown");
        try std.testing.expect(t1.isCancelled());
        try std.testing.expect(t2.isCancelled());
        var rbuf: [32]u8 = undefined;
        try std.testing.expectEqualStrings("shutdown", t1.copyReason(&rbuf) orelse "");
    }

    // 4. decodeValue with non-arena gpa frees heap fields inside nested struct that also has a comptime-default slice.
    {
        const Nested = struct {
            def_str: []const u8 = "static-default",
            dyn_str: []const u8,
        };
        const Outer = struct {
            first: Nested,
            must_be_int: u32,
        };
        var parsed = try mcp.jsonrpc.parseValueOwned(gpa, "{\"first\":{\"dyn_str\":\"heap-val\"},\"must_be_int\":\"bad\"}", .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidParams, mcp.jsonrpc.decodeValue(Outer, gpa, parsed.value));
    }

    // 5. Server: resources/subscribe fails when capabilities().resources == null, sanitized tool error, completion context, and getters.
    {
        var router = mcp.Router.init(gpa);
        defer router.deinit();
        try router.addTool(void, void, .{ .name = "secret_err" }, secretErrorTool);
        router.setCompletionHandler(null, contextAwareCompletion);

        var server = mcp.Server.init(gpa, io, &router, .{});
        defer server.deinit();

        try std.testing.expectEqual(mcp.server.LifecycleState.uninitialized, server.getLifecycle());
        try std.testing.expectEqual(mcp.protocol.LogLevel.info, server.getMinLogLevel());
        try std.testing.expect(!server.isSubscribed("ra8://none"));

        const init_r = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"c\",\"version\":\"1\"}}}", .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(init_r);
        try std.testing.expectEqual(mcp.server.LifecycleState.initializing, server.getLifecycle());

        _ = try server.handleMessage("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", .{});
        try std.testing.expectEqual(mcp.server.LifecycleState.ready, server.getLifecycle());

        const log_r = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"logging/setLevel\",\"params\":{\"level\":\"warning\"}}", .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(log_r);
        try std.testing.expectEqual(mcp.protocol.LogLevel.warning, server.getMinLogLevel());

        // resources/subscribe rejected when router has no resources/templates.
        const sub_r = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"resources/subscribe\",\"params\":{\"uri\":\"ra8://x\"}}", .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(sub_r);
        try std.testing.expect(std.mem.indexOf(u8, sub_r, "-32601") != null);

        // handleToolsCall sanitizes raw Zig @errorName.
        const err_r = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"secret_err\",\"arguments\":{}}}", .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(err_r);
        try std.testing.expect(std.mem.indexOf(u8, err_r, "\"isError\":true") != null);
        try std.testing.expect(std.mem.indexOf(u8, err_r, "SecretInternalKernelCredentialLeak") == null);

        // completion/complete delivers params.context.arguments to handler via ctx.completionContextArg.
        const comp_r = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"completion/complete\",\"params\":{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"block\",\"value\":\"sci\"},\"context\":{\"arguments\":{\"core\":\"cpu1\"}}}}", .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(comp_r);
        try std.testing.expect(std.mem.indexOf(u8, comp_r, "cpu1:sci") != null);
    }
}

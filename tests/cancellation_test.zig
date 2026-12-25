const std = @import("std");
const mcp = @import("mcp");

const SlowState = struct {
    started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    saw_cancel: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    reason_len: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    reason_buf: [64]u8 = undefined,
};

fn handleSlowWork(state: *SlowState, ctx: *mcp.RequestContext, _: void) anyerror!mcp.ToolResult {
    state.started.store(true, .release);
    var iter: usize = 0;
    while (iter < 2000) : (iter += 1) {
        if (ctx.isCancelled()) {
            if (ctx.cancel.copyReason(&state.reason_buf)) |r| {
                state.reason_len.store(r.len, .release);
            }
            state.saw_cancel.store(true, .release);
            return error.Cancelled;
        }
        ctx.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    return try mcp.ToolResult.textAlloc(ctx.arena, "finished without cancel");
}

fn runServer(transport: *mcp.MemoryTransport, server: *mcp.Server) void {
    transport.serve(server, "cancel-test") catch {};
}

test "cooperative CancelToken cancels in-flight tools/call via notifications/cancelled" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var state = SlowState{};
    var router = mcp.Router.init(gpa);
    defer router.deinit();

    try router.addToolWithContext(SlowState, void, void, .{
        .name = "slow_work",
        .description = "Long-running cancellable operation",
    }, &state, handleSlowWork);

    var server = mcp.Server.init(gpa, io, &router, .{});
    defer server.deinit();

    const transport = try mcp.MemoryTransport.init(gpa, io);
    defer transport.deinit();

    const srv_thread = try std.Thread.spawn(.{}, runServer, .{ transport, &server });
    defer {
        transport.closeClientToServer();
        srv_thread.join();
    }

    var client = mcp.Client.init(gpa, transport);
    defer client.deinit();

    var r_init = try client.initialize(.{ .name = "cancel-client", .version = "1.0.0" });
    r_init.deinit();
    try client.sendInitialized();

    const req_id = try client.callToolAsync("slow_work", .{}, null);

    // Wait until handler actually starts running.
    var spin: usize = 0;
    while (!state.started.load(.acquire) and spin < 1000) : (spin += 1) {
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(state.started.load(.acquire));

    // Send notifications/cancelled while tool is in-flight.
    try client.cancelRequest(req_id, "operator aborted");

    var resp = try client.readResponseFor(req_id);
    defer resp.deinit();

    try std.testing.expect(resp.value.err != null);
    try std.testing.expectEqual(mcp.jsonrpc.ErrorCode.REQUEST_CANCELLED, resp.value.err.?.code);
    try std.testing.expect(state.saw_cancel.load(.acquire));
    const rlen = state.reason_len.load(.acquire);
    try std.testing.expectEqualStrings("operator aborted", state.reason_buf[0..rlen]);
}

test "cross-session CancelRegistry isolation prevents session B from cancelling or unregistering session A" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Direct registry isolation check with identical requestId across two sessions.
    var reg = mcp.cancel.CancelRegistry.init(gpa);
    defer reg.deinit();

    const tok_a = try reg.register(io, "session-a", .{ .int = 1 });
    const tok_b = try reg.register(io, "session-b", .{ .int = 1 });

    // Session B cancels id=1 -> must NOT affect Session A.
    try std.testing.expect(reg.cancel(io, "session-b", .{ .int = 1 }, "b cancelled"));
    try std.testing.expect(tok_b.isCancelled());
    try std.testing.expect(!tok_a.isCancelled());

    // Session B unregisters id=1 -> Session A must still exist and remain uncancelled.
    reg.unregister(io, "session-b", .{ .int = 1 });
    try std.testing.expect(!tok_a.isCancelled());

    // Null session (stdio) cannot cancel Session A either.
    try std.testing.expect(!reg.cancel(io, null, .{ .int = 1 }, "wrong scope"));
    try std.testing.expect(!tok_a.isCancelled());

    // Session A cancels its own id=1 -> succeeds.
    try std.testing.expect(reg.cancel(io, "session-a", .{ .int = 1 }, "a cancelled"));
    try std.testing.expect(tok_a.isCancelled());
    reg.unregister(io, "session-a", .{ .int = 1 });

    // 2. End-to-end multi-session Server.handleMessage isolation check.
    var state = SlowState{};
    var router = mcp.Router.init(gpa);
    defer router.deinit();
    try router.addToolWithContext(SlowState, void, void, .{
        .name = "slow_work",
        .description = "Long-running cancellable operation",
    }, &state, handleSlowWork);

    var server = mcp.Server.init(gpa, io, &router, .{ .require_initialized = false });
    defer server.deinit();

    const Worker = struct {
        srv: *mcp.Server,
        resp: ?[]u8 = null,

        fn run(self: *@This()) void {
            const req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"slow_work\",\"arguments\":{}}}";
            self.resp = self.srv.handleMessage(req, .{ .session_id = "session-a" }) catch null;
        }
    };

    var w = Worker{ .srv = &server };
    const t = try std.Thread.spawn(.{}, Worker.run, .{&w});
    defer {
        t.join();
        if (w.resp) |r| gpa.free(r);
    }

    var spin: usize = 0;
    while (!state.started.load(.acquire) and spin < 1000) : (spin += 1) {
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(state.started.load(.acquire));

    // Session B sends notifications/cancelled for id=1 -> must NOT cancel Session A!
    const cancel_msg = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1,\"reason\":\"from-b\"}}";
    _ = try server.handleMessage(cancel_msg, .{ .session_id = "session-b" });
    io.sleep(.fromMilliseconds(15), .awake) catch {};
    try std.testing.expect(!state.saw_cancel.load(.acquire));

    // Now Session A cancels its own id=1 -> Session A exits promptly with REQUEST_CANCELLED.
    const cancel_a = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1,\"reason\":\"from-a\"}}";
    _ = try server.handleMessage(cancel_a, .{ .session_id = "session-a" });

    var wait_spin: usize = 0;
    while (!state.saw_cancel.load(.acquire) and wait_spin < 1000) : (wait_spin += 1) {
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(state.saw_cancel.load(.acquire));
    const rlen = state.reason_len.load(.acquire);
    try std.testing.expectEqualStrings("from-a", state.reason_buf[0..rlen]);
}

fn handleFastNoop(ctx: *mcp.RequestContext, _: void) anyerror!mcp.ToolResult {
    return try mcp.ToolResult.textAlloc(ctx.arena, "ok");
}

test "MemoryTransport actively reaps finished worker threads during long-lived session" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var router = mcp.Router.init(gpa);
    defer router.deinit();
    try router.addTool(void, void, .{ .name = "fast", .description = "Fast noop" }, handleFastNoop);

    var server = mcp.Server.init(gpa, io, &router, .{});
    defer server.deinit();

    const transport = try mcp.MemoryTransport.init(gpa, io);
    defer transport.deinit();

    const srv_thread = try std.Thread.spawn(.{}, runServer, .{ transport, &server });
    defer {
        transport.closeClientToServer();
        srv_thread.join();
    }

    var client = mcp.Client.init(gpa, transport);
    defer client.deinit();

    var r_init = try client.initialize(.{ .name = "reap-client", .version = "1.0.0" });
    r_init.deinit();
    try client.sendInitialized();

    for (0..25) |_| {
        var r = try client.callTool("fast", .{}, null);
        defer r.deinit();
        try std.testing.expect(r.value.err == null);
    }

    // Worker threads must have been reaped DURING the session, before transport closes.
    try std.testing.expect(transport.reaped_workers.load(.monotonic) >= 15);
}

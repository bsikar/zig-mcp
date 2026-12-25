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

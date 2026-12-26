const std = @import("std");
const mcp = @import("mcp");

fn readLineAlloc(gpa: std.mem.Allocator, reader: *std.Io.Reader) ![]u8 {
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(gpa);
    while (true) {
        const b = try reader.takeByte();
        if (b == '\n') break;
        if (b != '\r') try line.append(gpa, b);
    }
    return try line.toOwnedSlice(gpa);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var args_it = try init.minimal.args.iterateAllocator(gpa);
    defer args_it.deinit();
    _ = args_it.next(); // argv[0]
    const echo_exe = args_it.next() orelse return error.MissingEchoExeArg;

    var child = try std.process.spawn(io, .{
        .argv = &.{echo_exe},
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });

    const child_in = child.stdin.?;
    const child_out = child.stdout.?;

    var wbuf: [4096]u8 = undefined;
    var rbuf: [4096]u8 = undefined;
    var writer = child_in.writerStreaming(io, &wbuf);
    var reader = child_out.readerStreaming(io, &rbuf);

    // 1. Initialize handshake over real OS pipes.
    const init_req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"pipe-test\",\"version\":\"1.0\"}}}\n";
    try writer.interface.writeAll(init_req);
    try writer.interface.flush();

    const init_line = try readLineAlloc(gpa, &reader.interface);
    defer gpa.free(init_line);
    var init_parsed = try mcp.jsonrpc.parseMessageOwned(gpa, init_line, .{});
    defer init_parsed.deinit();
    if (init_parsed.value != .response or init_parsed.value.response.err != null) {
        return error.InitializeFailed;
    }

    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n");
    try writer.interface.flush();

    // 2. Measure 20 sequential round-trips over real OS pipes (Linux / Windows anonymous pipes).
    const rounds: usize = 20;
    var rtt_ns: [rounds]i96 = undefined;
    for (0..rounds) |i| {
        const req = try std.fmt.allocPrint(
            gpa,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":\"echo\",\"arguments\":{{\"text\":\"msg-{d}\"}}}}}}\n",
            .{ i + 2, i },
        );
        defer gpa.free(req);

        const t0 = std.Io.Timestamp.now(io, .awake);
        try writer.interface.writeAll(req);
        try writer.interface.flush();

        const resp_line = try readLineAlloc(gpa, &reader.interface);
        const t1 = std.Io.Timestamp.now(io, .awake);
        defer gpa.free(resp_line);

        rtt_ns[i] = t0.durationTo(t1).nanoseconds;

        // Verify stdout purity: every single line is valid JSON-RPC 2.0 with exact echo text.
        var parsed = try mcp.jsonrpc.parseMessageOwned(gpa, resp_line, .{});
        defer parsed.deinit();
        if (parsed.value != .response or parsed.value.response.err != null) {
            return error.InvalidPipeResponse;
        }
        const expected = try std.fmt.allocPrint(gpa, "msg-{d}", .{i});
        defer gpa.free(expected);
        const got = parsed.value.response.result.?.object.get("content").?.array.items[0].object.get("text").?.string;
        if (!std.mem.eql(u8, expected, got)) return error.EchoMismatch;
    }

    // Close stdin EOF -> child must exit cleanly with status 0.
    child_in.close(io);
    child.stdin = null;

    const term = try child.wait(io);
    switch (term) {
        .exited => |code| if (code != 0) return error.NonZeroChildExit,
        else => return error.AbnormalChildExit,
    }

    // Sort RTTs and assert median round-trip latency < 10 ms.
    std.mem.sort(i96, &rtt_ns, {}, std.sort.asc(i96));
    const median_ns = rtt_ns[rounds / 2];
    const median_us: i64 = @intCast(@divTrunc(median_ns, 1000));
    std.debug.print("stdio pipe median RTT: {d} us ({d} rounds)\n", .{ median_us, rounds });
    if (median_ns >= 10 * std.time.ns_per_ms) {
        return error.StdioPipeLatencyTooHigh;
    }

    // 3. Broken stdout pipe regression test: close stdout while stdin stays open;
    // child must exit cleanly without deadlocking inside reader_thread.join().
    var child2 = try std.process.spawn(io, .{
        .argv = &.{echo_exe},
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    const c2_in = child2.stdin.?;
    const c2_out = child2.stdout.?;
    var w2 = c2_in.writerStreaming(io, &wbuf);
    var r2 = c2_out.readerStreaming(io, &rbuf);

    try w2.interface.writeAll(init_req);
    try w2.interface.flush();
    const init2 = try readLineAlloc(gpa, &r2.interface);
    gpa.free(init2);

    try w2.interface.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n");
    try w2.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{\"text\":\"pre-close\"}}}\n");
    try w2.interface.flush();
    const echo2 = try readLineAlloc(gpa, &r2.interface);
    gpa.free(echo2);

    // Allow the finished echo worker to mark done, then send ping so serve() reaps it.
    io.sleep(.fromMilliseconds(10), .awake) catch {};
    try w2.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\"}\n");
    try w2.interface.flush();
    const ping2 = try readLineAlloc(gpa, &r2.interface);
    gpa.free(ping2);

    // Close stdout read end while keeping stdin OPEN, then trigger writeFrame failure.
    c2_out.close(io);
    child2.stdout = null;
    try w2.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"ping\"}\n");
    try w2.interface.flush();

    // Child must terminate cleanly even though c2_in is STILL open.
    const term2 = try child2.wait(io);
    if (child2.stdin) |s| {
        s.close(io);
        child2.stdin = null;
    }
    switch (term2) {
        .exited => |code| if (code != 0) return error.NonZeroChildExit,
        else => return error.AbnormalChildExit,
    }
}

const std = @import("std");
const mcp = @import("mcp");

fn sendRawHttp(
    gpa: std.mem.Allocator,
    io: std.Io,
    port: u16,
    raw_req: []const u8,
) ![]u8 {
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var wbuf: [4096]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    try writer.interface.writeAll(raw_req);
    try writer.interface.flush();

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var rbuf: [4096]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    var chunk: [2048]u8 = undefined;
    while (true) {
        const n = reader.interface.readSliceShort(&chunk) catch break;
        if (n == 0) break;
        try out.appendSlice(gpa, chunk[0..n]);
    }
    return try out.toOwnedSlice(gpa);
}

fn findHeaderValue(resp: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitSequence(u8, resp, "\r\n");
    _ = it.next();
    while (it.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

fn serveThreadMain(http_srv: *mcp.StreamableHttpServer) void {
    http_srv.serve() catch {};
}

fn cancellingResourceHandler(
    _: ?*anyopaque,
    ctx: *mcp.RequestContext,
    _: []const u8,
) anyerror![]const mcp.ResourceContents {
    _ = ctx;
    return error.Cancelled;
}

fn cancellingPromptHandler(
    _: ?*anyopaque,
    ctx: *mcp.RequestContext,
    _: ?std.json.ObjectMap,
) anyerror!mcp.protocol.GetPromptResult {
    _ = ctx;
    return error.Cancelled;
}

fn cancellingCompletionHandler(
    _: ?*anyopaque,
    ctx: *mcp.RequestContext,
    _: mcp.protocol.CompletionRef,
    _: mcp.protocol.CompletionArgument,
) anyerror!mcp.protocol.CompletionResult {
    _ = ctx;
    return error.Cancelled;
}

test "matchUriTemplate does not leak on partial match failure" {
    const gpa = std.testing.allocator;
    const res = try mcp.protocol.matchUriTemplate(gpa, "ra8://core/{core}/periph/{block}/regs", "ra8://core/m85/periph/sci0/other");
    try std.testing.expect(res == null);

    const ok = (try mcp.protocol.matchUriTemplate(gpa, "ra8://core/{core}/periph/{block}/regs", "ra8://core/m85/periph/sci0/regs")) orelse return error.TestUnexpectedResult;
    defer gpa.free(ok);
    try std.testing.expectEqual(@as(usize, 2), ok.len);
    try std.testing.expectEqualStrings("m85", mcp.protocol.getTemplateParam(ok, "core") orelse "");
    try std.testing.expectEqualStrings("sci0", mcp.protocol.getTemplateParam(ok, "block") orelse "");
}

test "CancelRegistry unregisterToken prevents duplicate-ID use-after-free and cancels all matches" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var reg = mcp.cancel.CancelRegistry.init(gpa);
    defer reg.deinit();

    const id: mcp.jsonrpc.Id = .{ .int = 42 };
    const tok_a = try reg.register(io, "sess-1", id);
    const tok_b = try reg.register(io, "sess-1", id);

    // Cancel must signal both duplicate entries.
    try std.testing.expect(reg.cancel(io, "sess-1", id, "duplicate-test"));
    try std.testing.expect(tok_a.isCancelled());
    try std.testing.expect(tok_b.isCancelled());

    // Request B finishing first must free only tok_b, leaving tok_a valid.
    reg.unregisterToken(io, tok_b);
    try std.testing.expect(tok_a.isCancelled());
    var reason_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("duplicate-test", tok_a.copyReason(&reason_buf) orelse "");

    reg.unregisterToken(io, tok_a);
}

test "jsonrpc decode rejects non-strict hex, non-finite floats, and cleans up slice on error" {
    const gpa = std.testing.allocator;

    const HexParams = struct {
        addr: u32,
        pub const mcp_meta = .{
            .fields = .{
                .addr = .{ .format = .hex_or_u32 },
            },
        };
    };

    const bad_hex_cases = [_][]const u8{
        "{\"addr\":\"0x\"}",
        "{\"addr\":\"0x_10\"}",
        "{\"addr\":\"0x+10\"}",
        "{\"addr\":\"0x-1\"}",
        "{\"addr\":\"+10\"}",
        "{\"addr\":\"1_0\"}",
    };
    for (bad_hex_cases) |raw| {
        var parsed = try mcp.jsonrpc.parseValueOwned(gpa, raw, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidParams, mcp.jsonrpc.decodeValue(HexParams, gpa, parsed.value));
    }

    const FloatParams = struct { val: f32 };
    const bad_float_cases = [_][]const u8{
        "{\"val\":1e400}",
        "{\"val\":-1e400}",
        "{\"val\":1e40}",
    };
    for (bad_float_cases) |raw| {
        var parsed = try mcp.jsonrpc.parseValueOwned(gpa, raw, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidParams, mcp.jsonrpc.decodeValue(FloatParams, gpa, parsed.value));
    }

    // Decoding a slice of strings where element 2 fails must not leak element 0 or 1 or the slice.
    var bad_slice = try mcp.jsonrpc.parseValueOwned(gpa, "[\"ok-0\",\"ok-1\",123]", .{});
    defer bad_slice.deinit();
    try std.testing.expectError(error.InvalidParams, mcp.jsonrpc.decodeValue([]const []const u8, gpa, bad_slice.value));
}

test "pagination decodeCursor rejects non-canonical signs and underscores" {
    const gpa = std.testing.allocator;
    const cases = [_][]const u8{ "o:+1", "o:1_0", "o:-1", "o:" };
    for (cases) |raw| {
        const enc_len = std.base64.url_safe_no_pad.Encoder.calcSize(raw.len);
        const enc = try gpa.alloc(u8, enc_len);
        defer gpa.free(enc);
        _ = std.base64.url_safe_no_pad.Encoder.encode(enc, raw);
        try std.testing.expectError(error.InvalidCursor, mcp.pagination.decodeCursor(enc));
    }
}

test "server enforces closed lifecycle, subscription cap, and Cancelled error mapping" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var router = mcp.Router.init(gpa);
    defer router.deinit();
    router.enable_resource_subscribe = true;
    try router.addResource(.{ .uri = "ra8://cancel", .name = "cancel" }, null, cancellingResourceHandler);
    try router.addPrompt(.{ .name = "cancel_prompt" }, null, cancellingPromptHandler);
    router.setCompletionHandler(null, cancellingCompletionHandler);

    var server = mcp.Server.init(gpa, io, &router, .{
        .require_initialized = false,
        .max_subscriptions = 2,
    });
    defer server.deinit();

    // Subscription cap enforced (2 allowed, 3rd rejected).
    for (0..2) |i| {
        const req = try std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"resources/subscribe\",\"params\":{{\"uri\":\"ra8://r/{d}\"}}}}", .{ i + 1, i });
        defer gpa.free(req);
        const resp = (try server.handleMessage(req, .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(resp);
        try std.testing.expect(std.mem.indexOf(u8, resp, "\"result\"") != null);
    }
    {
        const req = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"resources/subscribe\",\"params\":{\"uri\":\"ra8://r/overflow\"}}";
        const resp = (try server.handleMessage(req, .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(resp);
        try std.testing.expect(std.mem.indexOf(u8, resp, "\"error\"") != null);
    }

    // error.Cancelled maps to REQUEST_CANCELLED (-32800) on resources/read, prompts/get, completion/complete.
    const cancel_reqs = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"resources/read\",\"params\":{\"uri\":\"ra8://cancel\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"prompts/get\",\"params\":{\"name\":\"cancel_prompt\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"completion/complete\",\"params\":{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"cancel_prompt\"},\"argument\":{\"name\":\"a\",\"value\":\"b\"}}}",
    };
    for (cancel_reqs) |req| {
        const resp = (try server.handleMessage(req, .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(resp);
        try std.testing.expect(std.mem.indexOf(u8, resp, "-32800") != null);
    }

    // Closed lifecycle rejects all requests including initialize and ping.
    var closed_state = std.atomic.Value(u8).init(@backingInt(mcp.server.LifecycleState.closed));
    const ping_resp = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":20,\"method\":\"ping\"}", .{
        .lifecycle_override = &closed_state,
    })) orelse return error.TestUnexpectedResult;
    defer gpa.free(ping_resp);
    try std.testing.expect(std.mem.indexOf(u8, ping_resp, "\"error\"") != null);
}

test "streamable HTTP hardens duplicate headers, percent-encoded token query, port 0, content-type, Last-Event-ID, and max_sessions" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var router = mcp.Router.init(gpa);
    defer router.deinit();
    var server = mcp.Server.init(gpa, io, &router, .{});
    defer server.deinit();

    var http_srv = try mcp.StreamableHttpServer.init(gpa, io, &server, .{
        .listen_address = .{ .ip4 = .loopback(0) },
        .max_sessions = 1,
        .sse_ring_capacity = 0,
    });
    defer http_srv.deinit();
    try http_srv.listen();
    const port = http_srv.boundPort();

    const t = try std.Thread.spawn(.{}, serveThreadMain, .{&http_srv});
    defer {
        http_srv.stop();
        t.join();
    }

    const init_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"t\",\"version\":\"1\"}}}";

    // 1. Duplicate Sec-Fetch-Site with cross-site first, same-origin second MUST still be rejected (403).
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nSec-Fetch-Site: cross-site\r\nSec-Fetch-Site: same-origin\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, init_body.len, init_body },
        );
        defer gpa.free(req);
        const resp = try sendRawHttp(gpa, io, port, req);
        defer gpa.free(resp);
        try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 403"));
    }

    // 2. Duplicate Authorization header rejected (400).
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer a\r\nAuthorization: Bearer b\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, init_body.len, init_body },
        );
        defer gpa.free(req);
        const resp = try sendRawHttp(gpa, io, port, req);
        defer gpa.free(resp);
        try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 400"));
    }

    // 3. Percent-encoded ?%74oken=secret rejected (400).
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp?%74oken=secret HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, init_body.len, init_body },
        );
        defer gpa.free(req);
        const resp = try sendRawHttp(gpa, io, port, req);
        defer gpa.free(resp);
        try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 400"));
    }

    // 4. Port 0 Host header rejected (421).
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:0\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ init_body.len, init_body },
        );
        defer gpa.free(req);
        const resp = try sendRawHttp(gpa, io, port, req);
        defer gpa.free(resp);
        try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 421"));
    }

    // 5. Spoofed Content-Type (text/plain; application/json) rejected (415).
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: text/plain; application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, init_body.len, init_body },
        );
        defer gpa.free(req);
        const resp = try sendRawHttp(gpa, io, port, req);
        defer gpa.free(resp);
        try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 415"));
    }

    // 6. First valid initialize succeeds (200) with ring_capacity=0.
    var sid_owned: []u8 = undefined;
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, init_body.len, init_body },
        );
        defer gpa.free(req);
        const resp = try sendRawHttp(gpa, io, port, req);
        defer gpa.free(resp);
        try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200"));
        const sid = findHeaderValue(resp, "mcp-session-id") orelse return error.TestUnexpectedResult;
        sid_owned = try gpa.dupe(u8, sid);
    }
    defer gpa.free(sid_owned);

    // 7. Second initialize exceeds max_sessions=1 -> 503 Service Unavailable.
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, init_body.len, init_body },
        );
        defer gpa.free(req);
        const resp = try sendRawHttp(gpa, io, port, req);
        defer gpa.free(resp);
        try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 503"));
    }

    // 8. Malformed Last-Event-ID on GET /mcp rejected (400) instead of replaying from 0.
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAccept: text/event-stream\r\nMcp-Session-Id: {s}\r\nLast-Event-ID: not-a-number\r\n\r\n",
            .{ port, sid_owned },
        );
        defer gpa.free(req);
        const resp = try sendRawHttp(gpa, io, port, req);
        defer gpa.free(resp);
        try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 400"));
    }

    // 9. pushSessionEvent with ring_capacity=0 does not retain events or leak.
    _ = try http_srv.pushSessionEvent(sid_owned, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/test\"}");
}

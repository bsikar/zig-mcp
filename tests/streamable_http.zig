const std = @import("std");
const mcp = @import("mcp");

const HttpResp = struct {
    status: u16,
    raw: []u8,
    headers_raw: []const u8,
    body: []const u8,

    fn deinit(self: *HttpResp, allocator: std.mem.Allocator) void {
        allocator.free(self.raw);
    }

    fn getHeader(self: *const HttpResp, name: []const u8) ?[]const u8 {
        var it = std.mem.splitSequence(u8, self.headers_raw, "\r\n");
        _ = it.next(); // status line
        while (it.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), name)) {
                return std.mem.trim(u8, line[colon + 1 ..], " \t");
            }
        }
        return null;
    }
};

fn rawHttpRequest(
    gpa: std.mem.Allocator,
    io: std.Io,
    port: u16,
    raw_req: []const u8,
) !HttpResp {
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var wbuf: [4096]u8 = undefined;
    var rbuf: [4096]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    var r = stream.reader(io, &rbuf);

    try w.interface.writeAll(raw_req);
    try w.interface.flush();

    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(gpa);

    var tmp: [4096]u8 = undefined;
    while (true) {
        const n = r.interface.readSliceShort(&tmp) catch break;
        if (n == 0) break;
        try data.appendSlice(gpa, tmp[0..n]);
    }

    const owned = try data.toOwnedSlice(gpa);
    errdefer gpa.free(owned);

    const sep = std.mem.indexOf(u8, owned, "\r\n\r\n") orelse return error.InvalidHttpResponse;
    const headers_raw = owned[0..sep];
    const body = owned[sep + 4 ..];

    const first_space = std.mem.indexOfScalar(u8, headers_raw, ' ') orelse return error.InvalidHttpResponse;
    const status_str = headers_raw[first_space + 1 .. first_space + 4];
    const status = try std.fmt.parseInt(u16, status_str, 10);

    return .{
        .status = status,
        .raw = owned,
        .headers_raw = headers_raw,
        .body = body,
    };
}

fn verifyAuth(_: ?*anyopaque, auth_header: ?[]const u8) mcp.transport.streamable_http.AuthResult {
    const h = auth_header orelse return .{ .unauthorized = "missing authorization" };
    if (std.mem.eql(u8, h, "Bearer alice-token")) return .{ .ok = "alice" };
    if (std.mem.eql(u8, h, "Bearer bob-token")) return .{ .ok = "bob" };
    return .{ .unauthorized = "invalid token" };
}

fn handleProgressTool(ctx: *mcp.RequestContext, _: void) anyerror!mcp.ToolResult {
    try ctx.reportProgress(1, 2, "halfway");
    try ctx.reportProgress(2, 2, "complete");
    return try mcp.ToolResult.textAlloc(ctx.arena, "streamed ok");
}

fn runHttpThread(http_srv: *mcp.StreamableHttpServer) void {
    http_srv.serve() catch {};
}

const SseClientResult = struct {
    received: std.ArrayList(u8) = .empty,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    connected: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    err_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

fn sseReaderThread(gpa: std.mem.Allocator, io: std.Io, port: u16, req_str: []const u8, res: *SseClientResult) void {
    defer res.done.store(true, .release);
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = addr.connect(io, .{ .mode = .stream }) catch {
        res.err_flag.store(true, .release);
        return;
    };
    defer stream.close(io);

    var wbuf: [2048]u8 = undefined;
    var rbuf: [2048]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    var r = stream.reader(io, &rbuf);

    w.interface.writeAll(req_str) catch {
        res.err_flag.store(true, .release);
        return;
    };
    w.interface.flush() catch {
        res.err_flag.store(true, .release);
        return;
    };

    while (true) {
        const avail = r.interface.peekGreedy(1) catch break;
        const n = avail.len;
        res.received.appendSlice(gpa, avail) catch {
            r.interface.toss(n);
            break;
        };
        r.interface.toss(n);
        res.connected.store(true, .release);
    }
}

test "non-loopback bind without auth callback is refused" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var router = mcp.Router.init(gpa);
    defer router.deinit();
    var server = mcp.Server.init(gpa, io, &router, .{});
    defer server.deinit();

    // 0.0.0.0 without auth_callback MUST fail with AuthRequiredForNonLoopback.
    const bad = mcp.StreamableHttpServer.init(gpa, io, &server, .{
        .listen_address = .{ .ip4 = .unspecified(0) },
        .auth_callback = null,
    });
    try std.testing.expectError(error.AuthRequiredForNonLoopback, bad);

    // Non-loopback WITH auth_callback passes init validation.
    var ok = try mcp.StreamableHttpServer.init(gpa, io, &server, .{
        .listen_address = .{ .ip4 = .unspecified(0) },
        .auth_callback = .{ .verify_fn = verifyAuth },
    });
    ok.deinit();
}

test "Streamable HTTP security checks, CSPRNG session binding, POST SSE, GET Last-Event-ID resume, DELETE" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var router = mcp.Router.init(gpa);
    defer router.deinit();
    try router.addTool(void, void, .{ .name = "progress_op", .description = "Emits progress" }, handleProgressTool);

    var mcp_srv = mcp.Server.init(gpa, io, &router, .{
        .info = .{ .name = "http-test", .version = "0.1.0" },
    });
    defer mcp_srv.deinit();

    var http_srv = try mcp.StreamableHttpServer.init(gpa, io, &mcp_srv, .{
        .listen_address = .{ .ip4 = .loopback(0) },
        .max_body_bytes = 4096,
        .auth_callback = .{ .verify_fn = verifyAuth },
    });
    defer http_srv.deinit();
    try http_srv.listen();
    const port = http_srv.boundPort();

    const srv_thread = try std.Thread.spawn(.{}, runHttpThread, .{&http_srv});
    defer {
        http_srv.stop();
        srv_thread.join();
    }

    const init_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"http-cli\",\"version\":\"1.0\"}}}";

    // 1. Origin: null -> 403 Forbidden
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: null\r\nAuthorization: Bearer alice-token\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, init_body.len, init_body },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 403), resp.status);
    }

    // 2. Evil Origin -> 403 Forbidden
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: https://evil.example\r\nAuthorization: Bearer alice-token\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, init_body.len, init_body },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 403), resp.status);
    }

    // 3. Spoofed Host (DNS rebinding) -> 421 Misdirected Request
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: attacker.example\r\nAuthorization: Bearer alice-token\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ init_body.len, init_body },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 421), resp.status);
    }

    // 4. Sec-Fetch-Site: cross-site -> 403 Forbidden
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nSec-Fetch-Site: cross-site\r\nAuthorization: Bearer alice-token\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, init_body.len, init_body },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 403), resp.status);
    }

    // 5. Query string ?token= -> 400 Bad Request
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp?token=alice-token HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, init_body.len, init_body },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 400), resp.status);
    }

    // 6. Unsupported MCP-Protocol-Version -> 400 Bad Request
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer alice-token\r\nMCP-Protocol-Version: 1999-01-01\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, init_body.len, init_body },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 400), resp.status);
    }

    // 7. Missing auth -> 401 Unauthorized
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, init_body.len, init_body },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }

    // 8. Oversized body (> 4096) -> 413 Payload Too Large before JSON parse
    {
        const big = try gpa.alloc(u8, 5000);
        defer gpa.free(big);
        @memset(big, 'A');
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer alice-token\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, big.len, big },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 413), resp.status);
    }

    // 9. Valid initialize -> 200 OK + 64-hex CSPRNG 256-bit Mcp-Session-Id
    var sid_owned: []u8 = undefined;
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: http://127.0.0.1:{d}\r\nAuthorization: Bearer alice-token\r\nMCP-Protocol-Version: 2025-06-18\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, port, init_body.len, init_body },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const sid = resp.getHeader("mcp-session-id") orelse return error.MissingSessionId;
        try std.testing.expectEqual(@as(usize, 64), sid.len);
        for (sid) |c| {
            try std.testing.expect((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
        }
        sid_owned = try gpa.dupe(u8, sid);
    }
    defer gpa.free(sid_owned);

    // 10. Principal binding: bob cannot use alice's session -> 403 Forbidden
    {
        const ping_body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}";
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer bob-token\r\nMcp-Session-Id: {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, sid_owned, ping_body.len, ping_body },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 403), resp.status);
    }

    // 11. notifications/initialized -> 202 Accepted
    {
        const notif_body = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}";
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer alice-token\r\nMcp-Session-Id: {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, sid_owned, notif_body.len, notif_body },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 202), resp.status);
    }

    // 12. POST with Accept: text/event-stream + progressToken -> upgrades to SSE
    {
        const call_body = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"progress_op\",\"arguments\":{},\"_meta\":{\"progressToken\":\"tok-sse\"}}}";
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer alice-token\r\nMcp-Session-Id: {s}\r\nAccept: application/json, text/event-stream\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, sid_owned, call_body.len, call_body },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const ct = resp.getHeader("content-type") orelse return error.MissingContentType;
        try std.testing.expect(std.mem.indexOf(u8, ct, "text/event-stream") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "notifications/progress") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "streamed ok") != null);
    }

    // 13. GET /mcp resumable SSE via Last-Event-ID + live event + DELETE /mcp teardown
    {
        const e1 = try http_srv.pushSessionEvent(sid_owned, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"data\":\"ev1\"}}");
        _ = try http_srv.pushSessionEvent(sid_owned, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"data\":\"ev2\"}}");
        _ = try http_srv.pushSessionEvent(sid_owned, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"data\":\"ev3\"}}");

        const get_req = try std.fmt.allocPrint(
            gpa,
            "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer alice-token\r\nMcp-Session-Id: {s}\r\nAccept: text/event-stream\r\nLast-Event-ID: {d}\r\n\r\n",
            .{ port, sid_owned, e1 },
        );
        defer gpa.free(get_req);

        var sse_res = SseClientResult{};
        defer sse_res.received.deinit(gpa);

        const sse_t = try std.Thread.spawn(.{}, sseReaderThread, .{ gpa, io, port, get_req, &sse_res });
        var sse_joined = false;
        defer if (!sse_joined) {
            http_srv.stop();
            sse_t.join();
        };

        // Wait until SSE client receives initial replayed bytes.
        var spin: usize = 0;
        while (!sse_res.connected.load(.acquire) and spin < 1000) : (spin += 1) {
            io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        try std.testing.expect(sse_res.connected.load(.acquire));

        // Push a live event while GET SSE is open.
        _ = try http_srv.pushSessionEvent(sid_owned, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"data\":\"ev4-live\"}}");
        io.sleep(.fromMilliseconds(20), .awake) catch {};

        // DELETE /mcp tears down session and terminates the GET SSE stream cleanly!
        const del_req = try std.fmt.allocPrint(
            gpa,
            "DELETE /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer alice-token\r\nMcp-Session-Id: {s}\r\n\r\n",
            .{ port, sid_owned },
        );
        defer gpa.free(del_req);
        var del_resp = try rawHttpRequest(gpa, io, port, del_req);
        defer del_resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 204), del_resp.status);

        sse_t.join();
        sse_joined = true;
        try std.testing.expect(!sse_res.err_flag.load(.acquire));
        const sse_data = sse_res.received.items;
        // Must NOT replay ev1 (already seen via Last-Event-ID), MUST replay ev2, ev3, and live ev4!
        try std.testing.expect(std.mem.indexOf(u8, sse_data, "ev1") == null);
        try std.testing.expect(std.mem.indexOf(u8, sse_data, "ev2") != null);
        try std.testing.expect(std.mem.indexOf(u8, sse_data, "ev3") != null);
        try std.testing.expect(std.mem.indexOf(u8, sse_data, "ev4-live") != null);

        // Deleted session now returns 404 Not Found.
        const ping_body = "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"ping\"}";
        const after_del = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer alice-token\r\nMcp-Session-Id: {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, sid_owned, ping_body.len, ping_body },
        );
        defer gpa.free(after_del);
        var resp_404 = try rawHttpRequest(gpa, io, port, after_del);
        defer resp_404.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 404), resp_404.status);
    }

    // 14. Thread reclamation check: 20 sequential connections must be actively reaped before stop().
    {
        const bad_req = try std.fmt.allocPrint(
            gpa,
            "GET /missing HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n",
            .{port},
        );
        defer gpa.free(bad_req);
        for (0..20) |_| {
            var r = try rawHttpRequest(gpa, io, port, bad_req);
            defer r.deinit(gpa);
            try std.testing.expectEqual(@as(u16, 404), r.status);
        }
        try std.testing.expect(http_srv.reaped_connections.load(.monotonic) >= 15);
    }
}

test "streamable HTTP isLoopbackAddress covers IPv4, IPv6, IPv4-mapped IPv6, and rejects wildcards" {
    try std.testing.expect(mcp.transport.streamable_http.isLoopbackAddress(.{ .ip4 = .loopback(0) }));
    try std.testing.expect(mcp.transport.streamable_http.isLoopbackAddress(.{ .ip4 = .{ .bytes = .{ 127, 0, 0, 2 }, .port = 8080 } }));
    try std.testing.expect(!mcp.transport.streamable_http.isLoopbackAddress(.{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = 8080 } }));
    try std.testing.expect(mcp.transport.streamable_http.isLoopbackAddress(.{ .ip6 = .loopback(0) }));
    try std.testing.expect(mcp.transport.streamable_http.isLoopbackAddress(.{
        .ip6 = .{ .bytes = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1 }, .port = 0 },
    }));
    try std.testing.expect(!mcp.transport.streamable_http.isLoopbackAddress(.{
        .ip6 = .{ .bytes = @splat(0), .port = 8080 },
    }));
}

test "streamable HTTP escapes auth error JSON and rejects ?access_token= query params" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const InjectAuth = struct {
        fn verify(_: ?*anyopaque, auth_hdr: ?[]const u8) mcp.transport.streamable_http.AuthResult {
            if (auth_hdr == null) {
                return .{ .unauthorized = "bad \"quote\" \\ slash\nline" };
            }
            return .{ .forbidden = "denied \"principal\"" };
        }
    };

    var router = mcp.Router.init(gpa);
    defer router.deinit();
    var server = mcp.Server.init(gpa, io, &router, .{});
    defer server.deinit();

    var http_srv = try mcp.StreamableHttpServer.init(gpa, io, &server, .{
        .listen_address = .{ .ip4 = .loopback(0) },
        .auth_callback = .{ .verify_fn = InjectAuth.verify },
    });
    defer http_srv.deinit();
    try http_srv.listen();

    const port = http_srv.boundPort();
    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *mcp.StreamableHttpServer) void {
            s.serve() catch {};
        }
    }.run, .{&http_srv});
    defer {
        http_srv.stop();
        srv_thread.join();
    }

    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{{}}",
            .{port},
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
        var parsed = try mcp.jsonrpc.parseValueOwned(gpa, resp.body, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("bad \"quote\" \\ slash\nline", parsed.value.object.get("error").?.string);
    }

    {
        const req = try std.fmt.allocPrint(
            gpa,
            "GET /mcp?access_token=secret HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAccept: text/event-stream\r\n\r\n",
            .{port},
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 400), resp.status);
    }
}

test "Streamable HTTP rejects duplicate Host/Origin, malformed ports, oversized bodies, and frames multiline SSE safely" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var router = mcp.Router.init(gpa);
    defer router.deinit();
    var server = mcp.Server.init(gpa, io, &router, .{});
    defer server.deinit();

    var http_srv = try mcp.StreamableHttpServer.init(gpa, io, &server, .{
        .listen_address = .{ .ip4 = .loopback(0) },
        .max_body_bytes = 64,
    });
    defer http_srv.deinit();
    try http_srv.listen();

    const port = http_srv.boundPort();
    const srv_thread = try std.Thread.spawn(.{}, runHttpThread, .{&http_srv});
    defer {
        http_srv.stop();
        srv_thread.join();
    }

    // 1. Duplicate Host header smuggling -> 400 Bad Request.
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: evil.example\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{{}}",
            .{port},
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 400), resp.status);
    }

    // 2. Duplicate Origin header smuggling -> 403 Forbidden.
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: https://evil.example\r\nOrigin: http://localhost\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{{}}",
            .{port},
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 403), resp.status);
    }

    // 3. Malformed port tokens (+8080 / 8_080) in Host -> 421 Misdirected Request, Origin -> 403 Forbidden.
    {
        const req = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:+8080\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}";
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 421), resp.status);
    }
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: http://localhost:8_080\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{{}}",
            .{port},
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 403), resp.status);
    }

    // 4. Oversized Content-Length body -> 413 Payload Too Large.
    {
        const big_body: [100]u8 = @splat('x');
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, big_body.len, big_body },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 413), resp.status);
    }

    // 5. Malformed JSON POST body -> 400 Bad Request with JSON-RPC PARSE_ERROR (-32700).
    {
        const bad_json = "{\"jsonrpc\":";
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, bad_json.len, bad_json },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 400), resp.status);
        var parsed = try mcp.jsonrpc.parseMessageOwned(gpa, resp.body, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(i32, mcp.jsonrpc.ErrorCode.PARSE_ERROR), parsed.value.response.err.?.code);
    }

    // 6. Multiline SSE framing splits CRLF, LF, and bare CR (WHATWG SSE 9.2.6).
    {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try mcp.transport.streamable_http.writeSseEvent(&out.writer, 7, "line1\r\nevent: injected\nline3");
        try std.testing.expectEqualStrings(
            "id: 7\ndata: line1\ndata: event: injected\ndata: line3\n\n",
            out.written(),
        );
    }
    {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try mcp.transport.streamable_http.writeSseEvent(&out.writer, 8, "a\r\revent: injected\rdata: b");
        try std.testing.expectEqualStrings(
            "id: 8\ndata: a\ndata: \ndata: event: injected\ndata: data: b\n\n",
            out.written(),
        );
    }
}

test "Streamable HTTP supports 2025-11-25, echoes negotiated version, merges Accept headers, and requires Content-Type" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var router = mcp.Router.init(gpa);
    defer router.deinit();
    try router.addTool(void, void, .{ .name = "progress_op", .description = "Emits progress" }, handleProgressTool);

    var mcp_srv = mcp.Server.init(gpa, io, &router, .{});
    defer mcp_srv.deinit();

    var http_srv = try mcp.StreamableHttpServer.init(gpa, io, &mcp_srv, .{
        .listen_address = .{ .ip4 = .loopback(0) },
    });
    defer http_srv.deinit();
    try http_srv.listen();
    const port = http_srv.boundPort();

    const srv_thread = try std.Thread.spawn(.{}, runHttpThread, .{&http_srv});
    defer {
        http_srv.stop();
        srv_thread.join();
    }

    // 1. Missing Content-Type on non-empty POST -> 415 Unsupported Media Type.
    {
        const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}";
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, body.len, body },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 415), resp.status);
    }

    // 2. MCP-Protocol-Version: 2025-11-25 is accepted and echoed.
    {
        const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"v25\",\"version\":\"1\"}}}";
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nMCP-Protocol-Version: 2025-11-25\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, body.len, body },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("2025-11-25", resp.getHeader("mcp-protocol-version") orelse "");
    }

    // 3. Negotiating 2025-06-18 stores 2025-06-18 on the session and echoes it on subsequent POSTs.
    var sid618: []u8 = undefined;
    {
        const body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"v618\",\"version\":\"1\"}}}";
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nMCP-Protocol-Version: 2025-06-18\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, body.len, body },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("2025-06-18", resp.getHeader("mcp-protocol-version") orelse "");
        sid618 = try gpa.dupe(u8, resp.getHeader("mcp-session-id") orelse return error.MissingSessionId);
    }
    defer gpa.free(sid618);

    {
        const body = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}";
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nMcp-Session-Id: {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, sid618, body.len, body },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 202), resp.status);
        try std.testing.expectEqualStrings("2025-06-18", resp.getHeader("mcp-protocol-version") orelse "");
    }

    // 4. Multiple Accept headers merge so text/event-stream first + application/json second still upgrades POST SSE.
    {
        const body = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"progress_op\",\"arguments\":{},\"_meta\":{\"progressToken\":\"t1\"}}}";
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nMcp-Session-Id: {s}\r\nAccept: text/event-stream\r\nAccept: application/json\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, sid618, body.len, body },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("2025-06-18", resp.getHeader("mcp-protocol-version") orelse "");
        const ct = resp.getHeader("content-type") orelse "";
        try std.testing.expect(std.mem.indexOf(u8, ct, "text/event-stream") != null);
    }
}

test "Streamable HTTP does not leak sessions on invalid initialize and evicts via TTL and LRU" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var router = mcp.Router.init(gpa);
    defer router.deinit();
    var mcp_srv = mcp.Server.init(gpa, io, &router, .{});
    defer mcp_srv.deinit();

    // Part A: Invalid initialize never leaks sessions, and TTL expiry frees max_sessions=1.
    {
        var http_srv = try mcp.StreamableHttpServer.init(gpa, io, &mcp_srv, .{
            .listen_address = .{ .ip4 = .loopback(0) },
            .max_sessions = 1,
            .session_ttl_ms = 30,
        });
        defer http_srv.deinit();
        try http_srv.listen();
        const port = http_srv.boundPort();

        const srv_thread = try std.Thread.spawn(.{}, runHttpThread, .{&http_srv});
        defer {
            http_srv.stop();
            srv_thread.join();
        }

        // Send 3 invalid initialize calls (missing clientInfo) -> must NOT consume session slot.
        const bad_init = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\"}}";
        for (0..3) |_| {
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
            try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"error\"") != null);
        }

        // Valid initialize succeeds because invalid calls leaked 0 slots.
        const good_init = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"c\",\"version\":\"1\"}}}";
        var sid1: []u8 = undefined;
        {
            const req = try std.fmt.allocPrint(
                gpa,
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
                .{ port, good_init.len, good_init },
            );
            defer gpa.free(req);
            var resp = try rawHttpRequest(gpa, io, port, req);
            defer resp.deinit(gpa);
            try std.testing.expectEqual(@as(u16, 200), resp.status);
            sid1 = try gpa.dupe(u8, resp.getHeader("mcp-session-id") orelse return error.MissingSessionId);
        }
        defer gpa.free(sid1);

        // Wait past session_ttl_ms (30ms) -> next initialize evicts expired session and succeeds!
        io.sleep(.fromMilliseconds(60), .awake) catch {};
        {
            const req = try std.fmt.allocPrint(
                gpa,
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
                .{ port, good_init.len, good_init },
            );
            defer gpa.free(req);
            var resp = try rawHttpRequest(gpa, io, port, req);
            defer resp.deinit(gpa);
            try std.testing.expectEqual(@as(u16, 200), resp.status);
        }

        // Expired sid1 now returns 404.
        {
            const ping = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\"}";
            const req = try std.fmt.allocPrint(
                gpa,
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nMcp-Session-Id: {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
                .{ port, sid1, ping.len, ping },
            );
            defer gpa.free(req);
            var resp = try rawHttpRequest(gpa, io, port, req);
            defer resp.deinit(gpa);
            try std.testing.expectEqual(@as(u16, 404), resp.status);
        }
    }

    // Part B: LRU eviction when evict_lru_on_full = true.
    {
        var http_srv = try mcp.StreamableHttpServer.init(gpa, io, &mcp_srv, .{
            .listen_address = .{ .ip4 = .loopback(0) },
            .max_sessions = 1,
            .evict_lru_on_full = true,
        });
        defer http_srv.deinit();
        try http_srv.listen();
        const port = http_srv.boundPort();

        const srv_thread = try std.Thread.spawn(.{}, runHttpThread, .{&http_srv});
        defer {
            http_srv.stop();
            srv_thread.join();
        }

        const good_init = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"c\",\"version\":\"1\"}}}";
        for (0..3) |_| {
            const req = try std.fmt.allocPrint(
                gpa,
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
                .{ port, good_init.len, good_init },
            );
            defer gpa.free(req);
            var resp = try rawHttpRequest(gpa, io, port, req);
            defer resp.deinit(gpa);
            try std.testing.expectEqual(@as(u16, 200), resp.status);
        }
    }
}

test "Streamable HTTP GET SSE keepalive reclaims silently disconnected clients and isolates POST SSE" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var router = mcp.Router.init(gpa);
    defer router.deinit();
    try router.addTool(void, void, .{ .name = "progress_op", .description = "Emits progress" }, handleProgressTool);

    var mcp_srv = mcp.Server.init(gpa, io, &router, .{});
    defer mcp_srv.deinit();

    var http_srv = try mcp.StreamableHttpServer.init(gpa, io, &mcp_srv, .{
        .listen_address = .{ .ip4 = .loopback(0) },
        .max_connections = 2,
        .sse_keepalive_ms = 20,
    });
    defer http_srv.deinit();
    try http_srv.listen();
    const port = http_srv.boundPort();

    const srv_thread = try std.Thread.spawn(.{}, runHttpThread, .{&http_srv});
    defer {
        http_srv.stop();
        srv_thread.join();
    }

    // Initialize session.
    const init_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"sse\",\"version\":\"1\"}}}";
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

    {
        const notif_body = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}";
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nMcp-Session-Id: {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, sid, notif_body.len, notif_body },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 202), resp.status);
    }

    // 1. Open GET SSE stream while POST SSE executes -> GET SSE must NOT receive POST progress/response.
    {
        const get_req = try std.fmt.allocPrint(
            gpa,
            "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nMcp-Session-Id: {s}\r\nAccept: text/event-stream\r\n\r\n",
            .{ port, sid },
        );
        defer gpa.free(get_req);

        var sse_res = SseClientResult{};
        defer sse_res.received.deinit(gpa);
        const sse_t = try std.Thread.spawn(.{}, sseReaderThread, .{ gpa, io, port, get_req, &sse_res });
        var sse_joined = false;
        defer if (!sse_joined) {
            http_srv.stop();
            sse_t.join();
        };

        var spin: usize = 0;
        while (!sse_res.connected.load(.acquire) and spin < 1000) : (spin += 1) {
            io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        try std.testing.expect(sse_res.connected.load(.acquire));

        const call_body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"progress_op\",\"arguments\":{},\"_meta\":{\"progressToken\":\"iso-tok\"}}}";
        const post_req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nMcp-Session-Id: {s}\r\nAccept: text/event-stream\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, sid, call_body.len, call_body },
        );
        defer gpa.free(post_req);
        var post_resp = try rawHttpRequest(gpa, io, port, post_req);
        defer post_resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), post_resp.status);
        try std.testing.expect(std.mem.indexOf(u8, post_resp.body, "streamed ok") != null);

        // Push one genuine server notification and wait briefly, then delete session to close GET SSE cleanly.
        _ = try http_srv.pushSessionEvent(sid, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"data\":\"get-only\"}}");
        io.sleep(.fromMilliseconds(25), .awake) catch {};

        const del_req = try std.fmt.allocPrint(
            gpa,
            "DELETE /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nMcp-Session-Id: {s}\r\n\r\n",
            .{ port, sid },
        );
        defer gpa.free(del_req);
        var del_resp = try rawHttpRequest(gpa, io, port, del_req);
        defer del_resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 204), del_resp.status);

        sse_t.join();
        sse_joined = true;
        try std.testing.expect(std.mem.indexOf(u8, sse_res.received.items, "get-only") != null);
        try std.testing.expect(std.mem.indexOf(u8, sse_res.received.items, "streamed ok") == null);
        try std.testing.expect(std.mem.indexOf(u8, sse_res.received.items, "iso-tok") == null);
    }

    // 2. Silently drop 2 GET SSE clients (filling max_connections=2) -> keepalive must free both slots!
    var sid2: []u8 = undefined;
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
        sid2 = try gpa.dupe(u8, resp.getHeader("mcp-session-id") orelse return error.MissingSessionId);
    }
    defer gpa.free(sid2);

    const get_req2 = try std.fmt.allocPrint(
        gpa,
        "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nMcp-Session-Id: {s}\r\nAccept: text/event-stream\r\n\r\n",
        .{ port, sid2 },
    );
    defer gpa.free(get_req2);

    for (0..2) |_| {
        const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        const stream = try addr.connect(io, .{ .mode = .stream });
        var wbuf: [1024]u8 = undefined;
        var rbuf: [1024]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        var r = stream.reader(io, &rbuf);
        try w.interface.writeAll(get_req2);
        try w.interface.flush();
        // Wait for initial HTTP response headers, then drop the TCP socket abruptly.
        _ = try r.interface.peekGreedy(1);
        stream.close(io);
    }

    // Wait for keepalive ticks to detect both broken sockets and exit their connection threads.
    var wait_ms: usize = 0;
    while (http_srv.active_connections.load(.monotonic) > 0 and wait_ms < 2000) : (wait_ms += 10) {
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 0), http_srv.active_connections.load(.monotonic));

    // Server must still accept new requests cleanly.
    {
        const ping = "{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"ping\"}";
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nMcp-Session-Id: {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, sid2, ping.len, ping },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
    }
}

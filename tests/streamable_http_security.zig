const std = @import("std");
const mcp = @import("mcp");
const helpers = @import("http_test_helpers.zig");

const rawHttpRequest = helpers.rawHttpRequest;
const verifyAuth = helpers.verifyAuth;
const handleProgressTool = helpers.handleProgressTool;
const runHttpThread = helpers.runHttpThread;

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
    const srv_thread = try std.Thread.spawn(.{}, runHttpThread, .{&http_srv});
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

const std = @import("std");
const mcp = @import("mcp");
const helpers = @import("http_test_helpers.zig");

const rawHttpRequest = helpers.rawHttpRequest;
const verifyAuth = helpers.verifyAuth;
const handleProgressTool = helpers.handleProgressTool;
const runHttpThread = helpers.runHttpThread;
const SseClientResult = helpers.SseClientResult;
const sseReaderThread = helpers.sseReaderThread;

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

    // 10. Principal binding: bob cannot use alice's session -> uniform 404 Not Found (no 403/404 oracle)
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
        try std.testing.expectEqual(@as(u16, 404), resp.status);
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

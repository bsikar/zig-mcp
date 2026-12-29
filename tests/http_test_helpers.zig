const std = @import("std");
const mcp = @import("mcp");

pub const HttpResp = struct {
    status: u16,
    raw: []u8,
    headers_raw: []const u8,
    body: []const u8,

    pub fn deinit(self: *HttpResp, allocator: std.mem.Allocator) void {
        allocator.free(self.raw);
    }

    pub fn getHeader(self: *const HttpResp, name: []const u8) ?[]const u8 {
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

pub fn rawHttpRequest(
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

pub fn verifyAuth(_: ?*anyopaque, auth_header: ?[]const u8) mcp.transport.streamable_http.AuthResult {
    const h = auth_header orelse return .{ .unauthorized = "missing authorization" };
    if (std.mem.eql(u8, h, "Bearer alice-token")) return .{ .ok = "alice" };
    if (std.mem.eql(u8, h, "Bearer bob-token")) return .{ .ok = "bob" };
    return .{ .unauthorized = "invalid token" };
}

pub fn handleProgressTool(ctx: *mcp.RequestContext, _: void) anyerror!mcp.ToolResult {
    try ctx.reportProgress(1, 2, "halfway");
    try ctx.reportProgress(2, 2, "complete");
    return try mcp.ToolResult.textAlloc(ctx.arena, "streamed ok");
}

pub fn runHttpThread(http_srv: *mcp.StreamableHttpServer) void {
    http_srv.serve() catch {};
}

pub const SseClientResult = struct {
    received: std.ArrayList(u8) = .empty,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    connected: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    err_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

pub fn sseReaderThread(gpa: std.mem.Allocator, io: std.Io, port: u16, req_str: []const u8, res: *SseClientResult) void {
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

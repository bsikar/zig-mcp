const std = @import("std");
const mcp = @import("zig_mcp");

const EchoParams = struct {
    message: []const u8,

    pub const mcp_meta = .{
        .description = "Echo a message back to the caller",
        .fields = .{
            .message = .{ .description = "Text to echo" },
        },
    };
};

fn handleEcho(ctx: *mcp.RequestContext, params: EchoParams) anyerror!mcp.ToolResult {
    return try mcp.ToolResult.textAlloc(ctx.arena, params.message);
}

fn verifyToken(_: ?*anyopaque, auth_header: ?[]const u8) mcp.AuthResult {
    const hdr = auth_header orelse return .{ .unauthorized = "missing Authorization header" };
    if (std.mem.eql(u8, hdr, "Bearer dev-token")) return .{ .ok = "developer" };
    return .{ .forbidden = "invalid token" };
}

pub fn main(init: std.process.Init) !void {
    var router = mcp.Router.init(init.gpa);
    defer router.deinit();
    try router.addTool(EchoParams, void, .{
        .name = "echo",
        .description = "Echo a message",
    }, handleEcho);

    var server = mcp.Server.init(init.gpa, init.io, &router, .{
        .info = .{ .name = "example-http-mcp", .version = "0.2.1" },
    });
    defer server.deinit();

    var http_srv = try mcp.StreamableHttpServer.init(init.gpa, init.io, &server, .{
        .listen_address = .{ .ip4 = .loopback(8080) },
        .auth_callback = .{ .verify_fn = verifyToken },
    });
    defer http_srv.deinit();
    try http_srv.listen();
    try http_srv.serve();
}

const std = @import("std");
const mcp = @import("mcp");

const EchoParams = struct {
    text: []const u8,
};

fn handleEcho(ctx: *mcp.RequestContext, params: EchoParams) anyerror!mcp.ToolResult {
    return try mcp.ToolResult.textAlloc(ctx.arena, params.text);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var router = mcp.Router.init(gpa);
    defer router.deinit();
    try router.addTool(EchoParams, void, .{
        .name = "echo",
        .description = "Echo input text back",
    }, handleEcho);

    var server = mcp.Server.init(gpa, io, &router, .{
        .info = .{ .name = "zig-mcp-stdio-echo", .version = "0.1.0" },
    });
    defer server.deinit();

    var transport = mcp.StdioTransport.init(gpa, io, .{});
    try transport.serve(&server);
    if (transport.reaped_workers.load(.monotonic) == 0) {
        return error.NoWorkersReaped;
    }
}

const std = @import("std");
const mcp = @import("mcp");

const AddParams = struct {
    a: i64,
    b: i64,

    pub const mcp_meta = .{
        .description = "Add two integers",
        .fields = .{
            .a = .{ .description = "First integer" },
            .b = .{ .description = "Second integer" },
        },
    };
};

fn handleAdd(ctx: *mcp.RequestContext, params: AddParams) anyerror!mcp.ToolResult {
    const sum = std.math.add(i64, params.a, params.b) catch
        return try mcp.ToolResult.errTextAlloc(ctx.arena, "integer overflow");
    const out = try std.fmt.allocPrint(ctx.arena, "{d}", .{sum});
    return try mcp.ToolResult.textAlloc(ctx.arena, out);
}

pub fn main(init: std.process.Init) !void {
    var router = mcp.Router.init(init.gpa);
    defer router.deinit();
    try router.addTool(AddParams, void, .{
        .name = "add",
        .description = "Add two integers",
    }, handleAdd);

    var server = mcp.Server.init(init.gpa, init.io, &router, .{
        .info = .{ .name = "example-mcp", .version = "0.2.1" },
    });
    defer server.deinit();

    var transport = mcp.StdioTransport.init(init.gpa, init.io, .{});
    try transport.serve(&server);
}

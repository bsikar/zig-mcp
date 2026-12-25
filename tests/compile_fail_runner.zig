const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var args_it = try init.minimal.args.iterateAllocator(gpa);
    defer args_it.deinit();
    _ = args_it.next(); // argv[0]
    const zig_exe = args_it.next() orelse return error.MissingZigExe;
    const mcp_root = args_it.next() orelse return error.MissingMcpRoot;
    const bad_test = args_it.next() orelse return error.MissingBadTest;

    const mcp_mod_arg = try std.fmt.allocPrint(gpa, "-Mmcp={s}", .{mcp_root});
    defer gpa.free(mcp_mod_arg);
    const root_mod_arg = try std.fmt.allocPrint(gpa, "-Mroot={s}", .{bad_test});
    defer gpa.free(root_mod_arg);

    const res = try std.process.run(gpa, io, .{
        .argv = &.{
            zig_exe,
            "test",
            "--dep",
            "mcp",
            root_mod_arg,
            mcp_mod_arg,
        },
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    const failed_as_expected = switch (res.term) {
        .exited => |code| code != 0,
        else => false,
    };
    if (!failed_as_expected) {
        std.debug.print("EXPECTED compile error for bad mcp_meta field, but compilation succeeded!\n", .{});
        return error.CompileFailDidNotTrigger;
    }
    if (std.mem.indexOf(u8, res.stderr, "mcp_meta.fields references unknown field 'addr_typo'") == null) {
        std.debug.print("Unexpected compiler stderr:\n{s}\n", .{res.stderr});
        return error.UnexpectedCompileErrorMessage;
    }
}

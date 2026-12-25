const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Pure target-agnostic module (zero-option rule for Zig 0.17.0 diamond deduplication).
    const mcp_mod = b.addModule("mcp", .{
        .root_source_file = b.path("src/root.zig"),
    });

    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    _ = mcp_mod;

    const test_step = b.step("test", "Run zig-mcp unit and conformance tests");
    test_step.dependOn(&run_unit_tests.step);
}

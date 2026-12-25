const std = @import("std");

pub fn build(b: *std.Build) void {
    // Pure target-agnostic module (zero-option rule for Zig 0.17.0 diamond deduplication).
    const mcp_mod = b.addModule("mcp", .{
        .root_source_file = b.path("src/root.zig"),
    });

    if (b.dep_prefix.len != 0) return;

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const test_step = b.step("test", "Run zig-mcp unit, conformance, security, fuzz, and pipe latency tests");

    // 1. Internal unit tests + refAllDecls
    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);

    // 2. Integration & conformance test suites
    const suite_files = [_][]const u8{
        "tests/schema_test.zig",
        "tests/lifecycle_test.zig",
        "tests/cancellation_test.zig",
        "tests/streamable_http_test.zig",
        "tests/jsonrpc_fuzz_test.zig",
        "tests/hardening_audit_test.zig",
    };

    for (suite_files) |file_path| {
        const mod = b.createModule(.{
            .root_source_file = b.path(file_path),
            .target = target,
            .optimize = optimize,
        });
        mod.addImport("mcp", mcp_mod);
        const t = b.addTest(.{ .root_module = mod });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // 3. Compile-fail verification for misspelled `mcp_meta.fields`
    const cf_exe = b.addExecutable(.{
        .name = "compile_fail_runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/compile_fail_runner.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const run_cf = b.addRunArtifact(cf_exe);
    run_cf.addArg(b.graph.zig_exe);
    run_cf.addFileArg(b.path("src/root.zig"));
    run_cf.addFileArg(b.path("tests/compile_fail_bad_meta.zig"));
    test_step.dependOn(&run_cf.step);

    // 4. Cross-platform OS pipe stdio round-trip & latency (<10 ms) test
    const echo_mod = b.createModule(.{
        .root_source_file = b.path("tests/stdio_echo_server.zig"),
        .target = target,
        .optimize = optimize,
    });
    echo_mod.addImport("mcp", mcp_mod);
    const echo_exe = b.addExecutable(.{
        .name = "stdio_echo_server",
        .root_module = echo_mod,
    });

    const pipe_mod = b.createModule(.{
        .root_source_file = b.path("tests/stdio_pipe_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    pipe_mod.addImport("mcp", mcp_mod);
    const pipe_exe = b.addExecutable(.{
        .name = "stdio_pipe_test",
        .root_module = pipe_mod,
    });
    const run_pipe = b.addRunArtifact(pipe_exe);
    run_pipe.addArtifactArg(echo_exe);
    test_step.dependOn(&run_pipe.step);
}

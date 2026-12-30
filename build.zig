const std = @import("std");

pub fn build(b: *std.Build) void {
    // Pure target-agnostic module (zero-option rule for Zig 0.17.0 diamond deduplication).
    const mcp_mod = b.addModule("mcp", .{
        .root_source_file = b.path("src/root.zig"),
    });
    // Also expose under package name `zig_mcp` pointing to the exact same module instance
    // (consistent with the RA8 ecosystem `pkg_name == module_name` convention).
    b.modules.put(b.graph.arena, b.graph.dupeString("zig_mcp"), mcp_mod) catch @panic("OOM");

    if (b.dep_prefix.len != 0) return;

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Compiled examples (wired into default `zig build` so bare `zig build` validates
    // library and README example compilation instead of acting as a silent no-op).
    const examples_step = b.step("examples", "Compile stdio and Streamable HTTP example servers");
    const example_specs = [_]struct { name: []const u8, path: []const u8 }{
        .{ .name = "stdio_server_example", .path = "examples/stdio_server.zig" },
        .{ .name = "streamable_http_server_example", .path = "examples/streamable_http_server.zig" },
    };
    for (example_specs) |ex| {
        const ex_mod = b.createModule(.{
            .root_source_file = b.path(ex.path),
            .target = target,
            .optimize = optimize,
        });
        ex_mod.addImport("mcp", mcp_mod);
        ex_mod.addImport("zig_mcp", mcp_mod);
        const ex_exe = b.addExecutable(.{
            .name = ex.name,
            .root_module = ex_mod,
        });
        const install_ex = b.addInstallArtifact(ex_exe, .{});
        examples_step.dependOn(&install_ex.step);
        b.getInstallStep().dependOn(&install_ex.step);
    }

    const test_step = b.step("test", "Run zig-mcp unit, conformance, security, fuzz, and pipe latency tests");
    test_step.dependOn(examples_step);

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
        "tests/lifecycle.zig",
        "tests/cancellation.zig",
        "tests/streamable_http_security.zig",
        "tests/streamable_http_sessions.zig",
        "tests/hardening_audit.zig",
        "tests/conformance_fuzz.zig",
        "tests/audit_remediation.zig",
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
        .root_source_file = b.path("tests/stdio_pipe.zig"),
        .target = target,
        .optimize = optimize,
    });
    pipe_mod.addImport("mcp", mcp_mod);
    const pipe_exe = b.addExecutable(.{
        .name = "stdio_pipe",
        .root_module = pipe_mod,
    });
    const run_pipe = b.addRunArtifact(pipe_exe);
    run_pipe.addArtifactArg(echo_exe);
    test_step.dependOn(&run_pipe.step);
}

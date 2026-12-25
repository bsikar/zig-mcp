# zig-mcp

Pure-Zig (`0.17.0`, zero external dependencies) Model Context Protocol (`2025-11-25`) library
used by [bsikar/ra8-emulator](https://github.com/bsikar/ra8-emulator),
[bsikar/ra8-firmware](https://github.com/bsikar/ra8-firmware), and
[bsikar/ra8-ereader](https://github.com/bsikar/ra8-ereader).

## How to Use

Fetch and pin `v0.1.1` in `build.zig.zon` (`.fingerprint = 0x1c29ab0b7cd289da`, `.dependencies = .{}`):

```bash
zig fetch --save https://github.com/bsikar/zig-mcp/archive/refs/tags/v0.1.1.tar.gz
```

Wire the module in `build.zig` with empty dependency options so Zig `0.17.0` deduplicates the `mcp` module cleanly:

```zig
const mcp = b.dependency("zig_mcp", .{}).module("mcp");
exe.root_module.addImport("mcp", mcp);
```

Minimal typed tool (with `mcp_meta`) served over stdio transport:

```zig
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
    const out = try std.fmt.allocPrint(ctx.arena, "{d}", .{params.a + params.b});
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
        .info = .{ .name = "example-mcp", .version = "0.1.1" },
    });
    defer server.deinit();

    var transport = mcp.StdioTransport.init(init.gpa, init.io, .{});
    try transport.serve(&server);
}
```

## Features

- Full MCP `2025-11-25` lifecycle and primitives (tools, resources, resource templates, prompts, completions, logging, progress, cancellation, pagination)
- Comptime Draft 2020-12 JSON Schema generation with `mcp_meta` compile-time field verification
- Bounded iterative JSON-RPC 2.0 parser (`max_depth`, `max_keys`, `max_array_items`, streaming `max_bytes` before parse)
- Cross-platform NDJSON stdio transport (dedicated blocking stdin reader thread + `std.Io.Queue`, LF/CRLF-parity `max_line_bytes`, bounded concurrent tool-call workers)
- Streamable HTTP `/mcp` transport with SSE (`X-Accel-Buffering: no`), `Last-Event-ID` resume, 256-bit CSPRNG `Mcp-Session-Id`, `Origin`/`Host`/`Sec-Fetch-Site` validation, `?token=`/`?access_token=` rejection, and mandatory non-loopback `auth_callback`
- In-memory duplex transport + `mcp.Client` for deterministic testing

## Testing

Runs unit tests, schema/lifecycle/cancellation/HTTP suites, JSON-RPC adversarial fuzz tests,
comptime `mcp_meta` compile-fail verification, and an OS-pipe stdio round-trip latency check:

```bash
zig build test --summary all
```

## Ecosystem

Part of the RA8 Zig stack alongside [bsikar/fw-rpc](https://github.com/bsikar/fw-rpc),
[bsikar/ra8-target-model](https://github.com/bsikar/ra8-target-model),
[bsikar/ra8-firmware](https://github.com/bsikar/ra8-firmware),
[bsikar/ra8-emulator](https://github.com/bsikar/ra8-emulator), and
[bsikar/ra8-ereader](https://github.com/bsikar/ra8-ereader).

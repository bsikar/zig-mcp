# zig-mcp

[![CI](https://img.shields.io/github/actions/workflow/status/bsikar/zig-mcp/ci.yml?branch=main&label=CI)](https://github.com/bsikar/zig-mcp/actions/workflows/ci.yml)
![Zig 0.17.0](https://img.shields.io/badge/Zig-0.17.0-f7a41d)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Zero-dependency Zig (`0.17.0`) Model Context Protocol (`2025-11-25`) library used by [bsikar/ra8-emulator](https://github.com/bsikar/ra8-emulator), [bsikar/ra8-dap-ereader](https://github.com/bsikar/ra8-dap-ereader), and [bsikar/ra8-espresso-controller](https://github.com/bsikar/ra8-espresso-controller).

## Usage

```bash
zig fetch --save https://github.com/bsikar/zig-mcp/archive/refs/tags/v0.2.1.tar.gz
```

```zig
// build.zig (`.module("zig_mcp")` and `.module("mcp")` are aliases)
exe.root_module.addImport("mcp", b.dependency("zig_mcp", .{}).module("zig_mcp"));
```

Minimal stdio MCP server (see [examples/stdio_server.zig](examples/stdio_server.zig) for `mcp_meta` and [examples/streamable_http_server.zig](examples/streamable_http_server.zig) for authenticated Streamable HTTP + SSE):

```zig
const std = @import("std");
const mcp = @import("mcp");
const AddParams = struct { a: i64, b: i64 };

fn handleAdd(ctx: *mcp.RequestContext, p: AddParams) anyerror!mcp.ToolResult {
    const sum = std.math.add(i64, p.a, p.b) catch
        return try mcp.ToolResult.errTextAlloc(ctx.arena, "integer overflow");
    return try mcp.ToolResult.textAlloc(ctx.arena, try std.fmt.allocPrint(ctx.arena, "{d}", .{sum}));
}

pub fn main(init: std.process.Init) !void {
    var router = mcp.Router.init(init.gpa);
    defer router.deinit();
    try router.addTool(AddParams, void, .{ .name = "add", .description = "Add two integers" }, handleAdd);
    var server = mcp.Server.init(init.gpa, init.io, &router, .{ .info = .{ .name = "example-mcp", .version = "0.2.1" } });
    defer server.deinit();
    var transport = mcp.StdioTransport.init(init.gpa, init.io, .{});
    try transport.serve(&server);
}
```

## Features

- **MCP `2025-11-25` primitives:** Lifecycle, tools, resources, resource templates, prompts, completions, logging, progress, cancellation, and pagination.
- **Comptime JSON Schema:** Draft 2020-12 schema generation from Zig structs with compile-time `mcp_meta` field validation.
- **Bounded JSON-RPC 2.0:** Iterative parser with configurable depth, key, array, and byte limits.
- **Transports:** Cross-platform NDJSON stdio transport, Streamable HTTP `/mcp` with SSE resume, session IDs, Origin/Host checks, and mandatory non-loopback auth, plus in-memory duplex + `mcp.Client` for testing.

On Linux/macOS, `StreamableHttpServer` enforces read/write deadline watchdogs; on Windows, front untrusted deployments with a TLS reverse proxy that enforces socket timeouts.

## Build & Test

Requires Zig `0.17.0`:

```bash
zig build
zig build test --summary all
```

Part of the [RA8 ecosystem](https://github.com/search?q=user%3Absikar+topic%3Ara8&type=repositories).

## License

MIT. See [`LICENSE`](LICENSE).

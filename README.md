# zig-mcp

[![CI](https://img.shields.io/github/actions/workflow/status/bsikar/zig-mcp/ci.yml?branch=main&label=CI)](https://github.com/bsikar/zig-mcp/actions/workflows/ci.yml)
![Zig 0.17.0](https://img.shields.io/badge/Zig-0.17.0-f7a41d)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Pure-Zig (`0.17.0`, zero external dependencies) Model Context Protocol (`2025-11-25`) library
used by [bsikar/ra8-emulator](https://github.com/bsikar/ra8-emulator) and
[bsikar/ra8-dap-ereader](https://github.com/bsikar/ra8-dap-ereader).

## How to Use

Fetch and pin `v0.2.1` in `build.zig.zon`:

```bash
zig fetch --save https://github.com/bsikar/zig-mcp/archive/refs/tags/v0.2.1.tar.gz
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
        .info = .{ .name = "example-mcp", .version = "0.2.1" },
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

## RA8 Ecosystem

| Repository | Description |
| :--- | :--- |
| [`bsikar/ra8-firmware`](https://github.com/bsikar/ra8-firmware) | Pure-Zig bare-metal firmware for Renesas RA MCUs (`EK-RA8D2`, `FPB-RA8E1`, `FPB-RA4T1`, `RA8P1`): register-level HAL, first-party RTOS/USB/TCP-IP/BLE/TLS stacks, EIL & HIL |
| [`bsikar/ra8-emulator`](https://github.com/bsikar/ra8-emulator) | Cortex-M85/M55/M33 emulator & time-travel debugger in Zig (Ethos-U55 NPU, GDB/DAP, WebSocket RPC, MCP) |
| [`bsikar/ra8-hardware`](https://github.com/bsikar/ra8-hardware) | Rev 1.1 RA8P1 6" E-Ink e-reader, audiophile DAP & 12 MP camera open-hardware design (23 KiCad sheets, 16-layer PCB, `ngspice` sims, CNC enclosure) |
| [`bsikar/ra8-dap-ereader`](https://github.com/bsikar/ra8-dap-ereader) | Dual-core RA8P1 e-reader & audiophile DAP product firmware, board BSP, first-party `fw_os` apps, and 25-IC `ra8-emulator` virtual twin |
| [`bsikar/ra8-ci`](https://github.com/bsikar/ra8-ci) | Self-hosted multi-tier GitHub Actions scale-set plane (Azure, GCP Spot, Proxmox, Hyper-V), shared Zig cache, telemetry dashboard & leased HIL bench |
| [`bsikar/ra8-vscode`](https://github.com/bsikar/ra8-vscode) | Lean VS Code companion extension for `ra8-emulator` (DAP debugger, live GLCDC/e-paper board panel, target UART) |
| [`bsikar/ra8-target-model`](https://github.com/bsikar/ra8-target-model) | Pure-Zig zero-dependency Renesas RA (RA8/RA4) target memory map, bus, device & seam symbol model |
| [`bsikar/fw-rpc`](https://github.com/bsikar/fw-rpc) | Freestanding zero-heap Zig RPC core shared by `ra8-firmware`, `ra8-emulator`, and `ra8-dap-ereader` |
| [`bsikar/zig-mcp`](https://github.com/bsikar/zig-mcp) | Zero-dependency pure-Zig Model Context Protocol (MCP 2025-11-25) server SDK (stdio & Streamable HTTP/SSE) |
| [`bsikar/fw-pdf`](https://github.com/bsikar/fw-pdf) | Standalone freestanding zero-heap Zig PDF 1.7/2.0 & DjVu rendering engine |
| [`bsikar/fw-translate`](https://github.com/bsikar/fw-translate) | Standalone freestanding zero-heap Zig offline manga/comic translation runtime (Cortex-M85 / Ethos-U55) & model/eval tools |

## License

MIT. See [`LICENSE`](LICENSE).

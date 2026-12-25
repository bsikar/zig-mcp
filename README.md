# zig-mcp

Zero-dependency pure-Zig `0.17.0` SDK for the Model Context Protocol (**MCP `2025-06-18`**).

- Strictly zero external dependencies (`.dependencies = .{}`)
- Pure target-agnostic `mcp` module (`b.addModule("mcp", ...)`) for clean Zig package diamond deduplication
- Full MCP `2025-06-18` protocol coverage (tools, resources, URI templates, subscriptions, prompts, completions, logging, progress, cancellation, pagination)
- Comptime Draft 2020-12 JSON Schema generation with `mcp_meta` compile-time field verification
- Bounded iterative JSON-RPC 2.0 parser (`max_depth`, `max_keys`, `max_array_items`, streaming `max_bytes` before parse)
- Cross-platform NDJSON stdio transport (dedicated blocking stdin reader thread + `std.Io.Queue`, LF/CRLF-parity `max_line_bytes`, bounded concurrent tool-call workers)
- Streamable HTTP `/mcp` transport with SSE (`X-Accel-Buffering: no`), `Last-Event-ID` resume, 256-bit CSPRNG `Mcp-Session-Id`, `Origin`/`Host`/`Sec-Fetch-Site` validation, `?token=`/`?access_token=` rejection, and mandatory non-loopback `auth_callback`
- In-memory duplex transport + `mcp.Client` for deterministic testing

## Usage

Pin in `build.zig.zon` (`.fingerprint = 0x1c29ab0b7cd289da`, `.dependencies = .{}`)
and import with empty dependency options so Zig `0.17.0` deduplicates the `mcp` module cleanly:

```zig
const mcp = b.dependency("zig_mcp", .{}).module("mcp");
```

## Testing

Runs unit tests, schema/lifecycle/cancellation/HTTP suites, JSON-RPC adversarial fuzz tests,
comptime `mcp_meta` compile-fail verification, and an OS-pipe stdio round-trip latency check:

```bash
zig build test --summary all
```

# zig-mcp

Zero-dependency pure-Zig `0.17.0` SDK for the Model Context Protocol (**MCP `2025-06-18`**).

- Strictly zero external dependencies (`.dependencies = .{}`)
- Pure target-agnostic `mcp` module (`b.addModule("mcp", ...)`) for clean Zig package diamond deduplication
- Full MCP `2025-06-18` protocol coverage (tools, resources, URI templates, subscriptions, prompts, completions, logging, progress, cancellation, pagination)
- Comptime Draft 2020-12 JSON Schema generation with `mcp_meta` compile-time field verification
- Bounded iterative JSON-RPC 2.0 parser (`max_depth`, `max_keys`, streaming payload limit before parse)
- Cross-platform NDJSON stdio transport (dedicated blocking stdin reader thread + `std.Io.Queue`)
- Streamable HTTP `/mcp` transport with SSE, `Last-Event-ID` resume, 256-bit CSPRNG `Mcp-Session-Id`, `Origin`/`Host`/`Sec-Fetch-Site` validation, and mandatory non-loopback auth
- In-memory duplex transport + `mcp.Client` for deterministic testing

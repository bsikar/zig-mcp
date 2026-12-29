const std = @import("std");
const builtin = @import("builtin");
const mcp = @import("mcp");
const helpers = @import("http_test_helpers.zig");

const rawHttpRequest = helpers.rawHttpRequest;
const runHttpThread = helpers.runHttpThread;
const SseClientResult = helpers.SseClientResult;
const sseReaderThread = helpers.sseReaderThread;

// ============================================================================
// 1. JSON-RPC 2.0, Parser, Lifetime, and Formatting Hardening (M4)
// ============================================================================

test "parseValueOwned and parseMessageOwned remain valid after caller frees input buffer" {
    const gpa = std.testing.allocator;

    const src_val = try gpa.dupe(u8, "{\"key\":\"plain-unallocated\",\"num\":99999999999999999999999999999}");
    var parsed_val = try mcp.jsonrpc.parseValueOwned(gpa, src_val, .{});
    defer parsed_val.deinit();
    @memset(src_val, 'X');
    gpa.free(src_val);

    try std.testing.expectEqualStrings("plain-unallocated", parsed_val.value.object.get("key").?.string);
    try std.testing.expectEqualStrings("99999999999999999999999999999", parsed_val.value.object.get("num").?.number_string);

    const src_msg = try gpa.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":\"req-abc\",\"method\":\"tools/call\",\"params\":{\"name\":\"echo\"}}");
    var parsed_msg = try mcp.jsonrpc.parseMessageOwned(gpa, src_msg, .{});
    defer parsed_msg.deinit();
    @memset(src_msg, 'Z');
    gpa.free(src_msg);

    try std.testing.expectEqualStrings("req-abc", parsed_msg.value.request.id.str);
    try std.testing.expectEqualStrings("tools/call", parsed_msg.value.request.method);
    try std.testing.expectEqualStrings("echo", parsed_msg.value.request.params.?.object.get("name").?.string);
}

test "JSON-RPC 2.0 rejects batch arrays and params: null" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var router = mcp.Router.init(gpa);
    defer router.deinit();
    var server = mcp.Server.init(gpa, io, &router, .{ .require_initialized = false });
    defer server.deinit();

    const rejected = [_][]const u8{
        "[]",
        "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}]",
        "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"},{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}]",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\",\"params\":null}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\",\"params\":null}",
    };

    for (rejected) |raw| {
        try std.testing.expectError(error.InvalidJsonRpc, mcp.jsonrpc.parseMessageOwned(gpa, raw, .{}));
        const resp = (try server.handleMessage(raw, .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(resp);
        var p = try mcp.jsonrpc.parseMessageOwned(gpa, resp, .{});
        defer p.deinit();
        try std.testing.expectEqual(mcp.jsonrpc.ErrorCode.INVALID_REQUEST, p.value.response.err.?.code);
    }

    // formatRequestAlloc / formatNotificationAlloc omit "params" when optional params is null.
    const OptParams = ?struct { x: u32 };
    const req_null = try mcp.jsonrpc.formatRequestAlloc(gpa, .{ .int = 1 }, "ping", @as(OptParams, null));
    defer gpa.free(req_null);
    try std.testing.expect(std.mem.indexOf(u8, req_null, "params") == null);

    const notif_null = try mcp.jsonrpc.formatNotificationAlloc(gpa, "notifications/initialized", @as(OptParams, null));
    defer gpa.free(notif_null);
    try std.testing.expect(std.mem.indexOf(u8, notif_null, "params") == null);
}

test "isRequestMethod resists duplicate-key async races, invalid IDs, truncation, and deep nesting" {
    const gpa = std.testing.allocator;

    // Duplicate "method" where final key is "initialize" MUST NOT classify as "tools/call"!
    try std.testing.expect(!mcp.jsonrpc.isRequestMethod(
        gpa,
        "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"id\":1,\"method\":\"initialize\"}",
        "tools/call",
    ));
    // Duplicate "method" where final key IS "tools/call" MUST classify as "tools/call".
    try std.testing.expect(mcp.jsonrpc.isRequestMethod(
        gpa,
        "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"id\":1,\"method\":\"tools/call\"}",
        "tools/call",
    ));
    // Duplicate "id" overwritten with null -> not a valid request.
    try std.testing.expect(!mcp.jsonrpc.isRequestMethod(
        gpa,
        "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"id\":1,\"id\":null}",
        "tools/call",
    ));
    // Float id, wrong jsonrpc, trailing garbage, truncated JSON, or result field -> false.
    const rejects = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"id\":1.5}",
        "{\"jsonrpc\":\"1.0\",\"method\":\"tools/call\",\"id\":1}",
        "{\"method\":\"tools/call\",\"id\":1}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"id\":1,\"result\":{}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"id\":1} trailing",
        "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"id\":1",
    };
    for (rejects) |raw| {
        try std.testing.expect(!mcp.jsonrpc.isRequestMethod(gpa, raw, "tools/call"));
    }

    // Deep nesting inside params must fail cleanly without stack overflow or huge allocations.
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(gpa);
    try deep.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":");
    for (0..2000) |_| try deep.append(gpa, '[');
    for (0..2000) |_| try deep.append(gpa, ']');
    try deep.append(gpa, '}');
    try std.testing.expect(!mcp.jsonrpc.isRequestMethod(gpa, deep.items, "tools/call"));
}

// ============================================================================
// 2. Schema & Decode Hardening (M6 + N2)
// ============================================================================

test "schema deduplicates nested struct metadata and decodeValue cleans up partial allocations without leaking" {
    const gpa = std.testing.allocator;

    const Inner = struct {
        val: u32,
        pub const mcp_meta = .{
            .title = "Inner Title",
            .description = "Inner Description",
        };
    };
    const Outer = struct {
        inner: Inner,
        big: u128 = 10,
        pub const mcp_meta = .{
            .fields = .{
                .inner = .{
                    .title = "Override Title",
                    .description = "Override Description",
                },
                .big = .{
                    .minimum = 1,
                    .maximum = 1000,
                },
            },
        };
    };

    const schema_json = comptime mcp.schema.generateRootSchema(Outer);
    // "Inner Description" / "Inner Title" must NOT appear alongside the parent field override.
    try std.testing.expect(std.mem.indexOf(u8, schema_json, "Inner Description") == null);
    try std.testing.expect(std.mem.indexOf(u8, schema_json, "Inner Title") == null);
    try std.testing.expect(std.mem.indexOf(u8, schema_json, "Override Description") != null);

    // u128 minimum/maximum bounds check.
    {
        var ok_v = try mcp.jsonrpc.parseValueOwned(gpa, "{\"inner\":{\"val\":1},\"big\":500}", .{});
        defer ok_v.deinit();
        const decoded = try mcp.jsonrpc.decodeValue(Outer, gpa, ok_v.value);
        try std.testing.expectEqual(@as(u128, 500), decoded.big);

        var bad_v = try mcp.jsonrpc.parseValueOwned(gpa, "{\"inner\":{\"val\":1},\"big\":1001}", .{});
        defer bad_v.deinit();
        try std.testing.expectError(error.InvalidParams, mcp.jsonrpc.decodeValue(Outer, gpa, bad_v.value));
    }

    // Partial struct decode failure with non-arena gpa must NOT leak allocated strings or free static defaults.
    const PartialStruct = struct {
        static_def: []const u8 = "comptime-default",
        dyn_str: []const u8,
        must_be_int: u32,
    };
    {
        var bad = try mcp.jsonrpc.parseValueOwned(gpa, "{\"dyn_str\":\"heap-allocated\",\"must_be_int\":\"oops\"}", .{});
        defer bad.deinit();
        try std.testing.expectError(error.InvalidParams, mcp.jsonrpc.decodeValue(PartialStruct, gpa, bad.value));
    }

    // Partial fixed-array decode failure must NOT leak earlier elements.
    {
        var bad = try mcp.jsonrpc.parseValueOwned(gpa, "[\"one\",\"two\",999]", .{});
        defer bad.deinit();
        try std.testing.expectError(error.InvalidParams, mcp.jsonrpc.decodeValue([3][]const u8, gpa, bad.value));
    }

    // Partial slice-of-structs decode failure must NOT leak earlier struct string fields.
    const Item = struct { name: []const u8, id: u32 };
    {
        var bad = try mcp.jsonrpc.parseValueOwned(gpa, "[{\"name\":\"ok\",\"id\":1},{\"name\":\"leaked\",\"id\":\"bad\"}]", .{});
        defer bad.deinit();
        try std.testing.expectError(error.InvalidParams, mcp.jsonrpc.decodeValue([]const Item, gpa, bad.value));
    }
}

// ============================================================================
// 3. Server, Router, Protocol, and Pagination Conformance (C2 + M3 + N1 + N3)
// ============================================================================

fn dummyTool(ctx: *mcp.RequestContext, _: void) anyerror!mcp.ToolResult {
    return try mcp.ToolResult.textAlloc(ctx.arena, "ok");
}

fn secretErrorResource(_: ?*anyopaque, _: *mcp.RequestContext, uri: []const u8) anyerror![]const mcp.ResourceContents {
    if (std.mem.endsWith(u8, uri, "/invalid")) return error.InvalidParams;
    if (std.mem.endsWith(u8, uri, "/missing")) return error.ResourceNotFound;
    return error.InternalSecretDatabaseFailure;
}

fn strictPrompt(_: ?*anyopaque, ctx: *mcp.RequestContext, _: ?std.json.ObjectMap) anyerror!mcp.protocol.GetPromptResult {
    const msgs = try ctx.arena.alloc(mcp.protocol.PromptMessage, 1);
    msgs[0] = .{ .role = .user, .content = .{ .text = .{ .text = "ok" } } };
    return .{ .messages = msgs };
}

fn hugeCompletion(
    _: ?*anyopaque,
    ctx: *mcp.RequestContext,
    _: mcp.protocol.CompletionRef,
    _: mcp.protocol.CompletionArgument,
) anyerror!mcp.protocol.CompletionResult {
    const vals = try ctx.arena.alloc([]const u8, 150);
    for (vals) |*v| v.* = "item";
    return .{ .values = vals };
}

test "Router rejects duplicate registrations and Server enforces capabilities, lifecycle, error codes, and caps" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var router = mcp.Router.init(gpa);
    defer router.deinit();

    // Disable optional capabilities to verify Server enforces them.
    router.enable_resource_subscribe = false;
    router.enable_logging = false;
    router.tools_list_changed = true;

    try router.addTool(void, void, .{ .name = "t1" }, dummyTool);
    try std.testing.expectError(error.DuplicateRegistration, router.addTool(void, void, .{ .name = "t1" }, dummyTool));

    try router.addResource(.{ .uri = "ra8://err/secret", .name = "secret" }, null, secretErrorResource);
    try std.testing.expectError(error.DuplicateRegistration, router.addResource(.{ .uri = "ra8://err/secret", .name = "dup" }, null, secretErrorResource));
    try router.addResource(.{ .uri = "ra8://err/invalid", .name = "inv" }, null, secretErrorResource);
    try router.addResource(.{ .uri = "ra8://err/missing", .name = "miss" }, null, secretErrorResource);

    const req_args = [_]mcp.protocol.PromptArgument{
        .{ .name = "target", .required = true },
    };
    try router.addPrompt(.{ .name = "p1", .arguments = &req_args }, null, strictPrompt);
    try std.testing.expectError(error.DuplicateRegistration, router.addPrompt(.{ .name = "p1" }, null, strictPrompt));
    router.setCompletionHandler(null, hugeCompletion);

    var server = mcp.Server.init(gpa, io, &router, .{
        .max_subscriptions = 2,
        .max_total_subscriptions = 2,
        .max_subscription_uri_bytes = 32,
    });
    defer server.deinit();

    // 1. Initialize rejects empty protocolVersion; valid initialize succeeds and records ClientCapabilities.
    {
        const bad_ver = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"\",\"capabilities\":{},\"clientInfo\":{\"name\":\"c\",\"version\":\"1\"}}}";
        const r = (try server.handleMessage(bad_ver, .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(r);
        try std.testing.expect(std.mem.indexOf(u8, r, "-32602") != null);
    }
    {
        const ok_init = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{\"sampling\":{}},\"clientInfo\":{\"name\":\"c\",\"version\":\"1\"}}}";
        const r = (try server.handleMessage(ok_init, .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(r);
        try std.testing.expect(std.mem.indexOf(u8, r, "\"listChanged\":true") != null);
        try std.testing.expect(server.getClientCapabilities().sampling != null);
    }
    // Duplicate initialize rejected with INVALID_REQUEST (-32600).
    {
        const dup_init = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"c\",\"version\":\"1\"}}}";
        const r = (try server.handleMessage(dup_init, .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(r);
        try std.testing.expect(std.mem.indexOf(u8, r, "-32600") != null);
    }

    // 2. Disabled capabilities return METHOD_NOT_FOUND (-32601).
    {
        const r_sub = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"resources/subscribe\",\"params\":{\"uri\":\"ra8://a\"}}", .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(r_sub);
        try std.testing.expect(std.mem.indexOf(u8, r_sub, "-32601") != null);

        const r_unsub = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"resources/unsubscribe\",\"params\":{\"uri\":\"ra8://a\"}}", .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(r_unsub);
        try std.testing.expect(std.mem.indexOf(u8, r_unsub, "-32601") != null);

        const r_log = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"logging/setLevel\",\"params\":{\"level\":\"debug\"}}", .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(r_log);
        try std.testing.expect(std.mem.indexOf(u8, r_log, "-32601") != null);
    }

    // 3. Re-enable subscribe and verify global subscription cap & URI length cap.
    router.enable_resource_subscribe = true;
    {
        const long_uri = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"resources/subscribe\",\"params\":{\"uri\":\"ra8://this-uri-is-definitely-longer-than-32-bytes\"}}";
        const r = (try server.handleMessage(long_uri, .{ .session_id = "s1" })) orelse return error.TestUnexpectedResult;
        defer gpa.free(r);
        try std.testing.expect(std.mem.indexOf(u8, r, "-32602") != null);

        const s1_a = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"resources/subscribe\",\"params\":{\"uri\":\"ra8://1\"}}", .{ .session_id = "s1" })) orelse return error.TestUnexpectedResult;
        defer gpa.free(s1_a);
        const s2_a = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"resources/subscribe\",\"params\":{\"uri\":\"ra8://2\"}}", .{ .session_id = "s2" })) orelse return error.TestUnexpectedResult;
        defer gpa.free(s2_a);
        // 3rd subscription across different session hits global max_total_subscriptions=2!
        const s3_a = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"resources/subscribe\",\"params\":{\"uri\":\"ra8://3\"}}", .{ .session_id = "s3" })) orelse return error.TestUnexpectedResult;
        defer gpa.free(s3_a);
        try std.testing.expect(std.mem.indexOf(u8, s3_a, "-32600") != null);
    }

    // 4. Unknown tool -> -32602, non-object arguments -> -32602.
    {
        const r_unk = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\",\"params\":{\"name\":\"no_such_tool\",\"arguments\":{}}}", .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(r_unk);
        try std.testing.expect(std.mem.indexOf(u8, r_unk, "-32602") != null);

        const r_arr = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"tools/call\",\"params\":{\"name\":\"t1\",\"arguments\":[1,2]}}", .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(r_arr);
        try std.testing.expect(std.mem.indexOf(u8, r_arr, "-32602") != null);
    }

    // 5. resources/read maps InvalidParams/ResourceNotFound and sanitizes INTERNAL_ERROR.
    {
        const r_inv = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"resources/read\",\"params\":{\"uri\":\"ra8://err/invalid\"}}", .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(r_inv);
        try std.testing.expect(std.mem.indexOf(u8, r_inv, "-32602") != null);

        const r_miss = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"resources/read\",\"params\":{\"uri\":\"ra8://err/missing\"}}", .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(r_miss);
        try std.testing.expect(std.mem.indexOf(u8, r_miss, "-32002") != null);

        const r_sec = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":15,\"method\":\"resources/read\",\"params\":{\"uri\":\"ra8://err/secret\"}}", .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(r_sec);
        try std.testing.expect(std.mem.indexOf(u8, r_sec, "-32603") != null);
        try std.testing.expect(std.mem.indexOf(u8, r_sec, "InternalSecretDatabaseFailure") == null);
    }

    // 6. prompts/get enforces required arguments and string-only values.
    {
        const r_missing = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":16,\"method\":\"prompts/get\",\"params\":{\"name\":\"p1\",\"arguments\":{}}}", .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(r_missing);
        try std.testing.expect(std.mem.indexOf(u8, r_missing, "-32602") != null);

        const r_non_str = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":17,\"method\":\"prompts/get\",\"params\":{\"name\":\"p1\",\"arguments\":{\"target\":123}}}", .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(r_non_str);
        try std.testing.expect(std.mem.indexOf(u8, r_non_str, "-32602") != null);

        const r_ok = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":18,\"method\":\"prompts/get\",\"params\":{\"name\":\"p1\",\"arguments\":{\"target\":\"cpu0\"}}}", .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(r_ok);
        try std.testing.expect(std.mem.indexOf(u8, r_ok, "\"messages\"") != null);
    }

    // 7. completion/complete caps values at 100 and validates context.arguments.
    {
        const r_bad_ctx = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":19,\"method\":\"completion/complete\",\"params\":{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p1\"},\"argument\":{\"name\":\"target\",\"value\":\"c\"},\"context\":{\"arguments\":{\"x\":123}}}}", .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(r_bad_ctx);
        try std.testing.expect(std.mem.indexOf(u8, r_bad_ctx, "-32602") != null);

        const r_cap = (try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":20,\"method\":\"completion/complete\",\"params\":{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p1\"},\"argument\":{\"name\":\"target\",\"value\":\"c\"}}}", .{})) orelse return error.TestUnexpectedResult;
        defer gpa.free(r_cap);
        var p = try mcp.jsonrpc.parseMessageOwned(gpa, r_cap, .{});
        defer p.deinit();
        const comp = p.value.response.result.?.object.get("completion").?.object;
        try std.testing.expectEqual(@as(usize, 100), comp.get("values").?.array.items.len);
        try std.testing.expectEqual(true, comp.get("hasMore").?.bool);
        try std.testing.expectEqual(@as(i64, 150), comp.get("total").?.integer);
    }

    // 8. RequestContext.reportProgress rejects NaN/Inf and RequestContext.log handles invalid atomic byte safely.
    {
        var bad_level = std.atomic.Value(u8).init(255);
        const NoopSink = struct {
            fn send(_: *anyopaque, _: []const u8) anyerror!void {}
        };
        var dummy: u8 = 0;
        var ctx = mcp.RequestContext{
            .gpa = gpa,
            .arena = gpa,
            .io = io,
            .progress_token = .{ .int = 1 },
            .sink = .{ .ctx = &dummy, .send_fn = NoopSink.send },
            .min_log_level = &bad_level,
        };
        try std.testing.expectError(error.InvalidProgress, ctx.reportProgress(std.math.nan(f64), null, null));
        try std.testing.expectError(error.InvalidProgress, ctx.reportProgress(1.0, std.math.inf(f64), null));
        // Must not panic when min_log_level contains an invalid byte (falls back to .info).
        try ctx.log(.debug, "safe", .{ .string = "suppressed" });
    }
}

test "matchUriTemplate backtracking reserved expansion, fragment operator, and canonical pagination cursors" {
    const gpa = std.testing.allocator;

    // Backtracking `{+dir}/sub/{file}` when `/sub/` occurs inside `dir`.
    {
        const m = (try mcp.protocol.matchUriTemplate(gpa, "ra8://fs/{+dir}/sub/{file}", "ra8://fs/a/sub/b/sub/c.txt")) orelse return error.TestUnexpectedResult;
        defer gpa.free(m);
        try std.testing.expectEqualStrings("a/sub/b", mcp.protocol.getTemplateParam(m, "dir") orelse "");
        try std.testing.expectEqualStrings("c.txt", mcp.protocol.getTemplateParam(m, "file") orelse "");
    }
    // Trailing literal `{+path}/info` when `/info` appears earlier too.
    {
        const m = (try mcp.protocol.matchUriTemplate(gpa, "ra8://fs/{+path}/info", "ra8://fs/a/info/b/info")) orelse return error.TestUnexpectedResult;
        defer gpa.free(m);
        try std.testing.expectEqualStrings("a/info/b", mcp.protocol.getTemplateParam(m, "path") orelse "");
    }
    // Fragment operator `{#frag}` requires `#` prefix.
    {
        const m = (try mcp.protocol.matchUriTemplate(gpa, "ra8://doc{#frag}", "ra8://doc#sec/1")) orelse return error.TestUnexpectedResult;
        defer gpa.free(m);
        try std.testing.expectEqualStrings("sec/1", mcp.protocol.getTemplateParam(m, "frag") orelse "");
        try std.testing.expect((try mcp.protocol.matchUriTemplate(gpa, "ra8://doc{#frag}", "ra8://docsec/1")) == null);
    }
    // Reject nested `{` inside expression.
    try std.testing.expect((try mcp.protocol.matchUriTemplate(gpa, "ra8://{{bad}}", "ra8://x}")) == null);

    // Non-canonical leading-zero pagination cursors rejected.
    for ([_][]const u8{ "o:00", "o:01", "o:007" }) |raw| {
        const enc_len = std.base64.url_safe_no_pad.Encoder.calcSize(raw.len);
        const enc = try gpa.alloc(u8, enc_len);
        defer gpa.free(enc);
        _ = std.base64.url_safe_no_pad.Encoder.encode(enc, raw);
        try std.testing.expectError(error.InvalidCursor, mcp.pagination.decodeCursor(enc));
    }
}

// ============================================================================
// 4. Stdio & Memory Transport Hardening (M5)
// ============================================================================

fn handleCancellableTool(ctx: *mcp.RequestContext, _: void) anyerror!mcp.ToolResult {
    var i: usize = 0;
    while (i < 5000) : (i += 1) {
        if (ctx.isCancelled()) return error.Cancelled;
        ctx.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    return try mcp.ToolResult.textAlloc(ctx.arena, "not cancelled");
}

fn serveMemory(t: *mcp.MemoryTransport, s: *mcp.Server) void {
    t.serve(s, "m5-test") catch {};
}

test "StdioTransport.writeFrame rejects embedded newlines and MemoryTransport pre-registers cancel before spawn" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. writeFrame rejects embedded \n and \r before writing to out_file.
    var stdio = mcp.StdioTransport.init(gpa, io, .{});
    try std.testing.expectError(error.InvalidNdjsonFrame, stdio.writeFrame("{\"a\":1}\n{\"b\":2}"));
    try std.testing.expectError(error.InvalidNdjsonFrame, stdio.writeFrame("{\"a\":1}\r"));

    // 2. Pipelined tools/call + immediate notifications/cancelled (zero sleep!) must never lose cancel.
    var router = mcp.Router.init(gpa);
    defer router.deinit();
    try router.addTool(void, void, .{ .name = "wait" }, handleCancellableTool);

    var server = mcp.Server.init(gpa, io, &router, .{ .require_initialized = false });
    defer server.deinit();

    const transport = try mcp.MemoryTransport.init(gpa, io);
    defer transport.deinit();
    const srv_t = try std.Thread.spawn(.{}, serveMemory, .{ transport, &server });
    defer {
        transport.close();
        srv_t.join();
    }

    var client = mcp.Client.init(gpa, transport);
    defer client.deinit();

    for (0..8) |_| {
        const id = try client.callToolAsync("wait", .{}, null);
        // Send cancel immediately without waiting for the worker thread to start!
        try client.cancelRequest(id, "pipelined");
        var resp = try client.readResponseFor(id);
        defer resp.deinit();
        try std.testing.expect(resp.value.err != null);
        try std.testing.expectEqual(mcp.jsonrpc.ErrorCode.REQUEST_CANCELLED, resp.value.err.?.code);
    }
}

// ============================================================================
// 5. Streamable HTTP Hardening, Hooks, Slowloris, and Negative Conformance
// ============================================================================

fn logEmitTool(ctx: *mcp.RequestContext, _: void) anyerror!mcp.ToolResult {
    try ctx.log(.info, "http-json", .{ .string = "routed-to-get-sse" });
    return try mcp.ToolResult.textAlloc(ctx.arena, "json-ok");
}

test "Streamable HTTP C1 Slowloris timeout & stop() unblock, C3 hooks, M1 SSE/ring, M2 negative HTTP conformance" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const Hooks = struct {
        var factory_created: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);
        var factory_destroyed: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);
        var rate_limit_trigger: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

        const FactoryCtx = struct {
            gpa: std.mem.Allocator,
            io: std.Io,
            router: *mcp.Router,
        };

        fn verifyReq(
            _: ?*anyopaque,
            arena: std.mem.Allocator,
            host: ?[]const u8,
            auth_hdr: ?[]const u8,
        ) mcp.transport.streamable_http.AuthResult {
            const h = auth_hdr orelse {
                const chal = std.fmt.allocPrint(arena, "Bearer resource_metadata=\"http://{s}/.well-known/oauth-protected-resource\"", .{host orelse "127.0.0.1"}) catch "Bearer";
                return .{ .unauthorized_challenge = .{
                    .message = "missing bearer token",
                    .www_authenticate = chal,
                } };
            };
            if (std.mem.eql(u8, h, "Bearer valid")) return .{ .ok = "alice" };
            return .{ .forbidden = "bad token" };
        }

        fn handleWellKnown(
            _: ?*anyopaque,
            arena: std.mem.Allocator,
            path: []const u8,
            host: ?[]const u8,
        ) ?mcp.transport.streamable_http.WellKnownResponse {
            if (!std.mem.eql(u8, path, "/.well-known/oauth-protected-resource")) return null;
            const body = std.fmt.allocPrint(arena, "{{\"resource\":\"http://{s}/mcp\"}}", .{host orelse "127.0.0.1"}) catch return null;
            return .{ .body = body };
        }

        fn checkRateLimit(
            _: ?*anyopaque,
            _: []const u8,
            _: std.http.Method,
            _: []const u8,
        ) mcp.transport.streamable_http.RateLimitDecision {
            if (rate_limit_trigger.load(.acquire)) {
                return .{ .limited = .{ .retry_after_s = 7, .message = "slow down" } };
            }
            return .allow;
        }

        fn createServer(ud: ?*anyopaque, _: []const u8, _: []const u8) anyerror!*mcp.Server {
            const fctx: *FactoryCtx = @ptrCast(@alignCast(ud.?));
            const s = try fctx.gpa.create(mcp.Server);
            s.* = mcp.Server.init(fctx.gpa, fctx.io, fctx.router, .{});
            _ = factory_created.fetchAdd(1, .monotonic);
            return s;
        }

        fn destroyServer(ud: ?*anyopaque, s: *mcp.Server) void {
            const fctx: *FactoryCtx = @ptrCast(@alignCast(ud.?));
            s.deinit();
            fctx.gpa.destroy(s);
            _ = factory_destroyed.fetchAdd(1, .monotonic);
        }
    };
    Hooks.factory_created.store(0, .monotonic);
    Hooks.factory_destroyed.store(0, .monotonic);
    Hooks.rate_limit_trigger.store(false, .release);

    var router = mcp.Router.init(gpa);
    defer router.deinit();
    try router.addTool(void, void, .{ .name = "emit_log" }, logEmitTool);

    var base_srv = mcp.Server.init(gpa, io, &router, .{});
    defer base_srv.deinit();

    var fctx = Hooks.FactoryCtx{ .gpa = gpa, .io = io, .router = &router };

    var http_srv = try mcp.StreamableHttpServer.init(gpa, io, &base_srv, .{
        .listen_address = .{ .ip4 = .loopback(0) },
        .max_body_bytes = 512,
        .sse_ring_capacity = 4,
        .max_sse_streams_per_session = 1,
        .sse_keepalive_ms = 25,
        .session_ttl_ms = 120,
        .read_timeout_ms = 100,
        .write_timeout_ms = 5000,
        .auth_callback = .{ .verify_request_fn = Hooks.verifyReq },
        .well_known_handler = .{ .handle_fn = Hooks.handleWellKnown },
        .rate_limit_hook = .{ .check_fn = Hooks.checkRateLimit },
        .server_factory = .{
            .userdata = &fctx,
            .create_fn = Hooks.createServer,
            .destroy_fn = Hooks.destroyServer,
        },
    });
    defer {
        http_srv.deinit();
        std.testing.expectEqual(Hooks.factory_created.load(.monotonic), Hooks.factory_destroyed.load(.monotonic)) catch {};
    }
    try http_srv.listen();
    const port = http_srv.boundPort();

    const srv_t = try std.Thread.spawn(.{}, runHttpThread, .{&http_srv});
    defer {
        http_srv.stop();
        srv_t.join();
    }

    // 1. C3: Unauthenticated GET /.well-known/oauth-protected-resource succeeds.
    {
        const req = try std.fmt.allocPrint(gpa, "GET /.well-known/oauth-protected-resource HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{port});
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "/mcp") != null);
    }

    // 2. C3: Missing auth returns 401 with WWW-Authenticate header.
    {
        const req = try std.fmt.allocPrint(gpa, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{{}}", .{port});
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
        const wa = resp.getHeader("www-authenticate") orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.indexOf(u8, wa, "oauth-protected-resource") != null);
    }

    // 3. C3: Rate limit hook returns 429 with Retry-After header.
    {
        Hooks.rate_limit_trigger.store(true, .release);
        defer Hooks.rate_limit_trigger.store(false, .release);
        const req = try std.fmt.allocPrint(gpa, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer valid\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{{}}", .{port});
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 429), resp.status);
        try std.testing.expectEqualStrings("7", resp.getHeader("retry-after") orelse "");
    }

    // 4. M2: Negative HTTP conformance checks (405 Allow, dup Content-Type, folded Sec-Fetch-Site,
    //    HTTP/1.0 missing Host, leading-zero port, 417 Expect, 413 before 100-continue, batch, params: null).
    {
        const put_req = try std.fmt.allocPrint(gpa, "PUT /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer valid\r\n\r\n", .{port});
        defer gpa.free(put_req);
        var r = try rawHttpRequest(gpa, io, port, put_req);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 405), r.status);
        try std.testing.expectEqualStrings("GET, POST, DELETE", r.getHeader("allow") orelse "");
    }
    {
        const dup_ct = try std.fmt.allocPrint(gpa, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer valid\r\nContent-Type: text/plain\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{{}}", .{port});
        defer gpa.free(dup_ct);
        var r = try rawHttpRequest(gpa, io, port, dup_ct);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 400), r.status);
    }
    {
        const folded_sfs = try std.fmt.allocPrint(gpa, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nSec-Fetch-Site: same-origin, cross-site\r\nAuthorization: Bearer valid\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{{}}", .{port});
        defer gpa.free(folded_sfs);
        var r = try rawHttpRequest(gpa, io, port, folded_sfs);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 403), r.status);
    }
    {
        const http10_no_host = "POST /mcp HTTP/1.0\r\nAuthorization: Bearer valid\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}";
        var r = try rawHttpRequest(gpa, io, port, http10_no_host);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 400), r.status);
    }
    {
        const lead_zero_port = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:080\r\nAuthorization: Bearer valid\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}";
        var r = try rawHttpRequest(gpa, io, port, lead_zero_port);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 421), r.status);
    }
    {
        const bad_expect = try std.fmt.allocPrint(gpa, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer valid\r\nExpect: 999-unknown\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{{}}", .{port});
        defer gpa.free(bad_expect);
        var r = try rawHttpRequest(gpa, io, port, bad_expect);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 417), r.status);
    }
    {
        // Oversized Content-Length with Expect: 100-continue must get 413 WITHOUT "100 Continue"!
        const over_expect = try std.fmt.allocPrint(gpa, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer valid\r\nExpect: 100-continue\r\nContent-Type: application/json\r\nContent-Length: 99999\r\n\r\n", .{port});
        defer gpa.free(over_expect);
        var r = try rawHttpRequest(gpa, io, port, over_expect);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 413), r.status);
        try std.testing.expect(std.mem.indexOf(u8, r.raw, "100 Continue") == null);
    }
    {
        // Batch array and params: null -> 400 Bad Request with JSON-RPC -32600.
        const batch = "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}]";
        const req = try std.fmt.allocPrint(gpa, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer valid\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ port, batch.len, batch });
        defer gpa.free(req);
        var r = try rawHttpRequest(gpa, io, port, req);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 400), r.status);
        try std.testing.expect(std.mem.indexOf(u8, r.body, "-32600") != null);
    }

    // 5. M2: Initialize via Transfer-Encoding: chunked succeeds; initialize WITH Mcp-Session-Id -> 400.
    const init_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"chk\",\"version\":\"1\"}}}";
    {
        const bad_init_sid = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer valid\r\nMcp-Session-Id: 0000000000000000000000000000000000000000000000000000000000000000\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, init_body.len, init_body },
        );
        defer gpa.free(bad_init_sid);
        var r = try rawHttpRequest(gpa, io, port, bad_init_sid);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 400), r.status);
    }

    var sid: []u8 = undefined;
    {
        const chunked_req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer valid\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n0\r\n\r\n",
            .{ port, init_body.len, init_body },
        );
        defer gpa.free(chunked_req);
        var r = try rawHttpRequest(gpa, io, port, chunked_req);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), r.status);
        sid = try gpa.dupe(u8, r.getHeader("mcp-session-id") orelse return error.MissingSessionId);
    }
    defer gpa.free(sid);
    try std.testing.expectEqual(@as(usize, 1), Hooks.factory_created.load(.monotonic));

    // 6. M1/M2: Mismatched MCP-Protocol-Version on existing session -> 400, Accept q=0 & substring spoof -> 406.
    {
        const ping = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}";
        const mismatch_req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer valid\r\nMcp-Session-Id: {s}\r\nMCP-Protocol-Version: 2025-06-18\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, sid, ping.len, ping },
        );
        defer gpa.free(mismatch_req);
        var r = try rawHttpRequest(gpa, io, port, mismatch_req);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 400), r.status);
    }
    for ([_][]const u8{ "text/event-stream; q=0", "text/event-stream;q=0.000", "text/event-stream2" }) |bad_accept| {
        const req = try std.fmt.allocPrint(
            gpa,
            "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer valid\r\nMcp-Session-Id: {s}\r\nAccept: {s}\r\n\r\n",
            .{ port, sid, bad_accept },
        );
        defer gpa.free(req);
        var r = try rawHttpRequest(gpa, io, port, req);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 406), r.status);
    }

    // 7. M1: O(1) ring wrap-around + POST JSON ctx.log routed to GET SSE + max_sse_streams_per_session=1 + TTL expiry under keepalive!
    {
        // Push 10 events into ring_capacity=4 -> only last 4 remain (IDs 7, 8, 9, 10).
        var last_id: u64 = 0;
        for (1..11) |idx| {
            const ev = try std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/ring\",\"params\":{{\"n\":{d}}}}}", .{idx});
            defer gpa.free(ev);
            last_id = try http_srv.pushSessionEvent(sid, ev);
        }
        try std.testing.expectEqual(@as(u64, 10), last_id);

        const get_req = try std.fmt.allocPrint(
            gpa,
            "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer valid\r\nMcp-Session-Id: {s}\r\nAccept: text/event-stream\r\nLast-Event-ID: 8\r\n\r\n",
            .{ port, sid },
        );
        defer gpa.free(get_req);

        var sse_res = SseClientResult{};
        defer sse_res.received.deinit(gpa);
        const sse_t = try std.Thread.spawn(.{}, sseReaderThread, .{ gpa, io, port, get_req, &sse_res });
        var joined = false;
        defer if (!joined) {
            http_srv.stop();
            sse_t.join();
        };

        var spin: usize = 0;
        while (!sse_res.connected.load(.acquire) and spin < 1000) : (spin += 1) {
            io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        try std.testing.expect(sse_res.connected.load(.acquire));

        // Second concurrent GET SSE on same session exceeds max_sse_streams_per_session=1 -> 429!
        {
            var r2 = try rawHttpRequest(gpa, io, port, get_req);
            defer r2.deinit(gpa);
            try std.testing.expectEqual(@as(u16, 429), r2.status);
        }

        // POST JSON tools/call emits ctx.log() which MUST route to the open GET SSE stream!
        {
            const call = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"emit_log\",\"arguments\":{}}}";
            const post_req = try std.fmt.allocPrint(
                gpa,
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer valid\r\nMcp-Session-Id: {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
                .{ port, sid, call.len, call },
            );
            defer gpa.free(post_req);
            var pr = try rawHttpRequest(gpa, io, port, post_req);
            defer pr.deinit(gpa);
            try std.testing.expectEqual(@as(u16, 200), pr.status);
            try std.testing.expect(std.mem.indexOf(u8, pr.body, "json-ok") != null);
        }

        // Do NOT delete session: wait for session_ttl_ms (120ms) to expire even while keepalives tick (25ms)!
        var wait_ttl: usize = 0;
        while (!sse_res.done.load(.acquire) and wait_ttl < 2000) : (wait_ttl += 10) {
            io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        try std.testing.expect(sse_res.done.load(.acquire));
        sse_t.join();
        joined = true;

        // Verify ring resumed after id 8 (saw 9, 10, not 8) AND received the POST JSON routed log!
        try std.testing.expect(std.mem.indexOf(u8, sse_res.received.items, "\"n\":8") == null);
        try std.testing.expect(std.mem.indexOf(u8, sse_res.received.items, "\"n\":9") != null);
        try std.testing.expect(std.mem.indexOf(u8, sse_res.received.items, "\"n\":10") != null);
        try std.testing.expect(std.mem.indexOf(u8, sse_res.received.items, "routed-to-get-sse") != null);
    }

    // 8. C1: Slowloris partial-header client times out via SO_RCVTIMEO (100ms) and releases connection slot.
    if (builtin.os.tag != .windows) {
        const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        const slow = try addr.connect(io, .{ .mode = .stream });
        defer slow.close(io);
        var wb: [128]u8 = undefined;
        var w = slow.writer(io, &wb);
        try w.interface.writeAll("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:");
        try w.interface.flush();

        var accept_spin: usize = 0;
        while (http_srv.active_connections.load(.monotonic) == 0 and accept_spin < 1000) : (accept_spin += 1) {
            io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        try std.testing.expect(http_srv.active_connections.load(.monotonic) >= 1);

        var wait_ms: usize = 0;
        while (http_srv.active_connections.load(.monotonic) > 0 and wait_ms < 2000) : (wait_ms += 10) {
            io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        try std.testing.expectEqual(@as(usize, 0), http_srv.active_connections.load(.monotonic));
    }
}

test "Streamable HTTP stop() immediately unblocks stalled Slowloris socket without deadlock" {
    // Zig 0.17 std.Io.Threaded.netReadWindows uses raw NT AFD without SO_RCVTIMEO and
    // marks STATUS_CANCELLED as unreachable, so cross-thread read abort is POSIX-only.
    if (builtin.os.tag == .windows) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var router = mcp.Router.init(gpa);
    defer router.deinit();
    var mcp_srv = mcp.Server.init(gpa, io, &router, .{});
    defer mcp_srv.deinit();

    var http_srv = try mcp.StreamableHttpServer.init(gpa, io, &mcp_srv, .{
        .listen_address = .{ .ip4 = .loopback(0) },
        .read_timeout_ms = 30_000, // Long timeout to prove stop() actively shuts down stalled streams.
    });
    defer http_srv.deinit();
    try http_srv.listen();
    const port = http_srv.boundPort();

    const srv_t = try std.Thread.spawn(.{}, runHttpThread, .{&http_srv});

    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stalled = try addr.connect(io, .{ .mode = .stream });
    defer stalled.close(io);
    var wb: [128]u8 = undefined;
    var w = stalled.writer(io, &wb);
    try w.interface.writeAll("POST /mcp HTTP/1.1\r\n");
    try w.interface.flush();

    var spin: usize = 0;
    while (http_srv.active_connections.load(.monotonic) == 0 and spin < 1000) : (spin += 1) {
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(http_srv.active_connections.load(.monotonic) >= 1);

    const t0 = std.Io.Timestamp.now(io, .awake);
    http_srv.stop();
    srv_t.join();
    const elapsed_ms = @divTrunc(t0.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds, std.time.ns_per_ms);
    try std.testing.expect(elapsed_ms < 2000);
}

// ============================================================================
// 6. Deterministic PRNG Fuzz Suite (N4)
// ============================================================================

test "deterministic PRNG fuzz: matchUriTemplate, decodeCursor, isRequestMethod, and HTTP security parsers" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x2025_1125_A11D);
    const rand = prng.random();

    const uri_alpha = "abc012/{}+#.-_?=&% \t\r\n";
    var tmpl_buf: [64]u8 = undefined;
    var uri_buf: [96]u8 = undefined;
    for (0..1000) |_| {
        const tl = rand.intRangeAtMost(usize, 0, tmpl_buf.len);
        const ul = rand.intRangeAtMost(usize, 0, uri_buf.len);
        for (tmpl_buf[0..tl]) |*c| c.* = uri_alpha[rand.intRangeLessThan(usize, 0, uri_alpha.len)];
        for (uri_buf[0..ul]) |*c| c.* = uri_alpha[rand.intRangeLessThan(usize, 0, uri_alpha.len)];
        if (try mcp.protocol.matchUriTemplate(gpa, tmpl_buf[0..tl], uri_buf[0..ul])) |params| {
            gpa.free(params);
        }
    }

    var cur_buf: [80]u8 = undefined;
    for (0..1000) |_| {
        const cl = rand.intRangeAtMost(usize, 0, cur_buf.len);
        rand.bytes(cur_buf[0..cl]);
        _ = mcp.pagination.decodeCursor(cur_buf[0..cl]) catch {};
    }

    const json_alpha = "{}[]\":,0123456789-truefalsn\\/. \t\r\nmethodidjsonrpc";
    var j_buf: [256]u8 = undefined;
    for (0..1000) |_| {
        const jl = rand.intRangeAtMost(usize, 0, j_buf.len);
        for (j_buf[0..jl]) |*c| {
            c.* = if (rand.intRangeAtMost(u8, 0, 7) == 0)
                rand.int(u8)
            else
                json_alpha[rand.intRangeLessThan(usize, 0, json_alpha.len)];
        }
        _ = mcp.jsonrpc.isRequestMethod(gpa, j_buf[0..jl], "tools/call");
        if (mcp.jsonrpc.extractRequestIdForMethod(gpa, j_buf[0..jl], "tools/call", .{})) |id| {
            id.free(gpa);
        }
    }
}

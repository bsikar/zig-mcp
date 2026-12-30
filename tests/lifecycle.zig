const std = @import("std");
const mcp = @import("mcp");

const AddParams = struct {
    a: i64,
    b: i64,

    pub const mcp_meta = .{
        .description = "Adds two integers",
        .fields = .{
            .a = .{ .description = "First addend" },
            .b = .{ .description = "Second addend" },
        },
    };
};

const AddOutput = struct {
    sum: i64,
};

fn handleAdd(ctx: *mcp.RequestContext, params: AddParams) anyerror!AddOutput {
    try ctx.reportProgress(1, 2, "adding");
    try ctx.log(.debug, "math", .{ .string = "debug suppressed at warning level" });
    try ctx.log(.@"error", "math", .{ .string = "error emitted at warning level" });
    try ctx.reportProgress(2, 2, "done");
    return .{ .sum = params.a + params.b };
}

fn handleRichMedia(ctx: *mcp.RequestContext, _: void) anyerror!mcp.ToolResult {
    const blocks = try ctx.arena.alloc(mcp.ContentBlock, 4);
    blocks[0] = .{ .text = .{ .text = "ok" } };
    blocks[1] = .{ .image = .{ .data = "iVBORw0KGgo=", .mimeType = "image/png" } };
    blocks[2] = .{ .audio = .{ .data = "UklGRg==", .mimeType = "audio/wav" } };
    blocks[3] = .{ .resource = .{ .resource = .{ .text = .{
        .uri = "ra8://session/status",
        .mimeType = "application/json",
        .text = "{\"state\":\"halted\"}",
    } } } };
    return .{ .content = blocks };
}

fn handleFailTool(ctx: *mcp.RequestContext, _: void) anyerror!mcp.ToolResult {
    return try mcp.ToolResult.errTextAlloc(ctx.arena, "simulated domain failure");
}

fn handleDummy(ctx: *mcp.RequestContext, _: void) anyerror!mcp.ToolResult {
    return try mcp.ToolResult.textAlloc(ctx.arena, "noop");
}

fn policyCheck(_: ?*anyopaque, _: *mcp.RequestContext, tool_name: []const u8, _: ?std.json.Value) mcp.PolicyDecision {
    if (std.mem.eql(u8, tool_name, "forbidden_tool")) {
        return .{ .deny = .{
            .code = mcp.jsonrpc.ErrorCode.FORBIDDEN,
            .message = "blocked by capability policy",
        } };
    }
    return .allow;
}

fn readStaticStatus(_: ?*anyopaque, ctx: *mcp.RequestContext, uri: []const u8) anyerror![]const mcp.ResourceContents {
    const out = try ctx.arena.alloc(mcp.ResourceContents, 1);
    out[0] = .{ .text = .{
        .uri = uri,
        .mimeType = "application/json",
        .text = "{\"running\":false}",
    } };
    return out;
}

fn readPeriphTemplate(
    _: ?*anyopaque,
    ctx: *mcp.RequestContext,
    uri: []const u8,
    params: []const mcp.protocol.UriTemplateParam,
) anyerror![]const mcp.ResourceContents {
    const core = mcp.protocol.getTemplateParam(params, "core") orelse "unknown";
    const block = mcp.protocol.getTemplateParam(params, "block") orelse "unknown";
    const body = try std.fmt.allocPrint(ctx.arena, "{{\"core\":\"{s}\",\"block\":\"{s}\"}}", .{ core, block });
    const out = try ctx.arena.alloc(mcp.ResourceContents, 1);
    out[0] = .{ .text = .{
        .uri = uri,
        .mimeType = "application/json",
        .text = body,
    } };
    return out;
}

fn getTriagePrompt(
    _: ?*anyopaque,
    ctx: *mcp.RequestContext,
    args: ?std.json.ObjectMap,
) anyerror!mcp.protocol.GetPromptResult {
    const core = if (args) |a| (if (a.get("core")) |v| (if (v == .string) v.string else "cpu0") else "cpu0") else "cpu0";
    const msg_text = try std.fmt.allocPrint(ctx.arena, "Inspect hardfault on {s}", .{core});
    const msgs = try ctx.arena.alloc(mcp.protocol.PromptMessage, 1);
    msgs[0] = .{
        .role = .user,
        .content = .{ .text = .{ .text = msg_text } },
    };
    return .{
        .description = "HardFault triage playbook",
        .messages = msgs,
    };
}

fn handleComplete(
    _: ?*anyopaque,
    ctx: *mcp.RequestContext,
    ref: mcp.protocol.CompletionRef,
    arg: mcp.protocol.CompletionArgument,
) anyerror!mcp.protocol.CompletionResult {
    _ = ref;
    const vals = try ctx.arena.alloc([]const u8, 2);
    if (std.mem.eql(u8, arg.name, "core")) {
        vals[0] = "cpu0";
        vals[1] = "cpu1";
        return .{ .values = vals, .total = 2, .hasMore = false };
    }
    vals[0] = "sci0";
    vals[1] = "sci1";
    return .{ .values = vals, .total = 2, .hasMore = false };
}

fn runMemoryServer(transport: *mcp.MemoryTransport, server: *mcp.Server) void {
    transport.serve(server, "test-principal") catch {};
}

test "MCP 2025-11-25 full lifecycle, pagination, resources, prompts, completions, logging, progress, policy" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var router = mcp.Router.init(gpa);
    defer router.deinit();

    router.setBeforeToolCall(.{ .check_fn = policyCheck });
    try router.addTool(AddParams, AddOutput, .{
        .name = "add",
        .description = "Add two numbers",
        .annotations = .{ .readOnlyHint = true, .idempotentHint = true, .openWorldHint = false },
    }, handleAdd);
    try router.addTool(void, void, .{ .name = "rich_media", .description = "Returns rich content blocks" }, handleRichMedia);
    try router.addTool(void, void, .{ .name = "fail_tool", .description = "Returns isError" }, handleFailTool);
    try router.addTool(void, void, .{ .name = "forbidden_tool", .description = "Denied by hook" }, handleDummy);
    try router.addTool(void, void, .{ .name = "extra_tool", .description = "Forces 3rd page" }, handleDummy);

    try router.addResource(.{
        .uri = "ra8://session/status",
        .name = "Session Status",
        .mimeType = "application/json",
    }, null, readStaticStatus);

    try router.addResourceTemplate(.{
        .uriTemplate = "ra8://core/{core}/periph/{block}",
        .name = "Peripheral Block",
        .mimeType = "application/json",
    }, null, readPeriphTemplate);

    const prompt_args = [_]mcp.protocol.PromptArgument{
        .{ .name = "core", .description = "Target core", .required = false },
    };
    try router.addPrompt(.{
        .name = "triage_hardfault",
        .description = "Triage a HardFault",
        .arguments = &prompt_args,
    }, null, getTriagePrompt);

    router.setCompletionHandler(null, handleComplete);

    var server = mcp.Server.init(gpa, io, &router, .{
        .info = .{ .name = "test-server", .version = "0.1.0" },
        .instructions = "Use tools carefully.",
        .page_size = 2,
    });
    defer server.deinit();

    const transport = try mcp.MemoryTransport.init(gpa, io);
    defer transport.deinit();

    const srv_thread = try std.Thread.spawn(.{}, runMemoryServer, .{ transport, &server });
    defer {
        transport.closeClientToServer();
        srv_thread.join();
    }

    var client = mcp.Client.init(gpa, transport);
    defer client.deinit();

    // 1. Pre-initialize tools/list must fail; ping must succeed.
    {
        var r_pre = try client.listTools(null);
        defer r_pre.deinit();
        try std.testing.expect(r_pre.value.err != null);
        try std.testing.expectEqual(mcp.jsonrpc.ErrorCode.INVALID_REQUEST, r_pre.value.err.?.code);

        var r_ping = try client.ping();
        defer r_ping.deinit();
        try std.testing.expect(r_ping.value.err == null);
    }

    // 2. initialize + notifications/initialized
    {
        var r_init = try client.initialize(.{ .name = "test-client", .version = "1.0.0" });
        defer r_init.deinit();
        try std.testing.expect(r_init.value.err == null);
        const res = r_init.value.result.?.object;
        try std.testing.expectEqualStrings(mcp.PROTOCOL_VERSION, res.get("protocolVersion").?.string);
        try std.testing.expectEqualStrings("Use tools carefully.", res.get("instructions").?.string);
        const caps = res.get("capabilities").?.object;
        try std.testing.expect(caps.contains("tools"));
        try std.testing.expect(caps.contains("resources"));
        try std.testing.expect(caps.contains("prompts"));
        try std.testing.expect(caps.contains("logging"));
        try std.testing.expect(caps.contains("completions"));

        try client.sendInitialized();
    }

    // 3. Paginated tools/list (5 tools, page_size=2 -> 3 pages)
    {
        var total_tools: usize = 0;
        var cursor_buf: ?[]u8 = null;
        defer if (cursor_buf) |c| gpa.free(c);

        var pages: usize = 0;
        while (true) {
            var r = try client.listTools(cursor_buf);
            defer r.deinit();
            try std.testing.expect(r.value.err == null);
            const obj = r.value.result.?.object;
            const tools = obj.get("tools").?.array.items;
            total_tools += tools.len;
            pages += 1;

            if (pages == 1) {
                const add_def = tools[0].object;
                try std.testing.expectEqualStrings("add", add_def.get("name").?.string);
                try std.testing.expect(add_def.contains("inputSchema"));
                try std.testing.expect(add_def.contains("outputSchema"));
                try std.testing.expectEqual(true, add_def.get("annotations").?.object.get("readOnlyHint").?.bool);
            }

            if (cursor_buf) |c| {
                gpa.free(c);
                cursor_buf = null;
            }
            if (obj.get("nextCursor")) |nc| {
                cursor_buf = try gpa.dupe(u8, nc.string);
            } else break;
        }
        try std.testing.expectEqual(@as(usize, 5), total_tools);
        try std.testing.expectEqual(@as(usize, 3), pages);

        // Invalid cursor -> INVALID_PARAMS
        var r_bad = try client.listTools("!!!not-base64!!!");
        defer r_bad.deinit();
        try std.testing.expectEqual(mcp.jsonrpc.ErrorCode.INVALID_PARAMS, r_bad.value.err.?.code);
    }

    // 4. logging/setLevel -> warning, then tools/call with progressToken & structuredContent
    {
        var r_lvl = try client.setLogLevel(.warning);
        defer r_lvl.deinit();
        try std.testing.expect(r_lvl.value.err == null);

        var r_add = try client.callTool("add", .{ .a = 19, .b = 23 }, .{ .str = "prog-1" });
        defer r_add.deinit();
        try std.testing.expect(r_add.value.err == null);
        const res = r_add.value.result.?.object;
        try std.testing.expectEqual(@as(i64, 42), res.get("structuredContent").?.object.get("sum").?.integer);

        // Expect 2 progress notifications + 1 error log (debug log filtered out)
        var progress_count: usize = 0;
        var log_count: usize = 0;
        while (client.notifications.items.len > 0) {
            var n = try client.nextNotification();
            defer n.deinit();
            if (std.mem.eql(u8, n.value.method, "notifications/progress")) {
                progress_count += 1;
                try std.testing.expectEqualStrings("prog-1", n.value.params.?.object.get("progressToken").?.string);
            } else if (std.mem.eql(u8, n.value.method, "notifications/message")) {
                log_count += 1;
                try std.testing.expectEqualStrings("error", n.value.params.?.object.get("level").?.string);
            }
        }
        try std.testing.expectEqual(@as(usize, 2), progress_count);
        try std.testing.expectEqual(@as(usize, 1), log_count);
    }

    // 5. Rich media blocks, isError, and beforeToolCall policy deny
    {
        var r_media = try client.callTool("rich_media", .{}, null);
        defer r_media.deinit();
        const content = r_media.value.result.?.object.get("content").?.array.items;
        try std.testing.expectEqual(@as(usize, 4), content.len);
        try std.testing.expectEqualStrings("text", content[0].object.get("type").?.string);
        try std.testing.expectEqualStrings("image", content[1].object.get("type").?.string);
        try std.testing.expectEqualStrings("audio", content[2].object.get("type").?.string);
        try std.testing.expectEqualStrings("resource", content[3].object.get("type").?.string);

        var r_fail = try client.callTool("fail_tool", .{}, null);
        defer r_fail.deinit();
        try std.testing.expectEqual(true, r_fail.value.result.?.object.get("isError").?.bool);

        var r_deny = try client.callTool("forbidden_tool", .{}, null);
        defer r_deny.deinit();
        try std.testing.expectEqual(mcp.jsonrpc.ErrorCode.FORBIDDEN, r_deny.value.err.?.code);
    }

    // 6. Resources, URI templates, subscribe/unsubscribe notifications
    {
        var r_list = try client.listResources(null);
        defer r_list.deinit();
        try std.testing.expectEqual(@as(usize, 1), r_list.value.result.?.object.get("resources").?.array.items.len);

        var r_tmpl = try client.listResourceTemplates(null);
        defer r_tmpl.deinit();
        try std.testing.expectEqual(@as(usize, 1), r_tmpl.value.result.?.object.get("resourceTemplates").?.array.items.len);

        var r_static = try client.readResource("ra8://session/status");
        defer r_static.deinit();
        try std.testing.expectEqualStrings("{\"running\":false}", r_static.value.result.?.object.get("contents").?.array.items[0].object.get("text").?.string);

        var r_dyn = try client.readResource("ra8://core/cpu0/periph/sci0");
        defer r_dyn.deinit();
        try std.testing.expectEqualStrings("{\"core\":\"cpu0\",\"block\":\"sci0\"}", r_dyn.value.result.?.object.get("contents").?.array.items[0].object.get("text").?.string);

        var r_miss = try client.readResource("ra8://does/not/exist");
        defer r_miss.deinit();
        try std.testing.expectEqual(mcp.jsonrpc.ErrorCode.RESOURCE_NOT_FOUND, r_miss.value.err.?.code);

        var r_sub = try client.subscribeResource("ra8://session/status");
        defer r_sub.deinit();
        try std.testing.expect(try server.notifyResourceUpdated("ra8://session/status", transport.notificationSink()));

        var notif = try client.nextNotification();
        defer notif.deinit();
        try std.testing.expectEqualStrings("notifications/resources/updated", notif.value.method);
        try std.testing.expectEqualStrings("ra8://session/status", notif.value.params.?.object.get("uri").?.string);

        var r_unsub = try client.unsubscribeResource("ra8://session/status");
        defer r_unsub.deinit();
        try std.testing.expect(!try server.notifyResourceUpdated("ra8://session/status", transport.notificationSink()));
    }

    // 7. Prompts & Completions
    {
        var r_pl = try client.listPrompts(null);
        defer r_pl.deinit();
        try std.testing.expectEqual(@as(usize, 1), r_pl.value.result.?.object.get("prompts").?.array.items.len);

        var r_pg = try client.getPrompt("triage_hardfault", .{ .core = "cpu1" });
        defer r_pg.deinit();
        const msgs = r_pg.value.result.?.object.get("messages").?.array.items;
        try std.testing.expectEqualStrings("Inspect hardfault on cpu1", msgs[0].object.get("content").?.object.get("text").?.string);

        var r_comp = try client.complete(.{ .resource = "ra8://core/{core}/periph/{block}" }, .{ .name = "core", .value = "cp" });
        defer r_comp.deinit();
        const vals = r_comp.value.result.?.object.get("completion").?.object.get("values").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), vals.len);
        try std.testing.expectEqualStrings("cpu0", vals[0].string);
    }
}

test "Client.readResponseFor buffers out-of-order responses and nextNotification rejects non-notifications" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const transport = try mcp.MemoryTransport.init(gpa, io);
    defer transport.deinit();

    var client = mcp.Client.init(gpa, transport);
    defer client.deinit();

    // Server sends response id=2 before response id=1.
    try transport.sendToClient("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tag\":\"second\"}}");
    try transport.sendToClient("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tag\":\"first\"}}");

    var r1 = try client.readResponseFor(.{ .int = 1 });
    defer r1.deinit();
    try std.testing.expectEqualStrings("first", r1.value.result.?.object.get("tag").?.string);

    // Buffered response id=2 must be returned without dropping.
    var r2 = try client.readResponseFor(.{ .int = 2 });
    defer r2.deinit();
    try std.testing.expectEqualStrings("second", r2.value.result.?.object.get("tag").?.string);

    // Non-notification frame passed to nextNotification must return error.UnexpectedMessage (no panic).
    try transport.sendToClient("{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{}}");
    try std.testing.expectError(error.UnexpectedMessage, client.nextNotification());
}

test "Server isolates min_log_level and resource subscriptions per session" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const LogCounter = struct {
        count: usize = 0,
        fn send(ctx: *anyopaque, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
        }
    };

    const logTool = struct {
        fn call(ctx: *mcp.RequestContext, _: void) anyerror!mcp.ToolResult {
            try ctx.log(.info, "iso", .{ .string = "info-msg" });
            return try mcp.ToolResult.textAlloc(ctx.arena, "ok");
        }
    }.call;

    var router = mcp.Router.init(gpa);
    defer router.deinit();
    try router.addTool(void, void, .{ .name = "emit_info" }, logTool);
    try router.addResource(.{ .uri = "ra8://r/1", .name = "r1" }, null, readStaticStatus);

    var server = mcp.Server.init(gpa, io, &router, .{
        .require_initialized = false,
        .max_subscriptions = 1,
    });
    defer server.deinit();

    var lvl_a = std.atomic.Value(u8).init(@backingInt(mcp.protocol.LogLevel.info));
    var lvl_b = std.atomic.Value(u8).init(@backingInt(mcp.protocol.LogLevel.info));

    // Session A raises its log level to emergency -> must NOT mute Session B.
    const set_emerg = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"logging/setLevel\",\"params\":{\"level\":\"emergency\"}}";
    const r_set = (try server.handleMessage(set_emerg, .{
        .session_id = "sess-a",
        .min_log_level_override = &lvl_a,
    })) orelse return error.TestUnexpectedResult;
    defer gpa.free(r_set);

    var sink_a = LogCounter{};
    var sink_b = LogCounter{};
    const call_req = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"emit_info\",\"arguments\":{}}}";

    const ra = (try server.handleMessage(call_req, .{
        .session_id = "sess-a",
        .min_log_level_override = &lvl_a,
        .sink = .{ .ctx = &sink_a, .send_fn = LogCounter.send },
    })) orelse return error.TestUnexpectedResult;
    defer gpa.free(ra);
    try std.testing.expectEqual(@as(usize, 0), sink_a.count);

    const rb = (try server.handleMessage(call_req, .{
        .session_id = "sess-b",
        .min_log_level_override = &lvl_b,
        .sink = .{ .ctx = &sink_b, .send_fn = LogCounter.send },
    })) orelse return error.TestUnexpectedResult;
    defer gpa.free(rb);
    try std.testing.expectEqual(@as(usize, 1), sink_b.count);

    // Session A fills its max_subscriptions=1 quota -> Session B can still subscribe to the same URI.
    const sub_req = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"resources/subscribe\",\"params\":{\"uri\":\"ra8://r/1\"}}";
    const r_sa = (try server.handleMessage(sub_req, .{ .session_id = "sess-a" })) orelse return error.TestUnexpectedResult;
    defer gpa.free(r_sa);
    try std.testing.expect(std.mem.indexOf(u8, r_sa, "\"result\"") != null);

    const r_sb = (try server.handleMessage(sub_req, .{ .session_id = "sess-b" })) orelse return error.TestUnexpectedResult;
    defer gpa.free(r_sb);
    try std.testing.expect(std.mem.indexOf(u8, r_sb, "\"result\"") != null);

    // Session A unsubscribing does NOT affect Session B.
    const unsub_req = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"resources/unsubscribe\",\"params\":{\"uri\":\"ra8://r/1\"}}";
    const r_ua = (try server.handleMessage(unsub_req, .{ .session_id = "sess-a" })) orelse return error.TestUnexpectedResult;
    defer gpa.free(r_ua);
    try std.testing.expect(!server.isSubscribedForSession("sess-a", "ra8://r/1"));
    try std.testing.expect(server.isSubscribedForSession("sess-b", "ra8://r/1"));

    // removeSessionSubscriptions cleans up Session B cleanly.
    server.removeSessionSubscriptions("sess-b");
    try std.testing.expect(!server.isSubscribedForSession("sess-b", "ra8://r/1"));
}

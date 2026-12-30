const std = @import("std");
const jsonrpc = @import("jsonrpc.zig");
const protocol = @import("protocol.zig");
const pagination = @import("pagination.zig");
const cancel_mod = @import("cancel.zig");
const router_mod = @import("router.zig");

pub const ServerConfig = struct {
    info: protocol.Implementation = .{
        .name = "zig-mcp",
        .version = "0.2.1",
    },
    instructions: ?[]const u8 = null,
    page_size: usize = 50,
    parse_limits: jsonrpc.ParseLimits = .{},
    /// If true, non-lifecycle methods require `initialize` to have completed first.
    require_initialized: bool = true,
    /// Upper bound on active resource subscriptions per session to prevent memory exhaustion.
    max_subscriptions: usize = 1024,
    /// Global upper bound on active resource subscriptions across all sessions.
    max_total_subscriptions: usize = 8192,
    /// Maximum byte length of a single subscribed resource URI.
    max_subscription_uri_bytes: usize = 2048,
};

pub const LifecycleState = enum(u8) {
    uninitialized = 0,
    initializing = 1,
    ready = 2,
    closed = 3,
};

pub const DispatchOptions = struct {
    principal: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    sink: ?router_mod.NotificationSink = null,
    /// When provided, overrides the server's shared lifecycle state (e.g. per-session HTTP).
    lifecycle_override: ?*std.atomic.Value(u8) = null,
    /// When provided, overrides the server's shared minimum log level (e.g. per-session HTTP).
    min_log_level_override: ?*std.atomic.Value(u8) = null,
    /// When provided, receives the static negotiated protocol version on successful `initialize`.
    negotiated_protocol_version: ?*[]const u8 = null,
    /// When provided, reuses a cancellation token pre-registered by the transport before spawning
    /// an async worker thread (eliminates the pipelined `tools/call` + `notifications/cancelled` race).
    pre_registered_cancel: ?cancel_mod.CancelToken = null,
};

fn sessionEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |sa| {
        if (b) |sb| return std.mem.eql(u8, sa, sb);
        return false;
    }
    return b == null;
}

const SubscriptionEntry = struct {
    session_id: ?[]u8,
    uri: []u8,
};

pub const Server = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    router: *router_mod.Router,
    config: ServerConfig,

    lifecycle: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(LifecycleState.uninitialized)),
    min_log_level: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(protocol.LogLevel.info)),
    cancel_registry: cancel_mod.CancelRegistry,

    caps_mutex: std.Io.Mutex = .init,
    client_capabilities: protocol.ClientCapabilities = .{},

    sub_mutex: std.Io.Mutex = .init,
    subscriptions: std.ArrayList(SubscriptionEntry) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, router: *router_mod.Router, config: ServerConfig) Server {
        return .{
            .gpa = gpa,
            .io = io,
            .router = router,
            .config = config,
            .cancel_registry = cancel_mod.CancelRegistry.init(gpa),
        };
    }

    pub fn deinit(self: *Server) void {
        self.cancel_registry.deinit();
        for (self.subscriptions.items) |entry| {
            if (entry.session_id) |sid| self.gpa.free(sid);
            self.gpa.free(entry.uri);
        }
        self.subscriptions.deinit(self.gpa);
    }

    fn lifecycleFromByte(raw: u8) LifecycleState {
        return switch (raw) {
            @backingInt(LifecycleState.uninitialized) => .uninitialized,
            @backingInt(LifecycleState.initializing) => .initializing,
            @backingInt(LifecycleState.ready) => .ready,
            else => .closed,
        };
    }

    fn logLevelFromByte(raw: u8) protocol.LogLevel {
        return protocol.LogLevel.fromByte(raw);
    }

    pub fn getLifecycle(self: *const Server) LifecycleState {
        return lifecycleFromByte(self.lifecycle.load(.acquire));
    }

    pub fn getMinLogLevel(self: *const Server) protocol.LogLevel {
        return logLevelFromByte(self.min_log_level.load(.acquire));
    }

    pub fn getClientCapabilities(self: *Server) protocol.ClientCapabilities {
        self.caps_mutex.lockUncancelable(self.io);
        defer self.caps_mutex.unlock(self.io);
        return self.client_capabilities;
    }

    pub fn isSubscribedForSession(self: *Server, session_id: ?[]const u8, uri: []const u8) bool {
        self.sub_mutex.lockUncancelable(self.io);
        defer self.sub_mutex.unlock(self.io);
        for (self.subscriptions.items) |entry| {
            if (sessionEql(entry.session_id, session_id) and std.mem.eql(u8, entry.uri, uri)) {
                return true;
            }
        }
        return false;
    }

    pub fn isSubscribed(self: *Server, uri: []const u8) bool {
        return self.isSubscribedForSession(null, uri);
    }

    /// Drops all resource subscriptions owned by `session_id`.
    pub fn removeSessionSubscriptions(self: *Server, session_id: ?[]const u8) void {
        self.sub_mutex.lockUncancelable(self.io);
        defer self.sub_mutex.unlock(self.io);
        var i: usize = 0;
        while (i < self.subscriptions.items.len) {
            if (sessionEql(self.subscriptions.items[i].session_id, session_id)) {
                const removed = self.subscriptions.swapRemove(i);
                if (removed.session_id) |sid| self.gpa.free(sid);
                self.gpa.free(removed.uri);
            } else {
                i += 1;
            }
        }
    }

    /// Emits `notifications/resources/updated` to `sink` if `(session_id, uri)` is currently subscribed.
    pub fn notifyResourceUpdatedForSession(
        self: *Server,
        session_id: ?[]const u8,
        uri: []const u8,
        sink: router_mod.NotificationSink,
    ) anyerror!bool {
        if (!self.isSubscribedForSession(session_id, uri)) return false;
        const Payload = struct { uri: []const u8 };
        const raw = try jsonrpc.formatNotificationAlloc(self.gpa, "notifications/resources/updated", Payload{ .uri = uri });
        defer self.gpa.free(raw);
        try sink.send(raw);
        return true;
    }

    /// Emits `notifications/resources/updated` to `sink` if `uri` is currently subscribed (stdio/default session).
    pub fn notifyResourceUpdated(self: *Server, uri: []const u8, sink: router_mod.NotificationSink) anyerror!bool {
        return self.notifyResourceUpdatedForSession(null, uri, sink);
    }

    /// Triggers cancellation for an in-flight request scoped to `(session_id, id)`.
    pub fn cancelRequest(self: *Server, session_id: ?[]const u8, id: jsonrpc.Id, reason: ?[]const u8) bool {
        return self.cancel_registry.cancel(self.io, session_id, id, reason);
    }

    /// Cancels all in-flight requests belonging to `session_id`.
    pub fn cancelSession(self: *Server, session_id: ?[]const u8, reason: ?[]const u8) void {
        self.cancel_registry.cancelSession(self.io, session_id, reason);
    }

    /// Processes an already-parsed JSON-RPC message using `arena` for request-scoped scratch.
    /// Avoids double JSON parsing when the transport has already parsed the incoming frame.
    pub fn handleParsedMessage(
        self: *Server,
        arena: std.mem.Allocator,
        msg: jsonrpc.Message,
        opts: DispatchOptions,
    ) std.mem.Allocator.Error!?[]u8 {
        switch (msg) {
            .notification => |notif| {
                self.handleNotification(notif, opts);
                return null;
            },
            .response => return null,
            .request => |req| {
                return try self.handleRequest(arena, req, opts);
            },
        }
    }

    /// Processes a single incoming raw JSON-RPC message.
    /// Returns an owned JSON response slice (allocated from `self.gpa`) or `null` for notifications.
    pub fn handleMessage(
        self: *Server,
        raw_input: []const u8,
        opts: DispatchOptions,
    ) std.mem.Allocator.Error!?[]u8 {
        var req_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer req_arena.deinit();
        const arena = req_arena.allocator();

        const msg = jsonrpc.parseMessageBounded(arena, raw_input, self.config.parse_limits) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const mapped: struct { code: i32, text: []const u8 } = switch (err) {
                error.PayloadTooLarge => .{ .code = jsonrpc.ErrorCode.PAYLOAD_TOO_LARGE, .text = "Payload exceeds maximum allowed size" },
                error.MaxDepthExceeded => .{ .code = jsonrpc.ErrorCode.INVALID_REQUEST, .text = "JSON nesting depth limit exceeded" },
                error.MaxKeysExceeded => .{ .code = jsonrpc.ErrorCode.INVALID_REQUEST, .text = "JSON object key limit exceeded" },
                error.MaxArrayItemsExceeded => .{ .code = jsonrpc.ErrorCode.INVALID_REQUEST, .text = "JSON array item limit exceeded" },
                error.InvalidJson => .{ .code = jsonrpc.ErrorCode.PARSE_ERROR, .text = "Parse error: invalid JSON" },
                error.InvalidJsonRpc => .{ .code = jsonrpc.ErrorCode.INVALID_REQUEST, .text = "Invalid JSON-RPC 2.0 request" },
                error.OutOfMemory => return error.OutOfMemory,
            };
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, null, mapped.code, mapped.text, null);
        };

        return try self.handleParsedMessage(arena, msg, opts);
    }

    fn handleNotification(self: *Server, notif: jsonrpc.Notification, opts: DispatchOptions) void {
        if (std.mem.eql(u8, notif.method, "notifications/initialized")) {
            const state_ptr = opts.lifecycle_override orelse &self.lifecycle;
            if (lifecycleFromByte(state_ptr.load(.acquire)) == .initializing) {
                state_ptr.store(@backingInt(LifecycleState.ready), .release);
            }
            return;
        }
        if (std.mem.eql(u8, notif.method, "notifications/cancelled")) {
            const p = notif.params orelse return;
            if (p != .object) return;
            const rid_val = p.object.get("requestId") orelse return;
            const rid = jsonrpc.Id.fromJsonValue(rid_val) orelse return;
            const reason: ?[]const u8 = if (p.object.get("reason")) |rv|
                (if (rv == .string) rv.string else null)
            else
                null;
            _ = self.cancel_registry.cancel(self.io, opts.session_id, rid, reason);
            return;
        }
    }

    fn handleRequest(
        self: *Server,
        arena: std.mem.Allocator,
        req: jsonrpc.Request,
        opts: DispatchOptions,
    ) std.mem.Allocator.Error![]u8 {
        const state_ptr = opts.lifecycle_override orelse &self.lifecycle;

        const current_state = lifecycleFromByte(state_ptr.load(.acquire));
        if (current_state == .closed) {
            return try jsonrpc.formatErrorResponseAlloc(
                self.gpa,
                req.id,
                jsonrpc.ErrorCode.INVALID_REQUEST,
                "Server session is closed",
                null,
            );
        }

        if (std.mem.eql(u8, req.method, "ping")) {
            return try jsonrpc.formatSuccessResponseAlloc(self.gpa, req.id, protocol.EmptyObject{});
        }

        if (std.mem.eql(u8, req.method, "initialize")) {
            const init_res = try self.handleInitialize(arena, req, state_ptr);
            if (opts.negotiated_protocol_version) |out| {
                if (init_res.negotiated_version) |ver| out.* = ver;
            }
            return init_res.response;
        }

        if (self.config.require_initialized and current_state == .uninitialized) {
            return try jsonrpc.formatErrorResponseAlloc(
                self.gpa,
                req.id,
                jsonrpc.ErrorCode.INVALID_REQUEST,
                "Server not initialized: call initialize first",
                null,
            );
        }

        const owns_cancel_tok = opts.pre_registered_cancel == null;
        const cancel_tok = opts.pre_registered_cancel orelse try self.cancel_registry.register(self.io, opts.session_id, req.id);
        defer if (owns_cancel_tok) self.cancel_registry.unregisterToken(self.io, cancel_tok);
        const log_level_ptr = opts.min_log_level_override orelse &self.min_log_level;

        var ctx = router_mod.RequestContext{
            .gpa = self.gpa,
            .arena = arena,
            .io = self.io,
            .request_id = req.id,
            .progress_token = protocol.extractProgressToken(req.params),
            .cancel = cancel_tok,
            .principal = opts.principal,
            .session_id = opts.session_id,
            .sink = opts.sink,
            .min_log_level = log_level_ptr,
        };

        if (std.mem.eql(u8, req.method, "tools/list")) {
            return try self.handleToolsList(arena, req);
        }
        if (std.mem.eql(u8, req.method, "tools/call")) {
            return try self.handleToolsCall(&ctx, req);
        }
        if (std.mem.eql(u8, req.method, "resources/list")) {
            return try self.handleResourcesList(arena, req);
        }
        if (std.mem.eql(u8, req.method, "resources/templates/list")) {
            return try self.handleResourceTemplatesList(arena, req);
        }
        if (std.mem.eql(u8, req.method, "resources/read")) {
            return try self.handleResourcesRead(&ctx, req);
        }
        if (std.mem.eql(u8, req.method, "resources/subscribe")) {
            return try self.handleResourcesSubscribe(req, opts.session_id);
        }
        if (std.mem.eql(u8, req.method, "resources/unsubscribe")) {
            return try self.handleResourcesUnsubscribe(req, opts.session_id);
        }
        if (std.mem.eql(u8, req.method, "prompts/list")) {
            return try self.handlePromptsList(arena, req);
        }
        if (std.mem.eql(u8, req.method, "prompts/get")) {
            return try self.handlePromptsGet(&ctx, req);
        }
        if (std.mem.eql(u8, req.method, "completion/complete")) {
            return try self.handleCompletionComplete(&ctx, req);
        }
        if (std.mem.eql(u8, req.method, "logging/setLevel")) {
            return try self.handleLoggingSetLevel(req, log_level_ptr);
        }

        return try jsonrpc.formatErrorResponseAlloc(
            self.gpa,
            req.id,
            jsonrpc.ErrorCode.METHOD_NOT_FOUND,
            "Method not found",
            null,
        );
    }

    const InitializeResult = struct {
        response: []u8,
        negotiated_version: ?[]const u8 = null,
    };

    fn handleInitialize(
        self: *Server,
        arena: std.mem.Allocator,
        req: jsonrpc.Request,
        state_ptr: *std.atomic.Value(u8),
    ) std.mem.Allocator.Error!InitializeResult {
        const cur = lifecycleFromByte(state_ptr.load(.acquire));
        if (self.config.require_initialized and cur != .uninitialized) {
            return .{
                .response = try jsonrpc.formatErrorResponseAlloc(
                    self.gpa,
                    req.id,
                    jsonrpc.ErrorCode.INVALID_REQUEST,
                    "Server already initialized",
                    null,
                ),
            };
        }

        const params = jsonrpc.decodeParams(protocol.InitializeParams, arena, req.params) catch {
            return .{
                .response = try jsonrpc.formatErrorResponseAlloc(
                    self.gpa,
                    req.id,
                    jsonrpc.ErrorCode.INVALID_PARAMS,
                    "Invalid initialize params",
                    null,
                ),
            };
        };

        if (params.protocolVersion.len == 0) {
            return .{
                .response = try jsonrpc.formatErrorResponseAlloc(
                    self.gpa,
                    req.id,
                    jsonrpc.ErrorCode.INVALID_PARAMS,
                    "protocolVersion must not be empty",
                    null,
                ),
            };
        }

        const negotiated_version = protocol.negotiateProtocolVersion(params.protocolVersion);

        // Atomically claim the uninitialized -> initializing transition so concurrent
        // `initialize` calls cannot both succeed or race on `client_capabilities`.
        if (state_ptr.cmpxchgStrong(
            @backingInt(LifecycleState.uninitialized),
            @backingInt(LifecycleState.initializing),
            .acq_rel,
            .acquire,
        )) |prev_raw| {
            if (lifecycleFromByte(prev_raw) == .closed) {
                return .{
                    .response = try jsonrpc.formatErrorResponseAlloc(
                        self.gpa,
                        req.id,
                        jsonrpc.ErrorCode.INVALID_REQUEST,
                        "Server session is closed",
                        null,
                    ),
                };
            }
            if (self.config.require_initialized) {
                return .{
                    .response = try jsonrpc.formatErrorResponseAlloc(
                        self.gpa,
                        req.id,
                        jsonrpc.ErrorCode.INVALID_REQUEST,
                        "Server already initialized",
                        null,
                    ),
                };
            }
        }

        self.caps_mutex.lockUncancelable(self.io);
        self.client_capabilities = params.capabilities;
        self.caps_mutex.unlock(self.io);

        const result = protocol.InitializeResult{
            .protocolVersion = negotiated_version,
            .capabilities = self.router.capabilities(),
            .serverInfo = self.config.info,
            .instructions = self.config.instructions,
        };
        return .{
            .response = try jsonrpc.formatSuccessResponseAlloc(self.gpa, req.id, result),
            .negotiated_version = negotiated_version,
        };
    }

    fn extractCursor(params: ?std.json.Value) error{InvalidParams}!?[]const u8 {
        const p = params orelse return null;
        if (p != .object) return error.InvalidParams;
        const c = p.object.get("cursor") orelse return null;
        return switch (c) {
            .null => null,
            .string => |s| s,
            else => error.InvalidParams,
        };
    }

    fn handleToolsList(self: *Server, arena: std.mem.Allocator, req: jsonrpc.Request) std.mem.Allocator.Error![]u8 {
        const cursor = extractCursor(req.params) catch {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid cursor parameter", null);
        };
        const page = pagination.paginateSlice(
            router_mod.RegisteredTool,
            arena,
            self.router.tools.items,
            cursor,
            self.config.page_size,
        ) catch |err| switch (err) {
            error.InvalidCursor => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid pagination cursor", null),
            error.OutOfMemory => return error.OutOfMemory,
        };

        const defs = try arena.alloc(protocol.ToolDefinition, page.items.len);
        for (page.items, 0..) |item, i| defs[i] = item.def;

        const Result = struct {
            tools: []const protocol.ToolDefinition,
            nextCursor: ?[]const u8 = null,
        };
        return try jsonrpc.formatSuccessResponseAlloc(self.gpa, req.id, Result{
            .tools = defs,
            .nextCursor = page.next_cursor,
        });
    }

    fn handleToolsCall(self: *Server, ctx: *router_mod.RequestContext, req: jsonrpc.Request) std.mem.Allocator.Error![]u8 {
        const p = req.params orelse {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Missing params for tools/call", null);
        };
        if (p != .object) {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Params must be an object", null);
        }
        const name_val = p.object.get("name") orelse {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Missing tool name", null);
        };
        if (name_val != .string or name_val.string.len == 0) {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Tool name must be a non-empty string", null);
        }

        const tool = self.router.findTool(name_val.string) orelse {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Unknown tool", null);
        };

        const raw_args: ?std.json.Value = if (p.object.get("arguments")) |av| switch (av) {
            .object => av,
            .null => null,
            else => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Tool arguments must be an object", null),
        } else null;

        if (self.router.before_tool_call) |hook| {
            switch (hook.check_fn(hook.userdata, ctx, tool.def.name, raw_args)) {
                .allow => {},
                .deny => |d| {
                    return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, d.code, d.message, null);
                },
            }
        }

        const tool_result = tool.dispatch(tool.userdata, ctx, raw_args) catch |err| switch (err) {
            error.Cancelled => {
                return try jsonrpc.formatErrorResponseAlloc(
                    self.gpa,
                    req.id,
                    jsonrpc.ErrorCode.REQUEST_CANCELLED,
                    "Request cancelled",
                    null,
                );
            },
            error.InvalidParams => {
                return try jsonrpc.formatErrorResponseAlloc(
                    self.gpa,
                    req.id,
                    jsonrpc.ErrorCode.INVALID_PARAMS,
                    "Invalid tool arguments",
                    null,
                );
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                const err_res = try protocol.ToolResult.errTextAlloc(ctx.arena, "Tool execution error");
                return try jsonrpc.formatSuccessResponseAlloc(self.gpa, req.id, err_res);
            },
        };

        if (ctx.isCancelled()) {
            return try jsonrpc.formatErrorResponseAlloc(
                self.gpa,
                req.id,
                jsonrpc.ErrorCode.REQUEST_CANCELLED,
                "Request cancelled",
                null,
            );
        }

        return try jsonrpc.formatSuccessResponseAlloc(self.gpa, req.id, tool_result);
    }

    fn handleResourcesList(self: *Server, arena: std.mem.Allocator, req: jsonrpc.Request) std.mem.Allocator.Error![]u8 {
        const cursor = extractCursor(req.params) catch {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid cursor parameter", null);
        };
        const page = pagination.paginateSlice(
            router_mod.RegisteredResource,
            arena,
            self.router.resources.items,
            cursor,
            self.config.page_size,
        ) catch |err| switch (err) {
            error.InvalidCursor => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid pagination cursor", null),
            error.OutOfMemory => return error.OutOfMemory,
        };

        const defs = try arena.alloc(protocol.ResourceDefinition, page.items.len);
        for (page.items, 0..) |item, i| defs[i] = item.def;

        const Result = struct {
            resources: []const protocol.ResourceDefinition,
            nextCursor: ?[]const u8 = null,
        };
        return try jsonrpc.formatSuccessResponseAlloc(self.gpa, req.id, Result{
            .resources = defs,
            .nextCursor = page.next_cursor,
        });
    }

    fn handleResourceTemplatesList(self: *Server, arena: std.mem.Allocator, req: jsonrpc.Request) std.mem.Allocator.Error![]u8 {
        const cursor = extractCursor(req.params) catch {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid cursor parameter", null);
        };
        const page = pagination.paginateSlice(
            router_mod.RegisteredResourceTemplate,
            arena,
            self.router.resource_templates.items,
            cursor,
            self.config.page_size,
        ) catch |err| switch (err) {
            error.InvalidCursor => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid pagination cursor", null),
            error.OutOfMemory => return error.OutOfMemory,
        };

        const defs = try arena.alloc(protocol.ResourceTemplate, page.items.len);
        for (page.items, 0..) |item, i| defs[i] = item.def;

        const Result = struct {
            resourceTemplates: []const protocol.ResourceTemplate,
            nextCursor: ?[]const u8 = null,
        };
        return try jsonrpc.formatSuccessResponseAlloc(self.gpa, req.id, Result{
            .resourceTemplates = defs,
            .nextCursor = page.next_cursor,
        });
    }

    fn handleResourcesRead(self: *Server, ctx: *router_mod.RequestContext, req: jsonrpc.Request) std.mem.Allocator.Error![]u8 {
        const p = req.params orelse {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Missing params for resources/read", null);
        };
        if (p != .object) {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Params must be an object", null);
        }
        const uri_val = p.object.get("uri") orelse {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Missing uri", null);
        };
        if (uri_val != .string or uri_val.string.len == 0) {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "uri must be a non-empty string", null);
        }

        const Result = struct {
            contents: []const protocol.ResourceContents,
        };

        if (self.router.findResource(uri_val.string)) |res| {
            const contents = res.handler(res.userdata, ctx, uri_val.string) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Cancelled => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.REQUEST_CANCELLED, "Request cancelled", null),
                error.InvalidParams => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid resource parameters", null),
                error.ResourceNotFound => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.RESOURCE_NOT_FOUND, "Resource not found", null),
                else => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INTERNAL_ERROR, "Internal resource error", null),
            };
            if (ctx.isCancelled()) {
                return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.REQUEST_CANCELLED, "Request cancelled", null);
            }
            return try jsonrpc.formatSuccessResponseAlloc(self.gpa, req.id, Result{ .contents = contents });
        }

        for (self.router.resource_templates.items) |*tmpl| {
            if (try protocol.matchUriTemplate(ctx.arena, tmpl.def.uriTemplate, uri_val.string)) |captured| {
                const contents = tmpl.handler(tmpl.userdata, ctx, uri_val.string, captured) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Cancelled => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.REQUEST_CANCELLED, "Request cancelled", null),
                    error.InvalidParams => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid resource parameters", null),
                    error.ResourceNotFound => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.RESOURCE_NOT_FOUND, "Resource not found", null),
                    else => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INTERNAL_ERROR, "Internal resource error", null),
                };
                if (ctx.isCancelled()) {
                    return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.REQUEST_CANCELLED, "Request cancelled", null);
                }
                return try jsonrpc.formatSuccessResponseAlloc(self.gpa, req.id, Result{ .contents = contents });
            }
        }

        return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.RESOURCE_NOT_FOUND, "Resource not found", null);
    }

    fn handleResourcesSubscribe(self: *Server, req: jsonrpc.Request, session_id: ?[]const u8) std.mem.Allocator.Error![]u8 {
        if (!self.router.enable_resource_subscribe or self.router.capabilities().resources == null) {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.METHOD_NOT_FOUND, "Resource subscriptions not supported", null);
        }
        const p = req.params orelse {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Missing uri", null);
        };
        if (p != .object) return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid params", null);
        const uri_val = p.object.get("uri") orelse return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Missing uri", null);
        if (uri_val != .string or uri_val.string.len == 0) return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "uri must be a non-empty string", null);
        if (uri_val.string.len > self.config.max_subscription_uri_bytes) {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Resource URI exceeds maximum allowed length", null);
        }

        self.sub_mutex.lockUncancelable(self.io);
        defer self.sub_mutex.unlock(self.io);
        var session_count: usize = 0;
        for (self.subscriptions.items) |existing| {
            if (sessionEql(existing.session_id, session_id)) {
                if (std.mem.eql(u8, existing.uri, uri_val.string)) {
                    return try jsonrpc.formatSuccessResponseAlloc(self.gpa, req.id, protocol.EmptyObject{});
                }
                session_count += 1;
            }
        }
        if (session_count >= self.config.max_subscriptions or self.subscriptions.items.len >= self.config.max_total_subscriptions) {
            return try jsonrpc.formatErrorResponseAlloc(
                self.gpa,
                req.id,
                jsonrpc.ErrorCode.INVALID_REQUEST,
                "Maximum resource subscriptions reached",
                null,
            );
        }
        const owned_sid: ?[]u8 = if (session_id) |sid| try self.gpa.dupe(u8, sid) else null;
        errdefer if (owned_sid) |sid| self.gpa.free(sid);
        const uri_copy = try self.gpa.dupe(u8, uri_val.string);
        errdefer self.gpa.free(uri_copy);
        try self.subscriptions.append(self.gpa, .{
            .session_id = owned_sid,
            .uri = uri_copy,
        });
        return try jsonrpc.formatSuccessResponseAlloc(self.gpa, req.id, protocol.EmptyObject{});
    }

    fn handleResourcesUnsubscribe(self: *Server, req: jsonrpc.Request, session_id: ?[]const u8) std.mem.Allocator.Error![]u8 {
        if (!self.router.enable_resource_subscribe or self.router.capabilities().resources == null) {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.METHOD_NOT_FOUND, "Resource subscriptions not supported", null);
        }
        const p = req.params orelse {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Missing uri", null);
        };
        if (p != .object) return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid params", null);
        const uri_val = p.object.get("uri") orelse return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Missing uri", null);
        if (uri_val != .string or uri_val.string.len == 0) return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "uri must be a non-empty string", null);

        self.sub_mutex.lockUncancelable(self.io);
        defer self.sub_mutex.unlock(self.io);
        var i: usize = 0;
        while (i < self.subscriptions.items.len) : (i += 1) {
            const entry = self.subscriptions.items[i];
            if (sessionEql(entry.session_id, session_id) and std.mem.eql(u8, entry.uri, uri_val.string)) {
                const removed = self.subscriptions.swapRemove(i);
                if (removed.session_id) |sid| self.gpa.free(sid);
                self.gpa.free(removed.uri);
                break;
            }
        }
        return try jsonrpc.formatSuccessResponseAlloc(self.gpa, req.id, protocol.EmptyObject{});
    }

    fn handlePromptsList(self: *Server, arena: std.mem.Allocator, req: jsonrpc.Request) std.mem.Allocator.Error![]u8 {
        const cursor = extractCursor(req.params) catch {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid cursor parameter", null);
        };
        const page = pagination.paginateSlice(
            router_mod.RegisteredPrompt,
            arena,
            self.router.prompts.items,
            cursor,
            self.config.page_size,
        ) catch |err| switch (err) {
            error.InvalidCursor => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid pagination cursor", null),
            error.OutOfMemory => return error.OutOfMemory,
        };

        const defs = try arena.alloc(protocol.PromptDefinition, page.items.len);
        for (page.items, 0..) |item, i| defs[i] = item.def;

        const Result = struct {
            prompts: []const protocol.PromptDefinition,
            nextCursor: ?[]const u8 = null,
        };
        return try jsonrpc.formatSuccessResponseAlloc(self.gpa, req.id, Result{
            .prompts = defs,
            .nextCursor = page.next_cursor,
        });
    }

    fn handlePromptsGet(self: *Server, ctx: *router_mod.RequestContext, req: jsonrpc.Request) std.mem.Allocator.Error![]u8 {
        const p = req.params orelse {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Missing params for prompts/get", null);
        };
        if (p != .object) return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid params", null);
        const name_val = p.object.get("name") orelse return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Missing prompt name", null);
        if (name_val != .string or name_val.string.len == 0) return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Prompt name must be a non-empty string", null);

        const prompt = self.router.findPrompt(name_val.string) orelse {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Unknown prompt", null);
        };

        const args_map: ?std.json.ObjectMap = if (p.object.get("arguments")) |av| switch (av) {
            .object => |m| m,
            .null => null,
            else => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Prompt arguments must be an object", null),
        } else null;

        if (args_map) |m| {
            var it = m.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* != .string) {
                    return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Prompt argument values must be strings", null);
                }
            }
        }
        if (prompt.def.arguments) |declared_args| {
            for (declared_args) |decl| {
                if (decl.required orelse false) {
                    const provided = if (args_map) |m| m.get(decl.name) else null;
                    if (provided == null) {
                        return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Missing required prompt argument", null);
                    }
                }
            }
        }

        const result = prompt.handler(prompt.userdata, ctx, args_map) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Cancelled => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.REQUEST_CANCELLED, "Request cancelled", null),
            error.InvalidParams => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid prompt arguments", null),
            else => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INTERNAL_ERROR, "Internal prompt error", null),
        };
        if (ctx.isCancelled()) {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.REQUEST_CANCELLED, "Request cancelled", null);
        }

        return try jsonrpc.formatSuccessResponseAlloc(self.gpa, req.id, result);
    }

    fn handleCompletionComplete(self: *Server, ctx: *router_mod.RequestContext, req: jsonrpc.Request) std.mem.Allocator.Error![]u8 {
        const handler = self.router.completion_handler orelse {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.METHOD_NOT_FOUND, "Completions not supported", null);
        };
        const p = req.params orelse return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Missing params", null);
        if (p != .object) return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid params", null);

        const ref_val = p.object.get("ref") orelse return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Missing ref", null);
        const arg_val = p.object.get("argument") orelse return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Missing argument", null);
        if (ref_val != .object or arg_val != .object) {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid ref or argument", null);
        }

        const ref_type = ref_val.object.get("type") orelse return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Missing ref.type", null);
        if (ref_type != .string) return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid ref.type", null);

        const ref: protocol.CompletionRef = if (std.mem.eql(u8, ref_type.string, "ref/prompt")) blk: {
            const n = ref_val.object.get("name") orelse return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Missing ref.name", null);
            if (n != .string) return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid ref.name", null);
            break :blk .{ .prompt = n.string };
        } else if (std.mem.eql(u8, ref_type.string, "ref/resource")) blk: {
            const u = ref_val.object.get("uri") orelse return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Missing ref.uri", null);
            if (u != .string) return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid ref.uri", null);
            break :blk .{ .resource = u.string };
        } else {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Unsupported ref.type", null);
        };

        var completion_ctx_args: ?std.json.ObjectMap = null;
        if (p.object.get("context")) |ctx_val| {
            switch (ctx_val) {
                .null => {},
                .object => |ctx_obj| {
                    if (ctx_obj.get("arguments")) |cargs| {
                        switch (cargs) {
                            .null => {},
                            .object => |cm| {
                                var cit = cm.iterator();
                                while (cit.next()) |entry| {
                                    if (entry.value_ptr.* != .string) {
                                        return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid completion context arguments", null);
                                    }
                                }
                                completion_ctx_args = cm;
                            },
                            else => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid completion context arguments", null),
                        }
                    }
                },
                else => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid completion context", null),
            }
        }

        const arg_name = arg_val.object.get("name") orelse return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Missing argument.name", null);
        const arg_value = arg_val.object.get("value") orelse return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Missing argument.value", null);
        if (arg_name != .string or arg_value != .string) {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid argument fields", null);
        }

        ctx.completion_context = completion_ctx_args;
        defer ctx.completion_context = null;

        var comp_result = handler(self.router.completion_userdata, ctx, ref, .{
            .name = arg_name.string,
            .value = arg_value.string,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Cancelled => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.REQUEST_CANCELLED, "Request cancelled", null),
            error.InvalidParams => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid completion parameters", null),
            else => return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INTERNAL_ERROR, "Internal completion error", null),
        };
        if (ctx.isCancelled()) {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.REQUEST_CANCELLED, "Request cancelled", null);
        }

        // MCP 2025-11-25 requires completion.values to contain at most 100 items.
        if (comp_result.values.len > 100) {
            if (comp_result.total == null) comp_result.total = comp_result.values.len;
            comp_result.values = comp_result.values[0..100];
            comp_result.hasMore = true;
        }

        const Result = struct {
            completion: protocol.CompletionResult,
        };
        return try jsonrpc.formatSuccessResponseAlloc(self.gpa, req.id, Result{ .completion = comp_result });
    }

    fn handleLoggingSetLevel(
        self: *Server,
        req: jsonrpc.Request,
        log_level_ptr: *std.atomic.Value(u8),
    ) std.mem.Allocator.Error![]u8 {
        if (!self.router.enable_logging) {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.METHOD_NOT_FOUND, "Logging not supported", null);
        }
        const p = req.params orelse return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Missing level", null);
        if (p != .object) return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Invalid params", null);
        const lvl_val = p.object.get("level") orelse return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Missing level", null);
        if (lvl_val != .string) return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "level must be a string", null);

        const level = protocol.LogLevel.parse(lvl_val.string) orelse {
            return try jsonrpc.formatErrorResponseAlloc(self.gpa, req.id, jsonrpc.ErrorCode.INVALID_PARAMS, "Unknown log level", null);
        };
        log_level_ptr.store(@backingInt(level), .release);
        return try jsonrpc.formatSuccessResponseAlloc(self.gpa, req.id, protocol.EmptyObject{});
    }
};

const std = @import("std");
const jsonrpc = @import("jsonrpc.zig");
const protocol = @import("protocol.zig");
const schema = @import("schema.zig");
const cancel_mod = @import("cancel.zig");

pub const NotificationSink = struct {
    ctx: *anyopaque,
    send_fn: *const fn (ctx: *anyopaque, raw_json: []const u8) anyerror!void,

    pub fn send(self: NotificationSink, raw_json: []const u8) anyerror!void {
        return self.send_fn(self.ctx, raw_json);
    }
};

pub const RequestContext = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    request_id: ?jsonrpc.Id = null,
    progress_token: ?protocol.ProgressToken = null,
    cancel: cancel_mod.CancelToken = .none,
    principal: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    sink: ?NotificationSink = null,
    min_log_level: ?*const std.atomic.Value(u8) = null,
    /// Optional `params.context.arguments` map provided by `completion/complete` (MCP 2025-11-25).
    completion_context: ?std.json.ObjectMap = null,

    /// Looks up a string argument from `params.context.arguments` during `completion/complete`.
    pub fn completionContextArg(self: *const RequestContext, name: []const u8) ?[]const u8 {
        const ctx_map = self.completion_context orelse return null;
        const val = ctx_map.get(name) orelse return null;
        return if (val == .string) val.string else null;
    }

    pub fn isCancelled(self: *const RequestContext) bool {
        return self.cancel.isCancelled();
    }

    pub fn throwIfCancelled(self: *const RequestContext) error{Cancelled}!void {
        return self.cancel.throwIfCancelled();
    }

    /// Emits `notifications/progress` if the client attached `_meta.progressToken`.
    pub fn reportProgress(self: *RequestContext, progress: f64, total: ?f64, message: ?[]const u8) anyerror!void {
        if (!std.math.isFinite(progress)) return error.InvalidProgress;
        if (total) |t| {
            if (!std.math.isFinite(t)) return error.InvalidProgress;
        }
        const tok = self.progress_token orelse return;
        const s = self.sink orelse return;
        const notif = protocol.ProgressNotification{
            .progressToken = tok,
            .progress = progress,
            .total = total,
            .message = message,
        };
        const raw = try jsonrpc.formatNotificationAlloc(self.arena, "notifications/progress", notif);
        try s.send(raw);
    }

    /// Emits `notifications/message` if `level` meets or exceeds the client's `logging/setLevel`.
    pub fn log(
        self: *RequestContext,
        level: protocol.LogLevel,
        logger: ?[]const u8,
        data: std.json.Value,
    ) anyerror!void {
        const s = self.sink orelse return;
        const min_level: protocol.LogLevel = if (self.min_log_level) |atomic|
            protocol.LogLevel.fromByte(atomic.load(.acquire))
        else
            .info;
        if (!min_level.shouldEmit(level)) return;

        const Payload = struct {
            level: []const u8,
            logger: ?[]const u8 = null,
            data: std.json.Value,
        };
        const raw = try jsonrpc.formatNotificationAlloc(self.arena, "notifications/message", Payload{
            .level = @tagName(level),
            .logger = logger,
            .data = data,
        });
        try s.send(raw);
    }
};

pub const PolicyDecision = union(enum) {
    allow,
    deny: struct {
        code: i32 = jsonrpc.ErrorCode.FORBIDDEN,
        message: []const u8 = "Tool call denied by policy",
    },
};

pub const BeforeToolCallHook = struct {
    userdata: ?*anyopaque = null,
    check_fn: *const fn (
        userdata: ?*anyopaque,
        ctx: *RequestContext,
        tool_name: []const u8,
        raw_args: ?std.json.Value,
    ) PolicyDecision,
};

pub const ToolSpec = struct {
    name: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    annotations: ?protocol.ToolAnnotations = null,
};

pub const ResourceSpec = struct {
    uri: []const u8,
    name: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    mimeType: ?[]const u8 = null,
    size: ?u64 = null,
    annotations: ?protocol.ContentAnnotations = null,
};

pub const ResourceTemplateSpec = struct {
    uriTemplate: []const u8,
    name: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    mimeType: ?[]const u8 = null,
    annotations: ?protocol.ContentAnnotations = null,
};

pub const PromptSpec = struct {
    name: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    arguments: ?[]const protocol.PromptArgument = null,
};

pub const ToolDispatchFn = *const fn (
    userdata: ?*anyopaque,
    ctx: *RequestContext,
    raw_args: ?std.json.Value,
) anyerror!protocol.ToolResult;

pub const ResourceHandlerFn = *const fn (
    userdata: ?*anyopaque,
    ctx: *RequestContext,
    uri: []const u8,
) anyerror![]const protocol.ResourceContents;

pub const ResourceTemplateHandlerFn = *const fn (
    userdata: ?*anyopaque,
    ctx: *RequestContext,
    uri: []const u8,
    params: []const protocol.UriTemplateParam,
) anyerror![]const protocol.ResourceContents;

pub const PromptHandlerFn = *const fn (
    userdata: ?*anyopaque,
    ctx: *RequestContext,
    arguments: ?std.json.ObjectMap,
) anyerror!protocol.GetPromptResult;

pub const CompletionHandlerFn = *const fn (
    userdata: ?*anyopaque,
    ctx: *RequestContext,
    ref: protocol.CompletionRef,
    argument: protocol.CompletionArgument,
) anyerror!protocol.CompletionResult;

pub const RegisteredTool = struct {
    def: protocol.ToolDefinition,
    userdata: ?*anyopaque,
    dispatch: ToolDispatchFn,
};

pub const RegisteredResource = struct {
    def: protocol.ResourceDefinition,
    userdata: ?*anyopaque,
    handler: ResourceHandlerFn,
};

pub const RegisteredResourceTemplate = struct {
    def: protocol.ResourceTemplate,
    userdata: ?*anyopaque,
    handler: ResourceTemplateHandlerFn,
};

pub const RegisteredPrompt = struct {
    def: protocol.PromptDefinition,
    userdata: ?*anyopaque,
    handler: PromptHandlerFn,
};

pub const RegisterError = error{
    DuplicateRegistration,
} || std.mem.Allocator.Error;

/// Registry of MCP tools, resources, templates, prompts, and completion handlers.
///
/// **Concurrency contract:** `Router` is register-before-serve immutable once attached to a
/// running `Server` serving concurrent requests. Complete all `add*` / `set*` registrations
/// before starting `StdioTransport.serve`, `MemoryTransport.serve`, or `StreamableHttpServer.serve`.
/// For dynamic per-session routers, construct an isolated router/server pair via
/// `StreamableHttpConfig.server_factory`.
pub const Router = struct {
    gpa: std.mem.Allocator,
    tools: std.ArrayList(RegisteredTool) = .empty,
    resources: std.ArrayList(RegisteredResource) = .empty,
    resource_templates: std.ArrayList(RegisteredResourceTemplate) = .empty,
    prompts: std.ArrayList(RegisteredPrompt) = .empty,
    completion_userdata: ?*anyopaque = null,
    completion_handler: ?CompletionHandlerFn = null,
    before_tool_call: ?BeforeToolCallHook = null,
    enable_resource_subscribe: bool = true,
    enable_logging: bool = true,
    /// Advertises `capabilities.tools.listChanged` in `initialize` for deployments that
    /// emit `notifications/tools/list_changed` externally (does not imply concurrent `Router` mutation).
    tools_list_changed: bool = false,
    /// Advertises `capabilities.resources.listChanged` in `initialize`.
    resources_list_changed: bool = false,
    /// Advertises `capabilities.prompts.listChanged` in `initialize`.
    prompts_list_changed: bool = false,

    pub fn init(gpa: std.mem.Allocator) Router {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Router) void {
        self.tools.deinit(self.gpa);
        self.resources.deinit(self.gpa);
        self.resource_templates.deinit(self.gpa);
        self.prompts.deinit(self.gpa);
    }

    pub fn setBeforeToolCall(self: *Router, hook: BeforeToolCallHook) void {
        self.before_tool_call = hook;
    }

    pub fn setCompletionHandler(
        self: *Router,
        userdata: ?*anyopaque,
        handler: CompletionHandlerFn,
    ) void {
        self.completion_userdata = userdata;
        self.completion_handler = handler;
    }

    fn wrapToolResult(ctx: *RequestContext, ret: anytype) anyerror!protocol.ToolResult {
        if (@TypeOf(ret) == protocol.ToolResult) return ret;
        const json_text = try jsonrpc.stringifyAlloc(ctx.arena, ret);
        const blocks = try ctx.arena.alloc(protocol.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = json_text } };
        return .{
            .content = blocks,
            .structuredContent = .{ .bytes = json_text },
        };
    }

    fn addToolInternal(
        self: *Router,
        comptime UserData: ?type,
        comptime Params: type,
        comptime Output: type,
        spec: ToolSpec,
        userdata: ?*anyopaque,
        comptime handler_fn: anytype,
    ) RegisterError!void {
        comptime {
            if (Params != void and @typeInfo(Params) != .@"struct") {
                @compileError("zig-mcp: tool Params must be void or a struct (MCP inputSchema must have type 'object'): " ++ @typeName(Params));
            }
            if (Output != void and @typeInfo(Output) != .@"struct") {
                @compileError("zig-mcp: tool Output must be void or a struct (MCP outputSchema must have type 'object'): " ++ @typeName(Output));
            }
        }
        if (self.findTool(spec.name) != null) return error.DuplicateRegistration;
        const input_schema = comptime schema.generateRootSchema(Params);
        const output_schema: ?protocol.RawJson = if (Output != void)
            .{ .bytes = comptime schema.generateRootSchema(Output) }
        else
            null;

        const Wrapper = struct {
            fn call(raw_ud: ?*anyopaque, ctx: *RequestContext, raw_args: ?std.json.Value) anyerror!protocol.ToolResult {
                const decoded = try jsonrpc.decodeParams(Params, ctx.arena, raw_args);
                const ret = if (UserData) |UD| blk: {
                    const ud_ptr = raw_ud orelse return error.MissingUserdata;
                    const ud: *UD = @ptrCast(@alignCast(ud_ptr));
                    break :blk try handler_fn(ud, ctx, decoded);
                } else try handler_fn(ctx, decoded);
                return try wrapToolResult(ctx, ret);
            }
        };

        try self.tools.append(self.gpa, .{
            .def = .{
                .name = spec.name,
                .title = spec.title,
                .description = spec.description,
                .inputSchema = .{ .bytes = input_schema },
                .outputSchema = output_schema,
                .annotations = spec.annotations,
            },
            .userdata = userdata,
            .dispatch = Wrapper.call,
        });
    }

    /// Registers a typed tool handler whose input schema (and optional outputSchema) is
    /// generated at comptime from `Params` and `Output`.
    ///
    /// `handler_fn` may have signature:
    /// - `fn (*RequestContext, Params) anyerror!protocol.ToolResult`
    /// - `fn (*RequestContext, Params) anyerror!Output` (when `Output != void`, auto-populates `structuredContent` + JSON text)
    pub fn addTool(
        self: *Router,
        comptime Params: type,
        comptime Output: type,
        spec: ToolSpec,
        comptime handler_fn: anytype,
    ) RegisterError!void {
        return self.addToolInternal(null, Params, Output, spec, null, handler_fn);
    }

    /// Registers a typed tool handler with an explicit typed `userdata` pointer.
    /// `handler_fn` has signature `fn (*UserData, *RequestContext, Params) anyerror!(ToolResult | Output)`.
    pub fn addToolWithContext(
        self: *Router,
        comptime UserData: type,
        comptime Params: type,
        comptime Output: type,
        spec: ToolSpec,
        userdata: *UserData,
        comptime handler_fn: anytype,
    ) RegisterError!void {
        return self.addToolInternal(UserData, Params, Output, spec, userdata, handler_fn);
    }

    /// Registers a raw tool with pre-rendered JSON Schema strings.
    pub fn addRawTool(
        self: *Router,
        def: protocol.ToolDefinition,
        userdata: ?*anyopaque,
        dispatch: ToolDispatchFn,
    ) RegisterError!void {
        if (self.findTool(def.name) != null) return error.DuplicateRegistration;
        try self.tools.append(self.gpa, .{
            .def = def,
            .userdata = userdata,
            .dispatch = dispatch,
        });
    }

    pub fn addResource(
        self: *Router,
        spec: ResourceSpec,
        userdata: ?*anyopaque,
        handler: ResourceHandlerFn,
    ) RegisterError!void {
        if (self.findResource(spec.uri) != null) return error.DuplicateRegistration;
        try self.resources.append(self.gpa, .{
            .def = .{
                .uri = spec.uri,
                .name = spec.name,
                .title = spec.title,
                .description = spec.description,
                .mimeType = spec.mimeType,
                .size = spec.size,
                .annotations = spec.annotations,
            },
            .userdata = userdata,
            .handler = handler,
        });
    }

    pub fn addResourceTemplate(
        self: *Router,
        spec: ResourceTemplateSpec,
        userdata: ?*anyopaque,
        handler: ResourceTemplateHandlerFn,
    ) RegisterError!void {
        for (self.resource_templates.items) |*t| {
            if (std.mem.eql(u8, t.def.uriTemplate, spec.uriTemplate)) return error.DuplicateRegistration;
        }
        try self.resource_templates.append(self.gpa, .{
            .def = .{
                .uriTemplate = spec.uriTemplate,
                .name = spec.name,
                .title = spec.title,
                .description = spec.description,
                .mimeType = spec.mimeType,
                .annotations = spec.annotations,
            },
            .userdata = userdata,
            .handler = handler,
        });
    }

    pub fn addPrompt(
        self: *Router,
        spec: PromptSpec,
        userdata: ?*anyopaque,
        handler: PromptHandlerFn,
    ) RegisterError!void {
        if (self.findPrompt(spec.name) != null) return error.DuplicateRegistration;
        try self.prompts.append(self.gpa, .{
            .def = .{
                .name = spec.name,
                .title = spec.title,
                .description = spec.description,
                .arguments = spec.arguments,
            },
            .userdata = userdata,
            .handler = handler,
        });
    }

    pub fn findTool(self: *const Router, name: []const u8) ?*const RegisteredTool {
        for (self.tools.items) |*t| {
            if (std.mem.eql(u8, t.def.name, name)) return t;
        }
        return null;
    }

    pub fn findResource(self: *const Router, uri: []const u8) ?*const RegisteredResource {
        for (self.resources.items) |*r| {
            if (std.mem.eql(u8, r.def.uri, uri)) return r;
        }
        return null;
    }

    pub fn findPrompt(self: *const Router, name: []const u8) ?*const RegisteredPrompt {
        for (self.prompts.items) |*p| {
            if (std.mem.eql(u8, p.def.name, name)) return p;
        }
        return null;
    }

    pub fn capabilities(self: *const Router) protocol.ServerCapabilities {
        return .{
            .tools = if (self.tools.items.len > 0) .{ .listChanged = self.tools_list_changed } else null,
            .resources = if (self.resources.items.len > 0 or self.resource_templates.items.len > 0)
                .{ .subscribe = self.enable_resource_subscribe, .listChanged = self.resources_list_changed }
            else
                null,
            .prompts = if (self.prompts.items.len > 0) .{ .listChanged = self.prompts_list_changed } else null,
            .logging = if (self.enable_logging) .{} else null,
            .completions = if (self.completion_handler != null) .{} else null,
        };
    }
};

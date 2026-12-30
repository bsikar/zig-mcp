const std = @import("std");
const jsonrpc = @import("jsonrpc.zig");

pub const PROTOCOL_VERSION = "2025-11-25";

pub const SUPPORTED_PROTOCOL_VERSIONS = [_][]const u8{
    "2025-11-25",
    "2025-06-18",
    "2025-03-26",
    "2024-11-05",
};

pub fn isSupportedProtocolVersion(ver: []const u8) bool {
    for (SUPPORTED_PROTOCOL_VERSIONS) |v| {
        if (std.mem.eql(u8, ver, v)) return true;
    }
    return false;
}

/// Returns the matching static version string from `SUPPORTED_PROTOCOL_VERSIONS`,
/// or `PROTOCOL_VERSION` if `ver` is not recognized.
pub fn negotiateProtocolVersion(ver: []const u8) []const u8 {
    for (SUPPORTED_PROTOCOL_VERSIONS) |v| {
        if (std.mem.eql(u8, ver, v)) return v;
    }
    return PROTOCOL_VERSION;
}

pub const Implementation = struct {
    name: []const u8,
    version: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    websiteUrl: ?[]const u8 = null,

    pub const mcp_meta = .{ .additional_properties = true };
};

pub const EmptyObject = struct {
    pub const mcp_meta = .{ .additional_properties = true };

    pub fn jsonStringify(_: EmptyObject, jws: anytype) !void {
        try jws.beginObject();
        try jws.endObject();
    }
};

pub const ToolsCapability = struct {
    listChanged: ?bool = null,
};

pub const ResourcesCapability = struct {
    subscribe: ?bool = null,
    listChanged: ?bool = null,
};

pub const PromptsCapability = struct {
    listChanged: ?bool = null,
};

pub const ServerCapabilities = struct {
    tools: ?ToolsCapability = null,
    resources: ?ResourcesCapability = null,
    prompts: ?PromptsCapability = null,
    logging: ?EmptyObject = null,
    completions: ?EmptyObject = null,
};

pub const ClientCapabilities = struct {
    roots: ?struct {
        listChanged: ?bool = null,
        pub const mcp_meta = .{ .additional_properties = true };
    } = null,
    sampling: ?EmptyObject = null,
    elicitation: ?EmptyObject = null,

    pub const mcp_meta = .{ .additional_properties = true };
};

pub const InitializeParams = struct {
    protocolVersion: []const u8,
    capabilities: ClientCapabilities = .{},
    clientInfo: Implementation,

    pub const mcp_meta = .{ .additional_properties = true };
};

pub const InitializeResult = struct {
    protocolVersion: []const u8 = PROTOCOL_VERSION,
    capabilities: ServerCapabilities,
    serverInfo: Implementation,
    instructions: ?[]const u8 = null,
};

pub const ContentAnnotations = struct {
    audience: ?[]const []const u8 = null,
    priority: ?f64 = null,
    lastModified: ?[]const u8 = null,
};

pub const ToolAnnotations = struct {
    title: ?[]const u8 = null,
    readOnlyHint: ?bool = null,
    destructiveHint: ?bool = null,
    idempotentHint: ?bool = null,
    openWorldHint: ?bool = null,
};

pub const ResourceContents = union(enum) {
    text: TextResourceContents,
    blob: BlobResourceContents,

    pub const TextResourceContents = struct {
        uri: []const u8,
        mimeType: ?[]const u8 = null,
        text: []const u8,
    };

    pub const BlobResourceContents = struct {
        uri: []const u8,
        mimeType: ?[]const u8 = null,
        blob: []const u8,
    };

    pub fn jsonStringify(self: ResourceContents, jws: anytype) !void {
        switch (self) {
            .text => |t| try jws.write(t),
            .blob => |b| try jws.write(b),
        }
    }
};

pub const ContentBlock = union(enum) {
    text: TextContent,
    image: ImageContent,
    audio: AudioContent,
    resource: EmbeddedResource,
    resource_link: ResourceLink,

    pub const TextContent = struct {
        text: []const u8,
        annotations: ?ContentAnnotations = null,
    };

    pub const ImageContent = struct {
        data: []const u8,
        mimeType: []const u8,
        annotations: ?ContentAnnotations = null,
    };

    pub const AudioContent = struct {
        data: []const u8,
        mimeType: []const u8,
        annotations: ?ContentAnnotations = null,
    };

    pub const EmbeddedResource = struct {
        resource: ResourceContents,
        annotations: ?ContentAnnotations = null,
    };

    pub const ResourceLink = struct {
        uri: []const u8,
        name: []const u8,
        description: ?[]const u8 = null,
        mimeType: ?[]const u8 = null,
        annotations: ?ContentAnnotations = null,
    };

    pub fn jsonStringify(self: ContentBlock, jws: anytype) !void {
        try jws.beginObject();
        switch (self) {
            .text => |t| {
                try jws.objectField("type");
                try jws.write("text");
                try jws.objectField("text");
                try jws.write(t.text);
                if (t.annotations) |a| {
                    try jws.objectField("annotations");
                    try jws.write(a);
                }
            },
            .image => |img| {
                try jws.objectField("type");
                try jws.write("image");
                try jws.objectField("data");
                try jws.write(img.data);
                try jws.objectField("mimeType");
                try jws.write(img.mimeType);
                if (img.annotations) |a| {
                    try jws.objectField("annotations");
                    try jws.write(a);
                }
            },
            .audio => |aud| {
                try jws.objectField("type");
                try jws.write("audio");
                try jws.objectField("data");
                try jws.write(aud.data);
                try jws.objectField("mimeType");
                try jws.write(aud.mimeType);
                if (aud.annotations) |a| {
                    try jws.objectField("annotations");
                    try jws.write(a);
                }
            },
            .resource => |emb| {
                try jws.objectField("type");
                try jws.write("resource");
                try jws.objectField("resource");
                try emb.resource.jsonStringify(jws);
                if (emb.annotations) |a| {
                    try jws.objectField("annotations");
                    try jws.write(a);
                }
            },
            .resource_link => |rl| {
                try jws.objectField("type");
                try jws.write("resource_link");
                try jws.objectField("uri");
                try jws.write(rl.uri);
                try jws.objectField("name");
                try jws.write(rl.name);
                if (rl.description) |d| {
                    try jws.objectField("description");
                    try jws.write(d);
                }
                if (rl.mimeType) |m| {
                    try jws.objectField("mimeType");
                    try jws.write(m);
                }
                if (rl.annotations) |a| {
                    try jws.objectField("annotations");
                    try jws.write(a);
                }
            },
        }
        try jws.endObject();
    }
};

pub const RawJson = struct {
    bytes: []const u8,

    pub fn jsonStringify(self: RawJson, jws: anytype) !void {
        try jws.beginWriteRaw();
        if (std.mem.indexOfAny(u8, self.bytes, "\r\n") == null) {
            try jws.writer.writeAll(self.bytes);
        } else {
            // Strip insignificant CR/LF outside JSON strings (and escape any raw CR/LF inside
            // strings defensively) so multi-line schemas or structuredContent never break NDJSON.
            var in_string = false;
            var escaped = false;
            var chunk_start: usize = 0;
            for (self.bytes, 0..) |b, i| {
                if (in_string) {
                    if (escaped) {
                        escaped = false;
                    } else if (b == '\\') {
                        escaped = true;
                    } else if (b == '"') {
                        in_string = false;
                    } else if (b == '\n' or b == '\r') {
                        if (i > chunk_start) try jws.writer.writeAll(self.bytes[chunk_start..i]);
                        try jws.writer.writeAll(if (b == '\n') "\\n" else "\\r");
                        chunk_start = i + 1;
                    }
                } else {
                    if (b == '"') {
                        in_string = true;
                    } else if (b == '\n' or b == '\r') {
                        if (i > chunk_start) try jws.writer.writeAll(self.bytes[chunk_start..i]);
                        chunk_start = i + 1;
                    }
                }
            }
            if (chunk_start < self.bytes.len) {
                try jws.writer.writeAll(self.bytes[chunk_start..]);
            }
        }
        jws.endWriteRaw();
    }
};

pub const ToolDefinition = struct {
    name: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    inputSchema: RawJson,
    outputSchema: ?RawJson = null,
    annotations: ?ToolAnnotations = null,
};

pub const ToolResult = struct {
    content: []const ContentBlock,
    structuredContent: ?RawJson = null,
    isError: ?bool = null,

    pub fn textAlloc(allocator: std.mem.Allocator, msg: []const u8) std.mem.Allocator.Error!ToolResult {
        const blocks = try allocator.alloc(ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = msg } };
        return .{ .content = blocks };
    }

    pub fn errTextAlloc(allocator: std.mem.Allocator, msg: []const u8) std.mem.Allocator.Error!ToolResult {
        const blocks = try allocator.alloc(ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = msg } };
        return .{ .content = blocks, .isError = true };
    }

    pub fn imageAlloc(allocator: std.mem.Allocator, base64_data: []const u8, mime_type: []const u8) std.mem.Allocator.Error!ToolResult {
        const blocks = try allocator.alloc(ContentBlock, 1);
        blocks[0] = .{ .image = .{ .data = base64_data, .mimeType = mime_type } };
        return .{ .content = blocks };
    }

    pub fn audioAlloc(allocator: std.mem.Allocator, base64_data: []const u8, mime_type: []const u8) std.mem.Allocator.Error!ToolResult {
        const blocks = try allocator.alloc(ContentBlock, 1);
        blocks[0] = .{ .audio = .{ .data = base64_data, .mimeType = mime_type } };
        return .{ .content = blocks };
    }

    pub fn jsonStringify(self: ToolResult, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("content");
        try jws.beginArray();
        for (self.content) |block| {
            try block.jsonStringify(jws);
        }
        try jws.endArray();
        if (self.structuredContent) |sc| {
            try jws.objectField("structuredContent");
            try sc.jsonStringify(jws);
        }
        if (self.isError) |is_err| {
            try jws.objectField("isError");
            try jws.write(is_err);
        }
        try jws.endObject();
    }
};

pub const ResourceDefinition = struct {
    uri: []const u8,
    name: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    mimeType: ?[]const u8 = null,
    size: ?u64 = null,
    annotations: ?ContentAnnotations = null,
};

pub const ResourceTemplate = struct {
    uriTemplate: []const u8,
    name: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    mimeType: ?[]const u8 = null,
    annotations: ?ContentAnnotations = null,
};

pub const PromptArgument = struct {
    name: []const u8,
    description: ?[]const u8 = null,
    required: ?bool = null,
};

pub const PromptDefinition = struct {
    name: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    arguments: ?[]const PromptArgument = null,
};

pub const PromptRole = enum {
    user,
    assistant,
};

pub const PromptMessage = struct {
    role: PromptRole,
    content: ContentBlock,

    pub fn jsonStringify(self: PromptMessage, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("role");
        try jws.write(@tagName(self.role));
        try jws.objectField("content");
        try self.content.jsonStringify(jws);
        try jws.endObject();
    }
};

pub const GetPromptResult = struct {
    description: ?[]const u8 = null,
    messages: []const PromptMessage,
};

pub const CompletionRef = union(enum) {
    prompt: []const u8,
    resource: []const u8,

    pub fn jsonStringify(self: CompletionRef, jws: anytype) !void {
        try jws.beginObject();
        switch (self) {
            .prompt => |name| {
                try jws.objectField("type");
                try jws.write("ref/prompt");
                try jws.objectField("name");
                try jws.write(name);
            },
            .resource => |uri| {
                try jws.objectField("type");
                try jws.write("ref/resource");
                try jws.objectField("uri");
                try jws.write(uri);
            },
        }
        try jws.endObject();
    }
};

pub const CompletionArgument = struct {
    name: []const u8,
    value: []const u8,
};

pub const CompletionResult = struct {
    values: []const []const u8,
    total: ?usize = null,
    hasMore: ?bool = null,
};

pub const LogLevel = enum(u8) {
    debug = 0,
    info = 1,
    notice = 2,
    warning = 3,
    @"error" = 4,
    critical = 5,
    alert = 6,
    emergency = 7,

    pub fn parse(s: []const u8) ?LogLevel {
        return std.meta.stringToEnum(LogLevel, s);
    }

    pub fn fromByte(raw: u8) LogLevel {
        return switch (raw) {
            @backingInt(LogLevel.debug) => .debug,
            @backingInt(LogLevel.info) => .info,
            @backingInt(LogLevel.notice) => .notice,
            @backingInt(LogLevel.warning) => .warning,
            @backingInt(LogLevel.@"error") => .@"error",
            @backingInt(LogLevel.critical) => .critical,
            @backingInt(LogLevel.alert) => .alert,
            @backingInt(LogLevel.emergency) => .emergency,
            else => .info,
        };
    }

    pub fn shouldEmit(current_min: LogLevel, msg_level: LogLevel) bool {
        return @backingInt(msg_level) >= @backingInt(current_min);
    }
};

pub const ProgressToken = union(enum) {
    int: i64,
    str: []const u8,

    pub fn fromJsonValue(v: std.json.Value) ?ProgressToken {
        return switch (v) {
            .integer => |i| .{ .int = i },
            .string => |s| .{ .str = s },
            else => null,
        };
    }

    pub fn jsonStringify(self: ProgressToken, jws: anytype) !void {
        switch (self) {
            .int => |i| try jws.write(i),
            .str => |s| try jws.write(s),
        }
    }
};

pub const ProgressNotification = struct {
    progressToken: ProgressToken,
    progress: f64,
    total: ?f64 = null,
    message: ?[]const u8 = null,
};

pub const CancelledNotification = struct {
    requestId: jsonrpc.Id,
    reason: ?[]const u8 = null,
};

pub const UriTemplateParam = struct {
    name: []const u8,
    value: []const u8,
};

fn matchUriTemplateStep(
    allocator: std.mem.Allocator,
    template: []const u8,
    uri: []const u8,
    ti_in: usize,
    ui_in: usize,
    params: *std.ArrayList(UriTemplateParam),
    steps_remaining: *usize,
) std.mem.Allocator.Error!bool {
    var ti = ti_in;
    var ui = ui_in;

    while (ti < template.len) {
        if (steps_remaining.* == 0) return false;
        steps_remaining.* -= 1;

        if (template[ti] == '{') {
            const close = std.mem.indexOfScalarPos(u8, template, ti + 1, '}') orelse return false;
            var expr = template[ti + 1 .. close];
            if (expr.len == 0) return false;

            var allow_slash = false;
            var require_hash = false;
            if (expr[0] == '+') {
                allow_slash = true;
                expr = expr[1..];
            } else if (expr[0] == '#') {
                allow_slash = true;
                require_hash = true;
                expr = expr[1..];
            }
            if (expr.len == 0) return false;
            if (std.mem.indexOfAny(u8, expr, "{} \t\r\n") != null) return false;

            if (require_hash) {
                if (ui >= uri.len or uri[ui] != '#') return false;
                ui += 1;
            }

            const next_ti = close + 1;
            const next_lit_end = std.mem.indexOfScalarPos(u8, template, next_ti, '{') orelse template.len;
            const next_lit = template[next_ti..next_lit_end];

            if (next_lit.len == 0) {
                if (next_ti != template.len) return false;
                const captured = uri[ui..];
                if (captured.len == 0) return false;
                if (!allow_slash and std.mem.indexOfScalar(u8, captured, '/') != null) return false;
                try params.append(allocator, .{ .name = expr, .value = captured });
                return true;
            }

            if (next_lit_end == template.len) {
                if (!std.mem.endsWith(u8, uri[ui..], next_lit)) return false;
                const val_end = uri.len - next_lit.len;
                const captured = uri[ui..val_end];
                if (captured.len == 0) return false;
                if (!allow_slash and std.mem.indexOfScalar(u8, captured, '/') != null) return false;
                try params.append(allocator, .{ .name = expr, .value = captured });
                return true;
            }

            // Bounded backtracking over occurrences of `next_lit` in `uri[ui..]` so reserved
            // expansions like `{+dir}/sub/{file}` match even when `/sub/` occurs inside `dir`.
            const saved_len = params.items.len;
            var search_pos = ui;
            while (std.mem.indexOfPos(u8, uri, search_pos, next_lit)) |pos| {
                const captured = uri[ui..pos];
                if (captured.len > 0) {
                    if (!allow_slash and std.mem.indexOfScalar(u8, captured, '/') != null) {
                        return false;
                    }
                    try params.append(allocator, .{ .name = expr, .value = captured });
                    if (try matchUriTemplateStep(
                        allocator,
                        template,
                        uri,
                        next_lit_end,
                        pos + next_lit.len,
                        params,
                        steps_remaining,
                    )) {
                        return true;
                    }
                    params.items.len = saved_len;
                }
                if (!allow_slash and std.mem.indexOfScalar(u8, uri[ui .. pos + 1], '/') != null) {
                    return false;
                }
                if (pos + 1 > uri.len) break;
                search_pos = pos + 1;
            }
            return false;
        } else {
            if (ui >= uri.len or template[ti] != uri[ui]) return false;
            ti += 1;
            ui += 1;
        }
    }

    return ui == uri.len;
}

/// Matches an RFC 6570 Level 1/2 URI template (e.g. `ra8://core/{core}/periph/{block}`,
/// `{+path}` reserved expansion, or `{#frag}` fragment expansion) against a concrete `uri`,
/// returning captured key/value pairs. Returns `null` if `uri` does not match `template`.
pub fn matchUriTemplate(
    allocator: std.mem.Allocator,
    template: []const u8,
    uri: []const u8,
) std.mem.Allocator.Error!?[]UriTemplateParam {
    var params: std.ArrayList(UriTemplateParam) = .empty;
    var matched = false;
    defer if (!matched) params.deinit(allocator);

    var steps_remaining: usize = 4096;
    if (!try matchUriTemplateStep(allocator, template, uri, 0, 0, &params, &steps_remaining)) {
        return null;
    }
    const owned = try params.toOwnedSlice(allocator);
    matched = true;
    return owned;
}

/// Looks up a captured template parameter by name.
pub fn getTemplateParam(params: []const UriTemplateParam, name: []const u8) ?[]const u8 {
    for (params) |p| {
        if (std.mem.eql(u8, p.name, name)) return p.value;
    }
    return null;
}

/// Extracts `_meta.progressToken` from a JSON-RPC params object if present.
pub fn extractProgressToken(params: ?std.json.Value) ?ProgressToken {
    const p = params orelse return null;
    if (p != .object) return null;
    const meta = p.object.get("_meta") orelse return null;
    if (meta != .object) return null;
    const tok = meta.object.get("progressToken") orelse return null;
    return ProgressToken.fromJsonValue(tok);
}

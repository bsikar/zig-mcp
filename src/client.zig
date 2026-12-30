const std = @import("std");
const jsonrpc = @import("jsonrpc.zig");
const protocol = @import("protocol.zig");
const memory_mod = @import("transport/memory.zig");

/// Deterministic MCP `2025-11-25` client built over `MemoryTransport`.
pub const Client = struct {
    gpa: std.mem.Allocator,
    transport: *memory_mod.MemoryTransport,
    next_id: i64 = 1,
    parse_limits: jsonrpc.ParseLimits = .{
        .max_depth = 32,
        .max_keys = 1024,
        .max_array_items = 65536,
        .max_bytes = 4 * 1024 * 1024,
    },
    notifications: std.ArrayList([]u8) = .empty,
    responses: std.ArrayList([]u8) = .empty,

    pub fn init(gpa: std.mem.Allocator, transport: *memory_mod.MemoryTransport) Client {
        return .{
            .gpa = gpa,
            .transport = transport,
        };
    }

    pub fn deinit(self: *Client) void {
        for (self.notifications.items) |n| self.gpa.free(n);
        self.notifications.deinit(self.gpa);
        for (self.responses.items) |r| self.gpa.free(r);
        self.responses.deinit(self.gpa);
    }

    fn allocId(self: *Client) jsonrpc.Id {
        const id = self.next_id;
        self.next_id += 1;
        return .{ .int = id };
    }

    /// Sends a JSON-RPC request without waiting for its response; returns its `Id`.
    pub fn sendRequestAsync(self: *Client, method: []const u8, params: anytype) !jsonrpc.Id {
        const id = self.allocId();
        const raw = try jsonrpc.formatRequestAlloc(self.gpa, id, method, params);
        defer self.gpa.free(raw);
        try self.transport.sendToServer(raw);
        return id;
    }

    /// Sends a JSON-RPC notification.
    pub fn sendNotification(self: *Client, method: []const u8, params: anytype) !void {
        const raw = try jsonrpc.formatNotificationAlloc(self.gpa, method, params);
        defer self.gpa.free(raw);
        try self.transport.sendToServer(raw);
    }

    /// Waits for the JSON-RPC response matching `expected_id`, buffering any interleaved
    /// server notifications in `self.notifications` and out-of-order responses in `self.responses`.
    pub fn readResponseFor(self: *Client, expected_id: jsonrpc.Id) !jsonrpc.Parsed(jsonrpc.Response) {
        for (self.responses.items, 0..) |buffered, i| {
            var arena = std.heap.ArenaAllocator.init(self.gpa);
            var arena_owned = true;
            defer if (arena_owned) arena.deinit();

            const owned_raw = try arena.allocator().dupe(u8, buffered);
            const msg = try jsonrpc.parseMessageBounded(arena.allocator(), owned_raw, self.parse_limits);
            if (msg == .response) {
                const resp = msg.response;
                if (resp.id == null or resp.id.?.eql(expected_id)) {
                    const removed = self.responses.orderedRemove(i);
                    self.gpa.free(removed);
                    arena_owned = false;
                    return .{ .arena = arena, .value = resp };
                }
            }
        }

        while (true) {
            const raw = try self.transport.recvFromServer();
            var raw_owned = true;
            defer if (raw_owned) self.gpa.free(raw);

            var arena = std.heap.ArenaAllocator.init(self.gpa);
            var arena_owned = true;
            defer if (arena_owned) arena.deinit();

            const owned_raw = try arena.allocator().dupe(u8, raw);
            const msg = try jsonrpc.parseMessageBounded(arena.allocator(), owned_raw, self.parse_limits);
            switch (msg) {
                .notification => {
                    try self.notifications.append(self.gpa, raw);
                    raw_owned = false;
                },
                .response => |final_resp| {
                    if (final_resp.id) |rid| {
                        if (rid.eql(expected_id)) {
                            arena_owned = false;
                            return .{ .arena = arena, .value = final_resp };
                        }
                        try self.responses.append(self.gpa, raw);
                        raw_owned = false;
                    } else {
                        arena_owned = false;
                        return .{ .arena = arena, .value = final_resp };
                    }
                },
                .request => {},
            }
        }
    }

    pub fn call(self: *Client, method: []const u8, params: anytype) !jsonrpc.Parsed(jsonrpc.Response) {
        const id = try self.sendRequestAsync(method, params);
        return try self.readResponseFor(id);
    }

    /// Reads one pending notification directly from the server stream (or buffered notifications).
    pub fn nextNotification(self: *Client) !jsonrpc.Parsed(jsonrpc.Notification) {
        const raw = if (self.notifications.items.len > 0)
            self.notifications.orderedRemove(0)
        else
            try self.transport.recvFromServer();
        defer self.gpa.free(raw);

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const owned_raw = try arena.allocator().dupe(u8, raw);
        const msg = try jsonrpc.parseMessageBounded(arena.allocator(), owned_raw, self.parse_limits);
        if (msg != .notification) return error.UnexpectedMessage;
        return .{ .arena = arena, .value = msg.notification };
    }

    pub fn initialize(self: *Client, client_info: protocol.Implementation) !jsonrpc.Parsed(jsonrpc.Response) {
        return try self.call("initialize", protocol.InitializeParams{
            .protocolVersion = protocol.PROTOCOL_VERSION,
            .capabilities = .{},
            .clientInfo = client_info,
        });
    }

    pub fn sendInitialized(self: *Client) !void {
        try self.sendNotification("notifications/initialized", protocol.EmptyObject{});
    }

    pub fn ping(self: *Client) !jsonrpc.Parsed(jsonrpc.Response) {
        return try self.call("ping", protocol.EmptyObject{});
    }

    pub fn listTools(self: *Client, cursor: ?[]const u8) !jsonrpc.Parsed(jsonrpc.Response) {
        const Params = struct { cursor: ?[]const u8 = null };
        return try self.call("tools/list", Params{ .cursor = cursor });
    }

    pub fn callTool(
        self: *Client,
        name: []const u8,
        arguments: anytype,
        progress_token: ?protocol.ProgressToken,
    ) !jsonrpc.Parsed(jsonrpc.Response) {
        const id = try self.callToolAsync(name, arguments, progress_token);
        return try self.readResponseFor(id);
    }

    fn isEmptyArgs(comptime T: type) bool {
        if (T == void) return true;
        return switch (@typeInfo(T)) {
            .@"struct" => |st| st.field_names.len == 0,
            else => false,
        };
    }

    fn normalizeObjectArgs(arguments: anytype) if (isEmptyArgs(@TypeOf(arguments))) protocol.EmptyObject else @TypeOf(arguments) {
        if (comptime isEmptyArgs(@TypeOf(arguments))) {
            return .{};
        }
        return arguments;
    }

    pub fn callToolAsync(
        self: *Client,
        name: []const u8,
        arguments: anytype,
        progress_token: ?protocol.ProgressToken,
    ) !jsonrpc.Id {
        const norm_args = normalizeObjectArgs(arguments);
        if (progress_token) |pt| {
            const Meta = struct { progressToken: protocol.ProgressToken };
            const Params = struct {
                name: []const u8,
                arguments: @TypeOf(norm_args),
                _meta: Meta,
            };
            return try self.sendRequestAsync("tools/call", Params{
                .name = name,
                .arguments = norm_args,
                ._meta = .{ .progressToken = pt },
            });
        } else {
            const Params = struct {
                name: []const u8,
                arguments: @TypeOf(norm_args),
            };
            return try self.sendRequestAsync("tools/call", Params{
                .name = name,
                .arguments = norm_args,
            });
        }
    }

    pub fn listResources(self: *Client, cursor: ?[]const u8) !jsonrpc.Parsed(jsonrpc.Response) {
        const Params = struct { cursor: ?[]const u8 = null };
        return try self.call("resources/list", Params{ .cursor = cursor });
    }

    pub fn listResourceTemplates(self: *Client, cursor: ?[]const u8) !jsonrpc.Parsed(jsonrpc.Response) {
        const Params = struct { cursor: ?[]const u8 = null };
        return try self.call("resources/templates/list", Params{ .cursor = cursor });
    }

    pub fn readResource(self: *Client, uri: []const u8) !jsonrpc.Parsed(jsonrpc.Response) {
        const Params = struct { uri: []const u8 };
        return try self.call("resources/read", Params{ .uri = uri });
    }

    pub fn subscribeResource(self: *Client, uri: []const u8) !jsonrpc.Parsed(jsonrpc.Response) {
        const Params = struct { uri: []const u8 };
        return try self.call("resources/subscribe", Params{ .uri = uri });
    }

    pub fn unsubscribeResource(self: *Client, uri: []const u8) !jsonrpc.Parsed(jsonrpc.Response) {
        const Params = struct { uri: []const u8 };
        return try self.call("resources/unsubscribe", Params{ .uri = uri });
    }

    pub fn listPrompts(self: *Client, cursor: ?[]const u8) !jsonrpc.Parsed(jsonrpc.Response) {
        const Params = struct { cursor: ?[]const u8 = null };
        return try self.call("prompts/list", Params{ .cursor = cursor });
    }

    pub fn getPrompt(self: *Client, name: []const u8, arguments: anytype) !jsonrpc.Parsed(jsonrpc.Response) {
        const norm_args = normalizeObjectArgs(arguments);
        const Params = struct {
            name: []const u8,
            arguments: @TypeOf(norm_args),
        };
        return try self.call("prompts/get", Params{
            .name = name,
            .arguments = norm_args,
        });
    }

    pub fn complete(
        self: *Client,
        ref: protocol.CompletionRef,
        argument: protocol.CompletionArgument,
    ) !jsonrpc.Parsed(jsonrpc.Response) {
        const Params = struct {
            ref: protocol.CompletionRef,
            argument: protocol.CompletionArgument,
        };
        return try self.call("completion/complete", Params{
            .ref = ref,
            .argument = argument,
        });
    }

    pub fn completeWithContext(
        self: *Client,
        ref: protocol.CompletionRef,
        argument: protocol.CompletionArgument,
        context_arguments: anytype,
    ) !jsonrpc.Parsed(jsonrpc.Response) {
        const norm_args = normalizeObjectArgs(context_arguments);
        const Context = struct {
            arguments: @TypeOf(norm_args),
        };
        const Params = struct {
            ref: protocol.CompletionRef,
            argument: protocol.CompletionArgument,
            context: Context,
        };
        return try self.call("completion/complete", Params{
            .ref = ref,
            .argument = argument,
            .context = .{ .arguments = norm_args },
        });
    }

    pub fn setLogLevel(self: *Client, level: protocol.LogLevel) !jsonrpc.Parsed(jsonrpc.Response) {
        const Params = struct { level: []const u8 };
        return try self.call("logging/setLevel", Params{ .level = @tagName(level) });
    }

    pub fn cancelRequest(self: *Client, request_id: jsonrpc.Id, reason: ?[]const u8) !void {
        try self.sendNotification("notifications/cancelled", protocol.CancelledNotification{
            .requestId = request_id,
            .reason = reason,
        });
    }
};

const std = @import("std");
const types = @import("types.zig");

const VERSION = types.VERSION;
const ParseLimits = types.ParseLimits;
const ParseError = types.ParseError;
const Id = types.Id;
const Message = types.Message;
const Parsed = types.Parsed;

/// Reads from a streaming `std.Io.Reader` while enforcing `max_bytes` before parsing.
pub fn readBodyBounded(
    reader: *std.Io.Reader,
    allocator: std.mem.Allocator,
    max_bytes: usize,
) error{ PayloadTooLarge, ReadFailed, OutOfMemory }![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    var tmp: [4096]u8 = undefined;
    while (true) {
        const cap_plus_one = std.math.add(usize, max_bytes, 1) catch std.math.maxInt(usize);
        const remaining_allow = cap_plus_one - buf.items.len;
        const to_read = @min(tmp.len, remaining_allow);
        const n = reader.readSliceShort(tmp[0..to_read]) catch return error.ReadFailed;
        if (n == 0) break;
        if (n > max_bytes - buf.items.len) return error.PayloadTooLarge;
        try buf.appendSlice(allocator, tmp[0..n]);
    }
    return try buf.toOwnedSlice(allocator);
}

const Container = union(enum) {
    object: struct {
        map: std.json.ObjectMap,
        pending_key: ?[]const u8 = null,
        key_count: usize = 0,
    },
    array: std.json.Array,
};

fn attachValue(arena_allocator: std.mem.Allocator, stack: *std.ArrayList(Container), val: std.json.Value, root: *?std.json.Value) ParseError!void {
    if (stack.items.len == 0) {
        if (root.* != null) return error.InvalidJson;
        root.* = val;
        return;
    }
    const top = &stack.items[stack.items.len - 1];
    switch (top.*) {
        .object => |*obj| {
            const key = obj.pending_key orelse return error.InvalidJson;
            obj.pending_key = null;
            try obj.map.put(arena_allocator, key, val);
        },
        .array => |*arr| {
            try arr.append(val);
        },
    }
}

/// Strictly iterative, bounded JSON parser. Never recurses on the call stack.
/// Allocates all strings, arrays, and maps from `arena_allocator`.
pub fn parseValueBounded(
    arena_allocator: std.mem.Allocator,
    input: []const u8,
    limits: ParseLimits,
) ParseError!std.json.Value {
    if (input.len > limits.max_bytes) return error.PayloadTooLarge;

    var scanner = std.json.Scanner.initCompleteInput(arena_allocator, input);
    defer scanner.deinit();

    var stack: std.ArrayList(Container) = .empty;
    defer stack.deinit(arena_allocator);

    var root: ?std.json.Value = null;

    while (true) {
        const expecting_key = if (stack.items.len > 0) switch (stack.items[stack.items.len - 1]) {
            .object => |obj| obj.pending_key == null,
            .array => false,
        } else false;

        const token = scanner.nextAlloc(arena_allocator, .alloc_if_needed) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidJson,
        };

        switch (token) {
            .end_of_document => {
                if (stack.items.len != 0) return error.InvalidJson;
                return root orelse error.InvalidJson;
            },
            .object_begin => {
                if (expecting_key) return error.InvalidJson;
                if (stack.items.len == 0 and root != null) return error.InvalidJson;
                if (stack.items.len >= limits.max_depth) return error.MaxDepthExceeded;
                if (stack.items.len > 0 and stack.items[stack.items.len - 1] == .array) {
                    if (stack.items[stack.items.len - 1].array.items.len >= limits.max_array_items) {
                        return error.MaxArrayItemsExceeded;
                    }
                }
                try stack.append(arena_allocator, .{ .object = .{
                    .map = .empty,
                } });
            },
            .object_end => {
                if (stack.items.len == 0) return error.InvalidJson;
                const popped = stack.pop() orelse return error.InvalidJson;
                switch (popped) {
                    .object => |obj| {
                        if (obj.pending_key != null) return error.InvalidJson;
                        try attachValue(arena_allocator, &stack, .{ .object = obj.map }, &root);
                    },
                    .array => return error.InvalidJson,
                }
            },
            .array_begin => {
                if (expecting_key) return error.InvalidJson;
                if (stack.items.len == 0 and root != null) return error.InvalidJson;
                if (stack.items.len >= limits.max_depth) return error.MaxDepthExceeded;
                if (stack.items.len > 0 and stack.items[stack.items.len - 1] == .array) {
                    if (stack.items[stack.items.len - 1].array.items.len >= limits.max_array_items) {
                        return error.MaxArrayItemsExceeded;
                    }
                }
                try stack.append(arena_allocator, .{ .array = std.json.Array.init(arena_allocator) });
            },
            .array_end => {
                if (stack.items.len == 0) return error.InvalidJson;
                const popped = stack.pop() orelse return error.InvalidJson;
                switch (popped) {
                    .array => |arr| {
                        try attachValue(arena_allocator, &stack, .{ .array = arr }, &root);
                    },
                    .object => return error.InvalidJson,
                }
            },
            .string, .allocated_string => |s| {
                if (expecting_key) {
                    var obj = &stack.items[stack.items.len - 1].object;
                    if (obj.key_count >= limits.max_keys) return error.MaxKeysExceeded;
                    obj.key_count += 1;
                    obj.pending_key = s;
                } else {
                    if (stack.items.len > 0 and stack.items[stack.items.len - 1] == .array) {
                        if (stack.items[stack.items.len - 1].array.items.len >= limits.max_array_items) {
                            return error.MaxArrayItemsExceeded;
                        }
                    }
                    try attachValue(arena_allocator, &stack, .{ .string = s }, &root);
                }
            },
            .number, .allocated_number => |n| {
                if (expecting_key) return error.InvalidJson;
                if (stack.items.len > 0 and stack.items[stack.items.len - 1] == .array) {
                    if (stack.items[stack.items.len - 1].array.items.len >= limits.max_array_items) {
                        return error.MaxArrayItemsExceeded;
                    }
                }
                try attachValue(arena_allocator, &stack, std.json.Value.parseFromNumberSlice(n), &root);
            },
            .true => {
                if (expecting_key) return error.InvalidJson;
                if (stack.items.len > 0 and stack.items[stack.items.len - 1] == .array) {
                    if (stack.items[stack.items.len - 1].array.items.len >= limits.max_array_items) {
                        return error.MaxArrayItemsExceeded;
                    }
                }
                try attachValue(arena_allocator, &stack, .{ .bool = true }, &root);
            },
            .false => {
                if (expecting_key) return error.InvalidJson;
                if (stack.items.len > 0 and stack.items[stack.items.len - 1] == .array) {
                    if (stack.items[stack.items.len - 1].array.items.len >= limits.max_array_items) {
                        return error.MaxArrayItemsExceeded;
                    }
                }
                try attachValue(arena_allocator, &stack, .{ .bool = false }, &root);
            },
            .null => {
                if (expecting_key) return error.InvalidJson;
                if (stack.items.len > 0 and stack.items[stack.items.len - 1] == .array) {
                    if (stack.items[stack.items.len - 1].array.items.len >= limits.max_array_items) {
                        return error.MaxArrayItemsExceeded;
                    }
                }
                try attachValue(arena_allocator, &stack, .null, &root);
            },
            else => return error.InvalidJson,
        }
    }
}

pub fn parseValueOwned(
    gpa: std.mem.Allocator,
    input: []const u8,
    limits: ParseLimits,
) ParseError!Parsed(std.json.Value) {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const val = try parseValueBounded(arena.allocator(), input, limits);
    return .{ .arena = arena, .value = val };
}

pub fn parseMessageFromValue(val: std.json.Value) ParseError!Message {
    if (val != .object) return error.InvalidJsonRpc;
    const obj = val.object;

    const ver_val = obj.get("jsonrpc") orelse return error.InvalidJsonRpc;
    if (ver_val != .string or !std.mem.eql(u8, ver_val.string, VERSION)) {
        return error.InvalidJsonRpc;
    }

    if (obj.get("method")) |method_val| {
        if (method_val != .string or method_val.string.len == 0) return error.InvalidJsonRpc;
        if (obj.contains("result") or obj.contains("error")) return error.InvalidJsonRpc;
        const params = obj.get("params");
        if (params) |p| {
            if (p != .object and p != .array and p != .null) return error.InvalidJsonRpc;
        }
        if (obj.get("id")) |id_val| {
            const id = Id.fromJsonValue(id_val) orelse return error.InvalidJsonRpc;
            return .{ .request = .{
                .id = id,
                .method = method_val.string,
                .params = if (params) |p| (if (p == .null) null else p) else null,
            } };
        }
        return .{ .notification = .{
            .method = method_val.string,
            .params = if (params) |p| (if (p == .null) null else p) else null,
        } };
    }

    const has_result = obj.contains("result");
    const has_error = obj.contains("error");
    if (has_result == has_error) return error.InvalidJsonRpc;

    const id_val = obj.get("id") orelse return error.InvalidJsonRpc;
    const id: ?Id = switch (id_val) {
        .null => if (has_result) return error.InvalidJsonRpc else null,
        else => Id.fromJsonValue(id_val) orelse return error.InvalidJsonRpc,
    };

    if (has_error) {
        const err_val = obj.get("error") orelse return error.InvalidJsonRpc;
        if (err_val != .object) return error.InvalidJsonRpc;
        const code_val = err_val.object.get("code") orelse return error.InvalidJsonRpc;
        const msg_val = err_val.object.get("message") orelse return error.InvalidJsonRpc;
        if (code_val != .integer or msg_val != .string) return error.InvalidJsonRpc;
        const code = std.math.cast(i32, code_val.integer) orelse return error.InvalidJsonRpc;
        return .{ .response = .{
            .id = id,
            .result = null,
            .err = .{
                .code = code,
                .message = msg_val.string,
                .data = err_val.object.get("data"),
            },
        } };
    }

    return .{ .response = .{
        .id = id,
        .result = obj.get("result"),
        .err = null,
    } };
}

pub fn parseMessageBounded(
    arena_allocator: std.mem.Allocator,
    input: []const u8,
    limits: ParseLimits,
) ParseError!Message {
    const val = try parseValueBounded(arena_allocator, input, limits);
    return try parseMessageFromValue(val);
}

pub fn parseMessageOwned(
    gpa: std.mem.Allocator,
    input: []const u8,
    limits: ParseLimits,
) ParseError!Parsed(Message) {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const msg = try parseMessageBounded(arena.allocator(), input, limits);
    return .{ .arena = arena, .value = msg };
}

/// Returns true iff `raw_input` is a top-level JSON object with a string `"method"`
/// equal to `expected_method` (handling JSON escapes such as `"tools\/call"`) and
/// a string or numeric `"id"` field (i.e. a JSON-RPC request, not a notification).
pub fn isRequestMethod(
    gpa: std.mem.Allocator,
    raw_input: []const u8,
    expected_method: []const u8,
) bool {
    var scanner = std.json.Scanner.initCompleteInput(gpa, raw_input);
    defer scanner.deinit();

    const first = scanner.next() catch return false;
    if (first != .object_begin) return false;

    var matched_method = false;
    var has_id = false;

    while (true) {
        const key_tt = scanner.peekNextTokenType() catch return false;
        if (key_tt == .object_end) return matched_method and has_id;
        if (key_tt != .string) return false;

        const key_tok = scanner.nextAlloc(gpa, .alloc_if_needed) catch return false;
        const key_kind: enum { other, method, id } = switch (key_tok) {
            .string => |s| if (std.mem.eql(u8, s, "method"))
                .method
            else if (std.mem.eql(u8, s, "id"))
                .id
            else
                .other,
            .allocated_string => |s| blk: {
                defer gpa.free(s);
                break :blk if (std.mem.eql(u8, s, "method"))
                    .method
                else if (std.mem.eql(u8, s, "id"))
                    .id
                else
                    .other;
            },
            else => return false,
        };

        switch (key_kind) {
            .method => {
                const val_tt = scanner.peekNextTokenType() catch return false;
                if (val_tt != .string) return false;
                const val_tok = scanner.nextAlloc(gpa, .alloc_if_needed) catch return false;
                matched_method = switch (val_tok) {
                    .string => |s| std.mem.eql(u8, s, expected_method),
                    .allocated_string => |s| blk: {
                        defer gpa.free(s);
                        break :blk std.mem.eql(u8, s, expected_method);
                    },
                    else => return false,
                };
            },
            .id => {
                const val_tt = scanner.peekNextTokenType() catch return false;
                has_id = (val_tt == .string or val_tt == .number);
                scanner.skipValue() catch return false;
            },
            .other => {
                scanner.skipValue() catch return false;
            },
        }
        if (matched_method and has_id) return true;
    }
}

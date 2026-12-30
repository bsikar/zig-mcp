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
    if (input.len > limits.max_bytes) return error.PayloadTooLarge;
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const owned_input = try arena.allocator().dupe(u8, input);
    const val = try parseValueBounded(arena.allocator(), owned_input, limits);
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
            // JSON-RPC 2.0 Section 4.2: params, if present, MUST be a Structured value (Object or Array).
            if (p != .object and p != .array) return error.InvalidJsonRpc;
        }
        if (obj.get("id")) |id_val| {
            const id = Id.fromJsonValue(id_val) orelse return error.InvalidJsonRpc;
            return .{ .request = .{
                .id = id,
                .method = method_val.string,
                .params = params,
            } };
        }
        return .{ .notification = .{
            .method = method_val.string,
            .params = params,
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
    if (input.len > limits.max_bytes) return error.PayloadTooLarge;
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const owned_input = try arena.allocator().dupe(u8, input);
    const msg = try parseMessageBounded(arena.allocator(), owned_input, limits);
    return .{ .arena = arena, .value = msg };
}

fn skipValueBounded(scanner: *std.json.Scanner, max_depth: usize, tokens_remaining: *usize) bool {
    var depth: usize = 0;
    while (true) {
        if (tokens_remaining.* == 0) return false;
        tokens_remaining.* -= 1;
        const tok = scanner.next() catch return false;
        switch (tok) {
            .object_begin, .array_begin => {
                if (depth >= max_depth) return false;
                depth += 1;
            },
            .object_end, .array_end => {
                if (depth == 0) return false;
                depth -= 1;
                if (depth == 0) return true;
            },
            .string,
            .number,
            .true,
            .false,
            .null,
            => {
                if (depth == 0) return true;
            },
            .partial_string,
            .partial_string_escaped_1,
            .partial_string_escaped_2,
            .partial_string_escaped_3,
            .partial_string_escaped_4,
            .partial_number,
            => {},
            else => return false,
        }
    }
}

const BoundedStringResult = union(enum) {
    ok: []const u8,
    too_long,
    invalid,
};

fn appendBoundedPiece(buf: []u8, len: *usize, overflow: *bool, piece: []const u8) void {
    if (overflow.*) return;
    if (piece.len <= buf.len - len.*) {
        @memcpy(buf[len.* .. len.* + piece.len], piece);
        len.* += piece.len;
    } else {
        overflow.* = true;
    }
}

/// Consumes an entire JSON string token from `scanner` using streaming `scanner.next()`.
/// Always advances the scanner past the closing quote (whether escaped or unescaped, short
/// or arbitrarily long), preventing key/value parity desynchronization on oversized tokens.
fn readBoundedStringToken(
    scanner: *std.json.Scanner,
    buf: []u8,
    tokens_remaining: *usize,
) BoundedStringResult {
    var len: usize = 0;
    var overflow = false;
    while (true) {
        if (tokens_remaining.* == 0) return .invalid;
        tokens_remaining.* -= 1;
        const tok = scanner.next() catch return .invalid;
        switch (tok) {
            .string => |s| {
                appendBoundedPiece(buf, &len, &overflow, s);
                return if (overflow) .too_long else .{ .ok = buf[0..len] };
            },
            .partial_string => |s| appendBoundedPiece(buf, &len, &overflow, s),
            .partial_string_escaped_1 => |arr| appendBoundedPiece(buf, &len, &overflow, &arr),
            .partial_string_escaped_2 => |arr| appendBoundedPiece(buf, &len, &overflow, &arr),
            .partial_string_escaped_3 => |arr| appendBoundedPiece(buf, &len, &overflow, &arr),
            .partial_string_escaped_4 => |arr| appendBoundedPiece(buf, &len, &overflow, &arr),
            else => return .invalid,
        }
    }
}

const MatchStringResult = enum { matched, mismatched, invalid };

fn matchStringPiece(expected: []const u8, pos: *usize, ok: *bool, piece: []const u8) void {
    if (!ok.*) return;
    if (piece.len <= expected.len - pos.* and std.mem.eql(u8, piece, expected[pos.* .. pos.* + piece.len])) {
        pos.* += piece.len;
    } else {
        ok.* = false;
    }
}

/// Consumes an entire JSON string token from `scanner` and returns whether its decoded
/// UTF-8 bytes equal `expected`, without allocating or desynchronizing on long strings.
fn matchStringToken(
    scanner: *std.json.Scanner,
    expected: []const u8,
    tokens_remaining: *usize,
) MatchStringResult {
    var pos: usize = 0;
    var ok = true;
    while (true) {
        if (tokens_remaining.* == 0) return .invalid;
        tokens_remaining.* -= 1;
        const tok = scanner.next() catch return .invalid;
        switch (tok) {
            .string => |s| {
                matchStringPiece(expected, &pos, &ok, s);
                return if (ok and pos == expected.len) .matched else .mismatched;
            },
            .partial_string => |s| matchStringPiece(expected, &pos, &ok, s),
            .partial_string_escaped_1 => |arr| matchStringPiece(expected, &pos, &ok, &arr),
            .partial_string_escaped_2 => |arr| matchStringPiece(expected, &pos, &ok, &arr),
            .partial_string_escaped_3 => |arr| matchStringPiece(expected, &pos, &ok, &arr),
            .partial_string_escaped_4 => |arr| matchStringPiece(expected, &pos, &ok, &arr),
            else => return .invalid,
        }
    }
}

/// If `raw_input` is a valid top-level JSON-RPC 2.0 request object whose final `"method"`
/// equals `expected_method` (respecting JSON escapes and duplicate keys via last-key-wins)
/// and has a valid string or integer `"id"`, returns an owned copy of that `Id` (caller must
/// call `id.free(gpa)`). Returns `null` otherwise or if parse bounds are exceeded.
pub fn extractRequestIdForMethod(
    gpa: std.mem.Allocator,
    raw_input: []const u8,
    expected_method: []const u8,
    limits: ParseLimits,
) ?Id {
    if (raw_input.len > limits.max_bytes) return null;
    const max_scan_depth: usize = limits.max_depth;
    var tokens_remaining: usize = @max(limits.max_array_items *| 4, 16384);

    var scanner = std.json.Scanner.initCompleteInput(gpa, raw_input);
    defer scanner.deinit();

    const first = scanner.next() catch return null;
    if (first != .object_begin) return null;

    var jsonrpc_ok = false;
    var matched_method = false;
    var has_result_or_error = false;
    var key_count: usize = 0;
    var last_id: ?Id = null;
    var keep_id = false;
    defer if (!keep_id) {
        if (last_id) |id| id.free(gpa);
    };

    var key_buf: [32]u8 = undefined;

    while (true) {
        const key_tt = scanner.peekNextTokenType() catch return null;
        if (key_tt == .object_end) {
            _ = scanner.next() catch return null;
            const eof = scanner.next() catch return null;
            if (eof != .end_of_document) return null;
            if (jsonrpc_ok and matched_method and !has_result_or_error) {
                if (last_id) |id| {
                    keep_id = true;
                    return id;
                }
            }
            return null;
        }
        if (key_tt != .string) return null;
        if (key_count >= limits.max_keys) return null;
        key_count += 1;

        const key_kind: enum { other, jsonrpc, method, id, result_or_error } = switch (readBoundedStringToken(&scanner, &key_buf, &tokens_remaining)) {
            .ok => |s| if (std.mem.eql(u8, s, "jsonrpc"))
                .jsonrpc
            else if (std.mem.eql(u8, s, "method"))
                .method
            else if (std.mem.eql(u8, s, "id"))
                .id
            else if (std.mem.eql(u8, s, "result") or std.mem.eql(u8, s, "error"))
                .result_or_error
            else
                .other,
            // Key was fully consumed past its closing quote; only its value remains.
            .too_long => .other,
            .invalid => return null,
        };

        switch (key_kind) {
            .jsonrpc => {
                const val_tt = scanner.peekNextTokenType() catch return null;
                if (val_tt == .string) {
                    jsonrpc_ok = switch (matchStringToken(&scanner, VERSION, &tokens_remaining)) {
                        .matched => true,
                        .mismatched => false,
                        .invalid => return null,
                    };
                } else {
                    jsonrpc_ok = false;
                    if (!skipValueBounded(&scanner, max_scan_depth, &tokens_remaining)) return null;
                }
            },
            .method => {
                const val_tt = scanner.peekNextTokenType() catch return null;
                if (val_tt == .string) {
                    matched_method = switch (matchStringToken(&scanner, expected_method, &tokens_remaining)) {
                        .matched => true,
                        .mismatched => false,
                        .invalid => return null,
                    };
                } else {
                    matched_method = false;
                    if (!skipValueBounded(&scanner, max_scan_depth, &tokens_remaining)) return null;
                }
            },
            .id => {
                if (last_id) |old| {
                    old.free(gpa);
                    last_id = null;
                }
                const val_tt = scanner.peekNextTokenType() catch return null;
                if (val_tt == .string) {
                    const val_tok = scanner.nextAllocMax(gpa, .alloc_if_needed, limits.max_bytes) catch return null;
                    last_id = switch (val_tok) {
                        .string => |s| .{ .str = gpa.dupe(u8, s) catch return null },
                        .allocated_string => |s| .{ .str = s },
                        else => null,
                    };
                } else if (val_tt == .number) {
                    const val_tok = scanner.nextAllocMax(gpa, .alloc_if_needed, 64) catch return null;
                    const num_val = switch (val_tok) {
                        .number => |n| std.json.Value.parseFromNumberSlice(n),
                        .allocated_number => |n| blk: {
                            defer gpa.free(n);
                            break :blk std.json.Value.parseFromNumberSlice(n);
                        },
                        else => return null,
                    };
                    last_id = Id.fromJsonValue(num_val);
                } else {
                    if (!skipValueBounded(&scanner, max_scan_depth, &tokens_remaining)) return null;
                }
            },
            .result_or_error => {
                has_result_or_error = true;
                if (!skipValueBounded(&scanner, max_scan_depth, &tokens_remaining)) return null;
            },
            .other => {
                if (!skipValueBounded(&scanner, max_scan_depth, &tokens_remaining)) return null;
            },
        }
    }
}

/// Returns true iff `raw_input` is a valid top-level JSON-RPC 2.0 request object
/// with a final `"method"` equal to `expected_method` (handling JSON escapes such
/// as `"tools\/call"` and duplicate keys via last-key-wins) and a valid string or
/// integer `"id"` field. Bounded against deep nesting and oversized tokens so hostile
/// payloads fall back to the synchronous bounded parser without spawning worker threads.
pub fn isRequestMethod(
    gpa: std.mem.Allocator,
    raw_input: []const u8,
    expected_method: []const u8,
) bool {
    const id = extractRequestIdForMethod(gpa, raw_input, expected_method, .{}) orelse return false;
    id.free(gpa);
    return true;
}

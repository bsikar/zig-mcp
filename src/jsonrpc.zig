const std = @import("std");

pub const VERSION = "2.0";

pub const ErrorCode = struct {
    pub const PARSE_ERROR: i32 = -32700;
    pub const INVALID_REQUEST: i32 = -32600;
    pub const METHOD_NOT_FOUND: i32 = -32601;
    pub const INVALID_PARAMS: i32 = -32602;
    pub const INTERNAL_ERROR: i32 = -32603;

    // MCP & server-defined JSON-RPC error codes.
    pub const UNAUTHORIZED: i32 = -32001;
    pub const RESOURCE_NOT_FOUND: i32 = -32002;
    pub const FORBIDDEN: i32 = -32003;
    pub const PAYLOAD_TOO_LARGE: i32 = -32004;
    pub const REQUEST_CANCELLED: i32 = -32800;
};

pub const ParseLimits = struct {
    max_depth: usize = 16,
    max_keys: usize = 128,
    max_array_items: usize = 4096,
    max_bytes: usize = 256 * 1024,
};

pub const ParseError = error{
    PayloadTooLarge,
    MaxDepthExceeded,
    MaxKeysExceeded,
    MaxArrayItemsExceeded,
    InvalidJson,
    InvalidJsonRpc,
    OutOfMemory,
};

pub const DecodeError = error{
    InvalidParams,
    OutOfMemory,
};

pub const Id = union(enum) {
    int: i64,
    str: []const u8,

    pub fn eql(a: Id, b: Id) bool {
        return switch (a) {
            .int => |ai| switch (b) {
                .int => |bi| ai == bi,
                .str => false,
            },
            .str => |as| switch (b) {
                .int => false,
                .str => |bs| std.mem.eql(u8, as, bs),
            },
        };
    }

    pub fn dupe(self: Id, allocator: std.mem.Allocator) std.mem.Allocator.Error!Id {
        return switch (self) {
            .int => |i| .{ .int = i },
            .str => |s| .{ .str = try allocator.dupe(u8, s) },
        };
    }

    pub fn free(self: Id, allocator: std.mem.Allocator) void {
        switch (self) {
            .int => {},
            .str => |s| allocator.free(s),
        }
    }

    pub fn fromJsonValue(v: std.json.Value) ?Id {
        return switch (v) {
            .integer => |i| .{ .int = i },
            .string => |s| .{ .str = s },
            else => null,
        };
    }

    pub fn jsonStringify(self: Id, jws: anytype) !void {
        switch (self) {
            .int => |i| try jws.write(i),
            .str => |s| try jws.write(s),
        }
    }
};

pub const ErrorObject = struct {
    code: i32,
    message: []const u8,
    data: ?std.json.Value = null,
};

pub const Request = struct {
    id: Id,
    method: []const u8,
    params: ?std.json.Value = null,
};

pub const Notification = struct {
    method: []const u8,
    params: ?std.json.Value = null,
};

pub const Response = struct {
    id: ?Id = null,
    result: ?std.json.Value = null,
    err: ?ErrorObject = null,
};

pub const Message = union(enum) {
    request: Request,
    notification: Notification,
    response: Response,
};

pub fn Parsed(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        value: T,

        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
        }
    };
}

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

pub fn stringifyAlloc(allocator: std.mem.Allocator, value: anytype) std.mem.Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

pub fn formatSuccessResponseAlloc(allocator: std.mem.Allocator, id: Id, result: anytype) std.mem.Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .emit_null_optional_fields = false } };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("jsonrpc") catch return error.OutOfMemory;
    jw.write(VERSION) catch return error.OutOfMemory;
    jw.objectField("id") catch return error.OutOfMemory;
    id.jsonStringify(&jw) catch return error.OutOfMemory;
    jw.objectField("result") catch return error.OutOfMemory;
    jw.write(result) catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

pub fn formatRawSuccessResponseAlloc(allocator: std.mem.Allocator, id: Id, raw_result_json: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("jsonrpc") catch return error.OutOfMemory;
    jw.write(VERSION) catch return error.OutOfMemory;
    jw.objectField("id") catch return error.OutOfMemory;
    id.jsonStringify(&jw) catch return error.OutOfMemory;
    jw.objectField("result") catch return error.OutOfMemory;
    jw.beginWriteRaw() catch return error.OutOfMemory;
    jw.writer.writeAll(raw_result_json) catch return error.OutOfMemory;
    jw.endWriteRaw();
    jw.endObject() catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

pub fn formatErrorResponseAlloc(
    allocator: std.mem.Allocator,
    id: ?Id,
    code: i32,
    message: []const u8,
    data: ?std.json.Value,
) std.mem.Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .emit_null_optional_fields = false } };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("jsonrpc") catch return error.OutOfMemory;
    jw.write(VERSION) catch return error.OutOfMemory;
    jw.objectField("id") catch return error.OutOfMemory;
    if (id) |i| {
        i.jsonStringify(&jw) catch return error.OutOfMemory;
    } else {
        jw.write(null) catch return error.OutOfMemory;
    }
    jw.objectField("error") catch return error.OutOfMemory;
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("code") catch return error.OutOfMemory;
    jw.write(code) catch return error.OutOfMemory;
    jw.objectField("message") catch return error.OutOfMemory;
    jw.write(message) catch return error.OutOfMemory;
    if (data) |d| {
        jw.objectField("data") catch return error.OutOfMemory;
        jw.write(d) catch return error.OutOfMemory;
    }
    jw.endObject() catch return error.OutOfMemory;
    jw.endObject() catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

pub fn formatRequestAlloc(allocator: std.mem.Allocator, id: Id, method: []const u8, params: anytype) std.mem.Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .emit_null_optional_fields = false } };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("jsonrpc") catch return error.OutOfMemory;
    jw.write(VERSION) catch return error.OutOfMemory;
    jw.objectField("id") catch return error.OutOfMemory;
    id.jsonStringify(&jw) catch return error.OutOfMemory;
    jw.objectField("method") catch return error.OutOfMemory;
    jw.write(method) catch return error.OutOfMemory;
    if (@TypeOf(params) != @TypeOf(null) and @TypeOf(params) != void) {
        jw.objectField("params") catch return error.OutOfMemory;
        jw.write(params) catch return error.OutOfMemory;
    }
    jw.endObject() catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

pub fn formatNotificationAlloc(allocator: std.mem.Allocator, method: []const u8, params: anytype) std.mem.Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .emit_null_optional_fields = false } };
    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("jsonrpc") catch return error.OutOfMemory;
    jw.write(VERSION) catch return error.OutOfMemory;
    jw.objectField("method") catch return error.OutOfMemory;
    jw.write(method) catch return error.OutOfMemory;
    if (@TypeOf(params) != @TypeOf(null) and @TypeOf(params) != void) {
        jw.objectField("params") catch return error.OutOfMemory;
        jw.write(params) catch return error.OutOfMemory;
    }
    jw.endObject() catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

fn fieldAllowsHexInt(comptime Parent: type, comptime field_name: []const u8) bool {
    if (!@hasDecl(Parent, "mcp_meta")) return false;
    const meta = Parent.mcp_meta;
    const MetaT = @TypeOf(meta);
    if (!@hasField(MetaT, "fields")) return false;
    const FieldsT = @TypeOf(meta.fields);
    if (!@hasField(FieldsT, field_name)) return false;
    const fmeta = @field(meta.fields, field_name);
    const FMetaT = @TypeOf(fmeta);
    if (!@hasField(FMetaT, "format")) return false;
    const fmt = fmeta.format;
    const FmtT = @TypeOf(fmt);
    return switch (@typeInfo(FmtT)) {
        .enum_literal, .@"enum" => std.mem.eql(u8, @tagName(fmt), "hex_or_u32") or std.mem.eql(u8, @tagName(fmt), "hex_or_u64"),
        .pointer => std.mem.eql(u8, fmt, "hex_or_u32") or std.mem.eql(u8, fmt, "hex_or_u64"),
        else => false,
    };
}

fn isStrictAsciiHex(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

fn isStrictDecimalInt(s: []const u8, signed: bool) bool {
    if (s.len == 0) return false;
    const digits = if (signed and s[0] == '-') s[1..] else s;
    if (digits.len == 0) return false;
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn decodeInt(comptime T: type, val: std.json.Value, comptime allow_hex_string: bool) DecodeError!T {
    const is_signed = @typeInfo(T).int.signedness == .signed;
    switch (val) {
        .integer => |i| return std.math.cast(T, i) orelse return error.InvalidParams,
        .number_string => |s| {
            if (!isStrictDecimalInt(s, is_signed)) return error.InvalidParams;
            return std.fmt.parseInt(T, s, 10) catch return error.InvalidParams;
        },
        .string => |s| {
            if (!allow_hex_string) return error.InvalidParams;
            if (std.mem.startsWith(u8, s, "0x") or std.mem.startsWith(u8, s, "0X")) {
                if (!isStrictAsciiHex(s[2..])) return error.InvalidParams;
                return std.fmt.parseInt(T, s[2..], 16) catch return error.InvalidParams;
            }
            if (!isStrictDecimalInt(s, is_signed)) return error.InvalidParams;
            return std.fmt.parseInt(T, s, 10) catch return error.InvalidParams;
        },
        else => return error.InvalidParams,
    }
}

fn structAllowsAdditionalProperties(comptime T: type) bool {
    if (!@hasDecl(T, "mcp_meta")) return false;
    const meta = T.mcp_meta;
    if (!@hasField(@TypeOf(meta), "additional_properties")) return false;
    return meta.additional_properties;
}

fn structHasField(comptime T: type, name: []const u8) bool {
    inline for (@typeInfo(T).@"struct".field_names) |fname| {
        if (std.mem.eql(u8, fname, name)) return true;
    }
    return false;
}

fn isStringFieldType(comptime F: type) bool {
    const Base = if (@typeInfo(F) == .optional) @typeInfo(F).optional.child else F;
    return Base == []const u8 or Base == []u8;
}

fn validateFieldConstraints(comptime Parent: type, comptime field_name: []const u8, value: anytype) DecodeError!void {
    const V = @TypeOf(value);
    if (@typeInfo(V) == .optional) {
        if (value) |inner| {
            return validateFieldConstraints(Parent, field_name, inner);
        }
        return;
    }
    if (comptime !@hasDecl(Parent, "mcp_meta")) return;
    const meta = Parent.mcp_meta;
    if (comptime !@hasField(@TypeOf(meta), "fields")) return;
    if (comptime !@hasField(@TypeOf(meta.fields), field_name)) return;
    const fm = @field(meta.fields, field_name);
    const FM = @TypeOf(fm);

    if (comptime @hasField(FM, "minimum")) {
        switch (@typeInfo(V)) {
            .int => {
                if (comptime @typeInfo(@TypeOf(fm.minimum)) == .float or @typeInfo(@TypeOf(fm.minimum)) == .comptime_float) {
                    if (@as(f64, @floatFromInt(value)) < @as(f64, fm.minimum)) return error.InvalidParams;
                } else {
                    if (@as(i128, value) < @as(i128, fm.minimum)) return error.InvalidParams;
                }
            },
            .float => {
                if (@as(f64, value) < @as(f64, fm.minimum)) return error.InvalidParams;
            },
            else => {},
        }
    }
    if (comptime @hasField(FM, "maximum")) {
        switch (@typeInfo(V)) {
            .int => {
                if (comptime @typeInfo(@TypeOf(fm.maximum)) == .float or @typeInfo(@TypeOf(fm.maximum)) == .comptime_float) {
                    if (@as(f64, @floatFromInt(value)) > @as(f64, fm.maximum)) return error.InvalidParams;
                } else {
                    if (@as(i128, value) > @as(i128, fm.maximum)) return error.InvalidParams;
                }
            },
            .float => {
                if (@as(f64, value) > @as(f64, fm.maximum)) return error.InvalidParams;
            },
            else => {},
        }
    }
    if (comptime (V == []const u8 or V == []u8)) {
        if (comptime (@hasField(FM, "min_length") or @hasField(FM, "max_length"))) {
            const str_len = std.unicode.utf8CountCodepoints(value) catch value.len;
            if (comptime @hasField(FM, "min_length")) {
                if (str_len < @as(usize, fm.min_length)) return error.InvalidParams;
            }
            if (comptime @hasField(FM, "max_length")) {
                if (str_len > @as(usize, fm.max_length)) return error.InvalidParams;
            }
        }
    }
}

/// Decodes a `std.json.Value` into a typed Zig value using `allocator` (typically a request arena).
/// Enforces `mcp_meta` `additional_properties`, `minimum`, `maximum`, `min_length`, and `max_length`.
/// (`pattern` is emitted as a JSON Schema hint only; regex matching is out of scope for zero-dep Zig.)
pub fn decodeValue(comptime T: type, allocator: std.mem.Allocator, val: std.json.Value) DecodeError!T {
    return decodeValueWithHint(T, allocator, val, false);
}

fn decodeValueWithHint(
    comptime T: type,
    allocator: std.mem.Allocator,
    val: std.json.Value,
    comptime allow_hex_string: bool,
) DecodeError!T {
    if (T == std.json.Value) return val;
    if (T == void) {
        if (val == .null) return {};
        if (val == .object and val.object.count() == 0) return {};
        if (val == .array and val.array.items.len == 0) return {};
        return error.InvalidParams;
    }

    const info = @typeInfo(T);
    switch (info) {
        .bool => return switch (val) {
            .bool => |b| b,
            else => error.InvalidParams,
        },
        .int => return try decodeInt(T, val, allow_hex_string),
        .float => {
            const out: T = switch (val) {
                .float => |f| @floatCast(f),
                .integer => |i| @floatFromInt(i),
                .number_string => |s| std.fmt.parseFloat(T, s) catch return error.InvalidParams,
                else => return error.InvalidParams,
            };
            if (!std.math.isFinite(out)) return error.InvalidParams;
            return out;
        },
        .optional => |opt| {
            if (val == .null) return null;
            return try decodeValueWithHint(opt.child, allocator, val, allow_hex_string);
        },
        .@"enum" => {
            if (val != .string) return error.InvalidParams;
            return std.meta.stringToEnum(T, val.string) orelse return error.InvalidParams;
        },
        .pointer => |ptr| {
            if (ptr.size == .slice and ptr.child == u8) {
                if (val != .string) return error.InvalidParams;
                return try allocator.dupe(u8, val.string);
            }
            if (ptr.size == .slice) {
                if (val != .array) return error.InvalidParams;
                const slice = try allocator.alloc(ptr.child, val.array.items.len);
                var initialized: usize = 0;
                errdefer {
                    if (comptime ptr.child == []const u8 or ptr.child == []u8) {
                        for (slice[0..initialized]) |s| allocator.free(s);
                    }
                    allocator.free(slice);
                }
                for (val.array.items, 0..) |item, i| {
                    slice[i] = try decodeValueWithHint(ptr.child, allocator, item, false);
                    initialized = i + 1;
                }
                return slice;
            }
            @compileError("zig-mcp: unsupported pointer type in decodeValue: " ++ @typeName(T));
        },
        .array => |arr| {
            if (val != .array or val.array.items.len != arr.len) return error.InvalidParams;
            var out: T = undefined;
            for (val.array.items, 0..) |item, i| {
                out[i] = try decodeValueWithHint(arr.child, allocator, item, false);
            }
            return out;
        },
        .@"struct" => |st| {
            if (val != .object) return error.InvalidParams;
            const obj = val.object;
            if (comptime !structAllowsAdditionalProperties(T)) {
                var it = obj.iterator();
                while (it.next()) |entry| {
                    if (!structHasField(T, entry.key_ptr.*)) {
                        return error.InvalidParams;
                    }
                }
            }
            var result: T = undefined;
            inline for (st.field_names, st.field_types, st.field_attrs) |fname, ftype, fattr| {
                const hex_hint = comptime fieldAllowsHexInt(T, fname);
                if (obj.get(fname)) |fv| {
                    if (comptime isStringFieldType(ftype)) {
                        if (fv == .string) {
                            try validateFieldConstraints(T, fname, fv.string);
                        }
                    }
                    const decoded_val = try decodeValueWithHint(ftype, allocator, fv, hex_hint);
                    if (comptime !isStringFieldType(ftype)) {
                        try validateFieldConstraints(T, fname, decoded_val);
                    }
                    @field(result, fname) = decoded_val;
                } else if (fattr.defaultValue(ftype)) |def_val| {
                    try validateFieldConstraints(T, fname, def_val);
                    @field(result, fname) = def_val;
                } else if (@typeInfo(ftype) == .optional) {
                    @field(result, fname) = null;
                } else {
                    return error.InvalidParams;
                }
            }
            return result;
        },
        .@"union" => |un| {
            if (un.tag_type == null) @compileError("zig-mcp: untagged unions are not supported: " ++ @typeName(T));
            switch (val) {
                .string => |tag_name| {
                    inline for (un.field_names, un.field_types) |fname, ftype| {
                        if (ftype == void and std.mem.eql(u8, tag_name, fname)) {
                            return @unionInit(T, fname, {});
                        }
                    }
                    return error.InvalidParams;
                },
                .object => |obj| {
                    if (obj.count() != 1) return error.InvalidParams;
                    var it = obj.iterator();
                    const entry = it.next() orelse return error.InvalidParams;
                    inline for (un.field_names, un.field_types) |fname, ftype| {
                        if (std.mem.eql(u8, entry.key_ptr.*, fname)) {
                            const payload = try decodeValueWithHint(ftype, allocator, entry.value_ptr.*, false);
                            return @unionInit(T, fname, payload);
                        }
                    }
                    return error.InvalidParams;
                },
                else => return error.InvalidParams,
            }
        },
        else => @compileError("zig-mcp: unsupported type in decodeValue: " ++ @typeName(T)),
    }
}

/// Decodes optional JSON params into `T` (treats null/missing params as empty object `{}`).
pub fn decodeParams(comptime T: type, allocator: std.mem.Allocator, params: ?std.json.Value) DecodeError!T {
    if (T == void) {
        if (params) |p| return try decodeValue(void, allocator, p);
        return {};
    }
    if (params) |p| {
        return try decodeValue(T, allocator, p);
    }
    var empty: std.json.ObjectMap = .empty;
    defer empty.deinit(allocator);
    return try decodeValue(T, allocator, .{ .object = empty });
}

test "bounded iterative JSON parser enforces max_depth=16 without stack recursion" {
    const gpa = std.testing.allocator;
    const limits = ParseLimits{}; // max_depth = 16, max_keys = 128

    // Depth 16 exactly: allowed.
    const ok_depth = "[[[[[[[[[[[[[[[[]]]]]]]]]]]]]]]]";
    var ok_parsed = try parseValueOwned(gpa, ok_depth, limits);
    ok_parsed.deinit();

    // Depth 17: rejected with MaxDepthExceeded.
    const bad_depth = "[[[[[[[[[[[[[[[[[]]]]]]]]]]]]]]]]]";
    try std.testing.expectError(error.MaxDepthExceeded, parseValueOwned(gpa, bad_depth, limits));

    // Extreme depth 10,000: must fail immediately with MaxDepthExceeded, never stack overflow.
    var deep = try gpa.alloc(u8, 20_000);
    defer gpa.free(deep);
    @memset(deep[0..10_000], '[');
    @memset(deep[10_000..20_000], ']');
    try std.testing.expectError(error.MaxDepthExceeded, parseValueOwned(gpa, deep, limits));
}

test "bounded iterative JSON parser enforces max_keys=128 including duplicate keys" {
    const gpa = std.testing.allocator;
    const limits = ParseLimits{};

    var ok_buf: std.ArrayList(u8) = .empty;
    defer ok_buf.deinit(gpa);
    try ok_buf.append(gpa, '{');
    for (0..128) |i| {
        if (i > 0) try ok_buf.append(gpa, ',');
        var kbuf: [32]u8 = undefined;
        const entry = try std.fmt.bufPrint(&kbuf, "\"k{d}\":{d}", .{ i, i });
        try ok_buf.appendSlice(gpa, entry);
    }
    try ok_buf.append(gpa, '}');

    var ok_parsed = try parseValueOwned(gpa, ok_buf.items, limits);
    try std.testing.expectEqual(@as(usize, 128), ok_parsed.value.object.count());
    ok_parsed.deinit();

    // 129th key (even if duplicate) must fail with MaxKeysExceeded.
    var bad_buf: std.ArrayList(u8) = .empty;
    defer bad_buf.deinit(gpa);
    try bad_buf.appendSlice(gpa, ok_buf.items[0 .. ok_buf.items.len - 1]);
    try bad_buf.appendSlice(gpa, ",\"k0\":999}");
    try std.testing.expectError(error.MaxKeysExceeded, parseValueOwned(gpa, bad_buf.items, limits));
}

test "readBodyBounded enforces streaming body cap before JSON parse" {
    const gpa = std.testing.allocator;
    const big: [2048]u8 = @splat('x');
    var r = std.Io.Reader.fixed(&big);
    try std.testing.expectError(error.PayloadTooLarge, readBodyBounded(&r, gpa, 1024));

    var r_ok = std.Io.Reader.fixed(big[0..512]);
    const slice = try readBodyBounded(&r_ok, gpa, 1024);
    defer gpa.free(slice);
    try std.testing.expectEqual(@as(usize, 512), slice.len);
}

test "deterministic adversarial fuzz corpus never crashes or leaks" {
    const gpa = std.testing.allocator;
    const limits = ParseLimits{
        .max_depth = 16,
        .max_keys = 128,
        .max_array_items = 256,
        .max_bytes = 4096,
    };

    const seeds = [_][]const u8{
        "",
        "null",
        "{}",
        "[]",
        "{\"jsonrpc\":\"2.0\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":\"abc\",\"method\":\"tools/call\",\"params\":{}}",
        "{\"jsonrpc\":\"1.0\",\"id\":1,\"method\":\"ping\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"ping\"}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"\" }",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{},\"error\":{\"code\":-1,\"message\":\"x\"}}",
        "\"\\uD800\"",
        "{\"a\":1,}",
        "{\"a\":1} trailing",
        "[[[[[[[[[[[[[[[[[1]]]]]]]]]]]]]]]]]",
    };

    for (seeds) |s| {
        if (parseMessageOwned(gpa, s, limits)) |parsed_ok| {
            var p = parsed_ok;
            p.deinit();
        } else |_| {}
    }

    var prng = std.Random.DefaultPrng.init(0x5241_3800_1507);
    const rand = prng.random();
    const alphabet = "{}[]\":,0123456789-truefalsn\\u \t\r\nabcdef";

    var buf: [512]u8 = undefined;
    for (0..1000) |_| {
        const len = rand.intRangeAtMost(usize, 0, buf.len);
        for (buf[0..len]) |*c| {
            if (rand.intRangeAtMost(u8, 0, 9) == 0) {
                c.* = rand.int(u8);
            } else {
                c.* = alphabet[rand.intRangeLessThan(usize, 0, alphabet.len)];
            }
        }
        if (parseMessageOwned(gpa, buf[0..len], limits)) |parsed_ok| {
            var p = parsed_ok;
            p.deinit();
        } else |_| {}
    }
}

test "bounded iterative JSON parser enforces max_array_items boundary" {
    const gpa = std.testing.allocator;
    const limits = ParseLimits{ .max_array_items = 4 };

    var ok_p = try parseValueOwned(gpa, "[1,2,3,4]", limits);
    try std.testing.expectEqual(@as(usize, 4), ok_p.value.array.items.len);
    ok_p.deinit();

    try std.testing.expectError(error.MaxArrayItemsExceeded, parseValueOwned(gpa, "[1,2,3,4,5]", limits));
}

test "readBodyBounded handles max_bytes=0 and maxInt(usize) without overflow" {
    const gpa = std.testing.allocator;
    var r_empty = std.Io.Reader.fixed("");
    const empty_out = try readBodyBounded(&r_empty, gpa, 0);
    defer gpa.free(empty_out);
    try std.testing.expectEqual(@as(usize, 0), empty_out.len);

    var r_one = std.Io.Reader.fixed("a");
    try std.testing.expectError(error.PayloadTooLarge, readBodyBounded(&r_one, gpa, 0));

    var r_ok = std.Io.Reader.fixed("hello");
    const max_out = try readBodyBounded(&r_ok, gpa, std.math.maxInt(usize));
    defer gpa.free(max_out);
    try std.testing.expectEqualStrings("hello", max_out);
}

test "fuzz: parseMessageOwned handles arbitrary bytes without crash or leak" {
    const one = struct {
        fn one(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [512]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];
            const limits = ParseLimits{
                .max_depth = 16,
                .max_keys = 128,
                .max_array_items = 256,
                .max_bytes = 4096,
            };
            if (parseMessageOwned(std.testing.allocator, input, limits)) |ok| {
                var p = ok;
                p.deinit();
            } else |_| {}
        }
    }.one;
    try std.testing.fuzz({}, one, .{});
}

test "JSON-RPC 2.0 rejects request with result/error and responses with missing or invalid null id" {
    const gpa = std.testing.allocator;
    const invalid_msgs = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\",\"result\":{}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\",\"error\":{\"code\":-1,\"message\":\"x\"}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\",\"result\":{}}",
        "{\"jsonrpc\":\"2.0\",\"result\":{}}",
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"result\":{}}",
        "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32600,\"message\":\"no id\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"ping\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":{},\"method\":\"ping\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":[],\"method\":\"ping\"}",
    };
    for (invalid_msgs) |msg| {
        try std.testing.expectError(error.InvalidJsonRpc, parseMessageOwned(gpa, msg, .{}));
    }

    // Error response with explicit `"id": null` remains valid per JSON-RPC 2.0 Section 5.
    var err_ok = try parseMessageOwned(
        gpa,
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"parse error\"}}",
        .{},
    );
    defer err_ok.deinit();
    try std.testing.expect(err_ok.value == .response);
    try std.testing.expect(err_ok.value.response.id == null);
    try std.testing.expectEqual(@as(i32, -32700), (err_ok.value.response.err orelse return error.TestUnexpectedResult).code);
}

test "JSON unicode escape edge cases: valid surrogates pass, malformed escapes fail cleanly" {
    const gpa = std.testing.allocator;

    var ok = try parseValueOwned(gpa, "\"\\u0041\\uD83D\\uDE00\"", .{});
    defer ok.deinit();
    try std.testing.expectEqualStrings("A\xF0\x9F\x98\x80", ok.value.string);

    const bad_unicode = [_][]const u8{
        "\"\\uD800\"",
        "\"\\uDC00\"",
        "\"\\uD800\\u0041\"",
        "\"\\u12\"",
        "\"\\uZZZZ\"",
    };
    for (bad_unicode) |bad| {
        try std.testing.expectError(error.InvalidJson, parseValueOwned(gpa, bad, .{}));
    }
}

test "decodeValue enforces mcp_meta additionalProperties, minimum, maximum, min_length, max_length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const StrictParams = struct {
        count: u16 = 4,
        ratio: f64 = 0.5,
        name: []const u8,
        tag: ?[]const u8 = null,

        pub const mcp_meta = .{
            .fields = .{
                .count = .{ .minimum = 1, .maximum = 100 },
                .ratio = .{ .minimum = 0.0, .maximum = 1.0 },
                .name = .{ .min_length = 2, .max_length = 5 },
                .tag = .{ .min_length = 1, .max_length = 4 },
            },
        };
    };

    const OpenParams = struct {
        x: i32,
        pub const mcp_meta = .{ .additional_properties = true };
    };

    // Valid exact boundaries pass.
    {
        const v = try parseValueBounded(alloc, "{\"count\":1,\"ratio\":1.0,\"name\":\"ab\",\"tag\":\"wxyz\"}", .{});
        const d = try decodeValue(StrictParams, alloc, v);
        try std.testing.expectEqual(@as(u16, 1), d.count);
        try std.testing.expectEqual(@as(f64, 1.0), d.ratio);
        try std.testing.expectEqualStrings("ab", d.name);
        try std.testing.expectEqualStrings("wxyz", d.tag.?);
    }

    // Violations must fail with InvalidParams.
    const invalid_cases = [_][]const u8{
        "{\"name\":\"ab\",\"extra\":1}",
        "{\"count\":0,\"name\":\"ab\"}",
        "{\"count\":101,\"name\":\"ab\"}",
        "{\"ratio\":-0.1,\"name\":\"ab\"}",
        "{\"ratio\":1.1,\"name\":\"ab\"}",
        "{\"name\":\"a\"}",
        "{\"name\":\"abcdef\"}",
        "{\"name\":\"ab\",\"tag\":\"\"}",
        "{\"name\":\"ab\",\"tag\":\"12345\"}",
    };
    for (invalid_cases) |raw| {
        const v = try parseValueBounded(alloc, raw, .{});
        try std.testing.expectError(error.InvalidParams, decodeValue(StrictParams, alloc, v));
    }

    // Struct opting into additional_properties = true accepts unknown keys.
    {
        const v = try parseValueBounded(alloc, "{\"x\":7,\"extra\":\"ok\"}", .{});
        const d = try decodeValue(OpenParams, alloc, v);
        try std.testing.expectEqual(@as(i32, 7), d.x);
    }

    // void rejects non-empty parameter objects.
    {
        const v_bad = try parseValueBounded(alloc, "{\"unexpected\":true}", .{});
        try std.testing.expectError(error.InvalidParams, decodeParams(void, alloc, v_bad));
        const v_ok = try parseValueBounded(alloc, "{}", .{});
        try decodeParams(void, alloc, v_ok);
    }
}

test "isRequestMethod inspects parsed JSON-RPC method field and ignores embedded strings" {
    const gpa = std.testing.allocator;

    // Normal request matches.
    try std.testing.expect(isRequestMethod(
        gpa,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"x\"}}",
        "tools/call",
    ));
    // JSON-escaped slash matches ("tools\/call").
    try std.testing.expect(isRequestMethod(
        gpa,
        "{\"jsonrpc\":\"2.0\",\"params\":{},\"method\":\"tools\\/call\",\"id\":\"req-2\"}",
        "tools/call",
    ));
    // Substring "tools/call" inside params of another method MUST NOT match.
    try std.testing.expect(!isRequestMethod(
        gpa,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"\\\"tools/call\\\"\",\"version\":\"1\"}}}",
        "tools/call",
    ));
    // Notification without id MUST NOT match.
    try std.testing.expect(!isRequestMethod(
        gpa,
        "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"params\":{}}",
        "tools/call",
    ));
}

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
    pub const SERVER_BUSY: i32 = -32005;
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

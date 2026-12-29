const std = @import("std");
const types = @import("types.zig");

const VERSION = types.VERSION;
const Id = types.Id;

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

fn writeOptionalParams(jw: *std.json.Stringify, params: anytype) std.mem.Allocator.Error!void {
    const P = @TypeOf(params);
    if (P == @TypeOf(null) or P == void) return;
    if (@typeInfo(P) == .optional) {
        if (params) |inner| {
            jw.objectField("params") catch return error.OutOfMemory;
            jw.write(inner) catch return error.OutOfMemory;
        }
        return;
    }
    jw.objectField("params") catch return error.OutOfMemory;
    jw.write(params) catch return error.OutOfMemory;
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
    try writeOptionalParams(&jw, params);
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
    try writeOptionalParams(&jw, params);
    jw.endObject() catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

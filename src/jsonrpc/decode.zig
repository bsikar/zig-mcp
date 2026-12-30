const std = @import("std");
const types = @import("types.zig");

const DecodeError = types.DecodeError;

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
            .int => |int_info| {
                if (comptime @typeInfo(@TypeOf(fm.minimum)) == .float or @typeInfo(@TypeOf(fm.minimum)) == .comptime_float) {
                    if (@as(f64, @floatFromInt(value)) < @as(f64, fm.minimum)) return error.InvalidParams;
                } else if (comptime int_info.signedness == .unsigned and int_info.bits > 64) {
                    if (comptime fm.minimum > 0) {
                        if (@as(u128, value) < @as(u128, fm.minimum)) return error.InvalidParams;
                    }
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
            .int => |int_info| {
                if (comptime @typeInfo(@TypeOf(fm.maximum)) == .float or @typeInfo(@TypeOf(fm.maximum)) == .comptime_float) {
                    if (@as(f64, @floatFromInt(value)) > @as(f64, fm.maximum)) return error.InvalidParams;
                } else if (comptime int_info.signedness == .unsigned and int_info.bits > 64) {
                    if (comptime fm.maximum < 0) return error.InvalidParams;
                    if (@as(u128, value) > @as(u128, fm.maximum)) return error.InvalidParams;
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

fn canFreeRecursively(comptime T: type) bool {
    if (T == std.json.Value or T == void) return false;
    return switch (@typeInfo(T)) {
        .bool, .int, .float, .@"enum" => false,
        .optional => |opt| canFreeRecursively(opt.child),
        .pointer => |ptr| ptr.size == .slice,
        .array => |arr| canFreeRecursively(arr.child),
        .@"struct" => |st| blk: {
            for (st.field_types) |ftype| {
                if (canFreeRecursively(ftype)) break :blk true;
            }
            break :blk false;
        },
        .@"union" => |un| blk: {
            for (un.field_types) |ftype| {
                if (canFreeRecursively(ftype)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

fn freeDecodedValueWithDefaults(
    comptime T: type,
    allocator: std.mem.Allocator,
    val: T,
    comptime outer_default: ?T,
    comptime field_default: ?T,
) void {
    if (comptime !canFreeRecursively(T)) return;
    switch (@typeInfo(T)) {
        .optional => |opt| {
            if (val) |inner| {
                const od: ?opt.child = if (outer_default) |d| d else null;
                const fd: ?opt.child = if (field_default) |d| d else null;
                freeDecodedValueWithDefaults(opt.child, allocator, inner, od, fd);
            }
        },
        .pointer => |ptr| {
            if (ptr.size == .slice) {
                if (val.len == 0) return;
                if (comptime outer_default) |od| {
                    if (val.ptr == od.ptr) return;
                }
                if (comptime field_default) |fd| {
                    if (val.ptr == fd.ptr) return;
                }
                if (comptime ptr.child != u8 and canFreeRecursively(ptr.child)) {
                    for (val) |item| freeDecodedValueWithDefaults(ptr.child, allocator, item, null, null);
                }
                allocator.free(val);
            }
        },
        .array => |arr| {
            inline for (0..arr.len) |i| {
                const od: ?arr.child = if (outer_default) |d| d[i] else null;
                const fd: ?arr.child = if (field_default) |d| d[i] else null;
                freeDecodedValueWithDefaults(arr.child, allocator, val[i], od, fd);
            }
        },
        .@"struct" => |st| {
            inline for (st.field_names, st.field_types, st.field_attrs) |fname, ftype, fattr| {
                if (comptime canFreeRecursively(ftype)) {
                    const od: ?ftype = if (outer_default) |d| @field(d, fname) else if (field_default) |d| @field(d, fname) else null;
                    const fd: ?ftype = fattr.defaultValue(ftype);
                    freeDecodedValueWithDefaults(ftype, allocator, @field(val, fname), od, fd);
                }
            }
        },
        .@"union" => |un| {
            _ = un;
            switch (val) {
                inline else => |payload, tag| {
                    const FType = @FieldType(T, @tagName(tag));
                    const od: ?FType = if (outer_default) |d|
                        (if (@as(std.meta.Tag(T), d) == tag) @field(d, @tagName(tag)) else null)
                    else
                        null;
                    const fd: ?FType = if (field_default) |d|
                        (if (@as(std.meta.Tag(T), d) == tag) @field(d, @tagName(tag)) else null)
                    else
                        null;
                    freeDecodedValueWithDefaults(FType, allocator, payload, od, fd);
                },
            }
        },
        else => {},
    }
}

fn freeDecodedValue(comptime T: type, allocator: std.mem.Allocator, val: T) void {
    freeDecodedValueWithDefaults(T, allocator, val, null, null);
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
                    if (comptime canFreeRecursively(ptr.child)) {
                        for (slice[0..initialized]) |item| freeDecodedValue(ptr.child, allocator, item);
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
            var initialized: usize = 0;
            errdefer {
                if (comptime canFreeRecursively(arr.child)) {
                    for (out[0..initialized]) |item| freeDecodedValue(arr.child, allocator, item);
                }
            }
            for (val.array.items, 0..) |item, i| {
                out[i] = try decodeValueWithHint(arr.child, allocator, item, false);
                initialized = i + 1;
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
            var decoded_from_json: [st.field_names.len]bool = @splat(false);
            errdefer {
                inline for (st.field_names, st.field_types, 0..) |fname, ftype, idx| {
                    if (decoded_from_json[idx] and comptime canFreeRecursively(ftype)) {
                        freeDecodedValue(ftype, allocator, @field(result, fname));
                    }
                }
            }
            inline for (st.field_names, st.field_types, st.field_attrs, 0..) |fname, ftype, fattr, idx| {
                const hex_hint = comptime fieldAllowsHexInt(T, fname);
                if (obj.get(fname)) |fv| {
                    if (comptime isStringFieldType(ftype)) {
                        if (fv == .string) {
                            try validateFieldConstraints(T, fname, fv.string);
                        }
                    }
                    const decoded_val = try decodeValueWithHint(ftype, allocator, fv, hex_hint);
                    @field(result, fname) = decoded_val;
                    decoded_from_json[idx] = true;
                    if (comptime !isStringFieldType(ftype)) {
                        try validateFieldConstraints(T, fname, decoded_val);
                    }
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

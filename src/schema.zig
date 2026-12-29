const std = @import("std");

pub const max_schema_depth: usize = 8;
pub const DRAFT_2020_12_URI = "https://json-schema.org/draft/2020-12/schema";

/// Verifies `T.mcp_meta` at comptime:
/// - Ensures `mcp_meta` contains only recognized keys.
/// - Ensures every field listed in `mcp_meta.fields` exists on `T` (`@hasField(T, name)`).
/// - Ensures every per-field metadata struct contains only recognized keys.
///
/// Runtime decoding (`jsonrpc.decodeValue`) enforces `additional_properties`, `minimum`,
/// `maximum`, `min_length`, and `max_length`. `pattern` is emitted as a JSON Schema hint only
/// (regex evaluation is out of scope for zero-dependency Zig).
pub fn verifyMeta(comptime T: type) void {
    if (@typeInfo(T) != .@"struct") return;
    if (!@hasDecl(T, "mcp_meta")) return;

    const meta = T.mcp_meta;
    const MetaT = @TypeOf(meta);
    const meta_info = @typeInfo(MetaT);
    if (meta_info != .@"struct") {
        @compileError("zig-mcp: mcp_meta on " ++ @typeName(T) ++ " must be a struct");
    }

    inline for (meta_info.@"struct".field_names) |mf_name| {
        if (comptime std.mem.eql(u8, mf_name, "description")) {
            // valid
        } else if (comptime std.mem.eql(u8, mf_name, "title")) {
            // valid
        } else if (comptime std.mem.eql(u8, mf_name, "additional_properties")) {
            if (@TypeOf(meta.additional_properties) != bool) {
                @compileError("zig-mcp: mcp_meta.additional_properties on " ++ @typeName(T) ++ " must be a bool");
            }
        } else if (comptime std.mem.eql(u8, mf_name, "fields")) {
            const fields_meta = meta.fields;
            const FieldsT = @TypeOf(fields_meta);
            const fields_info = @typeInfo(FieldsT);
            if (fields_info != .@"struct") {
                @compileError("zig-mcp: mcp_meta.fields on " ++ @typeName(T) ++ " must be a struct");
            }
            inline for (fields_info.@"struct".field_names) |fm_name| {
                if (!@hasField(T, fm_name)) {
                    @compileError("zig-mcp: mcp_meta.fields references unknown field '" ++ fm_name ++ "' on " ++ @typeName(T));
                }
                const fmeta = @field(fields_meta, fm_name);
                const FMetaT = @TypeOf(fmeta);
                const fmeta_info = @typeInfo(FMetaT);
                if (fmeta_info != .@"struct") {
                    @compileError("zig-mcp: mcp_meta.fields." ++ fm_name ++ " on " ++ @typeName(T) ++ " must be a struct");
                }
                inline for (fmeta_info.@"struct".field_names) |fk_name| {
                    const ok = comptime (std.mem.eql(u8, fk_name, "description") or
                        std.mem.eql(u8, fk_name, "title") or
                        std.mem.eql(u8, fk_name, "format") or
                        std.mem.eql(u8, fk_name, "minimum") or
                        std.mem.eql(u8, fk_name, "maximum") or
                        std.mem.eql(u8, fk_name, "min_length") or
                        std.mem.eql(u8, fk_name, "max_length") or
                        std.mem.eql(u8, fk_name, "pattern"));
                    if (!ok) {
                        @compileError("zig-mcp: unsupported mcp_meta field attribute '" ++ fk_name ++ "' on " ++ @typeName(T) ++ "." ++ fm_name);
                    }
                }
                if (@hasField(FMetaT, "min_length")) {
                    const ml_info = @typeInfo(@TypeOf(fmeta.min_length));
                    if (ml_info != .int and ml_info != .comptime_int) {
                        @compileError("zig-mcp: mcp_meta.fields." ++ fm_name ++ ".min_length must be an integer");
                    }
                    if (fmeta.min_length < 0) {
                        @compileError("zig-mcp: mcp_meta.fields." ++ fm_name ++ ".min_length must be non-negative");
                    }
                }
                if (@hasField(FMetaT, "max_length")) {
                    const xl_info = @typeInfo(@TypeOf(fmeta.max_length));
                    if (xl_info != .int and xl_info != .comptime_int) {
                        @compileError("zig-mcp: mcp_meta.fields." ++ fm_name ++ ".max_length must be an integer");
                    }
                    if (fmeta.max_length < 0) {
                        @compileError("zig-mcp: mcp_meta.fields." ++ fm_name ++ ".max_length must be non-negative");
                    }
                }
                if (@hasField(FMetaT, "min_length") and @hasField(FMetaT, "max_length")) {
                    if (fmeta.min_length > fmeta.max_length) {
                        @compileError("zig-mcp: mcp_meta.fields." ++ fm_name ++ " has min_length > max_length");
                    }
                }
                if (@hasField(FMetaT, "minimum") and @hasField(FMetaT, "maximum")) {
                    if (fmeta.minimum > fmeta.maximum) {
                        @compileError("zig-mcp: mcp_meta.fields." ++ fm_name ++ " has minimum > maximum");
                    }
                }
                const RawFieldT = @FieldType(T, fm_name);
                const BaseFieldT = if (@typeInfo(RawFieldT) == .optional) @typeInfo(RawFieldT).optional.child else RawFieldT;
                if (@typeInfo(BaseFieldT) == .int) {
                    const int_min = std.math.minInt(BaseFieldT);
                    const int_max = std.math.maxInt(BaseFieldT);
                    if (@hasField(FMetaT, "minimum")) {
                        if (fmeta.minimum < int_min or fmeta.minimum > int_max) {
                            @compileError("zig-mcp: mcp_meta.fields." ++ fm_name ++ ".minimum is outside the representable range of " ++ @typeName(BaseFieldT));
                        }
                    }
                    if (@hasField(FMetaT, "maximum")) {
                        if (fmeta.maximum < int_min or fmeta.maximum > int_max) {
                            @compileError("zig-mcp: mcp_meta.fields." ++ fm_name ++ ".maximum is outside the representable range of " ++ @typeName(BaseFieldT));
                        }
                    }
                }
            }
        } else {
            @compileError("zig-mcp: unsupported mcp_meta attribute '" ++ mf_name ++ "' on " ++ @typeName(T));
        }
    }
}

fn comptimeEscapeJsonString(comptime s: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "\"";
        for (s) |c| {
            switch (c) {
                '"' => out = out ++ "\\\"",
                '\\' => out = out ++ "\\\\",
                '\n' => out = out ++ "\\n",
                '\r' => out = out ++ "\\r",
                '\t' => out = out ++ "\\t",
                else => {
                    if (c < 0x20) {
                        out = out ++ std.fmt.comptimePrint("\\u{x:0>4}", .{c});
                    } else {
                        out = out ++ &[_]u8{c};
                    }
                },
            }
        }
        return out ++ "\"";
    }
}

fn comptimeFormatValue(comptime v: anytype) []const u8 {
    comptime {
        const T = @TypeOf(v);
        return switch (@typeInfo(T)) {
            .bool => if (v) "true" else "false",
            .int, .comptime_int => std.fmt.comptimePrint("{d}", .{v}),
            .float, .comptime_float => blk: {
                if (!std.math.isFinite(@as(f64, v))) {
                    @compileError("zig-mcp: non-finite float value is not valid in JSON Schema");
                }
                break :blk std.fmt.comptimePrint("{d}", .{v});
            },
            .@"enum", .enum_literal => comptimeEscapeJsonString(@tagName(v)),
            .optional => if (v) |inner| comptimeFormatValue(inner) else "null",
            .pointer => |ptr| blk: {
                if (ptr.size == .slice and ptr.child == u8) {
                    break :blk comptimeEscapeJsonString(v);
                }
                if (ptr.size == .one) {
                    const child_info = @typeInfo(ptr.child);
                    if (child_info == .array and child_info.array.child == u8) {
                        break :blk comptimeEscapeJsonString(v);
                    }
                }
                @compileError("zig-mcp: unsupported default value type in schema: " ++ @typeName(T));
            },
            else => @compileError("zig-mcp: unsupported default value type in schema: " ++ @typeName(T)),
        };
    }
}

fn isComptimeDefaultSerializable(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .bool, .int, .comptime_int, .float, .comptime_float, .@"enum" => true,
        .optional => |opt| isComptimeDefaultSerializable(opt.child),
        .pointer => |ptr| ptr.size == .slice and ptr.child == u8,
        else => false,
    };
}

fn comptimeFormatTagOrString(comptime v: anytype) []const u8 {
    comptime {
        const T = @TypeOf(v);
        return switch (@typeInfo(T)) {
            .enum_literal, .@"enum" => @tagName(v),
            .pointer => v,
            else => @compileError("zig-mcp: format must be an enum literal or string"),
        };
    }
}

fn fieldMetaExtra(comptime Parent: type, comptime field_name: []const u8) []const u8 {
    comptime {
        if (!@hasDecl(Parent, "mcp_meta")) return "";
        const meta = Parent.mcp_meta;
        const MetaT = @TypeOf(meta);
        if (!@hasField(MetaT, "fields")) return "";
        const FieldsT = @TypeOf(meta.fields);
        if (!@hasField(FieldsT, field_name)) return "";
        const fm = @field(meta.fields, field_name);
        const FM = @TypeOf(fm);

        var extra: []const u8 = "";
        if (@hasField(FM, "title")) {
            extra = extra ++ ",\"title\":" ++ comptimeEscapeJsonString(fm.title);
        }
        if (@hasField(FM, "description")) {
            extra = extra ++ ",\"description\":" ++ comptimeEscapeJsonString(fm.description);
        }
        if (@hasField(FM, "format")) {
            extra = extra ++ ",\"format\":" ++ comptimeEscapeJsonString(comptimeFormatTagOrString(fm.format));
        }
        if (@hasField(FM, "minimum")) {
            extra = extra ++ ",\"minimum\":" ++ comptimeFormatValue(fm.minimum);
        }
        if (@hasField(FM, "maximum")) {
            extra = extra ++ ",\"maximum\":" ++ comptimeFormatValue(fm.maximum);
        }
        if (@hasField(FM, "min_length")) {
            extra = extra ++ ",\"minLength\":" ++ comptimeFormatValue(fm.min_length);
        }
        if (@hasField(FM, "max_length")) {
            extra = extra ++ ",\"maxLength\":" ++ comptimeFormatValue(fm.max_length);
        }
        if (@hasField(FM, "pattern")) {
            extra = extra ++ ",\"pattern\":" ++ comptimeEscapeJsonString(fm.pattern);
        }
        return extra;
    }
}

fn fieldMetaHasKey(comptime Parent: type, comptime field_name: []const u8, comptime key: []const u8) bool {
    if (!@hasDecl(Parent, "mcp_meta")) return false;
    const meta = Parent.mcp_meta;
    const MetaT = @TypeOf(meta);
    if (!@hasField(MetaT, "fields")) return false;
    const FieldsT = @TypeOf(meta.fields);
    if (!@hasField(FieldsT, field_name)) return false;
    const fm = @field(meta.fields, field_name);
    return @hasField(@TypeOf(fm), key);
}

fn fieldMetaHasHexFormat(comptime Parent: type, comptime field_name: []const u8) bool {
    if (!@hasDecl(Parent, "mcp_meta")) return false;
    const meta = Parent.mcp_meta;
    const MetaT = @TypeOf(meta);
    if (!@hasField(MetaT, "fields")) return false;
    const FieldsT = @TypeOf(meta.fields);
    if (!@hasField(FieldsT, field_name)) return false;
    const fm = @field(meta.fields, field_name);
    const FM = @TypeOf(fm);
    if (!@hasField(FM, "format")) return false;
    const fmt = comptimeFormatTagOrString(fm.format);
    return std.mem.eql(u8, fmt, "hex_or_u32") or std.mem.eql(u8, fmt, "hex_or_u64");
}

const SchemaFieldHints = struct {
    omit_min: bool = false,
    omit_max: bool = false,
    omit_title: bool = false,
    omit_description: bool = false,
    hex_int_string: bool = false,
};

fn generateSchemaInner(
    comptime T: type,
    comptime depth: usize,
    comptime include_dollar_schema: bool,
    comptime extra_kv: []const u8,
    comptime hints: SchemaFieldHints,
) []const u8 {
    comptime {
        if (depth > max_schema_depth) {
            @compileError("zig-mcp: schema nesting depth exceeded max_schema_depth (" ++ std.fmt.comptimePrint("{d}", .{max_schema_depth}) ++ ") for type " ++ @typeName(T));
        }

        const dollar_prefix = if (include_dollar_schema)
            "\"$schema\":" ++ comptimeEscapeJsonString(DRAFT_2020_12_URI) ++ ","
        else
            "";

        if (T == std.json.Value) {
            if (include_dollar_schema) {
                return "{" ++ "\"$schema\":" ++ comptimeEscapeJsonString(DRAFT_2020_12_URI) ++ extra_kv ++ "}";
            }
            if (extra_kv.len > 0) {
                return "{" ++ extra_kv[1..] ++ "}";
            }
            return "{}";
        }

        if (T == void) {
            return "{" ++ dollar_prefix ++ "\"type\":\"object\",\"properties\":{},\"additionalProperties\":false" ++ extra_kv ++ "}";
        }

        const info = @typeInfo(T);
        switch (info) {
            .bool => return "{" ++ dollar_prefix ++ "\"type\":\"boolean\"" ++ extra_kv ++ "}",
            .int => |int_info| {
                var int_body: []const u8 = "\"type\":\"integer\"";
                if (int_info.bits <= 64) {
                    if (!hints.omit_min) {
                        const min_val = std.math.minInt(T);
                        int_body = int_body ++ ",\"minimum\":" ++ std.fmt.comptimePrint("{d}", .{min_val});
                    }
                    if (!hints.omit_max) {
                        const max_val = std.math.maxInt(T);
                        int_body = int_body ++ ",\"maximum\":" ++ std.fmt.comptimePrint("{d}", .{max_val});
                    }
                }
                if (hints.hex_int_string) {
                    const str_pattern = if (int_info.signedness == .signed)
                        "^(0[xX][0-9a-fA-F]+|-?[0-9]+)$"
                    else
                        "^(0[xX][0-9a-fA-F]+|[0-9]+)$";
                    return "{" ++ dollar_prefix ++ "\"oneOf\":[{" ++ int_body ++ "},{\"type\":\"string\",\"pattern\":" ++ comptimeEscapeJsonString(str_pattern) ++ "}]" ++ extra_kv ++ "}";
                }
                return "{" ++ dollar_prefix ++ int_body ++ extra_kv ++ "}";
            },
            .float => return "{" ++ dollar_prefix ++ "\"type\":\"number\"" ++ extra_kv ++ "}",
            .optional => |opt| {
                const inner = generateSchemaInner(opt.child, depth, false, "", .{
                    .omit_min = hints.omit_min,
                    .omit_max = hints.omit_max,
                    .omit_title = hints.omit_title,
                    .omit_description = hints.omit_description,
                    .hex_int_string = hints.hex_int_string,
                });
                return "{" ++ dollar_prefix ++ "\"anyOf\":[" ++ inner ++ ",{\"type\":\"null\"}]" ++ extra_kv ++ "}";
            },
            .@"enum" => |en| {
                var vals: []const u8 = "";
                for (en.field_names, 0..) |fname, i| {
                    if (i > 0) vals = vals ++ ",";
                    vals = vals ++ comptimeEscapeJsonString(fname);
                }
                return "{" ++ dollar_prefix ++ "\"type\":\"string\",\"enum\":[" ++ vals ++ "]" ++ extra_kv ++ "}";
            },
            .pointer => |ptr| {
                if (ptr.size == .slice and ptr.child == u8) {
                    return "{" ++ dollar_prefix ++ "\"type\":\"string\"" ++ extra_kv ++ "}";
                }
                if (ptr.size == .slice) {
                    const item_schema = generateSchemaInner(ptr.child, depth + 1, false, "", .{});
                    return "{" ++ dollar_prefix ++ "\"type\":\"array\",\"items\":" ++ item_schema ++ extra_kv ++ "}";
                }
                @compileError("zig-mcp: unsupported pointer type for JSON Schema: " ++ @typeName(T));
            },
            .array => |arr| {
                const item_schema = generateSchemaInner(arr.child, depth + 1, false, "", .{});
                const n_str = std.fmt.comptimePrint("{d}", .{arr.len});
                return "{" ++ dollar_prefix ++ "\"type\":\"array\",\"items\":" ++ item_schema ++ ",\"minItems\":" ++ n_str ++ ",\"maxItems\":" ++ n_str ++ extra_kv ++ "}";
            },
            .@"struct" => |st| {
                verifyMeta(T);

                var header: []const u8 = dollar_prefix ++ "\"type\":\"object\"";
                var additional_props: bool = false;
                if (@hasDecl(T, "mcp_meta")) {
                    const meta = T.mcp_meta;
                    const MetaT = @TypeOf(meta);
                    if (!hints.omit_title and @hasField(MetaT, "title")) {
                        header = header ++ ",\"title\":" ++ comptimeEscapeJsonString(meta.title);
                    }
                    if (!hints.omit_description and @hasField(MetaT, "description")) {
                        header = header ++ ",\"description\":" ++ comptimeEscapeJsonString(meta.description);
                    }
                    if (@hasField(MetaT, "additional_properties")) {
                        additional_props = meta.additional_properties;
                    }
                }

                var props: []const u8 = "";
                var reqs: []const u8 = "";
                var req_count: usize = 0;

                for (st.field_names, st.field_types, st.field_attrs, 0..) |fname, ftype, fattr, i| {
                    if (i > 0) props = props ++ ",";

                    var f_extra: []const u8 = fieldMetaExtra(T, fname);
                    const has_default = fattr.default_value_ptr != null;
                    const is_optional = @typeInfo(ftype) == .optional;

                    if (has_default and isComptimeDefaultSerializable(ftype)) {
                        if (fattr.defaultValue(ftype)) |def_val| {
                            if (!is_optional or def_val != null) {
                                f_extra = f_extra ++ ",\"default\":" ++ comptimeFormatValue(def_val);
                            }
                        }
                    }

                    const omit_min = fieldMetaHasKey(T, fname, "minimum");
                    const omit_max = fieldMetaHasKey(T, fname, "maximum");
                    const omit_title = fieldMetaHasKey(T, fname, "title");
                    const omit_description = fieldMetaHasKey(T, fname, "description");
                    const hex_int = fieldMetaHasHexFormat(T, fname);

                    const f_schema = generateSchemaInner(ftype, depth + 1, false, f_extra, .{
                        .omit_min = omit_min,
                        .omit_max = omit_max,
                        .omit_title = omit_title,
                        .omit_description = omit_description,
                        .hex_int_string = hex_int,
                    });
                    props = props ++ comptimeEscapeJsonString(fname) ++ ":" ++ f_schema;

                    if (!is_optional and !has_default) {
                        if (req_count > 0) reqs = reqs ++ ",";
                        reqs = reqs ++ comptimeEscapeJsonString(fname);
                        req_count += 1;
                    }
                }

                var out: []const u8 = "{" ++ header ++ ",\"properties\":{" ++ props ++ "}";
                if (req_count > 0) {
                    out = out ++ ",\"required\":[" ++ reqs ++ "]";
                }
                out = out ++ ",\"additionalProperties\":" ++ (if (additional_props) "true" else "false") ++ extra_kv ++ "}";
                return out;
            },
            .@"union" => |un| {
                if (un.tag_type == null) {
                    @compileError("zig-mcp: untagged unions are not supported in JSON Schema: " ++ @typeName(T));
                }
                var variants: []const u8 = "";
                for (un.field_names, un.field_types, 0..) |fname, ftype, i| {
                    if (i > 0) variants = variants ++ ",";
                    if (ftype == void) {
                        variants = variants ++ "{\"const\":" ++ comptimeEscapeJsonString(fname) ++ "}";
                    } else {
                        const payload_schema = generateSchemaInner(ftype, depth + 1, false, "", .{});
                        const name_q = comptimeEscapeJsonString(fname);
                        variants = variants ++ "{\"type\":\"object\",\"properties\":{" ++ name_q ++ ":" ++ payload_schema ++ "},\"required\":[" ++ name_q ++ "],\"additionalProperties\":false}";
                    }
                }
                return "{" ++ dollar_prefix ++ "\"oneOf\":[" ++ variants ++ "]" ++ extra_kv ++ "}";
            },
            else => @compileError("zig-mcp: unsupported type for JSON Schema: " ++ @typeName(T)),
        }
    }
}

/// Generates a Draft 2020-12 JSON Schema string at comptime for `T`, including `$schema`.
pub fn generateRootSchema(comptime T: type) []const u8 {
    comptime {
        @setEvalBranchQuota(200_000);
        return generateSchemaInner(T, 0, true, "", .{});
    }
}

/// Generates a JSON Schema fragment string at comptime for `T` without `$schema`.
pub fn generateSchema(comptime T: type) []const u8 {
    comptime {
        @setEvalBranchQuota(200_000);
        return generateSchemaInner(T, 0, false, "", .{});
    }
}

test {
    _ = schema_unit_tests;
}

const schema_unit_tests = struct {
    const schema = @import("schema.zig");
    const jsonrpc = @import("jsonrpc.zig");

    const Mode = enum {
        fast,
        accurate,
        cycle_exact,
    };

    const Filter = struct {
        prefix: []const u8,
        case_sensitive: bool = true,
    };

    const Action = union(enum) {
        halt: void,
        step: u32,
        write_reg: struct {
            name: []const u8,
            value: u32,
        },
    };

    const ReadMemParams = struct {
        addr: u32,
        len: u16 = 64,
        mode: Mode = .accurate,
        tag: ?[]const u8 = null,
        filter: ?Filter = null,
        indices: ?[]const u16 = null,
        magic: ?[4]u8 = null,
        action: ?Action = null,

        pub const mcp_meta = .{
            .title = "Read Memory Parameters",
            .description = "Parameters for reading bounded guest memory",
            .fields = .{
                .addr = .{
                    .description = "Start address (u32 or 0x hex)",
                    .format = .hex_or_u32,
                },
                .len = .{
                    .description = "Number of bytes to read",
                    .minimum = 1,
                    .maximum = 65535,
                },
                .tag = .{
                    .description = "Optional correlation tag",
                    .min_length = 1,
                    .max_length = 64,
                    .pattern = "^[a-zA-Z0-9_-]+$",
                },
            },
        };
    };

    test "comptime Draft 2020-12 JSON Schema generation with mcp_meta" {
        const schema_json = comptime schema.generateRootSchema(ReadMemParams);

        var parsed = try jsonrpc.parseValueOwned(std.testing.allocator, schema_json, .{
            .max_depth = 16,
            .max_keys = 128,
            .max_bytes = 64 * 1024,
        });
        defer parsed.deinit();

        const root = parsed.value.object;
        try std.testing.expectEqualStrings(schema.DRAFT_2020_12_URI, (root.get("$schema") orelse return error.TestUnexpectedResult).string);
        try std.testing.expectEqualStrings("object", (root.get("type") orelse return error.TestUnexpectedResult).string);
        try std.testing.expectEqualStrings("Read Memory Parameters", (root.get("title") orelse return error.TestUnexpectedResult).string);
        try std.testing.expectEqualStrings("Parameters for reading bounded guest memory", (root.get("description") orelse return error.TestUnexpectedResult).string);
        try std.testing.expectEqual(false, (root.get("additionalProperties") orelse return error.TestUnexpectedResult).bool);

        // Only `addr` is required (all others have defaults or are optional).
        const req = (root.get("required") orelse return error.TestUnexpectedResult).array.items;
        try std.testing.expectEqual(@as(usize, 1), req.len);
        try std.testing.expectEqualStrings("addr", req[0].string);

        const props = (root.get("properties") orelse return error.TestUnexpectedResult).object;

        // `addr`: hex_or_u32 -> oneOf (bounded u32 integer OR hex/decimal string) + mcp_meta format & description
        const addr = (props.get("addr") orelse return error.TestUnexpectedResult).object;
        const addr_one_of = (addr.get("oneOf") orelse return error.TestUnexpectedResult).array.items;
        try std.testing.expectEqual(@as(usize, 2), addr_one_of.len);
        const addr_int = addr_one_of[0].object;
        try std.testing.expectEqualStrings("integer", (addr_int.get("type") orelse return error.TestUnexpectedResult).string);
        try std.testing.expectEqual(@as(i64, 0), (addr_int.get("minimum") orelse return error.TestUnexpectedResult).integer);
        try std.testing.expectEqual(@as(i64, std.math.maxInt(u32)), (addr_int.get("maximum") orelse return error.TestUnexpectedResult).integer);
        try std.testing.expectEqualStrings("string", (addr_one_of[1].object.get("type") orelse return error.TestUnexpectedResult).string);
        try std.testing.expectEqualStrings("hex_or_u32", (addr.get("format") orelse return error.TestUnexpectedResult).string);
        try std.testing.expectEqualStrings("Start address (u32 or 0x hex)", (addr.get("description") orelse return error.TestUnexpectedResult).string);

        // `len`: custom minimum/maximum override + default
        const len_prop = (props.get("len") orelse return error.TestUnexpectedResult).object;
        try std.testing.expectEqual(@as(i64, 1), (len_prop.get("minimum") orelse return error.TestUnexpectedResult).integer);
        try std.testing.expectEqual(@as(i64, 65535), (len_prop.get("maximum") orelse return error.TestUnexpectedResult).integer);
        try std.testing.expectEqual(@as(i64, 64), (len_prop.get("default") orelse return error.TestUnexpectedResult).integer);

        // `mode`: enum + default
        const mode_prop = (props.get("mode") orelse return error.TestUnexpectedResult).object;
        try std.testing.expectEqualStrings("string", (mode_prop.get("type") orelse return error.TestUnexpectedResult).string);
        try std.testing.expectEqual(@as(usize, 3), (mode_prop.get("enum") orelse return error.TestUnexpectedResult).array.items.len);
        try std.testing.expectEqualStrings("accurate", (mode_prop.get("default") orelse return error.TestUnexpectedResult).string);

        // `tag`: optional (?[]const u8) -> anyOf([string, null]) + minLength, maxLength, pattern
        const tag_prop = (props.get("tag") orelse return error.TestUnexpectedResult).object;
        const tag_any_of = (tag_prop.get("anyOf") orelse return error.TestUnexpectedResult).array.items;
        try std.testing.expectEqual(@as(usize, 2), tag_any_of.len);
        try std.testing.expectEqualStrings("string", (tag_any_of[0].object.get("type") orelse return error.TestUnexpectedResult).string);
        try std.testing.expectEqualStrings("null", (tag_any_of[1].object.get("type") orelse return error.TestUnexpectedResult).string);
        try std.testing.expectEqual(@as(i64, 1), (tag_prop.get("minLength") orelse return error.TestUnexpectedResult).integer);
        try std.testing.expectEqual(@as(i64, 64), (tag_prop.get("maxLength") orelse return error.TestUnexpectedResult).integer);
        try std.testing.expectEqualStrings("^[a-zA-Z0-9_-]+$", (tag_prop.get("pattern") orelse return error.TestUnexpectedResult).string);

        // `magic`: optional fixed array ?[4]u8 -> anyOf([array(4..4), null])
        const magic_prop = (props.get("magic") orelse return error.TestUnexpectedResult).object;
        const magic_inner = (magic_prop.get("anyOf") orelse return error.TestUnexpectedResult).array.items[0].object;
        try std.testing.expectEqualStrings("array", (magic_inner.get("type") orelse return error.TestUnexpectedResult).string);
        try std.testing.expectEqual(@as(i64, 4), (magic_inner.get("minItems") orelse return error.TestUnexpectedResult).integer);
        try std.testing.expectEqual(@as(i64, 4), (magic_inner.get("maxItems") orelse return error.TestUnexpectedResult).integer);

        // `action`: optional tagged union ?Action -> anyOf([oneOf(...), null])
        const action_prop = (props.get("action") orelse return error.TestUnexpectedResult).object;
        const action_inner = (action_prop.get("anyOf") orelse return error.TestUnexpectedResult).array.items[0].object;
        const one_of = (action_inner.get("oneOf") orelse return error.TestUnexpectedResult).array.items;
        try std.testing.expectEqual(@as(usize, 3), one_of.len);
        try std.testing.expectEqualStrings("halt", (one_of[0].object.get("const") orelse return error.TestUnexpectedResult).string);
    }

    test "decodeParams supports hex_or_u32, defaults, nested structs, arrays, and tagged unions" {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const input =
            \\{
            \\  "addr": "0x20001000",
            \\  "filter": { "prefix": "ra8_" },
            \\  "indices": [1, 2, 255],
            \\  "magic": [82, 65, 56, 0],
            \\  "action": { "step": 10 }
            \\}
        ;
        const val = try jsonrpc.parseValueBounded(alloc, input, .{});
        const decoded = try jsonrpc.decodeParams(ReadMemParams, alloc, val);

        try std.testing.expectEqual(@as(u32, 0x20001000), decoded.addr);
        try std.testing.expectEqual(@as(u16, 64), decoded.len);
        try std.testing.expectEqual(Mode.accurate, decoded.mode);
        try std.testing.expect(decoded.tag == null);
        try std.testing.expectEqualStrings("ra8_", (decoded.filter orelse return error.TestUnexpectedResult).prefix);
        try std.testing.expect((decoded.filter orelse return error.TestUnexpectedResult).case_sensitive);
        try std.testing.expectEqualSlices(u16, &.{ 1, 2, 255 }, (decoded.indices orelse return error.TestUnexpectedResult));
        try std.testing.expectEqualSlices(u8, &.{ 82, 65, 56, 0 }, &(decoded.magic orelse return error.TestUnexpectedResult));
        try std.testing.expectEqual(@as(u32, 10), (decoded.action orelse return error.TestUnexpectedResult).step);

        // Void union variant as bare string
        const input2 = "{\"addr\": 4096, \"action\": \"halt\"}";
        const val2 = try jsonrpc.parseValueBounded(alloc, input2, .{});
        const decoded2 = try jsonrpc.decodeParams(ReadMemParams, alloc, val2);
        try std.testing.expectEqual(@as(u32, 4096), decoded2.addr);
        try std.testing.expect((decoded2.action orelse return error.TestUnexpectedResult) == .halt);
    }
};

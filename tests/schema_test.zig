const std = @import("std");
const mcp = @import("mcp");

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
                .maximum = 65536,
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
    const schema_json = comptime mcp.schema.generateRootSchema(ReadMemParams);

    var parsed = try mcp.jsonrpc.parseValueOwned(std.testing.allocator, schema_json, .{
        .max_depth = 16,
        .max_keys = 128,
        .max_bytes = 64 * 1024,
    });
    defer parsed.deinit();

    const root = parsed.value.object;
    try std.testing.expectEqualStrings(mcp.schema.DRAFT_2020_12_URI, root.get("$schema").?.string);
    try std.testing.expectEqualStrings("object", root.get("type").?.string);
    try std.testing.expectEqualStrings("Read Memory Parameters", root.get("title").?.string);
    try std.testing.expectEqualStrings("Parameters for reading bounded guest memory", root.get("description").?.string);
    try std.testing.expectEqual(false, root.get("additionalProperties").?.bool);

    // Only `addr` is required (all others have defaults or are optional).
    const req = root.get("required").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), req.len);
    try std.testing.expectEqualStrings("addr", req[0].string);

    const props = root.get("properties").?.object;

    // `addr`: bounded u32 + mcp_meta format & description
    const addr = props.get("addr").?.object;
    try std.testing.expectEqualStrings("integer", addr.get("type").?.string);
    try std.testing.expectEqual(@as(i64, 0), addr.get("minimum").?.integer);
    try std.testing.expectEqual(@as(i64, std.math.maxInt(u32)), addr.get("maximum").?.integer);
    try std.testing.expectEqualStrings("hex_or_u32", addr.get("format").?.string);
    try std.testing.expectEqualStrings("Start address (u32 or 0x hex)", addr.get("description").?.string);

    // `len`: custom minimum/maximum override + default
    const len_prop = props.get("len").?.object;
    try std.testing.expectEqual(@as(i64, 1), len_prop.get("minimum").?.integer);
    try std.testing.expectEqual(@as(i64, 65536), len_prop.get("maximum").?.integer);
    try std.testing.expectEqual(@as(i64, 64), len_prop.get("default").?.integer);

    // `mode`: enum + default
    const mode_prop = props.get("mode").?.object;
    try std.testing.expectEqualStrings("string", mode_prop.get("type").?.string);
    try std.testing.expectEqual(@as(usize, 3), mode_prop.get("enum").?.array.items.len);
    try std.testing.expectEqualStrings("accurate", mode_prop.get("default").?.string);

    // `tag`: minLength, maxLength, pattern
    const tag_prop = props.get("tag").?.object;
    try std.testing.expectEqual(@as(i64, 1), tag_prop.get("minLength").?.integer);
    try std.testing.expectEqual(@as(i64, 64), tag_prop.get("maxLength").?.integer);
    try std.testing.expectEqualStrings("^[a-zA-Z0-9_-]+$", tag_prop.get("pattern").?.string);

    // `magic`: fixed array [4]u8
    const magic_prop = props.get("magic").?.object;
    try std.testing.expectEqualStrings("array", magic_prop.get("type").?.string);
    try std.testing.expectEqual(@as(i64, 4), magic_prop.get("minItems").?.integer);
    try std.testing.expectEqual(@as(i64, 4), magic_prop.get("maxItems").?.integer);

    // `action`: tagged union -> oneOf
    const action_prop = props.get("action").?.object;
    const one_of = action_prop.get("oneOf").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), one_of.len);
    try std.testing.expectEqualStrings("halt", one_of[0].object.get("const").?.string);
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
    const val = try mcp.jsonrpc.parseValueBounded(alloc, input, .{});
    const decoded = try mcp.jsonrpc.decodeParams(ReadMemParams, alloc, val);

    try std.testing.expectEqual(@as(u32, 0x20001000), decoded.addr);
    try std.testing.expectEqual(@as(u16, 64), decoded.len);
    try std.testing.expectEqual(Mode.accurate, decoded.mode);
    try std.testing.expect(decoded.tag == null);
    try std.testing.expectEqualStrings("ra8_", decoded.filter.?.prefix);
    try std.testing.expect(decoded.filter.?.case_sensitive);
    try std.testing.expectEqualSlices(u16, &.{ 1, 2, 255 }, decoded.indices.?);
    try std.testing.expectEqualSlices(u8, &.{ 82, 65, 56, 0 }, &decoded.magic.?);
    try std.testing.expectEqual(@as(u32, 10), decoded.action.?.step);

    // Void union variant as bare string
    const input2 = "{\"addr\": 4096, \"action\": \"halt\"}";
    const val2 = try mcp.jsonrpc.parseValueBounded(alloc, input2, .{});
    const decoded2 = try mcp.jsonrpc.decodeParams(ReadMemParams, alloc, val2);
    try std.testing.expectEqual(@as(u32, 4096), decoded2.addr);
    try std.testing.expect(decoded2.action.? == .halt);
}

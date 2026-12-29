const std = @import("std");
const jsonrpc = @import("../jsonrpc.zig");

const ParseLimits = jsonrpc.ParseLimits;
const readBodyBounded = jsonrpc.readBodyBounded;
const parseValueBounded = jsonrpc.parseValueBounded;
const parseValueOwned = jsonrpc.parseValueOwned;
const parseMessageOwned = jsonrpc.parseMessageOwned;
const isRequestMethod = jsonrpc.isRequestMethod;
const decodeValue = jsonrpc.decodeValue;
const decodeParams = jsonrpc.decodeParams;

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

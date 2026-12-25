const std = @import("std");
const mcp = @import("mcp");

test "bounded iterative JSON parser enforces max_depth=16 without stack recursion" {
    const gpa = std.testing.allocator;
    const limits = mcp.jsonrpc.ParseLimits{}; // max_depth = 16, max_keys = 128

    // Depth 16 exactly: allowed.
    const ok_depth = "[[[[[[[[[[[[[[[[]]]]]]]]]]]]]]]]";
    var ok_parsed = try mcp.jsonrpc.parseValueOwned(gpa, ok_depth, limits);
    ok_parsed.deinit();

    // Depth 17: rejected with MaxDepthExceeded.
    const bad_depth = "[[[[[[[[[[[[[[[[[]]]]]]]]]]]]]]]]]";
    try std.testing.expectError(error.MaxDepthExceeded, mcp.jsonrpc.parseValueOwned(gpa, bad_depth, limits));

    // Extreme depth 10,000: must fail immediately with MaxDepthExceeded, never stack overflow.
    var deep = try gpa.alloc(u8, 20_000);
    defer gpa.free(deep);
    @memset(deep[0..10_000], '[');
    @memset(deep[10_000..20_000], ']');
    try std.testing.expectError(error.MaxDepthExceeded, mcp.jsonrpc.parseValueOwned(gpa, deep, limits));
}

test "bounded iterative JSON parser enforces max_keys=128 including duplicate keys" {
    const gpa = std.testing.allocator;
    const limits = mcp.jsonrpc.ParseLimits{};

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

    var ok_parsed = try mcp.jsonrpc.parseValueOwned(gpa, ok_buf.items, limits);
    try std.testing.expectEqual(@as(usize, 128), ok_parsed.value.object.count());
    ok_parsed.deinit();

    // 129th key (even if duplicate) must fail with MaxKeysExceeded.
    var bad_buf: std.ArrayList(u8) = .empty;
    defer bad_buf.deinit(gpa);
    try bad_buf.appendSlice(gpa, ok_buf.items[0 .. ok_buf.items.len - 1]);
    try bad_buf.appendSlice(gpa, ",\"k0\":999}");
    try std.testing.expectError(error.MaxKeysExceeded, mcp.jsonrpc.parseValueOwned(gpa, bad_buf.items, limits));
}

test "readBodyBounded enforces streaming body cap before JSON parse" {
    const gpa = std.testing.allocator;
    const big: [2048]u8 = @splat('x');
    var r = std.Io.Reader.fixed(&big);
    try std.testing.expectError(error.PayloadTooLarge, mcp.jsonrpc.readBodyBounded(&r, gpa, 1024));

    var r_ok = std.Io.Reader.fixed(big[0..512]);
    const slice = try mcp.jsonrpc.readBodyBounded(&r_ok, gpa, 1024);
    defer gpa.free(slice);
    try std.testing.expectEqual(@as(usize, 512), slice.len);
}

test "deterministic adversarial fuzz corpus never crashes or leaks" {
    const gpa = std.testing.allocator;
    const limits = mcp.jsonrpc.ParseLimits{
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
        if (mcp.jsonrpc.parseMessageOwned(gpa, s, limits)) |parsed_ok| {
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
        if (mcp.jsonrpc.parseMessageOwned(gpa, buf[0..len], limits)) |parsed_ok| {
            var p = parsed_ok;
            p.deinit();
        } else |_| {}
    }
}

test "bounded iterative JSON parser enforces max_array_items boundary" {
    const gpa = std.testing.allocator;
    const limits = mcp.jsonrpc.ParseLimits{ .max_array_items = 4 };

    var ok_p = try mcp.jsonrpc.parseValueOwned(gpa, "[1,2,3,4]", limits);
    try std.testing.expectEqual(@as(usize, 4), ok_p.value.array.items.len);
    ok_p.deinit();

    try std.testing.expectError(error.MaxArrayItemsExceeded, mcp.jsonrpc.parseValueOwned(gpa, "[1,2,3,4,5]", limits));
}

test "readBodyBounded handles max_bytes=0 and maxInt(usize) without overflow" {
    const gpa = std.testing.allocator;
    var r_empty = std.Io.Reader.fixed("");
    const empty_out = try mcp.jsonrpc.readBodyBounded(&r_empty, gpa, 0);
    defer gpa.free(empty_out);
    try std.testing.expectEqual(@as(usize, 0), empty_out.len);

    var r_one = std.Io.Reader.fixed("a");
    try std.testing.expectError(error.PayloadTooLarge, mcp.jsonrpc.readBodyBounded(&r_one, gpa, 0));

    var r_ok = std.Io.Reader.fixed("hello");
    const max_out = try mcp.jsonrpc.readBodyBounded(&r_ok, gpa, std.math.maxInt(usize));
    defer gpa.free(max_out);
    try std.testing.expectEqualStrings("hello", max_out);
}

test "pagination cursor round-trip and adversarial decode refusals" {
    const gpa = std.testing.allocator;
    for ([_]usize{ 0, 1, 42, 65535, std.math.maxInt(u32), std.math.maxInt(usize) }) |off| {
        const cur = try mcp.pagination.encodeCursor(gpa, off);
        defer gpa.free(cur);
        try std.testing.expectEqual(off, try mcp.pagination.decodeCursor(cur));
    }

    const bad_cursors = [_][]const u8{
        "",
        "!!!not-base64!!!",
        "YQ",
        "eDox",
        "bzotMQ",
        "bzo5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
    };
    for (bad_cursors) |bad| {
        try std.testing.expectError(error.InvalidCursor, mcp.pagination.decodeCursor(bad));
    }
}

test "fuzz: parseMessageOwned handles arbitrary bytes without crash or leak" {
    const one = struct {
        fn one(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [512]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];
            const limits = mcp.jsonrpc.ParseLimits{
                .max_depth = 16,
                .max_keys = 128,
                .max_array_items = 256,
                .max_bytes = 4096,
            };
            if (mcp.jsonrpc.parseMessageOwned(std.testing.allocator, input, limits)) |ok| {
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
        try std.testing.expectError(error.InvalidJsonRpc, mcp.jsonrpc.parseMessageOwned(gpa, msg, .{}));
    }

    // Error response with explicit `"id": null` remains valid per JSON-RPC 2.0 Section 5.
    var err_ok = try mcp.jsonrpc.parseMessageOwned(
        gpa,
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"parse error\"}}",
        .{},
    );
    defer err_ok.deinit();
    try std.testing.expect(err_ok.value == .response);
    try std.testing.expect(err_ok.value.response.id == null);
    try std.testing.expectEqual(@as(i32, -32700), err_ok.value.response.err.?.code);
}

test "JSON unicode escape edge cases: valid surrogates pass, malformed escapes fail cleanly" {
    const gpa = std.testing.allocator;

    var ok = try mcp.jsonrpc.parseValueOwned(gpa, "\"\\u0041\\uD83D\\uDE00\"", .{});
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
        try std.testing.expectError(error.InvalidJson, mcp.jsonrpc.parseValueOwned(gpa, bad, .{}));
    }
}

test "paginateSlice handles maxInt(usize) page_size without integer overflow" {
    const gpa = std.testing.allocator;
    const items = [_]u8{ 10, 20, 30, 40 };
    const cur1 = try mcp.pagination.encodeCursor(gpa, 1);
    defer gpa.free(cur1);

    const page = try mcp.pagination.paginateSlice(u8, gpa, &items, cur1, std.math.maxInt(usize));
    try std.testing.expect(page.next_cursor == null);
    try std.testing.expectEqualSlices(u8, &.{ 20, 30, 40 }, page.items);
}

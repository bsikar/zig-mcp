const std = @import("std");

pub const CursorError = error{
    InvalidCursor,
};

/// Encodes a numeric offset into an opaque URL-safe base64 cursor string.
pub fn encodeCursor(allocator: std.mem.Allocator, offset: usize) std.mem.Allocator.Error![]u8 {
    var decimal_buf: [32]u8 = undefined;
    const raw = std.fmt.bufPrint(&decimal_buf, "o:{d}", .{offset}) catch return error.OutOfMemory;
    const enc_len = std.base64.url_safe_no_pad.Encoder.calcSize(raw.len);
    const out = try allocator.alloc(u8, enc_len);
    _ = std.base64.url_safe_no_pad.Encoder.encode(out, raw);
    return out;
}

/// Decodes an opaque cursor back into a numeric offset.
pub fn decodeCursor(cursor: []const u8) CursorError!usize {
    if (cursor.len == 0 or cursor.len > 64) return error.InvalidCursor;
    const dec_len = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(cursor) catch return error.InvalidCursor;
    if (dec_len < 3 or dec_len > 32) return error.InvalidCursor;
    var buf: [32]u8 = undefined;
    std.base64.url_safe_no_pad.Decoder.decode(buf[0..dec_len], cursor) catch return error.InvalidCursor;
    const decoded = buf[0..dec_len];
    if (!std.mem.startsWith(u8, decoded, "o:")) return error.InvalidCursor;
    const digits = decoded[2..];
    if (digits.len == 0) return error.InvalidCursor;
    if (digits.len > 1 and digits[0] == '0') return error.InvalidCursor;
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return error.InvalidCursor;
    }
    return std.fmt.parseInt(usize, digits, 10) catch return error.InvalidCursor;
}

pub fn Page(comptime T: type) type {
    return struct {
        items: []const T,
        next_cursor: ?[]u8,
    };
}

/// Paginates `all_items` using an optional cursor and page size.
pub fn paginateSlice(
    comptime T: type,
    allocator: std.mem.Allocator,
    all_items: []const T,
    cursor_opt: ?[]const u8,
    page_size: usize,
) (CursorError || std.mem.Allocator.Error)!Page(T) {
    const effective_page = if (page_size == 0) 50 else page_size;
    const offset: usize = if (cursor_opt) |c| try decodeCursor(c) else 0;
    if (offset > all_items.len) return error.InvalidCursor;

    const end = @min(offset +| effective_page, all_items.len);
    const next_cursor: ?[]u8 = if (end < all_items.len)
        try encodeCursor(allocator, end)
    else
        null;

    return .{
        .items = all_items[offset..end],
        .next_cursor = next_cursor,
    };
}

test "pagination cursor round-trip and adversarial decode refusals" {
    const gpa = std.testing.allocator;
    for ([_]usize{ 0, 1, 42, 65535, std.math.maxInt(u32), std.math.maxInt(usize) }) |off| {
        const cur = try encodeCursor(gpa, off);
        defer gpa.free(cur);
        try std.testing.expectEqual(off, try decodeCursor(cur));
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
        try std.testing.expectError(error.InvalidCursor, decodeCursor(bad));
    }
}

test "paginateSlice handles maxInt(usize) page_size without integer overflow" {
    const gpa = std.testing.allocator;
    const items = [_]u8{ 10, 20, 30, 40 };
    const cur1 = try encodeCursor(gpa, 1);
    defer gpa.free(cur1);

    const page = try paginateSlice(u8, gpa, &items, cur1, std.math.maxInt(usize));
    try std.testing.expect(page.next_cursor == null);
    try std.testing.expectEqualSlices(u8, &.{ 20, 30, 40 }, page.items);
}

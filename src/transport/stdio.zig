const std = @import("std");
const jsonrpc = @import("../jsonrpc.zig");
const cancel_mod = @import("../cancel.zig");
const router_mod = @import("../router.zig");
const server_mod = @import("../server.zig");
const ThreadReaper = @import("thread_reaper.zig").ThreadReaper;

pub const StdioConfig = struct {
    in_file: ?std.Io.File = null,
    out_file: ?std.Io.File = null,
    max_line_bytes: usize = 256 * 1024,
    max_concurrent_tool_calls: usize = 64,
    principal: ?[]const u8 = "stdio",
};

const IncomingFrame = union(enum) {
    line: []u8,
    too_long,
    read_error,
};

/// Cross-platform NDJSON stdio transport.
///
/// Uses a dedicated blocking stdin reader thread feeding a thread-safe `std.Io.Queue`
/// to avoid Windows anonymous-pipe polling stalls while preserving strict `stdout` purity.
pub const StdioTransport = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    in_file: std.Io.File,
    out_file: std.Io.File,
    max_line_bytes: usize,
    max_concurrent_tool_calls: usize,
    principal: ?[]const u8,

    write_mutex: std.Io.Mutex = .init,
    queue_buf: [64]IncomingFrame = undefined,
    queue: std.Io.Queue(IncomingFrame) = undefined,
    reaped_workers: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    pub fn init(gpa: std.mem.Allocator, io: std.Io, config: StdioConfig) StdioTransport {
        return .{
            .gpa = gpa,
            .io = io,
            .in_file = config.in_file orelse std.Io.File.stdin(),
            .out_file = config.out_file orelse std.Io.File.stdout(),
            .max_line_bytes = config.max_line_bytes,
            .max_concurrent_tool_calls = config.max_concurrent_tool_calls,
            .principal = config.principal,
        };
    }

    /// Writes a single newline-delimited JSON frame to `out_file` and flushes immediately.
    /// Strict `stdout` purity: only single-line JSON-RPC frames are ever emitted here.
    /// Rejects any frame containing embedded `\r` or `\n` characters to guarantee NDJSON framing.
    pub fn writeFrame(self: *StdioTransport, raw_json: []const u8) !void {
        if (std.mem.indexOfAny(u8, raw_json, "\r\n") != null) {
            return error.InvalidNdjsonFrame;
        }

        self.write_mutex.lockUncancelable(self.io);
        defer self.write_mutex.unlock(self.io);

        var out_buf: [4096]u8 = undefined;
        var writer = self.out_file.writerStreaming(self.io, &out_buf);
        try writer.interface.writeAll(raw_json);
        try writer.interface.writeByte('\n');
        try writer.interface.flush();
    }

    pub fn notificationSink(self: *StdioTransport) router_mod.NotificationSink {
        return .{
            .ctx = self,
            .send_fn = sinkSend,
        };
    }

    fn sinkSend(ctx: *anyopaque, raw_json: []const u8) anyerror!void {
        const self: *StdioTransport = @ptrCast(@alignCast(ctx));
        try self.writeFrame(raw_json);
    }

    fn readerThreadMain(self: *StdioTransport) void {
        defer self.queue.close(self.io);

        var read_buf: [4096]u8 = undefined;
        var reader = self.in_file.readerStreaming(self.io, &read_buf);

        var accum = LineAccumulator.init(self.gpa, self.max_line_bytes);
        defer accum.deinit();

        while (true) {
            const avail = reader.interface.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => {
                    if (accum.finishEof() catch return) |frame| {
                        self.queue.putOneUncancelable(self.io, frame) catch {
                            if (frame == .line) self.gpa.free(frame.line);
                        };
                    }
                    return;
                },
                error.ReadFailed => {
                    self.queue.putOneUncancelable(self.io, .read_error) catch {};
                    return;
                },
            };
            const n = avail.len;
            var start: usize = 0;
            for (avail, 0..) |b, i| {
                if (b == '\n') {
                    const frame = accum.finishLine(avail[start..i]) catch {
                        reader.interface.toss(n);
                        return;
                    };
                    if (frame) |f| {
                        self.queue.putOneUncancelable(self.io, f) catch {
                            if (f == .line) self.gpa.free(f.line);
                            reader.interface.toss(n);
                            return;
                        };
                    }
                    start = i + 1;
                }
            }

            if (start < n) {
                accum.pushChunk(avail[start..n]) catch {
                    reader.interface.toss(n);
                    return;
                };
            }
            reader.interface.toss(n);
        }
    }

    const WorkerArgs = struct {
        transport: *StdioTransport,
        server: *server_mod.Server,
        raw_line: []u8,
        req_id: jsonrpc.Id,
        done: *std.atomic.Value(bool),
        cancel_tok: cancel_mod.CancelToken,
    };

    fn workerMain(args: WorkerArgs) void {
        defer args.done.store(true, .release);
        defer args.server.cancel_registry.unregisterToken(args.transport.io, args.cancel_tok);
        defer args.transport.gpa.free(args.raw_line);
        defer args.req_id.free(args.transport.gpa);
        const maybe_resp = args.server.handleMessage(args.raw_line, .{
            .principal = args.transport.principal,
            .sink = args.transport.notificationSink(),
            .pre_registered_cancel = args.cancel_tok,
        }) catch return;
        if (maybe_resp) |resp| {
            defer args.server.gpa.free(resp);
            args.transport.writeFrame(resp) catch |err| switch (err) {
                error.InvalidNdjsonFrame => {
                    const fallback = jsonrpc.formatErrorResponseAlloc(
                        args.transport.gpa,
                        args.req_id,
                        jsonrpc.ErrorCode.INTERNAL_ERROR,
                        "Internal serialization error: response contained invalid newline",
                        null,
                    ) catch return;
                    defer args.transport.gpa.free(fallback);
                    args.transport.writeFrame(fallback) catch {};
                },
                else => {},
            };
        }
    }

    fn handleLineSync(self: *StdioTransport, server: *server_mod.Server, raw_line: []u8) !bool {
        defer self.gpa.free(raw_line);
        if (try server.handleMessage(raw_line, .{
            .principal = self.principal,
            .sink = self.notificationSink(),
        })) |resp| {
            defer server.gpa.free(resp);
            self.writeFrame(resp) catch |err| switch (err) {
                error.InvalidNdjsonFrame => {
                    const fallback = try jsonrpc.formatErrorResponseAlloc(
                        self.gpa,
                        null,
                        jsonrpc.ErrorCode.INTERNAL_ERROR,
                        "Internal serialization error: response contained invalid newline",
                        null,
                    );
                    defer self.gpa.free(fallback);
                    self.writeFrame(fallback) catch return false;
                    return true;
                },
                else => return false,
            };
        }
        return true;
    }

    /// Runs the blocking stdio server loop until EOF on `in_file` or write failure on `out_file`.
    pub fn serve(self: *StdioTransport, server: *server_mod.Server) !void {
        self.queue = .init(&self.queue_buf);

        var reader_future = try self.io.concurrent(readerThreadMain, .{self});
        var workers = ThreadReaper.init(self.gpa, &self.reaped_workers);
        var cancel_workers_on_exit = false;
        defer {
            self.queue.close(self.io);
            reader_future.cancel(self.io);
            if (cancel_workers_on_exit) {
                server.cancelSession(null, "transport closed");
            }
            workers.deinit();
            // Free any unread lines in queue.
            while (self.queue.getOneUncancelable(self.io)) |frame| {
                switch (frame) {
                    .line => |s| self.gpa.free(s),
                    .too_long, .read_error => {},
                }
            } else |_| {}
        }

        while (true) {
            workers.reapFinished();
            const frame = self.queue.getOne(self.io) catch |err| switch (err) {
                error.Closed, error.Canceled => break,
            };
            workers.reapFinished();

            switch (frame) {
                .read_error => {
                    cancel_workers_on_exit = true;
                    break;
                },
                .too_long => {
                    const err_resp = try jsonrpc.formatErrorResponseAlloc(
                        self.gpa,
                        null,
                        jsonrpc.ErrorCode.PAYLOAD_TOO_LARGE,
                        "NDJSON frame exceeds maximum allowed line size",
                        null,
                    );
                    defer self.gpa.free(err_resp);
                    self.writeFrame(err_resp) catch {
                        cancel_workers_on_exit = true;
                        break;
                    };
                },
                .line => |raw_line| {
                    const async_req_id = if (self.max_concurrent_tool_calls > 0)
                        jsonrpc.extractRequestIdForMethod(self.gpa, raw_line, "tools/call", server.config.parse_limits)
                    else
                        null;
                    if (async_req_id) |req_id| {
                        var req_id_owned = true;
                        defer if (req_id_owned) req_id.free(self.gpa);
                        var spawned = false;
                        if (workers.activeCount() < self.max_concurrent_tool_calls) {
                            // Pre-register the cancel token on the reader/dispatch thread BEFORE spawning
                            // so a pipelined `notifications/cancelled` arriving immediately cannot race.
                            if (server.cancel_registry.register(self.io, null, req_id)) |cancel_tok| {
                                if (workers.prepare()) |done| {
                                    if (std.Thread.spawn(.{}, workerMain, .{WorkerArgs{
                                        .transport = self,
                                        .server = server,
                                        .raw_line = raw_line,
                                        .req_id = req_id,
                                        .done = done,
                                        .cancel_tok = cancel_tok,
                                    }})) |thread| {
                                        workers.commit(thread, done);
                                        req_id_owned = false;
                                        spawned = true;
                                    } else |_| {
                                        workers.abort(done);
                                        server.cancel_registry.unregisterToken(self.io, cancel_tok);
                                    }
                                } else |_| {
                                    server.cancel_registry.unregisterToken(self.io, cancel_tok);
                                }
                            } else |_| {}
                        }
                        if (!spawned) {
                            // Never fall back to blocking the dispatch thread when the worker pool
                            // is saturated, as that would deadlock incoming `notifications/cancelled`.
                            self.gpa.free(raw_line);
                            const busy_resp = try jsonrpc.formatErrorResponseAlloc(
                                self.gpa,
                                req_id,
                                jsonrpc.ErrorCode.SERVER_BUSY,
                                "Server busy: maximum concurrent tool calls reached",
                                null,
                            );
                            defer self.gpa.free(busy_resp);
                            self.writeFrame(busy_resp) catch {
                                cancel_workers_on_exit = true;
                                break;
                            };
                        }
                    } else {
                        if (!try self.handleLineSync(server, raw_line)) {
                            cancel_workers_on_exit = true;
                            break;
                        }
                    }
                },
            }
        }
    }
};

/// Bounded NDJSON line accumulator that strips a single trailing `\r` before
/// enforcing `max_line_bytes`, so exact-limit Windows CRLF (`\r\n`) frames match
/// Linux LF (`\n`) even when `\r` and `\n` arrive in separate pipe reads.
const LineAccumulator = struct {
    gpa: std.mem.Allocator,
    max_line_bytes: usize,
    buf: std.ArrayList(u8) = .empty,
    discarding_oversize: bool = false,

    fn init(gpa: std.mem.Allocator, max_line_bytes: usize) LineAccumulator {
        return .{ .gpa = gpa, .max_line_bytes = max_line_bytes };
    }

    fn deinit(self: *LineAccumulator) void {
        self.buf.deinit(self.gpa);
    }

    fn maxWithCr(self: *const LineAccumulator) usize {
        return std.math.add(usize, self.max_line_bytes, 1) catch std.math.maxInt(usize);
    }

    fn pushChunk(self: *LineAccumulator, chunk: []const u8) std.mem.Allocator.Error!void {
        if (self.discarding_oversize or chunk.len == 0) return;
        const next_len = std.math.add(usize, self.buf.items.len, chunk.len) catch {
            self.discarding_oversize = true;
            self.buf.clearRetainingCapacity();
            return;
        };
        if (next_len > self.maxWithCr() or (next_len > self.max_line_bytes and chunk[chunk.len - 1] != '\r')) {
            self.discarding_oversize = true;
            self.buf.clearRetainingCapacity();
            return;
        }
        try self.buf.appendSlice(self.gpa, chunk);
    }

    fn finishLine(self: *LineAccumulator, seg: []const u8) std.mem.Allocator.Error!?IncomingFrame {
        try self.pushChunk(seg);
        if (self.discarding_oversize) {
            self.discarding_oversize = false;
            self.buf.clearRetainingCapacity();
            return .too_long;
        }
        defer self.buf.clearRetainingCapacity();
        var trimmed = self.buf.items;
        if (trimmed.len > 0 and trimmed[trimmed.len - 1] == '\r') {
            trimmed = trimmed[0 .. trimmed.len - 1];
        }
        if (trimmed.len > self.max_line_bytes) return .too_long;
        if (trimmed.len == 0) return null;
        return .{ .line = try self.gpa.dupe(u8, trimmed) };
    }

    fn finishEof(self: *LineAccumulator) std.mem.Allocator.Error!?IncomingFrame {
        if (self.discarding_oversize) {
            self.discarding_oversize = false;
            self.buf.clearRetainingCapacity();
            return .too_long;
        }
        defer self.buf.clearRetainingCapacity();
        if (self.buf.items.len == 0) return null;
        var trimmed = self.buf.items;
        if (trimmed.len > 0 and trimmed[trimmed.len - 1] == '\r') {
            trimmed = trimmed[0 .. trimmed.len - 1];
        }
        if (trimmed.len > self.max_line_bytes) return .too_long;
        if (trimmed.len == 0) return null;
        return .{ .line = try self.gpa.dupe(u8, trimmed) };
    }
};

test "stdio LineAccumulator handles exact max_line_bytes on LF, Windows CRLF, and split CRLF" {
    const gpa = std.testing.allocator;
    var acc = LineAccumulator.init(gpa, 8);
    defer acc.deinit();

    const f_lf = (try acc.finishLine("12345678")) orelse return error.TestUnexpectedResult;
    defer gpa.free(f_lf.line);
    try std.testing.expectEqualStrings("12345678", f_lf.line);

    const f_crlf = (try acc.finishLine("abcdefgh\r")) orelse return error.TestUnexpectedResult;
    defer gpa.free(f_crlf.line);
    try std.testing.expectEqualStrings("abcdefgh", f_crlf.line);

    try acc.pushChunk("ABCDEFGH\r");
    const f_split = (try acc.finishLine("")) orelse return error.TestUnexpectedResult;
    defer gpa.free(f_split.line);
    try std.testing.expectEqualStrings("ABCDEFGH", f_split.line);

    const f_over = (try acc.finishLine("123456789")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(IncomingFrame.too_long, f_over);

    const f_over_crlf = (try acc.finishLine("123456789\r")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(IncomingFrame.too_long, f_over_crlf);
}

test "deterministic PRNG fuzz: stdio LineAccumulator maintains max_line_bytes invariant across arbitrary chunk splits" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x57D1_0F02_1125);
    const rand = prng.random();

    var raw: [128]u8 = undefined;
    for (0..500) |_| {
        const limit = rand.intRangeAtMost(usize, 0, 32);
        var acc = LineAccumulator.init(gpa, limit);
        defer acc.deinit();

        const total = rand.intRangeAtMost(usize, 0, raw.len);
        for (raw[0..total]) |*b| {
            const pick = rand.intRangeAtMost(u8, 0, 9);
            b.* = switch (pick) {
                0 => '\n',
                1 => '\r',
                else => 'a' + (pick % 26),
            };
        }

        var pos: usize = 0;
        while (pos < total) {
            const chunk_len = rand.intRangeAtMost(usize, 1, @min(@as(usize, 16), total - pos));
            const chunk = raw[pos .. pos + chunk_len];
            pos += chunk_len;

            var start: usize = 0;
            for (chunk, 0..) |b, i| {
                if (b == '\n') {
                    if (try acc.finishLine(chunk[start..i])) |frame| {
                        if (frame == .line) {
                            try std.testing.expect(frame.line.len <= limit);
                            gpa.free(frame.line);
                        }
                    }
                    start = i + 1;
                }
            }
            if (start < chunk.len) {
                try acc.pushChunk(chunk[start..]);
            }
        }
        if (try acc.finishEof()) |frame| {
            if (frame == .line) {
                try std.testing.expect(frame.line.len <= limit);
                gpa.free(frame.line);
            }
        }
    }
}

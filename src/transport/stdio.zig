const std = @import("std");
const builtin = @import("builtin");
const jsonrpc = @import("../jsonrpc.zig");
const router_mod = @import("../router.zig");
const server_mod = @import("../server.zig");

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
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    reader_exited: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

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
    /// Strict `stdout` purity: only JSON-RPC frames are ever emitted here.
    pub fn writeFrame(self: *StdioTransport, raw_json: []const u8) !void {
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
        defer {
            self.reader_exited.store(true, .release);
            self.queue.close(self.io);
        }

        var read_buf: [4096]u8 = undefined;
        var reader = self.in_file.readerStreaming(self.io, &read_buf);

        var accum = LineAccumulator.init(self.gpa, self.max_line_bytes);
        defer accum.deinit();

        while (!self.stopping.load(.acquire)) {
            if (comptime builtin.os.tag != .windows) {
                if (reader.interface.bufferedLen() == 0) {
                    var fds = [_]std.posix.pollfd{.{
                        .fd = self.in_file.handle,
                        .events = std.posix.POLL.IN,
                        .revents = 0,
                    }};
                    const ready = std.posix.poll(&fds, 50) catch return;
                    if (ready == 0) continue;
                }
            }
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

    const WorkerSlot = struct {
        thread: std.Thread,
        done: *std.atomic.Value(bool),
    };

    const WorkerArgs = struct {
        transport: *StdioTransport,
        server: *server_mod.Server,
        raw_line: []u8,
        done: *std.atomic.Value(bool),
    };

    fn workerMain(args: WorkerArgs) void {
        defer args.done.store(true, .release);
        defer args.transport.gpa.free(args.raw_line);
        const maybe_resp = args.server.handleMessage(args.raw_line, .{
            .principal = args.transport.principal,
            .sink = args.transport.notificationSink(),
        }) catch return;
        if (maybe_resp) |resp| {
            defer args.transport.gpa.free(resp);
            args.transport.writeFrame(resp) catch {};
        }
    }

    fn reapFinishedWorkers(self: *StdioTransport, workers: *std.ArrayList(WorkerSlot)) void {
        var i: usize = 0;
        while (i < workers.items.len) {
            if (workers.items[i].done.load(.acquire)) {
                const slot = workers.swapRemove(i);
                slot.thread.join();
                self.gpa.destroy(slot.done);
                _ = self.reaped_workers.fetchAdd(1, .monotonic);
            } else {
                i += 1;
            }
        }
    }

    fn shouldRunAsync(self: *const StdioTransport, raw_line: []const u8) bool {
        return jsonrpc.isRequestMethod(self.gpa, raw_line, "tools/call");
    }

    fn cancelReaderIo(self: *StdioTransport) void {
        if (comptime builtin.os.tag == .windows) {
            const win = struct {
                extern "kernel32" fn CancelIoEx(
                    hFile: std.os.windows.HANDLE,
                    lpOverlapped: ?*anyopaque,
                ) callconv(.winapi) std.os.windows.BOOL;
            };
            var spin: usize = 0;
            while (!self.reader_exited.load(.acquire) and spin < 200) : (spin += 1) {
                _ = win.CancelIoEx(self.in_file.handle, null);
                self.io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
        }
    }

    /// Runs the blocking stdio server loop until EOF on `in_file` or write failure on `out_file`.
    pub fn serve(self: *StdioTransport, server: *server_mod.Server) !void {
        self.stopping.store(false, .release);
        self.reader_exited.store(false, .release);
        self.queue = .init(&self.queue_buf);

        const reader_thread = try std.Thread.spawn(.{}, readerThreadMain, .{self});
        var workers: std.ArrayList(WorkerSlot) = .empty;
        defer {
            self.stopping.store(true, .release);
            self.queue.close(self.io);
            self.cancelReaderIo();
            reader_thread.join();
            for (workers.items) |slot| {
                slot.thread.join();
                self.gpa.destroy(slot.done);
            }
            workers.deinit(self.gpa);
            // Free any unread lines in queue.
            while (self.queue.getOneUncancelable(self.io)) |frame| {
                switch (frame) {
                    .line => |s| self.gpa.free(s),
                    .too_long, .read_error => {},
                }
            } else |_| {}
        }

        while (true) {
            self.reapFinishedWorkers(&workers);
            const frame = self.queue.getOne(self.io) catch |err| switch (err) {
                error.Closed, error.Canceled => break,
            };
            self.reapFinishedWorkers(&workers);

            switch (frame) {
                .read_error => break,
                .too_long => {
                    const err_resp = try jsonrpc.formatErrorResponseAlloc(
                        self.gpa,
                        null,
                        jsonrpc.ErrorCode.PAYLOAD_TOO_LARGE,
                        "NDJSON frame exceeds maximum allowed line size",
                        null,
                    );
                    defer self.gpa.free(err_resp);
                    self.writeFrame(err_resp) catch break;
                },
                .line => |raw_line| {
                    if (self.shouldRunAsync(raw_line) and workers.items.len < self.max_concurrent_tool_calls) {
                        var spawned = false;
                        if (workers.ensureUnusedCapacity(self.gpa, 1)) |_| {
                            if (self.gpa.create(std.atomic.Value(bool))) |done| {
                                done.* = std.atomic.Value(bool).init(false);
                                if (std.Thread.spawn(.{}, workerMain, .{WorkerArgs{
                                    .transport = self,
                                    .server = server,
                                    .raw_line = raw_line,
                                    .done = done,
                                }})) |thread| {
                                    workers.appendAssumeCapacity(.{ .thread = thread, .done = done });
                                    spawned = true;
                                } else |_| {
                                    self.gpa.destroy(done);
                                }
                            } else |_| {}
                        } else |_| {}
                        if (!spawned) {
                            defer self.gpa.free(raw_line);
                            if (try server.handleMessage(raw_line, .{
                                .principal = self.principal,
                                .sink = self.notificationSink(),
                            })) |resp| {
                                defer self.gpa.free(resp);
                                self.writeFrame(resp) catch break;
                            }
                        }
                    } else {
                        defer self.gpa.free(raw_line);
                        if (try server.handleMessage(raw_line, .{
                            .principal = self.principal,
                            .sink = self.notificationSink(),
                        })) |resp| {
                            defer self.gpa.free(resp);
                            self.writeFrame(resp) catch break;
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

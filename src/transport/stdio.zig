const std = @import("std");
const jsonrpc = @import("../jsonrpc.zig");
const router_mod = @import("../router.zig");
const server_mod = @import("../server.zig");

pub const StdioConfig = struct {
    in_file: ?std.Io.File = null,
    out_file: ?std.Io.File = null,
    max_line_bytes: usize = 256 * 1024,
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
        defer self.queue.close(self.io);

        var read_buf: [4096]u8 = undefined;
        var reader = self.in_file.readerStreaming(self.io, &read_buf);

        var line_buf: std.ArrayList(u8) = .empty;
        defer line_buf.deinit(self.gpa);
        var discarding_oversize = false;

        while (true) {
            const avail = reader.interface.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => {
                    if (discarding_oversize) {
                        self.queue.putOneUncancelable(self.io, .too_long) catch {};
                    } else if (line_buf.items.len > 0) {
                        var trimmed = line_buf.items;
                        if (trimmed.len > 0 and trimmed[trimmed.len - 1] == '\r') {
                            trimmed = trimmed[0 .. trimmed.len - 1];
                        }
                        if (trimmed.len > 0) {
                            const owned = self.gpa.dupe(u8, trimmed) catch return;
                            self.queue.putOneUncancelable(self.io, .{ .line = owned }) catch {
                                self.gpa.free(owned);
                            };
                        }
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
                    const seg = avail[start..i];
                    if (!discarding_oversize) {
                        if (line_buf.items.len + seg.len > self.max_line_bytes) {
                            discarding_oversize = true;
                            line_buf.clearRetainingCapacity();
                        } else {
                            line_buf.appendSlice(self.gpa, seg) catch {
                                reader.interface.toss(n);
                                return;
                            };
                        }
                    }

                    if (discarding_oversize) {
                        self.queue.putOneUncancelable(self.io, .too_long) catch {
                            reader.interface.toss(n);
                            return;
                        };
                        discarding_oversize = false;
                        line_buf.clearRetainingCapacity();
                    } else {
                        var trimmed = line_buf.items;
                        if (trimmed.len > 0 and trimmed[trimmed.len - 1] == '\r') {
                            trimmed = trimmed[0 .. trimmed.len - 1];
                        }
                        if (trimmed.len > 0) {
                            const owned = self.gpa.dupe(u8, trimmed) catch {
                                reader.interface.toss(n);
                                return;
                            };
                            self.queue.putOneUncancelable(self.io, .{ .line = owned }) catch {
                                self.gpa.free(owned);
                                reader.interface.toss(n);
                                return;
                            };
                        }
                        line_buf.clearRetainingCapacity();
                    }
                    start = i + 1;
                }
            }

            if (start < n) {
                const tail = avail[start..n];
                if (!discarding_oversize) {
                    if (line_buf.items.len + tail.len > self.max_line_bytes) {
                        discarding_oversize = true;
                        line_buf.clearRetainingCapacity();
                    } else {
                        line_buf.appendSlice(self.gpa, tail) catch {
                            reader.interface.toss(n);
                            return;
                        };
                    }
                }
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

    fn shouldRunAsync(raw_line: []const u8) bool {
        return std.mem.indexOf(u8, raw_line, "\"tools/call\"") != null;
    }

    /// Runs the blocking stdio server loop until EOF on `in_file`.
    pub fn serve(self: *StdioTransport, server: *server_mod.Server) !void {
        self.queue = .init(&self.queue_buf);

        const reader_thread = try std.Thread.spawn(.{}, readerThreadMain, .{self});
        var workers: std.ArrayList(WorkerSlot) = .empty;
        defer {
            self.queue.close(self.io);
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
                    if (shouldRunAsync(raw_line)) {
                        const done = try self.gpa.create(std.atomic.Value(bool));
                        done.* = std.atomic.Value(bool).init(false);
                        const thread = std.Thread.spawn(.{}, workerMain, .{WorkerArgs{
                            .transport = self,
                            .server = server,
                            .raw_line = raw_line,
                            .done = done,
                        }}) catch {
                            self.gpa.destroy(done);
                            defer self.gpa.free(raw_line);
                            if (try server.handleMessage(raw_line, .{
                                .principal = self.principal,
                                .sink = self.notificationSink(),
                            })) |resp| {
                                defer self.gpa.free(resp);
                                self.writeFrame(resp) catch break;
                            }
                            continue;
                        };
                        try workers.append(self.gpa, .{ .thread = thread, .done = done });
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

const std = @import("std");
const jsonrpc = @import("../jsonrpc.zig");
const router_mod = @import("../router.zig");
const server_mod = @import("../server.zig");

/// Deterministic in-memory duplex transport backed by two `std.Io.Queue` channels.
/// Ideal for sub-second conformance, cancellation, and policy tests.
pub const MemoryTransport = struct {
    gpa: std.mem.Allocator,
    io: std.Io,

    c2s_buf: [64][]u8 = undefined,
    s2c_buf: [64][]u8 = undefined,
    c2s: std.Io.Queue([]u8) = undefined,
    s2c: std.Io.Queue([]u8) = undefined,

    closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    reaped_workers: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    pub fn init(gpa: std.mem.Allocator, io: std.Io) std.mem.Allocator.Error!*MemoryTransport {
        const self = try gpa.create(MemoryTransport);
        self.* = .{
            .gpa = gpa,
            .io = io,
        };
        self.c2s = .init(&self.c2s_buf);
        self.s2c = .init(&self.s2c_buf);
        return self;
    }

    pub fn deinit(self: *MemoryTransport) void {
        self.close();
        // Drain any remaining queued messages to avoid leaks.
        while (self.c2s.getOneUncancelable(self.io)) |msg| {
            self.gpa.free(msg);
        } else |_| {}
        while (self.s2c.getOneUncancelable(self.io)) |msg| {
            self.gpa.free(msg);
        } else |_| {}
        self.gpa.destroy(self);
    }

    pub fn close(self: *MemoryTransport) void {
        if (!self.closed.swap(true, .acq_rel)) {
            self.c2s.close(self.io);
            self.s2c.close(self.io);
        }
    }

    pub fn closeClientToServer(self: *MemoryTransport) void {
        self.c2s.close(self.io);
    }

    pub fn sendToServer(self: *MemoryTransport, raw_json: []const u8) !void {
        const copy = try self.gpa.dupe(u8, raw_json);
        errdefer self.gpa.free(copy);
        try self.c2s.putOne(self.io, copy);
    }

    pub fn recvFromClient(self: *MemoryTransport) ![]u8 {
        return try self.c2s.getOne(self.io);
    }

    pub fn sendToClient(self: *MemoryTransport, raw_json: []const u8) !void {
        const copy = try self.gpa.dupe(u8, raw_json);
        errdefer self.gpa.free(copy);
        try self.s2c.putOne(self.io, copy);
    }

    pub fn recvFromServer(self: *MemoryTransport) ![]u8 {
        return try self.s2c.getOne(self.io);
    }

    pub fn notificationSink(self: *MemoryTransport) router_mod.NotificationSink {
        return .{
            .ctx = self,
            .send_fn = sendSinkAdapter,
        };
    }

    fn sendSinkAdapter(ctx: *anyopaque, raw_json: []const u8) anyerror!void {
        const self: *MemoryTransport = @ptrCast(@alignCast(ctx));
        try self.sendToClient(raw_json);
    }

    const WorkerSlot = struct {
        thread: std.Thread,
        done: *std.atomic.Value(bool),
    };

    const WorkerArgs = struct {
        transport: *MemoryTransport,
        server: *server_mod.Server,
        raw_msg: []u8,
        principal: ?[]const u8,
        done: *std.atomic.Value(bool),
    };

    fn workerMain(args: WorkerArgs) void {
        defer args.done.store(true, .release);
        defer args.transport.gpa.free(args.raw_msg);
        const maybe_resp = args.server.handleMessage(args.raw_msg, .{
            .principal = args.principal,
            .sink = args.transport.notificationSink(),
        }) catch return;
        if (maybe_resp) |resp| {
            defer args.transport.gpa.free(resp);
            args.transport.sendToClient(resp) catch {};
        }
    }

    fn reapFinishedWorkers(self: *MemoryTransport, workers: *std.ArrayList(WorkerSlot)) void {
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

    fn shouldRunAsync(self: *const MemoryTransport, raw_msg: []const u8) bool {
        // Dispatch `tools/call` on a worker thread so `notifications/cancelled`
        // arriving on the transport thread takes effect immediately.
        return jsonrpc.isRequestMethod(self.gpa, raw_msg, "tools/call");
    }

    /// Runs the MCP server loop on this transport until `c2s` is closed.
    pub fn serve(self: *MemoryTransport, server: *server_mod.Server, principal: ?[]const u8) !void {
        var workers: std.ArrayList(WorkerSlot) = .empty;
        defer {
            for (workers.items) |slot| {
                slot.thread.join();
                self.gpa.destroy(slot.done);
            }
            workers.deinit(self.gpa);
        }

        while (true) {
            self.reapFinishedWorkers(&workers);
            const raw_msg = self.recvFromClient() catch |err| switch (err) {
                error.Closed, error.Canceled => break,
            };
            self.reapFinishedWorkers(&workers);

            if (self.shouldRunAsync(raw_msg)) {
                var spawned = false;
                if (workers.ensureUnusedCapacity(self.gpa, 1)) |_| {
                    if (self.gpa.create(std.atomic.Value(bool))) |done| {
                        done.* = std.atomic.Value(bool).init(false);
                        if (std.Thread.spawn(.{}, workerMain, .{WorkerArgs{
                            .transport = self,
                            .server = server,
                            .raw_msg = raw_msg,
                            .principal = principal,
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
                    defer self.gpa.free(raw_msg);
                    if (try server.handleMessage(raw_msg, .{
                        .principal = principal,
                        .sink = self.notificationSink(),
                    })) |resp| {
                        defer self.gpa.free(resp);
                        self.sendToClient(resp) catch {};
                    }
                }
            } else {
                defer self.gpa.free(raw_msg);
                if (try server.handleMessage(raw_msg, .{
                    .principal = principal,
                    .sink = self.notificationSink(),
                })) |resp| {
                    defer self.gpa.free(resp);
                    self.sendToClient(resp) catch {};
                }
            }
        }
    }
};

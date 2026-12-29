const std = @import("std");
const protocol = @import("../../protocol.zig");
const server_mod = @import("../../server.zig");

pub const SseEvent = struct {
    id: u64,
    data: []u8,
};

pub fn nowMs(io: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
}

pub const Session = struct {
    id: [64]u8,
    principal: []u8,
    protocol_version: []const u8 = protocol.PROTOCOL_VERSION,
    ref_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),
    lifecycle: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(server_mod.LifecycleState.uninitialized)),
    min_log_level: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(protocol.LogLevel.info)),
    last_active_ms: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    active_sse_streams: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    next_event_id: std.atomic.Value(u64) = std.atomic.Value(u64).init(1),
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    ring: []SseEvent = &.{},
    ring_head: usize = 0,
    ring_len: usize = 0,
    ring_capacity: usize,
    owned_server: ?*server_mod.Server = null,
    server_factory_userdata: ?*anyopaque = null,
    server_destroy_fn: ?*const fn (userdata: ?*anyopaque, server: *server_mod.Server) void = null,

    pub fn touch(self: *Session, io: std.Io) void {
        self.last_active_ms.store(nowMs(io), .release);
    }

    pub fn retain(self: *Session) void {
        _ = self.ref_count.fetchAdd(1, .acq_rel);
    }

    pub fn release(self: *Session, gpa: std.mem.Allocator) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            self.deinit(gpa);
        }
    }

    pub fn deinit(self: *Session, gpa: std.mem.Allocator) void {
        if (self.owned_server) |srv| {
            if (self.server_destroy_fn) |destroy| {
                destroy(self.server_factory_userdata, srv);
            }
        }
        gpa.free(self.principal);
        if (self.ring.len > 0) {
            var i: usize = 0;
            while (i < self.ring_len) : (i += 1) {
                const idx = (self.ring_head + i) % self.ring.len;
                gpa.free(self.ring[idx].data);
            }
            gpa.free(self.ring);
        }
        gpa.destroy(self);
    }

    /// Allocates a strictly monotonic session-wide SSE event ID shared across POST and GET streams.
    pub fn allocEventId(self: *Session) u64 {
        while (true) {
            const cur = self.next_event_id.load(.monotonic);
            const next = cur +| 1;
            if (self.next_event_id.cmpxchgWeak(cur, next, .monotonic, .monotonic) == null) {
                return cur;
            }
        }
    }

    pub fn tryAcquireSseStream(self: *Session, max_streams: usize) bool {
        if (max_streams == 0) {
            _ = self.active_sse_streams.fetchAdd(1, .acq_rel);
            return true;
        }
        while (true) {
            const cur = self.active_sse_streams.load(.acquire);
            if (cur >= max_streams) return false;
            if (self.active_sse_streams.cmpxchgWeak(cur, cur + 1, .acq_rel, .acquire) == null) {
                return true;
            }
        }
    }

    pub fn releaseSseStream(self: *Session) void {
        _ = self.active_sse_streams.fetchSub(1, .acq_rel);
    }

    /// Appends an event to the $O(1)$ circular ring buffer and wakes all waiting GET SSE streams.
    pub fn pushEvent(self: *Session, gpa: std.mem.Allocator, io: std.Io, raw_json: []const u8) std.mem.Allocator.Error!u64 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const eid = self.allocEventId();

        if (self.ring_capacity == 0) {
            self.cond.broadcast(io);
            return eid;
        }
        if (self.ring.len == 0) {
            self.ring = try gpa.alloc(SseEvent, self.ring_capacity);
        }
        const copy = try gpa.dupe(u8, raw_json);

        if (self.ring_len == self.ring.len) {
            gpa.free(self.ring[self.ring_head].data);
            self.ring[self.ring_head] = .{ .id = eid, .data = copy };
            self.ring_head = (self.ring_head + 1) % self.ring.len;
        } else {
            const idx = (self.ring_head + self.ring_len) % self.ring.len;
            self.ring[idx] = .{ .id = eid, .data = copy };
            self.ring_len += 1;
        }
        self.cond.broadcast(io);
        return eid;
    }

    /// Copies all buffered events with `ev.id > last_seen.*` into `out` (caller must hold `self.mutex`).
    pub fn collectEventsAfterLocked(
        self: *const Session,
        gpa: std.mem.Allocator,
        last_seen: *u64,
        out: *std.ArrayList(SseEvent),
    ) void {
        if (self.ring.len == 0) return;
        var i: usize = 0;
        while (i < self.ring_len) : (i += 1) {
            const ev = self.ring[(self.ring_head + i) % self.ring.len];
            if (ev.id > last_seen.*) {
                const copy = gpa.dupe(u8, ev.data) catch break;
                out.append(gpa, .{ .id = ev.id, .data = copy }) catch {
                    gpa.free(copy);
                    break;
                };
                last_seen.* = ev.id;
            }
        }
    }

    pub fn close(self: *Session, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closed.store(true, .release);
        self.cond.broadcast(io);
    }
};

pub fn generateSessionId(io: std.Io) ![64]u8 {
    var entropy: [32]u8 = undefined;
    try io.randomSecure(&entropy);
    return std.fmt.bytesToHex(entropy, .lower);
}

pub fn writeSseEvent(writer: anytype, id: u64, data: []const u8) !void {
    try writer.print("id: {d}\n", .{id});
    var start: usize = 0;
    var i: usize = 0;
    while (i < data.len) : (i += 1) {
        const b = data[i];
        if (b == '\n' or b == '\r') {
            try writer.print("data: {s}\n", .{data[start..i]});
            if (b == '\r' and i + 1 < data.len and data[i + 1] == '\n') {
                i += 1;
            }
            start = i + 1;
        }
    }
    try writer.print("data: {s}\n\n", .{data[start..]});
}

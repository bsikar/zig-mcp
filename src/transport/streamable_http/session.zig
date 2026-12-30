const std = @import("std");
const protocol = @import("../../protocol.zig");
const server_mod = @import("../../server.zig");

pub const SseEvent = struct {
    id: u64,
    data: []u8,
};

pub const PostSseEvent = struct {
    id: u64,
    stream_id: u64,
    data: []u8,
};

/// Live subscriber queue used when `sse_ring_capacity == 0` so active `GET /mcp` SSE streams
/// still receive real-time events without retaining replay history on idle sessions.
pub const LiveSubscriber = struct {
    events: std.ArrayList(SseEvent) = .empty,
    max_queued: usize = 64,

    pub fn deinit(self: *LiveSubscriber, gpa: std.mem.Allocator) void {
        for (self.events.items) |ev| gpa.free(ev.data);
        self.events.deinit(gpa);
    }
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
    next_post_stream_id: std.atomic.Value(u64) = std.atomic.Value(u64).init(1),
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    ring: []SseEvent = &.{},
    ring_head: usize = 0,
    ring_len: usize = 0,
    post_ring: []PostSseEvent = &.{},
    post_ring_head: usize = 0,
    post_ring_len: usize = 0,
    live_subscribers: std.ArrayList(*LiveSubscriber) = .empty,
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
        if (self.post_ring.len > 0) {
            var i: usize = 0;
            while (i < self.post_ring_len) : (i += 1) {
                const idx = (self.post_ring_head + i) % self.post_ring.len;
                gpa.free(self.post_ring[idx].data);
            }
            gpa.free(self.post_ring);
        }
        self.live_subscribers.deinit(gpa);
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

    pub fn allocPostStreamId(self: *Session) u64 {
        return self.next_post_stream_id.fetchAdd(1, .monotonic);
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

    pub fn registerLiveSubscriber(self: *Session, gpa: std.mem.Allocator, io: std.Io, sub: *LiveSubscriber) std.mem.Allocator.Error!void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.live_subscribers.append(gpa, sub);
    }

    pub fn unregisterLiveSubscriber(self: *Session, io: std.Io, sub: *LiveSubscriber) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.live_subscribers.items, 0..) |item, i| {
            if (item == sub) {
                _ = self.live_subscribers.swapRemove(i);
                return;
            }
        }
    }

    /// Records a POST SSE event into the session's bounded POST replay ring so a client that
    /// disconnects mid-POST can resume missed progress/response events via `GET /mcp` +
    /// `Last-Event-ID`, without delivering POST events onto unrelated live `GET /mcp` streams.
    /// Returns `null` when `ring_capacity == 0` (so unresumable streams omit `id:`).
    pub fn recordPostEvent(
        self: *Session,
        gpa: std.mem.Allocator,
        io: std.Io,
        stream_id: u64,
        raw_json: []const u8,
    ) std.mem.Allocator.Error!?u64 {
        if (self.ring_capacity == 0) return null;

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const eid = self.allocEventId();
        if (self.post_ring.len == 0) {
            self.post_ring = try gpa.alloc(PostSseEvent, self.ring_capacity);
        }
        const copy = try gpa.dupe(u8, raw_json);

        if (self.post_ring_len == self.post_ring.len) {
            gpa.free(self.post_ring[self.post_ring_head].data);
            self.post_ring[self.post_ring_head] = .{ .id = eid, .stream_id = stream_id, .data = copy };
            self.post_ring_head = (self.post_ring_head + 1) % self.post_ring.len;
        } else {
            const idx = (self.post_ring_head + self.post_ring_len) % self.post_ring.len;
            self.post_ring[idx] = .{ .id = eid, .stream_id = stream_id, .data = copy };
            self.post_ring_len += 1;
        }
        return eid;
    }

    /// If `last_event_id` matches a recorded POST SSE event, copies all subsequent events from
    /// that same POST stream into `out` and returns `true`. Caller must hold `self.mutex`.
    pub fn collectPostReplayLocked(
        self: *const Session,
        gpa: std.mem.Allocator,
        last_event_id: u64,
        out: *std.ArrayList(SseEvent),
    ) bool {
        if (last_event_id == 0 or self.post_ring.len == 0) return false;
        var matched_stream: ?u64 = null;
        var i: usize = 0;
        while (i < self.post_ring_len) : (i += 1) {
            const ev = self.post_ring[(self.post_ring_head + i) % self.post_ring.len];
            if (ev.id == last_event_id) {
                matched_stream = ev.stream_id;
                break;
            }
        }
        const target_stream = matched_stream orelse return false;

        var j: usize = 0;
        while (j < self.post_ring_len) : (j += 1) {
            const ev = self.post_ring[(self.post_ring_head + j) % self.post_ring.len];
            if (ev.stream_id == target_stream and ev.id > last_event_id) {
                const copy = gpa.dupe(u8, ev.data) catch break;
                out.append(gpa, .{ .id = ev.id, .data = copy }) catch {
                    gpa.free(copy);
                    break;
                };
            }
        }
        return true;
    }

    /// Appends an event to the $O(1)$ circular ring buffer and wakes all waiting GET SSE streams.
    /// When `ring_capacity == 0`, delivers directly to active live subscribers without retaining history.
    pub fn pushEvent(self: *Session, gpa: std.mem.Allocator, io: std.Io, raw_json: []const u8) std.mem.Allocator.Error!u64 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const eid = self.allocEventId();

        if (self.ring_capacity == 0) {
            for (self.live_subscribers.items) |sub| {
                if (sub.events.items.len >= sub.max_queued) continue;
                const copy = gpa.dupe(u8, raw_json) catch continue;
                sub.events.append(gpa, .{ .id = 0, .data = copy }) catch {
                    gpa.free(copy);
                };
            }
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

pub fn writeSseEventOptionalId(writer: anytype, id: ?u64, data: []const u8) !void {
    if (id) |eid| {
        try writer.print("id: {d}\n", .{eid});
    }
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

pub fn writeSsePrimingEvent(writer: anytype, id: u64) !void {
    try writer.print("id: {d}\ndata: \n\n", .{id});
}

pub fn writeSseEvent(writer: anytype, id: u64, data: []const u8) !void {
    try writeSseEventOptionalId(writer, id, data);
}

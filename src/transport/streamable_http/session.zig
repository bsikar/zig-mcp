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
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    next_event_id: u64 = 1,
    events: std.ArrayList(SseEvent) = .empty,
    ring_capacity: usize,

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
        gpa.free(self.principal);
        for (self.events.items) |ev| gpa.free(ev.data);
        self.events.deinit(gpa);
        gpa.destroy(self);
    }

    pub fn pushEvent(self: *Session, gpa: std.mem.Allocator, io: std.Io, raw_json: []const u8) std.mem.Allocator.Error!u64 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const eid = self.next_event_id;
        self.next_event_id +|= 1;

        if (self.ring_capacity == 0) {
            self.cond.broadcast(io);
            return eid;
        }
        const copy = try gpa.dupe(u8, raw_json);
        errdefer gpa.free(copy);

        if (self.events.items.len >= self.ring_capacity) {
            const oldest = self.events.orderedRemove(0);
            gpa.free(oldest.data);
        }
        try self.events.append(gpa, .{ .id = eid, .data = copy });
        self.cond.broadcast(io);
        return eid;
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

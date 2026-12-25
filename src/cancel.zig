const std = @import("std");
const jsonrpc = @import("jsonrpc.zig");

/// Shared atomic cancellation state for a single in-flight request.
pub const CancelState = struct {
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    mutex: std.Io.Mutex = .init,
    reason_buf: [256]u8 = undefined,
    reason_len: usize = 0,
    has_reason: bool = false,

    pub fn cancel(self: *CancelState, io: std.Io, reason_opt: ?[]const u8) void {
        if (reason_opt) |r| {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            const n = @min(r.len, self.reason_buf.len);
            @memcpy(self.reason_buf[0..n], r[0..n]);
            self.reason_len = n;
            self.has_reason = true;
        }
        self.cancelled.store(true, .release);
    }

    pub fn isCancelled(self: *const CancelState) bool {
        return self.cancelled.load(.acquire);
    }

    pub fn copyReason(self: *CancelState, io: std.Io, out: []u8) ?[]const u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.has_reason) return null;
        const n = @min(self.reason_len, out.len);
        @memcpy(out[0..n], self.reason_buf[0..n]);
        return out[0..n];
    }
};

/// Lightweight cooperative cancellation token handed to request handlers.
pub const CancelToken = struct {
    state: ?*CancelState = null,
    io: ?std.Io = null,

    pub const none: CancelToken = .{ .state = null, .io = null };

    pub fn isCancelled(self: CancelToken) bool {
        const s = self.state orelse return false;
        return s.isCancelled();
    }

    pub fn throwIfCancelled(self: CancelToken) error{Cancelled}!void {
        if (self.isCancelled()) return error.Cancelled;
    }

    pub fn copyReason(self: CancelToken, out: []u8) ?[]const u8 {
        const s = self.state orelse return null;
        const io = self.io orelse return null;
        return s.copyReason(io, out);
    }
};

fn sessionEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |sa| {
        if (b) |sb| return std.mem.eql(u8, sa, sb);
        return false;
    }
    return b == null;
}

/// Thread-safe registry tracking active in-flight requests scoped by `(session_id, request_id)`.
pub const CancelRegistry = struct {
    const Entry = struct {
        session_id: ?[]u8,
        id: jsonrpc.Id,
        owned_str: ?[]u8,
        state: *CancelState,
    };

    gpa: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    entries: std.ArrayList(Entry) = .empty,

    pub fn init(gpa: std.mem.Allocator) CancelRegistry {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *CancelRegistry) void {
        for (self.entries.items) |entry| {
            if (entry.session_id) |sid| self.gpa.free(sid);
            if (entry.owned_str) |s| self.gpa.free(s);
            self.gpa.destroy(entry.state);
        }
        self.entries.deinit(self.gpa);
    }

    pub fn register(
        self: *CancelRegistry,
        io: std.Io,
        session_id: ?[]const u8,
        id: jsonrpc.Id,
    ) std.mem.Allocator.Error!CancelToken {
        const state = try self.gpa.create(CancelState);
        errdefer self.gpa.destroy(state);
        state.* = .{};

        const owned_sid: ?[]u8 = if (session_id) |sid| try self.gpa.dupe(u8, sid) else null;
        errdefer if (owned_sid) |sid| self.gpa.free(sid);

        const owned_str: ?[]u8 = switch (id) {
            .str => |s| try self.gpa.dupe(u8, s),
            .int => null,
        };
        errdefer if (owned_str) |s| self.gpa.free(s);

        const stored_id: jsonrpc.Id = if (owned_str) |s| .{ .str = s } else id;

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.entries.append(self.gpa, .{
            .session_id = owned_sid,
            .id = stored_id,
            .owned_str = owned_str,
            .state = state,
        });
        return .{ .state = state, .io = io };
    }

    pub fn cancel(
        self: *CancelRegistry,
        io: std.Io,
        session_id: ?[]const u8,
        id: jsonrpc.Id,
        reason: ?[]const u8,
    ) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var matched = false;
        for (self.entries.items) |entry| {
            if (sessionEql(entry.session_id, session_id) and entry.id.eql(id)) {
                entry.state.cancel(io, reason);
                matched = true;
            }
        }
        return matched;
    }

    pub fn cancelSession(self: *CancelRegistry, io: std.Io, session_id: ?[]const u8, reason: ?[]const u8) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.entries.items) |entry| {
            if (sessionEql(entry.session_id, session_id)) {
                entry.state.cancel(io, reason);
            }
        }
    }

    pub fn cancelAll(self: *CancelRegistry, io: std.Io, reason: ?[]const u8) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.entries.items) |entry| {
            entry.state.cancel(io, reason);
        }
    }

    /// Unregisters the exact entry owned by `token`, preventing duplicate concurrent
    /// request IDs from freeing another in-flight request's `CancelState`.
    pub fn unregisterToken(self: *CancelRegistry, io: std.Io, token: CancelToken) void {
        const target_state = token.state orelse return;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var i: usize = 0;
        while (i < self.entries.items.len) : (i += 1) {
            if (self.entries.items[i].state == target_state) {
                const entry = self.entries.swapRemove(i);
                if (entry.session_id) |sid| self.gpa.free(sid);
                if (entry.owned_str) |s| self.gpa.free(s);
                self.gpa.destroy(entry.state);
                return;
            }
        }
    }

    pub fn unregister(self: *CancelRegistry, io: std.Io, session_id: ?[]const u8, id: jsonrpc.Id) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var i: usize = 0;
        while (i < self.entries.items.len) : (i += 1) {
            const e = self.entries.items[i];
            if (sessionEql(e.session_id, session_id) and e.id.eql(id)) {
                const entry = self.entries.swapRemove(i);
                if (entry.session_id) |sid| self.gpa.free(sid);
                if (entry.owned_str) |s| self.gpa.free(s);
                self.gpa.destroy(entry.state);
                return;
            }
        }
    }
};

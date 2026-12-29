const std = @import("std");

/// Tracks spawned worker/connection OS threads paired with heap-allocated completion flags
/// so long-running transports can reclaim finished threads without leaking OS resources.
pub const ThreadReaper = struct {
    pub const Slot = struct {
        thread: std.Thread,
        done: *std.atomic.Value(bool),
    };

    gpa: std.mem.Allocator,
    reaped_counter: *std.atomic.Value(usize),
    slots: std.ArrayList(Slot) = .empty,

    pub fn init(gpa: std.mem.Allocator, reaped_counter: *std.atomic.Value(usize)) ThreadReaper {
        return .{
            .gpa = gpa,
            .reaped_counter = reaped_counter,
        };
    }

    pub fn activeCount(self: *const ThreadReaper) usize {
        return self.slots.items.len;
    }

    /// Joins and destroys all threads whose completion flag is set.
    pub fn reapFinished(self: *ThreadReaper) void {
        var i: usize = 0;
        while (i < self.slots.items.len) {
            if (self.slots.items[i].done.load(.acquire)) {
                const slot = self.slots.swapRemove(i);
                slot.thread.join();
                self.gpa.destroy(slot.done);
                _ = self.reaped_counter.fetchAdd(1, .monotonic);
            } else {
                i += 1;
            }
        }
    }

    /// Reserves a tracking slot and allocates an initialized completion flag.
    /// Call `commit` after `std.Thread.spawn` succeeds, or `abort` if spawning fails.
    pub fn prepare(self: *ThreadReaper) std.mem.Allocator.Error!*std.atomic.Value(bool) {
        try self.slots.ensureUnusedCapacity(self.gpa, 1);
        const done = try self.gpa.create(std.atomic.Value(bool));
        done.* = std.atomic.Value(bool).init(false);
        return done;
    }

    pub fn commit(self: *ThreadReaper, thread: std.Thread, done: *std.atomic.Value(bool)) void {
        self.slots.appendAssumeCapacity(.{ .thread = thread, .done = done });
    }

    pub fn abort(self: *ThreadReaper, done: *std.atomic.Value(bool)) void {
        self.gpa.destroy(done);
    }

    /// Joins all remaining threads and frees tracking memory.
    pub fn deinit(self: *ThreadReaper) void {
        for (self.slots.items) |slot| {
            slot.thread.join();
            self.gpa.destroy(slot.done);
        }
        self.slots.deinit(self.gpa);
    }
};

test "ThreadReaper reaps completed threads and cleans up remaining slots" {
    const gpa = std.testing.allocator;
    var reaped = std.atomic.Value(usize).init(0);
    var reaper = ThreadReaper.init(gpa, &reaped);
    defer reaper.deinit();

    const Worker = struct {
        fn run(done: *std.atomic.Value(bool)) void {
            done.store(true, .release);
        }
    };

    for (0..4) |_| {
        const done = try reaper.prepare();
        const t = std.Thread.spawn(.{}, Worker.run, .{done}) catch |err| {
            reaper.abort(done);
            return err;
        };
        reaper.commit(t, done);
    }

    var tries: usize = 0;
    while (reaper.activeCount() > 0 and tries < 1000) : (tries += 1) {
        reaper.reapFinished();
        if (reaper.activeCount() > 0) {
            std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
    }
    try std.testing.expectEqual(@as(usize, 0), reaper.activeCount());
    try std.testing.expectEqual(@as(usize, 4), reaped.load(.monotonic));
}

const std = @import("std");

pub const Cancellation = struct {
    generation: *const std.atomic.Value(u64),
    expected: u64,
    checks: *std.atomic.Value(u64),

    pub fn check(self: Cancellation) error{Cancelled}!void {
        _ = self.checks.fetchAdd(1, .monotonic);
        if (self.generation.load(.acquire) != self.expected) return error.Cancelled;
    }

    pub fn isCancelled(self: Cancellation) bool {
        return self.generation.load(.acquire) != self.expected;
    }
};

pub const Cancel = struct {
    generation: std.atomic.Value(u64) = .init(0),
    checks: std.atomic.Value(u64) = .init(0),

    pub fn cancel(self: *Cancel) void {
        _ = self.generation.fetchAdd(1, .acq_rel);
    }

    pub fn handle(self: *Cancel) Cancellation {
        return .{
            .generation = &self.generation,
            .expected = self.generation.load(.acquire),
            .checks = &self.checks,
        };
    }

    pub fn checkCount(self: *const Cancel) u64 {
        return self.checks.load(.acquire);
    }
};

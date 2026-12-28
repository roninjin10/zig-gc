//! A loop of escaping locals that are dropped at once: the garbage-collected heap must not grow.
// gc-test: needs=lowering,heap timeout=120

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const Point = struct { x: u64, y: u64, history: [14]u64 };

noinline fn point(x: u64, y: u64) *Point {
    var p: Point = .{ .x = x, .y = y, .history = @splat(x ^ y) };
    return &p;
}

const limit = 128 << 20;

pub fn main() void {
    const total = 10_000_000;
    var latest: [16]*Point = undefined;
    for (&latest, 0..) |*slot, i| slot.* = point(i, 1);
    var sum: u64 = 0;
    for (0..total) |i| {
        const p = point(i, 1);
        sum +%= p.x + p.y + p.history[13];
        latest[i % latest.len] = p;
        if (i % 65536 == 0) {
            const now = support.residentBytes();
            if (now > limit) support.fail("resident set grew to {d} MiB after {d} locals ({d} collections)", .{
                now >> 20, i, gc.stats().collections,
            });
        }
    }
    for (latest) |p| {
        support.check(p.x >= total - latest.len and p.history[0] == p.x ^ 1, "a recent local was overwritten");
    }
    var expected: u64 = 0;
    for (0..total) |i| expected +%= i + 1 + (i ^ 1);
    support.expectEqual(expected, sum, "sum over all locals");
    const stats = gc.stats();
    support.check(stats.total_allocated >= total * @sizeOf(Point), "the locals must live in the garbage-collected heap");
    support.check(stats.collections > 0, "no collection started by itself");
    support.pass("{d} MiB of locals, {d} collections", .{ stats.total_allocated >> 20, stats.collections });
}

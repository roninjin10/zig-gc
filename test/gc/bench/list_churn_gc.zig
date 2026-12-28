//! A queue of linked nodes, each the local of a loop iteration: nodes enter at one end and are dropped at
//! the other. Compiled with `-fgc`. The twin is list_churn_manual.zig.

const std = @import("std");
const harness = @import("harness.zig");

pub const std_options = harness.std_options;
pub const std_options_debug_threaded_io = harness.std_options_debug_threaded_io;
pub const std_options_debug_io = harness.std_options_debug_io;
pub const panic = harness.panic;

const Node = struct { value: u64, next: ?*Node = null, payload: [5]u64 = @splat(1) };

const live = 50_000;
const total = 10_000_000;

fn work() u64 {
    var first: ?*Node = null;
    var last: ?*Node = null;
    var sum: u64 = 0;
    for (0..total) |i| {
        var node: Node = .{ .value = i };
        if (last) |l| l.next = &node else first = &node;
        last = &node;
        if (i >= live) {
            const old = first.?;
            first = old.next;
            sum += old.value + old.payload[4];
        }
    }
    return sum;
}

pub fn main() void {
    const n = total - live;
    harness.measure(true, work, n * (n - 1) / 2 + n);
}

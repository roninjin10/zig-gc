//! Arrays that grow by copying to a bigger one. Old slices stay valid, as in Go: they still refer to
//! the old memory. Buffers start as locals.
// gc-test: needs=lowering

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const Stack = struct {
    items: []u64,
    len: usize = 0,

    fn init() Stack {
        var first: [4]u64 = @splat(0);
        return .{ .items = &first };
    }

    fn push(s: *Stack, value: u64) void {
        if (s.len == s.items.len) {
            const bigger = gc.alloc(u64, s.items.len * 2);
            @memcpy(bigger[0..s.len], s.items);
            s.items = bigger;
        }
        s.items[s.len] = value;
        s.len += 1;
    }
};

pub fn main() !void {
    var snapshots: [20][]const u64 = undefined;
    var taken: usize = 0;
    var stack: Stack = @call(.never_inline, Stack.init, .{});
    for (0..100_000) |i| {
        stack.push(i * 3);
        if (std.math.isPowerOfTwo(i + 1)) {
            snapshots[taken] = stack.items[0..stack.len];
            taken += 1;
        }
        if (i % 20_000 == 0) gc.collect();
    }
    support.disturb([64]u64, 2_000);
    for (stack.items[0..stack.len], 0..) |item, i| support.check(item == i * 3, "grown array: contents");
    support.expectEqual(17, taken, "number of snapshots");
    for (snapshots[0..taken], 0..) |snapshot, k| {
        support.check(snapshot.len == @as(usize, 1) << @intCast(k), "old slice: length");
        for (snapshot, 0..) |item, i| support.check(item == i * 3, "old slice: contents after the array has grown");
    }

    // The standard list with the heap as its allocator. Its old buffers are passed to `free` and may be
    // overwritten (in safe modes `Allocator.free` does that), so only the list itself is looked at.
    var list: std.ArrayList(u64) = .empty;
    for (0..50_000) |i| try list.append(gc.allocator, i);
    support.disturb([64]u64, 2_000);
    support.expectEqual(50_000, list.items.len, "ArrayList: length");
    for (list.items, 0..) |item, i| support.check(item == i, "ArrayList: contents");
    support.pass("grown arrays and their old slices are intact", .{});
}

//! Builds strings and a map from strings to lists of numbers, again and again, with an explicit allocator
//! that gets everything back. The twin is map_strings_gc.zig.

const std = @import("std");
const harness = @import("harness.zig");

pub const std_options = harness.std_options;
pub const std_options_debug_threaded_io = harness.std_options_debug_threaded_io;
pub const std_options_debug_io = harness.std_options_debug_io;
pub const panic = harness.panic;

const rounds = 40;
const keys = 20_000;
const Lists = std.StringHashMap(std.ArrayList(u32));

fn build(round: usize) error{OutOfMemory}!Lists {
    const gpa = std.heap.smp_allocator;
    var map: Lists = .empty;
    for (0..3 * keys) |i| {
        const key = try gpa.print("round {d} key {d}", .{ round, i % keys });
        const entry = try map.getOrPut(gpa, key);
        if (entry.found_existing) gpa.free(key) else entry.value_ptr.* = .empty;
        try entry.value_ptr.append(gpa, @intCast(i));
    }
    return map;
}

fn work() u64 {
    var sum: u64 = 0;
    for (0..rounds) |round| {
        const gpa = std.heap.smp_allocator;
        var map = build(round) catch @panic("out of memory");
        var it = map.iterator();
        while (it.next()) |entry| {
            for (entry.value_ptr.items) |value| sum += value;
            sum += entry.key_ptr.len;
            entry.value_ptr.deinit(gpa);
            gpa.free(entry.key_ptr.*);
        }
        map.deinit(gpa);
    }
    return sum;
}

pub fn main() void {
    harness.measure(false, work, expected);
}

/// All numbers below 3 * keys, and the length of every key, in every round.
const expected = blk: {
    @setEvalBranchQuota(10_000);
    var total: u64 = rounds * (3 * keys * (3 * keys - 1) / 2);
    for (0..rounds) |round| total += keys * ("round  key ".len + digits(round));
    // 10 keys with one digit, 90 with two, 900 with three, 9000 with four, the others with five.
    total += rounds * (10 + 90 * 2 + 900 * 3 + 9_000 * 4 + (keys - 10_000) * 5);
    break :blk total;
};

fn digits(n: usize) usize {
    return if (n < 10) 1 else 1 + digits(n / 10);
}

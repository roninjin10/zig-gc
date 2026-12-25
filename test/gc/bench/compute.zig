//! No allocation at all: matrices, vectors and scalars in locals that do not escape. The same file is
//! compiled with and without `-fgc`; any difference in time, or any allocation, is a cost of the mode.

const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness.zig");

pub const std_options = harness.std_options;
pub const std_options_debug_threaded_io = harness.std_options_debug_threaded_io;
pub const std_options_debug_io = harness.std_options_debug_io;
pub const panic = harness.panic;

const gc_mode = @hasDecl(builtin, "gc") and builtin.gc;

const n = 24;
const Matrix = [n][n]u32;

fn multiply(a: Matrix, b: Matrix) Matrix {
    var result: Matrix = undefined;
    for (0..n) |y| {
        for (0..n) |x| {
            var sum: u32 = 0;
            for (0..n) |k| sum +%= a[y][k] *% b[k][x];
            result[y][x] = sum;
        }
    }
    return result;
}

fn collatz(limit: u32) u32 {
    var longest: u32 = 0;
    var start: u32 = 1;
    while (start < limit) : (start += 1) {
        var value: u64 = start;
        var steps: u32 = 0;
        while (value != 1) : (steps += 1) value = if (value % 2 == 0) value / 2 else 3 * value + 1;
        longest = @max(longest, steps);
    }
    return longest;
}

fn work() u64 {
    var power: Matrix = undefined;
    var step: Matrix = undefined;
    for (0..n) |y| {
        for (0..n) |x| {
            power[y][x] = @intFromBool(x == y);
            const mixed = @as(u32, @intCast(y * n + x + 1)) *% 0x9e3779b1;
            step[y][x] = mixed ^ (mixed >> 15);
        }
    }
    for (0..3_000) |_| power = multiply(power, step);
    var trace: u32 = 0;
    for (0..n) |i| trace +%= power[i][i];
    return trace + (@as(u64, collatz(1_000_000)) << 32);
}

pub fn main() void {
    // Trace of step^3000 modulo 2^32, and the longest Collatz sequence below a million; computed apart.
    harness.measure(gc_mode, work, 2349401473 + (524 << 32));
}

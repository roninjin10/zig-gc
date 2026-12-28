//! `std.gc.allocator` reports exhaustion as an error, and the program can go on afterwards: memory that
//! became unreachable is available again.
// gc-test: needs=heap

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const memory = 128 << 20;
const block_len = 64 << 10;

var held: [8 * memory / block_len]?[]u8 = @splat(null);

/// Fill the memory; returns the number of blocks that fit.
noinline fn exhaust() usize {
    for (&held, 0..) |*slot, i| {
        const block = gc.allocator.alloc(u8, block_len) catch return i;
        @memset(block, @truncate(i));
        slot.* = block;
    }
    support.fail("oom: the memory limit is not effective", .{});
}

pub fn main() !void {
    support.limitMemory(memory);
    const Error = std.mem.Allocator.Error;
    support.check(gc.allocator.alloc(u8, 1 << 46) == Error.OutOfMemory, "oom: an impossible size must be an error");

    var first: usize = 0;
    for (0..4) |round| {
        const fit = exhaust();
        if (round == 0) first = fit;
        support.check(gc.allocator.alloc(u8, memory / 2) == Error.OutOfMemory, "oom: exhausted heap must return an error");
        for (held[0..fit], 0..) |slot, i| {
            const block = slot.?;
            support.check(block[0] == @as(u8, @truncate(i)) and block[block_len - 1] == block[0], "oom: a live block was damaged");
        }
        if (fit < memory / block_len / 4 or fit < first / 2)
            support.fail("oom: round {d}: only {d} blocks fit, {d} at first: dropped memory is not reused", .{ round, fit, first });
        held = @splat(null);
        support.clobberStack();
    }
    support.pass("{d} blocks fit, again and again", .{first});
}

//! Pointers that the optimiser may keep only in registers across the call that collects. Interesting
//! mainly in optimised code.
// gc-test: needs=heap,roots

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const Cell = struct { value: u64, pad: [3]u64 };

noinline fn cell(value: u64) *Cell {
    const c = gc.create(Cell);
    c.* = .{ .value = value, .pad = @splat(value) };
    return c;
}

/// Nothing else happens in the frame that holds the values, so that the optimiser has no reason to
/// spill them: with optimisation some of them are then only in callee-saved registers. A collector that
/// neither saves these nor scans the frames in which something else saved them loses the objects.
noinline fn sumAcrossCollection(seed: u64) u64 {
    const a = cell(seed + 1);
    const b = cell(seed + 2);
    const c = cell(seed + 3);
    const d = cell(seed + 4);
    const e = cell(seed + 5);
    const f = cell(seed + 6);
    support.clobberStack();
    gc.collect();
    @call(.never_inline, support.overwriteFreed, .{ Cell, 256 });
    return a.value + b.value + c.value + d.value + e.value + f.value +
        a.pad[2] + b.pad[2] + c.pad[2] + d.pad[2] + e.pad[2] + f.pad[2];
}

noinline fn collectHere() void {
    support.collectAndReuse(Cell, 256, "registers");
}

/// The same with more live pointers than there are callee-saved registers, and a deeper stack.
noinline fn sum(seed: u64) u64 {
    const a = cell(seed + 1);
    const b = cell(seed + 2);
    const c = cell(seed + 3);
    const d = cell(seed + 4);
    const e = cell(seed + 5);
    const f = cell(seed + 6);
    const g = cell(seed + 7);
    const h = cell(seed + 8);
    collectHere();
    return a.value + b.value + c.value + d.value + e.value + f.value + g.value + h.value +
        a.pad[2] + b.pad[2] + c.pad[2] + d.pad[2] + e.pad[2] + f.pad[2] + g.pad[2] + h.pad[2];
}

/// The optimiser may keep a derived pointer only, past or inside the array.
noinline fn derived(len: usize) u64 {
    const items = gc.alloc(u64, len);
    for (items, 0..) |*item, i| item.* = i;
    var total: u64 = 0;
    for (items, 0..) |*item, i| {
        if (i % (len / 4) == 1) collectHere();
        total += item.*;
    }
    var i = items.len;
    while (i > 0) {
        i -= 1;
        if (i % (len / 4) == 1) collectHere();
        total += items[i];
    }
    return total;
}

pub fn main() void {
    for (0..20) |round| {
        const seed = round * 1000;
        const before = gc.stats().collections;
        support.expectEqual(2 * (6 * seed + 21), sumAcrossCollection(seed), "values held in callee-saved registers");
        support.check(gc.stats().collections > before, "std.gc.collect() did not run a collection");
        support.expectEqual(2 * (8 * seed + 36), sum(seed), "values held in registers");
    }
    support.expectEqual(1000 * 999, derived(1000), "array walked by a derived pointer");
    support.pass("pointers in registers keep their objects alive", .{});
}

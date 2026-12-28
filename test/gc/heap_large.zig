//! Large objects: interior pointers far into them, reuse after they die, mixed with small objects.
// gc-test: needs=heap,roots timeout=120

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const sizes = [_]usize{ 5_000, 40_000, 200_000, 1 << 20, 3 << 20, (16 << 20) + 123 };

var middles: [sizes.len]?*u64 = @splat(null);

fn wordAt(size: usize, index: usize) u64 {
    return size *% 0x9e3779b97f4a7c15 +% index;
}

noinline fn fill() void {
    for (sizes, &middles) |size, *middle| {
        const words = gc.alloc(u64, size / 8);
        for (words, 0..) |*word, i| word.* = wordAt(size, i);
        middle.* = &words[words.len * 3 / 4];
    }
}

noinline fn garbage() void {
    for (0..3) |_| {
        for (sizes) |size| @memset(gc.alloc(u8, size), support.poison);
    }
    support.overwriteFreed([64]u8, 1_000);
}

pub fn main() void {
    fill();
    for (0..5) |_| {
        support.collect("large objects");
        garbage();
    }
    support.collect("large objects, at the end");
    for (sizes, middles) |size, middle| {
        const len = size / 8;
        const words = (@as([*]u64, @ptrCast(middle.?)) - len * 3 / 4)[0..len];
        for (words, 0..) |word, i| {
            if (word != wordAt(size, i))
                support.fail("large object of {d} bytes: word {d} was overwritten although a pointer into it exists", .{ size, i });
        }
    }

    // Dead large objects must be given back or reused.
    middles = @splat(null);
    const block = 8 << 20;
    const before = gc.stats();
    var i: usize = 0;
    while (i < 100) : (i += 1) {
        @memset(gc.alloc(u8, block), @truncate(i));
        support.clobberStack();
        gc.collect();
        const resident = support.residentBytes();
        if (resident > 40 * block)
            support.fail("large objects: resident set grew to {d} MiB after {d} blocks of 8 MiB", .{ resident >> 20, i + 1 });
    }
    const after = gc.stats();
    support.check(after.freed_objects - before.freed_objects >= 90, "large objects: at least 90 of 100 dead blocks are reclaimed");
    if (after.live_bytes > before.live_bytes + 10 * block)
        support.fail("large objects: live_bytes is {d} MiB", .{after.live_bytes >> 20});
    support.pass("large objects survive by interior pointers and are reclaimed when dead", .{});
}

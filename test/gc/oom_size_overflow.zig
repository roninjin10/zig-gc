//! A length whose size in bytes overflows must panic, not wrap around to a small allocation.
// gc-test: needs=nothing expect=panic:garbage-collected_heap_is_out_of_memory

const std = @import("std");
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

pub fn main() void {
    var n: usize = std.math.maxInt(usize) / 8 + 2;
    std.mem.doNotOptimizeAway(&n);
    const items = std.gc.alloc(u64, n);
    support.fail("oom: an impossible slice of {d} items was allocated", .{items.len});
}

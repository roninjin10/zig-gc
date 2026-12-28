//! The same without a custom handler: the process must die by the normal panic, message included.
// gc-test: needs=nothing expect=panic:garbage-collected_heap_is_out_of_memory

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

const Block = struct { previous: ?*Block, words: [1023]u64 };

const memory = 128 << 20;

pub fn main() void {
    support.limitMemory(memory);
    var newest: ?*Block = null;
    var blocks: usize = 0;
    while (blocks * @sizeOf(Block) < 4 * memory) : (blocks += 1) {
        const block = gc.create(Block);
        block.* = .{ .previous = newest, .words = @splat(blocks) };
        newest = block;
    }
    support.fail("oom: {d} blocks of live data fit into {d} MiB", .{ blocks, memory >> 20 });
}

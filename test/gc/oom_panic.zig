//! When live data really fills the memory, an implicit allocation panics with the documented message,
//! and by then nothing that is live has been damaged.
// gc-test: needs=heap

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;

const Block = struct { id: u64, previous: ?*Block, words: [1022]u64 };

var newest: ?*Block = null;
var blocks: u64 = 0;
var in_panic = false;
// Not locals of the panic handler: those could be allocated in the heap that is full.
var it: ?*Block = null;
var seen: u64 = 0;

pub const panic = std.debug.FullPanic(onPanic);

fn onPanic(message: []const u8, _: ?usize) noreturn {
    if (in_panic) support.fail("oom: panic while handling the panic: {s}", .{message});
    in_panic = true;
    if (std.mem.find(u8, message, "out of memory") == null)
        support.fail("oom: unexpected panic: {s}", .{message});
    it = newest;
    while (it) |block| : (it = block.previous) {
        seen += 1;
        if (block.id != blocks - seen) support.fail("oom: live block {d} was damaged", .{blocks - seen});
        for (block.words) |word| if (word != block.id) support.fail("oom: contents of live block {d} were damaged", .{block.id});
    }
    if (seen != blocks) support.fail("oom: {d} of {d} live blocks are left", .{ seen, blocks });
    if (blocks * @sizeOf(Block) < memory / 4)
        support.fail("oom: only {d} KiB of {d} KiB could be used", .{ (blocks * @sizeOf(Block)) >> 10, memory >> 10 });
    support.pass("out of memory after {d} live blocks, all intact", .{blocks});
    std.process.exit(0);
}

const memory = 128 << 20;

pub fn main() void {
    support.limitMemory(memory);
    while (blocks * @sizeOf(Block) < 4 * memory) {
        const block = gc.create(Block);
        block.* = .{ .id = blocks, .previous = newest, .words = @splat(blocks) };
        newest = block;
        blocks += 1;
    }
    support.fail("oom: {d} MiB of live data fit into {d} MiB", .{ (blocks * @sizeOf(Block)) >> 20, memory >> 20 });
}

//! Allocates much more than it keeps, without ever calling `collect`: the collector has to start by
//! itself, and the resident set has to stay bounded.
// gc-test: needs=heap timeout=120

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const Message = struct { id: u64, text: []u8, previous: ?*Message };

const limit = 192 << 20;
var peak: usize = 0;

fn checkMemory(comptime phase: []const u8) void {
    const now = support.residentBytes();
    peak = @max(peak, now);
    if (now > limit) support.fail(
        phase ++ ": resident set grew to {d} MiB (limit {d} MiB) with a live set of a few MiB; {d} collections",
        .{ now >> 20, limit >> 20, gc.stats().collections },
    );
}

var window: [4096]?*Message = @splat(null);

noinline fn smallObjects(rounds: usize) void {
    var random: support.Random = .{ .state = 1 };
    for (0..rounds) |i| {
        const message = gc.create(Message);
        const len = 1 + random.below(300);
        // `previous` makes short chains, so that dead objects refer to each other.
        const previous = if (i % 8 == 0) null else window[(i + window.len - 1) % window.len];
        message.* = .{ .id = i, .text = gc.alloc(u8, len), .previous = previous };
        @memset(message.text, @truncate(i));
        window[i % window.len] = message;
        if (i % 4096 == 0) checkMemory("small objects");
    }
    for (window, 0..) |slot, i| {
        const message = slot orelse support.fail("the live window has a hole at {d}", .{i});
        support.check(message.id % window.len == i, "live message has the wrong id");
        for (message.text) |byte| support.check(byte == @as(u8, @truncate(message.id)), "live message was overwritten");
    }
}

noinline fn largeObjects(rounds: usize) void {
    var held: [4][]u8 = @splat(&.{});
    for (0..rounds) |i| {
        const block = gc.alloc(u8, (1 << 20) + i * 1000);
        // Touch every page, or the pages would not count.
        var at: usize = 0;
        while (at < block.len) : (at += 4096) block[at] = @truncate(i);
        held[i % held.len] = block;
        if (i % 16 == 0) checkMemory("large objects");
    }
    for (held, rounds - held.len..) |block, i| {
        support.check(held[i % held.len].len == (1 << 20) + i * 1000, "live block has the wrong size");
        _ = block;
        support.check(held[i % held.len][4096 * 200] == @as(u8, @truncate(i)), "live block was overwritten");
    }
}

pub fn main() void {
    const collections = gc.stats().collections;
    smallObjects(4_000_000);
    const between = gc.stats();
    support.check(between.collections > collections, "small objects: no collection started by itself");
    largeObjects(2_000);
    const end = gc.stats();
    support.check(end.collections > between.collections, "large objects: no collection started by itself");
    support.check(end.total_allocated > 2 << 30, "the test must allocate far more than the limit");
    support.pass("{d} MiB allocated, peak resident set {d} MiB, {d} collections", .{
        end.total_allocated >> 20, peak >> 20, end.collections - collections,
    });
}

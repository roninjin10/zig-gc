//! A program that neither uses `-fgc` nor `std.gc` contains nothing of the garbage collector.
// gc-test: needs=nothing flags=none expect=no-gc-symbols

const std = @import("std");

pub fn main() !void {
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(std.heap.page_allocator);
    for (0..100) |i| try list.append(std.heap.page_allocator, @intCast(i));
    if (list.items.len != 100) std.process.exit(1);
    std.debug.print("ok: {d} items\n", .{list.items.len});
}

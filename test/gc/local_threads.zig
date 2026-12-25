//! Escaping locals in several threads at once: each thread must get its own objects, unharmed.
// gc-test: needs=lowering timeout=120

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

const Tree = struct { left: ?*const Tree, right: ?*const Tree, label: u64 };

noinline fn build(depth: u32, label: u64) ?*const Tree {
    if (depth == 0) return null;
    const tree: Tree = .{
        .left = build(depth - 1, label),
        .right = build(depth - 1, label),
        .label = label,
    };
    return &tree;
}

noinline fn count(tree: ?*const Tree, label: u64) u64 {
    const t = tree orelse return 0;
    if (t.label != label) support.fail("threads: found label {d} in a tree of label {d}", .{ t.label, label });
    return 1 + count(t.left, label) + count(t.right, label);
}

fn work(label: u64) void {
    for (0..20) |i| {
        const tree = build(9, label * 100 + i);
        if (i % 4 == 0) gc.collect();
        support.expectEqual(511, count(tree, label * 100 + i), "threads: number of nodes");
    }
}

pub fn main() !void {
    const own = build(9, 12345);
    var threads: [4]std.Thread = undefined;
    for (&threads, 1..) |*thread, i| thread.* = try std.Thread.spawn(.{}, work, .{@as(u64, i)});
    work(77);
    for (threads) |thread| thread.join();
    support.disturb(Tree, 1_000);
    support.expectEqual(511, count(own, 12345), "threads: tree of the main thread");
    support.pass("locals of several threads are separate", .{});
}

//! A binary tree of locals, built by recursion. While the right half is being built, the left half is
//! only referenced from the stack or from a register, and collections run in the middle of it.
// gc-test: needs=lowering

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const Tree = struct {
    left: ?*const Tree,
    right: ?*const Tree,
    depth: u32,
    check: u32,
};

var made: u64 = 0;
var collect_every: u64 = 0;

noinline fn build(depth: u32) ?*const Tree {
    if (depth == 0) return null;
    const node: Tree = .{
        .left = build(depth - 1),
        .right = build(depth - 1),
        .depth = depth,
        .check = depth *% 0x9e3779b9,
    };
    made += 1;
    if (made % collect_every == 0) gc.collect();
    return &node;
}

noinline fn count(tree: ?*const Tree, depth: u32) u64 {
    const node = tree orelse {
        if (depth != 0) support.fail("a subtree of depth {d} is missing", .{depth});
        return 0;
    };
    if (node.depth != depth or node.check != depth *% 0x9e3779b9)
        support.fail("node of depth {d} was overwritten (depth {d}, check {x})", .{ depth, node.depth, node.check });
    return 1 + count(node.left, depth - 1) + count(node.right, depth - 1);
}

pub fn main() void {
    collect_every = 1;
    const small = build(6);
    support.expectEqual(63, count(small, 6), "small tree, collecting after every node");

    collect_every = 997;
    const large = build(15);
    support.disturb(Tree, 2_000);
    support.expectEqual((1 << 15) - 1, count(large, 15), "large tree");

    // Drop trees repeatedly while one stays alive.
    for (0..20) |_| _ = build(10);
    support.disturb(Tree, 2_000);
    support.expectEqual((1 << 15) - 1, count(large, 15), "large tree after garbage was made");
    support.expectEqual(63, count(small, 6), "small tree after garbage was made");
    support.pass("trees of locals are intact", .{});
}

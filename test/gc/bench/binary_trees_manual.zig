//! The classic binary trees benchmark with an explicit allocator: every node is allocated and freed one
//! by one. The twin is binary_trees_gc.zig.

const std = @import("std");
const harness = @import("harness.zig");

pub const std_options = harness.std_options;
pub const std_options_debug_threaded_io = harness.std_options_debug_threaded_io;
pub const std_options_debug_io = harness.std_options_debug_io;
pub const panic = harness.panic;

const Tree = struct { left: ?*const Tree = null, right: ?*const Tree = null };

fn build(gpa: std.mem.Allocator, depth: u32) *const Tree {
    const tree = gpa.create(Tree) catch @panic("out of memory");
    tree.* = if (depth == 0) .{} else .{ .left = build(gpa, depth - 1), .right = build(gpa, depth - 1) };
    return tree;
}

fn destroy(gpa: std.mem.Allocator, tree: *const Tree) void {
    if (tree.left) |left| {
        destroy(gpa, left);
        destroy(gpa, tree.right.?);
    }
    gpa.destroy(tree);
}

fn countAndDestroy(gpa: std.mem.Allocator, tree: *const Tree) u64 {
    defer destroy(gpa, tree);
    return count(tree);
}

fn count(tree: *const Tree) u64 {
    const left = tree.left orelse return 1;
    return 1 + count(left) + count(tree.right.?);
}

const max_depth = 17;

fn work() u64 {
    const gpa = std.heap.smp_allocator;
    var total = countAndDestroy(gpa, build(gpa, max_depth + 1));
    const long_lived = build(gpa, max_depth);
    var depth: u32 = 4;
    while (depth <= max_depth) : (depth += 4) {
        const iterations = @as(u32, 1) << @intCast(max_depth - depth + 4);
        for (0..iterations) |_| total += countAndDestroy(gpa, build(gpa, depth));
    }
    return total + countAndDestroy(gpa, long_lived);
}

pub fn main() void {
    harness.measure(false, work, expected);
}

/// (2^19 - 1) + (2^18 - 1) + the sum over depths 4, 8, 12, 16 of iterations * (2^(depth + 1) - 1).
const expected = blk: {
    var total: u64 = (1 << (max_depth + 2)) - 1 + (1 << (max_depth + 1)) - 1;
    var depth = 4;
    while (depth <= max_depth) : (depth += 4) total += (1 << (max_depth - depth + 4)) * ((1 << (depth + 1)) - 1);
    break :blk total;
};

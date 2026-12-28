//! Unreachable cycles are reclaimed, reachable ones are not (explicit API).
// gc-test: needs=heap

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const Node = struct { id: u64, edges: [3]?*Node, pad: [2]u64 };

/// `size` nodes, each pointing at three others: every node is on many cycles.
noinline fn cluster(id: u64, size: usize) *Node {
    const nodes = gc.alloc(*Node, size);
    for (nodes, 0..) |*slot, i| {
        slot.* = gc.create(Node);
        slot.*.* = .{ .id = id + i, .edges = @splat(null), .pad = @splat(id) };
    }
    for (nodes, 0..) |node, i| {
        node.edges = .{ nodes[(i + 1) % size], nodes[(i + size - 1) % size], nodes[(i * 7 + 3) % size] };
    }
    return nodes[0];
}

fn verify(first: *Node, id: u64, size: usize) void {
    var node = first;
    for (0..size) |i| {
        support.check(node.id == id + i and node.pad[1] == id, "node of a live cluster was overwritten");
        support.check(node.edges[1].?.edges[0].? == node, "back edge of a live cluster");
        node = node.edges[0].?;
    }
    support.check(node == first, "a live cluster is closed");
}

noinline fn makeGarbage(clusters: usize, size: usize) void {
    for (0..clusters) |i| std.mem.doNotOptimizeAway(cluster(i, size));
}

pub fn main() void {
    const kept = 64;
    var live: [kept]*Node = undefined;
    for (&live, 0..) |*slot, i| slot.* = cluster(i * 1000, 9);
    support.collect("before making garbage");
    const start = gc.stats();

    const Case = struct { clusters: usize, size: usize };
    for ([_]Case{
        .{ .clusters = 20_000, .size = 1 }, // each node points at itself
        .{ .clusters = 20_000, .size = 2 },
        .{ .clusters = 5_000, .size = 9 },
        .{ .clusters = 100, .size = 1000 },
    }) |case| {
        const before = gc.stats();
        makeGarbage(case.clusters, case.size);
        support.collect("after making garbage");
        const after = gc.stats();
        const made = case.clusters * (case.size + 1);
        const freed = after.freed_objects - before.freed_objects;
        if (freed < made / 10 * 9) support.fail(
            "unreachable cycles: {d} of {d} objects freed ({d} clusters of {d})",
            .{ freed, made, case.clusters, case.size },
        );
        if (after.live_objects > before.live_objects + made / 10) support.fail(
            "unreachable cycles: {d} objects still live, {d} before",
            .{ after.live_objects, before.live_objects },
        );
        support.overwriteFreed(Node, 2_000);
        for (live, 0..) |node, i| verify(node, i * 1000, 9);
    }
    const end = gc.stats();
    if (end.live_bytes > start.live_bytes + (4 << 20))
        support.fail("live_bytes grew from {d} to {d}", .{ start.live_bytes, end.live_bytes });
    support.pass("{d} objects in dead cycles reclaimed", .{end.freed_objects - start.freed_objects});
}

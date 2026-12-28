//! Cyclic graphs made of locals: reachable ones survive, unreachable ones are reclaimed.
// gc-test: needs=lowering,heap

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const Node = struct {
    id: u64,
    prev: *Node,
    next: *Node,
    pad: [4]u64 = @splat(0),
};

const ring_len = 4;

/// Four locals that point at each other.
noinline fn ring(id: u64) *Node {
    var a: Node = .{ .id = id, .prev = undefined, .next = undefined };
    var b: Node = .{ .id = id + 1, .prev = &a, .next = undefined };
    var c: Node = .{ .id = id + 2, .prev = &b, .next = undefined };
    var d: Node = .{ .id = id + 3, .prev = &c, .next = &a };
    a.prev = &d;
    a.next = &b;
    b.next = &c;
    c.next = &d;
    return &a;
}

noinline fn selfReference(id: u64) *Node {
    var node: Node = .{ .id = id, .prev = undefined, .next = undefined };
    node.prev = &node;
    node.next = &node;
    return &node;
}

fn verifyRing(first: *Node, id: u64, comptime name: []const u8) void {
    var node = first;
    for (0..ring_len) |i| {
        if (node.id != id + i) support.fail(name ++ ": node {d} of the ring has id {d}", .{ id + i, node.id });
        support.check(node.next.prev == node, name ++ ": next.prev must lead back");
        node = node.next;
    }
    support.check(node == first, name ++ ": the ring must be closed");
}

noinline fn makeGarbage(count: usize) void {
    for (0..count) |i| {
        std.mem.doNotOptimizeAway(ring(i * ring_len));
        std.mem.doNotOptimizeAway(selfReference(i));
    }
}

pub fn main() void {
    const kept = 500;
    var rings: [kept]*Node = undefined;
    for (&rings, 0..) |*slot, i| slot.* = @call(.never_inline, ring, .{i * 100});
    const self = @call(.never_inline, selfReference, .{77});
    support.collectAndReuse(Node, 2_000, "live rings");
    for (rings, 0..) |first, i| verifyRing(first, i * 100, "live ring");
    support.check(self.id == 77 and self.next == self and self.prev == self, "self-referencing local");

    const rounds = 5;
    const per_round = 10_000;
    const garbage = per_round * (ring_len + 1);
    support.collect("before making garbage");
    const before = gc.stats();
    for (0..rounds) |_| {
        makeGarbage(per_round);
        support.collect("after making garbage");
    }
    const after = gc.stats();
    const freed = after.freed_objects - before.freed_objects;
    if (freed < rounds * garbage / 10 * 9)
        support.fail("unreachable cycles are not reclaimed: {d} of at least {d} objects freed", .{ freed, rounds * garbage });
    if (after.live_objects > before.live_objects + garbage / 10)
        support.fail("unreachable cycles pile up: {d} live objects, {d} before", .{ after.live_objects, before.live_objects });
    for (rings, 0..) |first, i| verifyRing(first, i * 100, "live ring after garbage was made");
    support.pass("live cycles survive, {d} dead objects reclaimed", .{freed});
}

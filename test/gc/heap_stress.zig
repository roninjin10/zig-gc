//! Random graph surgery, checked against a model that holds only numbers. Any object that is freed too
//! early, overlaps another one, or loses an edge shows up as a difference from the model.
// gc-test: needs=heap,roots timeout=120

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const slots = 2_000;
const max_edges = 4;

const Node = struct {
    slot: u32,
    version: u32,
    edges: [max_edges]?*Node,
    payload: []u8,
};

/// The graph: reachable from `table` only.
var table: [slots]?*Node = @splat(null);

/// The model. `edges[s][e]` is the slot and version of the node the edge must lead to.
const Edge = struct { slot: u32, version: u32 };
var versions: [slots]u32 = @splat(0);
var edges: [slots][max_edges]?Edge = @splat(@splat(null));
var payload_len: [slots]u32 = @splat(0);

fn patternByte(slot: u32, version: u32) u8 {
    return @truncate((slot *% 167) +% version *% 13 +% 1);
}

noinline fn replace(random: *support.Random, slot: u32) void {
    const node = gc.create(Node);
    versions[slot] += 1;
    // Sizes from a few bytes to a few pages, mostly small.
    const len: u32 = @intCast(switch (random.below(100)) {
        0 => random.below(40_000),
        1...10 => random.below(3_000),
        else => random.below(120),
    });
    node.* = .{
        .slot = slot,
        .version = versions[slot],
        .edges = @splat(null),
        .payload = gc.alloc(u8, len),
    };
    @memset(node.payload, patternByte(slot, versions[slot]));
    payload_len[slot] = len;
    for (&node.edges, &edges[slot]) |*edge, *model| {
        const to = random.below(slots);
        const other = table[to];
        edge.* = other;
        model.* = if (other) |o| .{ .slot = o.slot, .version = o.version } else null;
    }
    table[slot] = node;
}

noinline fn redirect(random: *support.Random, slot: u32) void {
    const node = table[slot] orelse return;
    const e = random.below(max_edges);
    // Half of the time follow two edges, which may reach a node that is no longer in the table.
    var to = table[random.below(slots)];
    if (random.below(2) == 0) {
        if (to) |first| to = first.edges[random.below(max_edges)] orelse first;
    }
    node.edges[e] = to;
    edges[slot][e] = if (to) |o| .{ .slot = o.slot, .version = o.version } else null;
}

fn verifyNode(node: *const Node, depth: u32) void {
    if (node.slot >= slots) support.fail("stress: a node was overwritten (slot {d})", .{node.slot});
    const byte = patternByte(node.slot, node.version);
    for (node.payload) |b| {
        if (b != byte) support.fail("stress: the payload of slot {d} version {d} was overwritten", .{ node.slot, node.version });
    }
    if (depth == 0) return;
    for (node.edges) |edge| if (edge) |next| verifyNode(next, depth - 1);
}

fn verify() void {
    for (table, 0..) |entry, s| {
        const node = entry orelse continue;
        if (node.slot != s or node.version != versions[s] or node.payload.len != payload_len[s])
            support.fail("stress: slot {d} holds slot {d} version {d}, expected version {d}", .{ s, node.slot, node.version, versions[s] });
        for (node.edges, edges[s]) |edge, model| {
            if ((edge == null) != (model == null)) support.fail("stress: slot {d} lost an edge", .{s});
            const to = edge orelse continue;
            if (to.slot != model.?.slot or to.version != model.?.version)
                support.fail("stress: an edge of slot {d} leads to the wrong node", .{s});
        }
        verifyNode(node, 2);
    }
}

pub fn main() void {
    var random: support.Random = .{ .state = 20261225 };
    for (0..200_000) |step| {
        const slot: u32 = @intCast(random.below(slots));
        switch (random.below(10)) {
            0...6 => replace(&random, slot),
            7...8 => redirect(&random, slot),
            else => table[slot] = null,
        }
        if (step % 10_000 == 9_999) support.collect("stress");
        if (step % 20_000 == 19_999) verify();
        // A chain of old versions would grow without bound; cut it now and then.
        if (step % 50_000 == 49_999) {
            for (&table, &edges) |*entry, *model| {
                if (entry.*) |node| {
                    node.edges = @splat(null);
                    model.* = @splat(null);
                }
            }
        }
    }
    verify();
    support.collect("stress, at the end");
    verify();
    const stats = gc.stats();
    support.check(stats.freed_objects > stats.live_objects, "stress: most objects are dead by now");
    support.pass("{d} collections, {d} objects freed, {d} live", .{ stats.collections, stats.freed_objects, stats.live_objects });
}

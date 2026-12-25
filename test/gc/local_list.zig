//! Linked lists whose nodes are locals of a loop body: every iteration must make a distinct node.
// gc-test: needs=lowering

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const Node = struct { id: u64, check: u64, next: ?*Node };

const salt = 0x9e3779b97f4a7c15;

/// Newest first. Collects while the only reference to the list is a local.
noinline fn prepend(count: u64, collect_every: u64) ?*Node {
    var head: ?*Node = null;
    var i: u64 = 0;
    while (i < count) : (i += 1) {
        var node: Node = .{ .id = i, .check = i *% salt, .next = head };
        head = &node;
        if (i % collect_every == collect_every - 1) gc.collect();
    }
    return head;
}

/// Oldest first, through a pointer to the `next` field of the last node (an interior pointer).
noinline fn append(count: u64) ?*Node {
    var head: ?*Node = null;
    var tail = &head;
    for (0..@intCast(count)) |i| {
        var node: Node = .{ .id = i, .check = i *% salt, .next = null };
        tail.* = &node;
        tail = &node.next;
    }
    return head;
}

/// In place, by redirecting pointers only.
fn reverse(list: ?*Node) ?*Node {
    var result: ?*Node = null;
    var rest = list;
    while (rest) |node| {
        rest = node.next;
        node.next = result;
        result = node;
    }
    return result;
}

fn verify(list: ?*Node, count: u64, comptime descending: bool, comptime name: []const u8) void {
    var seen: u64 = 0;
    var it = list;
    while (it) |node| : (it = node.next) {
        if (seen == count) support.fail(name ++ ": the list is longer than {d} nodes (a cycle?)", .{count});
        const expected = if (descending) count - 1 - seen else seen;
        if (node.id != expected or node.check != expected *% salt)
            support.fail(name ++ ": node {d} has id {d}, expected {d}", .{ seen, node.id, expected });
        seen += 1;
    }
    support.expectEqual(count, seen, name ++ ": number of nodes");
}

pub fn main() void {
    const short = @call(.never_inline, prepend, .{ 5, 1 });
    support.clobberStack();
    verify(short, 5, true, "short list, collecting after every node");

    const first = @call(.never_inline, prepend, .{ 20_000, 1_000 });
    const second = @call(.never_inline, append, .{20_000});
    support.disturb(Node, 1_000);
    verify(first, 20_000, true, "list built by prepending");
    verify(second, 20_000, false, "list built by appending");

    const reversed = reverse(first);
    support.disturb(Node, 1_000);
    verify(reversed, 20_000, false, "reversed list");
    verify(short, 5, true, "short list at the end");
    support.pass("lists of loop locals are intact", .{});
}

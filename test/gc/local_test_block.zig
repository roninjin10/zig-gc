//! `zig test -fgc`: locals escape from test blocks and from the functions they call.
// gc-test: needs=lowering kind=test

const std = @import("std");
const builtin = @import("builtin");
const support = @import("support.zig");

const Node = struct { id: u64, next: ?*Node = null };

var kept: ?*Node = null;

noinline fn make(id: u64) *Node {
    var node: Node = .{ .id = id };
    return &node;
}

test "a returned local is independent of its frame" {
    const a = make(1);
    const b = make(2);
    support.disturb(Node, 100);
    try std.testing.expect(a != b);
    try std.testing.expectEqual(1, a.id);
    try std.testing.expectEqual(2, b.id);
}

test "a local of a test block outlives the test" {
    var node: Node = .{ .id = 3 };
    kept = &node;
}

test "a later test still sees it" {
    support.disturb(Node, 100);
    try std.testing.expectEqual(3, kept.?.id);
}

test "builtin.gc tells the mode of this module" {
    try std.testing.expect(builtin.gc);
}

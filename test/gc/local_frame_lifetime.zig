//! An escaped local lives at least until its function returns, even if the collector cannot see any
//! pointer to it. Everything here is valid in ordinary Zig: a function stores the address of a local
//! only in memory that is not scanned, and reads the local through it while the local is in scope. A
//! forced collection in between must change nothing.
//!
//! After its scope has ended, or in a later iteration, a local is only reachable the usual way, so
//! nothing here looks at one through such a pointer then.
// gc-test: needs=lowering,heap,roots

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const Node = struct {
    id: u64,
    next: ?*Node = null,
    pad: [6]u64,

    fn init(id: u64) Node {
        return .{ .id = id, .pad = @splat(~id) };
    }

    fn intact(node: *const Node, id: u64) bool {
        if (node.id != id) return false;
        for (node.pad) |word| if (word != ~id) return false;
        return true;
    }
};

/// Lives in pages that come directly from the operating system.
const Raw = struct {
    node: *Node,
    constant: *const Node,
    bytes: []u8,
    nodes: [8]*Node,
    word: usize,
};

/// Collect, then hand out all the memory that became free, filled with something else.
fn collectAndReuse(comptime T: type, count: usize) void {
    support.collectAndReuse(T, count, "frame lifetime");
}

/// Also wipes the dead stack below the caller, where a copy of a pointer could hide a mistake.
inline fn force(comptime T: type, count: usize) void {
    support.clobberStack();
    @call(.never_inline, collectAndReuse, .{ T, count });
}

inline fn forceNodes() void {
    force(Node, 300);
}

fn variable(raw: *Raw, id: u64) bool {
    var node: Node = .init(id);
    raw.node = &node;
    forceNodes();
    return raw.node.intact(id);
}

fn constant(raw: *Raw, id: u64) bool {
    const node: Node = .init(id);
    raw.constant = &node;
    forceNodes();
    return raw.constant.intact(id);
}

fn temporary(raw: *Raw, id: u64) bool {
    raw.constant = &.{ .id = id, .pad = @splat(~id) };
    forceNodes();
    return raw.constant.intact(id);
}

fn writtenThrough(raw: *Raw, id: u64) bool {
    var node: Node = .init(0);
    raw.node = &node;
    forceNodes();
    raw.node.* = .init(id);
    forceNodes();
    return raw.node.intact(id);
}

fn interiorSlice(raw: *Raw, id: u64) bool {
    var bytes: [64]u8 = undefined;
    @memset(&bytes, @truncate(id));
    raw.bytes = bytes[40..50];
    force([64]u8, 300);
    for (raw.bytes) |byte| if (byte != @as(u8, @truncate(id))) return false;
    return raw.bytes.len == 10;
}

fn largeArray(raw: *Raw, id: u64) bool {
    var bytes: [200_000]u8 = undefined;
    raw.bytes = bytes[150_000..];
    @memset(raw.bytes, @truncate(id));
    force([200_000]u8, 4);
    for (raw.bytes) |byte| if (byte != @as(u8, @truncate(id))) return false;
    return raw.bytes.len == 50_000;
}

/// More locals than there are registers in which one of the addresses could survive by accident.
fn several(raw: *Raw, id: u64) bool {
    var a: Node = .init(id);
    raw.nodes[0] = &a;
    var b: Node = .init(id + 1);
    raw.nodes[1] = &b;
    var c: Node = .init(id + 2);
    raw.nodes[2] = &c;
    var d: Node = .init(id + 3);
    raw.nodes[3] = &d;
    var e: Node = .init(id + 4);
    raw.nodes[4] = &e;
    var f: Node = .init(id + 5);
    raw.nodes[5] = &f;
    var g: Node = .init(id + 6);
    raw.nodes[6] = &g;
    var h: Node = .init(id + 7);
    raw.nodes[7] = &h;
    forceNodes();
    for (raw.nodes, 0..) |node, i| if (!node.intact(id + i)) return false;
    return true;
}

/// Only the head of the list is in raw memory.
fn chain(raw: *Raw, id: u64) bool {
    var last: Node = .init(id + 2);
    var middle: Node = .init(id + 1);
    middle.next = &last;
    var first: Node = .init(id);
    first.next = &middle;
    raw.node = &first;
    forceNodes();
    const second = raw.node.next.?;
    return raw.node.intact(id) and second.intact(id + 1) and second.next.?.intact(id + 2);
}

fn capturedPayload(raw: *Raw, id: u64) bool {
    var optional: ?Node = if (id == 0) null else .init(id);
    if (optional) |*node| raw.node = node else return true;
    forceNodes();
    return raw.node.intact(id);
}

fn capturedVariant(raw: *Raw, id: u64) bool {
    var value: union(enum) { number: u64, node: Node } = .{ .node = .init(id) };
    switch (value) {
        .number => return false,
        .node => |*node| raw.node = node,
    }
    forceNodes();
    return raw.node.intact(id);
}

/// The address exists only as another number. Undoing the operation is valid.
fn encodedAddress(raw: *Raw, id: u64) bool {
    var node: Node = .init(id);
    raw.word = ~@intFromPtr(&node);
    forceNodes();
    return @as(*Node, @ptrFromInt(~raw.word)).intact(id);
}

fn loop(raw: *Raw, id: u64) bool {
    for (0..5) |i| {
        var node: Node = .init(id + i);
        raw.node = &node;
        forceNodes();
        if (!raw.node.intact(id + i)) return false;
    }
    return true;
}

/// The local of the outer loop must survive everything that the inner one declares.
fn nestedLoops(raw: *Raw, id: u64) bool {
    var i: u64 = 0;
    while (i < 3) : (i += 1) {
        var outer: Node = .init(id + i);
        raw.nodes[0] = &outer;
        for (0..3) |j| {
            var inner: Node = .init(id + 10 * j);
            raw.nodes[1] = &inner;
            forceNodes();
            if (!raw.nodes[1].intact(id + 10 * j)) return false;
            if (!raw.nodes[0].intact(id + i)) return false;
        }
        if (!raw.nodes[0].intact(id + i)) return false;
    }
    return true;
}

/// In half of the iterations the inner declaration is not executed.
fn sometimesDeclared(raw: *Raw, id: u64) bool {
    var always: Node = .init(id);
    raw.nodes[0] = &always;
    for (0..4) |i| {
        if (i % 2 == id % 2) {
            var sometimes: Node = .init(id + i);
            raw.nodes[1] = &sometimes;
            forceNodes();
            if (!raw.nodes[1].intact(id + i)) return false;
        } else forceNodes();
    }
    return raw.nodes[0].intact(id);
}

inline fn inlined(slot: **Node, id: u64) bool {
    var node: Node = .init(id);
    slot.* = &node;
    forceNodes();
    return slot.*.intact(id);
}

fn inlineFunction(raw: *Raw, id: u64) bool {
    return inlined(&raw.nodes[0], id);
}

/// The local of the caller must survive two expansions of the inline function and their locals.
fn aroundInlineFunction(raw: *Raw, id: u64) bool {
    var node: Node = .init(id);
    raw.node = &node;
    if (!inlined(&raw.nodes[0], id + 1)) return false;
    if (!inlined(&raw.nodes[1], id + 2)) return false;
    return raw.node.intact(id);
}

fn inlineFunctionInLoop(raw: *Raw, id: u64) bool {
    var node: Node = .init(id);
    raw.node = &node;
    for (0..4) |i| if (!inlined(&raw.nodes[i], id + i)) return false;
    return raw.node.intact(id);
}

inline fn withInlined(raw: *Raw, id: u64) bool {
    var node: Node = .init(id);
    raw.nodes[2] = &node;
    return inlined(&raw.nodes[3], id + 1) and raw.nodes[2].intact(id);
}

fn nestedInlineFunctions(raw: *Raw, id: u64) bool {
    return withInlined(raw, id) and withInlined(raw, id + 5);
}

fn store(slot: **Node, node: *Node) void {
    slot.* = node;
}

/// Every active call has its own local.
fn recursive(slots: []*Node, id: u64) bool {
    if (slots.len == 0) {
        forceNodes();
        return true;
    }
    var node: Node = .init(id);
    @call(.never_inline, store, .{ &slots[0], &node });
    const deeper = @call(.never_inline, recursive, .{ slots[1..], id + 1 });
    return deeper and slots[0].intact(id);
}

fn recursion(raw: *Raw, id: u64) bool {
    return recursive(&raw.nodes, id);
}

/// `defer` runs before the function returns, so the local is still there.
fn deferred(raw: *Raw, id: u64) bool {
    var ok = false;
    withDefer(raw, id, &ok);
    return ok;
}

fn withDefer(raw: *Raw, id: u64, ok: *bool) void {
    var node: Node = .init(id);
    raw.node = &node;
    defer ok.* = raw.node.intact(id);
    forceNodes();
}

fn afterError(raw: *Raw, id: u64) bool {
    var ok = false;
    withErrdefer(raw, id, &ok) catch return ok;
    return false;
}

fn withErrdefer(raw: *Raw, id: u64, ok: *bool) error{Expected}!void {
    var node: Node = .init(id);
    raw.node = &node;
    errdefer ok.* = raw.node.intact(id);
    forceNodes();
    if (raw.node.id == id or id != 0) return error.Expected;
}

/// The example from the design: a list of pointers whose memory belongs to an ordinary allocator.
fn listOfPointers(gpa: std.mem.Allocator, id: u64) !bool {
    var list: std.ArrayList(*Node) = .empty;
    defer list.deinit(gpa);
    var a: Node = .init(id);
    try list.append(gpa, &a);
    var b: Node = .init(id + 1);
    try list.append(gpa, &b);
    for (0..3) |i| {
        var node: Node = .init(id + 2 + i);
        try list.append(gpa, &node);
        forceNodes();
        if (!list.pop().?.intact(id + 2 + i)) return false;
    }
    return list.items.len == 2 and list.items[0].intact(id) and list.items[1].intact(id + 1);
}

/// The guarantee ends with the function: it must not turn into a leak.
fn publish(slot: **Node, id: u64) void {
    var node: Node = .init(id);
    slot.* = &node;
}

fn exercise(raw: *Raw, comptime name: []const u8, comptime shape: anytype) void {
    for (0..10) |round| {
        if (!@call(.never_inline, shape, .{ raw, 1000 * round + 7 }))
            return support.note("{s}: the local was freed before its function returned", .{name});
    }
}

pub fn main(init: std.process.Init) !void {
    const raw = &support.isolatedPages(Raw, 1)[0];

    inline for (.{
        .{ "var", variable },
        .{ "const", constant },
        .{ "temporary", temporary },
        .{ "written through the pointer", writtenThrough },
        .{ "slice of an array", interiorSlice },
        .{ "eight locals", several },
        .{ "chain of locals", chain },
        .{ "captured optional payload", capturedPayload },
        .{ "captured union payload", capturedVariant },
        .{ "encoded address", encodedAddress },
        .{ "loop", loop },
        .{ "nested loops", nestedLoops },
        .{ "declaration that is not always executed", sometimesDeclared },
        .{ "inline function", inlineFunction },
        .{ "around inline functions", aroundInlineFunction },
        .{ "inline function in a loop", inlineFunctionInLoop },
        .{ "nested inline functions", nestedInlineFunctions },
        .{ "recursion", recursion },
        .{ "defer", deferred },
        .{ "errdefer", afterError },
    }) |case| exercise(raw, case[0], case[1]);

    for (0..10) |round| {
        if (!try @call(.never_inline, listOfPointers, .{ std.heap.page_allocator, 1000 * round }))
            support.note("list in page_allocator: a local was freed before its function returned", .{});
        if (!try @call(.never_inline, listOfPointers, .{ init.gpa, 1000 * round }))
            support.note("list in init.gpa: a local was freed before its function returned", .{});
    }

    const count = 4_000;
    support.collect("before the leak check");
    const before = gc.stats().freed_objects;
    for (0..count) |i| @call(.never_inline, publish, .{ &raw.node, i });
    support.collect("leak check");
    const freed = gc.stats().freed_objects - before;
    if (freed < count / 10 * 9)
        support.note("only {d} of {d} locals were reclaimed after their function had returned", .{ freed, count });

    // Last, because a large block may be unmapped when it is freed: reading it then crashes.
    support.print("next is a slice of a large array; a crash here means that the array was freed\n", .{});
    exercise(raw, "slice of a large array", largeArray);
    support.finish("locals live until their function returns");
}

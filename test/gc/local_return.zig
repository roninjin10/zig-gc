//! `return &local` in its common forms. The pointee must keep its value after the frame is gone, and
//! every call must make a new object.
// gc-test: needs=lowering

const std = @import("std");
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const Node = struct {
    id: u64,
    next: ?*const Node = null,
    pad: [5]u64 = @splat(0),
};

noinline fn varLocal(id: u64) *Node {
    var node: Node = .{ .id = id };
    return &node;
}

noinline fn constLocal(id: u64) *const Node {
    const node: Node = .{ .id = id };
    return &node;
}

noinline fn throughConst(id: u64) *Node {
    var node: Node = .{ .id = id };
    const pointer = &node;
    return pointer;
}

noinline fn throughVar(id: u64) *Node {
    var node: Node = .{ .id = id };
    var other: Node = .{ .id = id };
    var pointer = &node;
    if (id % 2 == 0) pointer = &other;
    return pointer;
}

noinline fn undefinedThenAssigned(id: u64) *Node {
    var node: Node = undefined;
    node.id = id;
    node.next = null;
    return &node;
}

noinline fn fromBlock(id: u64) *Node {
    return blk: {
        var node: Node = .{ .id = id };
        break :blk &node;
    };
}

noinline fn fromBranch(id: u64) *const Node {
    if (id % 2 == 0) {
        const even: Node = .{ .id = id };
        return &even;
    } else {
        var odd: Node = .{ .id = 0 };
        odd.id = id;
        return &odd;
    }
}

noinline fn fromSwitch(id: u64) *const Node {
    switch (id % 3) {
        0 => {
            const node: Node = .{ .id = id };
            return &node;
        },
        1 => {
            var node: Node = .{ .id = id - 1 };
            node.id += 1;
            return &node;
        },
        else => return varLocal(id),
    }
}

noinline fn fromLoop(id: u64) *Node {
    var i: u64 = 0;
    while (true) : (i += 1) {
        var node: Node = .{ .id = i };
        if (i == id) return &node;
    }
}

noinline fn parameter(node: Node) *const Node {
    return &node;
}
noinline fn viaParameter(id: u64) *const Node {
    return parameter(.{ .id = id });
}

noinline fn scalarParameter(id: u64) *const u64 {
    return &id;
}

noinline fn anonymousLiteral(id: u64) *const Node {
    return &.{ .id = id };
}

noinline fn typedLiteral(id: u64) *const Node {
    return &Node{ .id = id };
}

noinline fn makeNode(id: u64) Node {
    return .{ .id = id };
}
noinline fn callResult(id: u64) *const Node {
    return &makeNode(id);
}

noinline fn inferredType(id: u64) *const Node {
    const node = makeNode(id);
    return &node;
}

noinline fn inferredFromBranches(id: u64) *const Node {
    const node = if (id % 2 == 0) makeNode(id) else Node{ .id = id, .next = null };
    return &node;
}

noinline fn optional(id: u64) ?*Node {
    var node: Node = .{ .id = id };
    return &node;
}
noinline fn unwrapOptional(id: u64) *const Node {
    return optional(id).?;
}

noinline fn errorUnion(id: u64) error{TooBig}!*Node {
    if (id > 1 << 40) return error.TooBig;
    var node: Node = .{ .id = id };
    return &node;
}
noinline fn unwrapErrorUnion(id: u64) *const Node {
    return errorUnion(id) catch support.fail("errorUnion failed", .{});
}

const Holder = struct { before: u32, node: *Node, after: u32 };
noinline fn inStruct(id: u64) Holder {
    var node: Node = .{ .id = id };
    return .{ .before = 1, .node = &node, .after = 2 };
}
noinline fn unwrapStruct(id: u64) *const Node {
    const holder = inStruct(id);
    support.check(holder.before == 1 and holder.after == 2, "neighbours of a returned pointer");
    return holder.node;
}

const Choice = union(enum) { none, node: *const Node };
noinline fn inUnion(id: u64) Choice {
    const node: Node = .{ .id = id };
    return .{ .node = &node };
}
noinline fn unwrapUnion(id: u64) *const Node {
    return inUnion(id).node;
}

noinline fn chain(id: u64) *const Node {
    const last: Node = .{ .id = id + 1 };
    const first: Node = .{ .id = id, .next = &last };
    return &first;
}
noinline fn checkedChain(id: u64) *const Node {
    const first = chain(id);
    support.clobberStack();
    support.check(first.next.?.id == id + 1, "a local that is only referenced by another local");
    return first;
}

noinline fn field(id: u64) *u64 {
    var node: Node = .{ .id = id };
    return &node.id;
}

noinline fn element(id: u64) *u64 {
    var array: [8]u64 = @splat(0);
    array[@intCast(id % 8)] = id;
    return &array[@intCast(id % 8)];
}

fn Generic(comptime T: type) type {
    return struct {
        noinline fn box(value: T) *T {
            var copy = value;
            _ = &copy;
            return &copy;
        }
    };
}
noinline fn generic(id: u64) *u64 {
    return Generic(u64).box(id);
}

inline fn inlined(id: u64) *Node {
    var node: Node = .{ .id = id };
    return &node;
}
noinline fn callsInlined(id: u64) *Node {
    return inlined(id);
}

noinline fn cCallingConvention(id: u64) callconv(.c) *Node {
    var node: Node = .{ .id = id };
    return &node;
}
noinline fn viaCCallingConvention(id: u64) *Node {
    return cCallingConvention(id);
}

noinline fn recursive(id: u64) *const Node {
    return recursiveInner(id, 10);
}
noinline fn recursiveInner(id: u64, depth: u32) *const Node {
    var node: Node = .{ .id = id };
    if (depth == 0) return &node;
    const inner = recursiveInner(id, depth - 1);
    support.check(inner != &node, "recursive calls must have separate locals");
    support.check(node.id == id and inner.id == id, "recursive locals keep their value");
    node.next = inner;
    return if (depth % 2 == 0) &node else inner;
}

fn idOf(p: anytype) u64 {
    return if (@typeInfo(@TypeOf(p)).pointer.child == u64) p.* else p.id;
}

var pointer_to_function: *const fn (u64) *Node = &varLocal;
noinline fn indirect(id: u64) *Node {
    return pointer_to_function(id);
}

/// Whether every object still has the value it was made with.
fn verify(comptime name: []const u8, held: anytype, comptime when: []const u8) bool {
    for (held, 1000..) |p, id| {
        if (idOf(p) == id) continue;
        support.note("{s}: found {d} instead of {d} {s}", .{ name, idOf(p), id, when });
        return false;
    }
    return true;
}

fn exercise(comptime name: []const u8, comptime make: anytype) void {
    const count = 64;
    const Pointer = @typeInfo(@TypeOf(make)).@"fn".return_type.?;
    var held: [count]Pointer = undefined;
    for (&held, 1000..) |*slot, id| slot.* = @call(.never_inline, make, .{id});
    support.clobberStack();
    if (!verify(name, held, "after the function returned")) return;
    for (held, 0..) |p, i| {
        for (held[0..i]) |q| {
            if (p == q) return support.note("{s}: two calls returned the same object", .{name});
        }
    }
    support.disturb(Node, 4 * count);
    _ = verify(name, held, "after a collection");
}

pub fn main() void {
    exercise("return &var", varLocal);
    exercise("return &const", constLocal);
    exercise("through a const", throughConst);
    exercise("through a var", throughVar);
    exercise("undefined, then assigned", undefinedThenAssigned);
    exercise("break from a block", fromBlock);
    exercise("from an if", fromBranch);
    exercise("from a switch", fromSwitch);
    exercise("from a loop", fromLoop);
    exercise("&parameter", viaParameter);
    exercise("&scalar parameter", scalarParameter);
    exercise("&.{...}", anonymousLiteral);
    exercise("&T{...}", typedLiteral);
    exercise("&call()", callResult);
    exercise("inferred type", inferredType);
    exercise("inferred type, two branches", inferredFromBranches);
    exercise("optional pointer", unwrapOptional);
    exercise("error union", unwrapErrorUnion);
    exercise("pointer in a struct", unwrapStruct);
    exercise("pointer in a union", unwrapUnion);
    exercise("chain of locals", checkedChain);
    exercise("&local.field", field);
    exercise("&local[i]", element);
    exercise("generic function", generic);
    exercise("inline function", callsInlined);
    exercise("C calling convention", viaCCallingConvention);
    exercise("recursion", recursive);
    exercise("function pointer", indirect);
    support.finish("returned locals keep their value and identity");
}

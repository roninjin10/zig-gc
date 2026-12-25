//! Less obvious ways for the address of a local to outlive its frame. Escape analysis must treat every
//! one of them as escaping: leaving any of these locals on the stack is a miscompilation.
// gc-test: needs=lowering

const std = @import("std");
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const Item = struct { id: u64, link: ?*Item = null, tail: [4]u64 = @splat(0) };

const slots = 32;

/// Where the functions below put addresses. Deliberately typed in different ways.
var sink: ?*Item = null;
var sink_const: ?*const Item = null;
var sink_any: ?*anyopaque = null;
var sink_int: usize = 0;
var sink_slice: []Item = &.{};
var sink_atomic: std.atomic.Value(?*Item) = .init(null);
var sink_optional_struct: ?struct { a: u8, item: *Item } = null;
var sink_union: union(enum) { nothing, item: *Item, many: []Item } = .nothing;
var sink_error_union: error{Nope}!*Item = error.Nope;
var sink_array: [4]?*Item = @splat(null);

noinline fn viaGlobal(id: u64) *Item {
    var item: Item = .{ .id = id };
    sink = &item;
    return sink.?;
}

noinline fn viaConstGlobal(id: u64) *const Item {
    const item: Item = .{ .id = id };
    sink_const = &item;
    return sink_const.?;
}

noinline fn viaAnyopaque(id: u64) *Item {
    var item: Item = .{ .id = id };
    sink_any = &item;
    return @ptrCast(@alignCast(sink_any.?));
}

noinline fn viaInteger(id: u64) *Item {
    var item: Item = .{ .id = id };
    sink_int = @intFromPtr(&item);
    return @ptrFromInt(sink_int);
}

noinline fn viaSlice(id: u64) *Item {
    var items: [3]Item = @splat(.{ .id = 0 });
    items[1].id = id;
    sink_slice = items[1..];
    return &sink_slice[0];
}

noinline fn viaAtomic(id: u64) *Item {
    var item: Item = .{ .id = id };
    sink_atomic.store(&item, .seq_cst);
    return sink_atomic.load(.seq_cst).?;
}

noinline fn viaAtomicSwap(id: u64) *Item {
    var item: Item = .{ .id = id };
    _ = sink_atomic.swap(&item, .seq_cst);
    return sink_atomic.swap(null, .seq_cst).?;
}

noinline fn viaOptionalStruct(id: u64) *Item {
    var item: Item = .{ .id = id };
    sink_optional_struct = .{ .a = 1, .item = &item };
    return sink_optional_struct.?.item;
}

noinline fn viaUnionField(id: u64) *Item {
    var item: Item = .{ .id = id };
    sink_union = .{ .item = &item };
    return sink_union.item;
}

noinline fn viaUnionSlice(id: u64) *Item {
    var items: [2]Item = .{ .{ .id = id }, .{ .id = 0 } };
    sink_union = .{ .many = &items };
    return &sink_union.many[0];
}

noinline fn viaErrorUnion(id: u64) *Item {
    var item: Item = .{ .id = id };
    sink_error_union = &item;
    return sink_error_union catch support.fail("error union lost its payload", .{});
}

noinline fn viaArrayElement(id: u64) *Item {
    var item: Item = .{ .id = id };
    sink_array[@intCast(id % sink_array.len)] = &item;
    return sink_array[@intCast(id % sink_array.len)].?;
}

noinline fn viaCopiedStruct(id: u64) *Item {
    const Pair = struct { first: *Item, second: *Item };
    var item: Item = .{ .id = id };
    const source: Pair = .{ .first = &item, .second = &item };
    var target: Pair = undefined;
    @memcpy(std.mem.asBytes(&target), std.mem.asBytes(&source));
    return target.second;
}

noinline fn viaBytes(id: u64) *Item {
    var item: Item = .{ .id = id };
    var bytes = std.mem.toBytes(&item);
    std.mem.doNotOptimizeAway(&bytes);
    return std.mem.bytesToValue(*Item, &bytes);
}

noinline fn storeTo(target: *?*Item, value: *Item) void {
    target.* = value;
}
noinline fn viaCalleeStore(id: u64) *Item {
    var item: Item = .{ .id = id };
    storeTo(&sink, &item);
    return sink.?;
}

noinline fn viaOutParameter(out: *?*Item, id: u64) void {
    var item: Item = .{ .id = id };
    out.* = &item;
}
noinline fn outParameter(id: u64) *Item {
    var result: ?*Item = null;
    viaOutParameter(&result, id);
    return result.?;
}

noinline fn same(item: *Item) *Item {
    return item;
}
noinline fn viaIdentity(id: u64) *Item {
    var item: Item = .{ .id = id };
    return same(&item);
}

noinline fn viaIndirectCall(id: u64) *Item {
    var function: *const fn (*Item) *Item = &same;
    std.mem.doNotOptimizeAway(&function);
    var item: Item = .{ .id = id };
    return function(&item);
}

const Method = struct {
    item: Item,
    fn self(m: *Method) *Method {
        return m;
    }
    fn inner(m: *Method) *Item {
        return &m.item;
    }
};
noinline fn viaMethods(id: u64) *Item {
    var object: Method = .{ .item = .{ .id = id } };
    return object.self().inner();
}

noinline fn viaParentPointer(id: u64) *Item {
    var item: Item = .{ .id = id };
    const link = &item.link;
    return @alignCast(@fieldParentPtr("link", link));
}

noinline fn viaPointerArithmetic(id: u64) *Item {
    var items: [4]Item = @splat(.{ .id = 0 });
    items[2].id = id;
    var many: [*]Item = &items;
    many += 2;
    return &many[0];
}

noinline fn viaPayloadCapture(id: u64) *Item {
    var maybe: ?Item = null;
    if (id < 1 << 60) maybe = .{ .id = id };
    if (maybe) |*payload| return payload;
    support.fail("optional payload is missing", .{});
}

noinline fn viaSwitchCapture(id: u64) *Item {
    const Value = union(enum) { number: u64, item: Item };
    var value: Value = .{ .number = id };
    value = .{ .item = .{ .id = id } };
    switch (value) {
        .number => support.fail("wrong union tag", .{}),
        .item => |*item| return item,
    }
}

noinline fn viaForCapture(id: u64) *Item {
    var items: [4]Item = undefined;
    for (&items, 0..) |*item, i| item.* = .{ .id = id + 10 * i };
    for (&items) |*item| {
        if (item.id == id) return item;
    }
    support.fail("element is missing", .{});
}

noinline fn viaErrorCapture(id: u64) *Item {
    var result: error{Bad}!Item = error.Bad;
    if (id < 1 << 60) result = .{ .id = id };
    if (result) |*item| return item else |_| support.fail("unexpected error", .{});
}

noinline fn viaSelectedPointer(id: u64) *Item {
    var a: Item = .{ .id = id };
    var b: Item = .{ .id = id };
    const chosen = if (id % 2 == 0) &a else &b;
    return chosen;
}

/// Stands for the result when a function below notices an error itself.
var wrong: Item = .{ .id = 0 };

noinline fn viaPreviousIteration(id: u64) *Item {
    var previous: ?*Item = null;
    var i: u64 = 0;
    while (i <= id) : (i += 1) {
        var item: Item = .{ .id = i, .link = previous };
        // The local of the previous iteration is another object, and has kept its value.
        if (previous) |p| if (p == &item or p.id != i - 1) return &wrong;
        previous = &item;
    }
    return previous.?;
}

noinline fn viaDefer(id: u64) *Item {
    var item: Item = .{ .id = id };
    {
        defer sink = &item;
        item.id += 0;
    }
    return sink.?;
}

noinline fn failing(id: u64) error{Expected}!void {
    var item: Item = .{ .id = id };
    errdefer sink = &item;
    return error.Expected;
}
noinline fn viaErrdefer(id: u64) *Item {
    sink = null;
    failing(id) catch return sink orelse support.fail("errdefer did not run", .{});
    support.fail("the error got lost", .{});
}

noinline fn viaPointerToPointer(id: u64) *Item {
    var item: Item = .{ .id = id };
    var pointer: *Item = &item;
    const outer: **Item = &pointer;
    return outer.*;
}

noinline fn viaClosure(id: u64) *Item {
    const Closure = struct {
        captured: *Item,
        fn call(c: @This()) *Item {
            return c.captured;
        }
    };
    var item: Item = .{ .id = id };
    const closure: Closure = .{ .captured = &item };
    return closure.call();
}

noinline fn viaTuple(id: u64) *Item {
    var item: Item = .{ .id = id };
    const tuple = .{ @as(u32, 1), &item, @as(u8, 2) };
    return tuple[1];
}

noinline fn viaVector(id: u64) *Item {
    var item: Item = .{ .id = id };
    const vector: @Vector(2, usize) = .{ @intFromPtr(&item), 0 };
    return @ptrFromInt(vector[0]);
}

noinline fn viaCompareExchange(id: u64) *Item {
    var item: Item = .{ .id = id };
    sink_atomic.store(null, .seq_cst);
    support.check(sink_atomic.cmpxchgStrong(null, &item, .seq_cst, .seq_cst) == null, "cmpxchg");
    return sink_atomic.load(.seq_cst).?;
}

noinline fn viaInlineAssembly(id: u64) *Item {
    var item: Item = .{ .id = id };
    const address = asm volatile (
        \\movq %[in], %[out]
        : [out] "=r" (-> usize),
        : [in] "r" (@intFromPtr(&item)),
    );
    return @ptrFromInt(address);
}

noinline fn viaLabelledLoop(id: u64) *Item {
    const found = outer: for (0..4) |i| {
        var item: Item = .{ .id = id };
        for (0..4) |j| {
            if (i * j == 6) break :outer &item;
        }
    } else support.fail("loop did not break", .{});
    return found;
}

noinline fn viaSwitchLoop(id: u64) *Item {
    var kept: ?*Item = null;
    loop: switch (@as(u8, 0)) {
        0 => {
            var item: Item = .{ .id = id };
            kept = &item;
            continue :loop 1;
        },
        1 => {
            var other: Item = .{ .id = 0 };
            std.mem.doNotOptimizeAway(&other);
            continue :loop 2;
        },
        else => {},
    }
    return kept.?;
}

/// Whether every item still has the value it was made with.
fn verify(comptime name: []const u8, items: []const *const Item, comptime when: []const u8) bool {
    for (items, 1..) |item, id| {
        if (item.id == id) continue;
        support.note("escape " ++ name ++ ": found {d} instead of {d} " ++ when, .{ item.id, id });
        return false;
    }
    return true;
}

fn exercise(comptime name: []const u8, comptime make: anytype) void {
    var held: [slots]*const Item = undefined;
    for (&held, 1..) |*slot, id| slot.* = @call(.never_inline, make, .{id});
    support.clobberStack();
    if (!verify(name, &held, "after the frame was left")) return;
    for (held, 0..) |item, i| {
        for (held[0..i]) |other| {
            if (item == other) return support.note("escape " ++ name ++ ": two executions made the same object", .{});
        }
    }
    support.disturb(Item, 4 * slots);
    _ = verify(name, &held, "after a collection");
}

pub fn main() void {
    exercise("through a global", viaGlobal);
    exercise("through a const global", viaConstGlobal);
    exercise("through *anyopaque", viaAnyopaque);
    exercise("through @intFromPtr", viaInteger);
    exercise("through a global slice", viaSlice);
    exercise("through an atomic store", viaAtomic);
    exercise("through an atomic swap", viaAtomicSwap);
    exercise("through an optional struct", viaOptionalStruct);
    exercise("through a union field", viaUnionField);
    exercise("through a slice in a union", viaUnionSlice);
    exercise("through an error union", viaErrorUnion);
    exercise("through an array element", viaArrayElement);
    exercise("through @memcpy", viaCopiedStruct);
    exercise("through its bytes", viaBytes);
    exercise("through a store in a callee", viaCalleeStore);
    exercise("through an out parameter", outParameter);
    exercise("through a callee's result", viaIdentity);
    exercise("through an indirect call", viaIndirectCall);
    exercise("through methods", viaMethods);
    exercise("through @fieldParentPtr", viaParentPointer);
    exercise("through pointer arithmetic", viaPointerArithmetic);
    exercise("through an optional payload capture", viaPayloadCapture);
    exercise("through a switch capture", viaSwitchCapture);
    exercise("through a for capture", viaForCapture);
    exercise("through an error union capture", viaErrorCapture);
    exercise("through a selected pointer", viaSelectedPointer);
    exercise("through the previous iteration", viaPreviousIteration);
    exercise("through defer", viaDefer);
    exercise("through errdefer", viaErrdefer);
    exercise("through a pointer to a pointer", viaPointerToPointer);
    exercise("through a closure", viaClosure);
    exercise("through a tuple", viaTuple);
    exercise("through a vector", viaVector);
    exercise("through cmpxchg", viaCompareExchange);
    exercise("through inline assembly", viaInlineAssembly);
    exercise("through a labelled loop", viaLabelledLoop);
    exercise("through a switch loop", viaSwitchLoop);
    support.finish("all escaping locals survive");
}

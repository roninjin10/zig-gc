//! Objects are only scanned where their type can hold a pointer. A pointer that is missed is a use
//! after free, so this keeps targets alive through one field of every kind of type.
// gc-test: needs=heap,roots

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const count = 200;

const Target = struct { id: u64, pad: [5]u64 };

fn target(id: u64) *Target {
    const t = gc.create(Target);
    t.* = .{ .id = id, .pad = @splat(~id) };
    return t;
}

const ExternUnion = extern union { number: u64, target: *Target };
const BareUnion = union { number: u64, target: *Target };
const Tagged = union(enum) { number: u8, target: *Target, name: []const u8 };
const Extern = extern struct { a: u8, target: *Target, b: u8 };
const Deep = struct { a: [3]struct { b: u16, c: ?struct { d: u8, e: [2]?*Target } } };
const Interface = struct { context: *anyopaque, call: *const fn (*anyopaque) u64 };

fn idOfContext(context: *anyopaque) u64 {
    const t: *Target = @ptrCast(@alignCast(context));
    return t.id;
}

/// `T` is the type of the object, `put` stores the only reference, `take` reads it back.
fn Case(
    comptime name: []const u8,
    comptime T: type,
    comptime put: fn (*T, *Target) void,
    comptime take: fn (*const T) *const Target,
) type {
    return struct {
        var objects: [count]?*T = @splat(null);
        var slices: [count][]T = @splat(&.{});

        noinline fn fill() void {
            for (&objects, 0..) |*slot, i| {
                const object = gc.create(T);
                put(object, target(i));
                slot.* = object;
            }
            // The last element of a slice: strides matter, not only the first element.
            for (&slices, 0..) |*slot, i| {
                const items = gc.alloc(T, 1 + i % 7);
                for (items) |*item| put(item, target(i));
                slot.* = items;
            }
        }

        fn verify(t: *const Target, i: usize) void {
            if (t.id != i or t.pad[4] != ~@as(u64, i))
                support.fail("layout " ++ name ++ ": the target {d} was freed although the object refers to it", .{i});
        }

        fn run() void {
            fill();
            for (0..3) |_| {
                support.collect("layout " ++ name);
                support.overwriteFreed(Target, 8 * count);
                support.overwriteFreed(T, count);
            }
            for (objects, 0..) |object, i| verify(take(object.?), i);
            for (slices, 0..) |items, i| {
                for (items) |*item| verify(take(item), i);
            }
            objects = @splat(null);
            slices = @splat(&.{});
        }
    };
}

fn putPointer(o: **Target, t: *Target) void {
    o.* = t;
}
fn takePointer(o: *const *Target) *const Target {
    return o.*;
}
fn putOptional(o: *?*Target, t: *Target) void {
    o.* = t;
}
fn takeOptional(o: *const ?*Target) *const Target {
    return o.*.?;
}
fn putSlice(o: *[]Target, t: *Target) void {
    o.* = @as([*]Target, @ptrCast(t))[0..1];
}
fn takeSlice(o: *const []Target) *const Target {
    return &o.*[0];
}
fn putOptionalSlice(o: *?[]const Target, t: *Target) void {
    o.* = @as([*]Target, @ptrCast(t))[0..1];
}
fn takeOptionalSlice(o: *const ?[]const Target) *const Target {
    return &o.*.?[0];
}
fn putCPointer(o: *[*c]Target, t: *Target) void {
    o.* = t;
}
fn takeCPointer(o: *const [*c]Target) *const Target {
    return o.*;
}
fn putOpaque(o: **anyopaque, t: *Target) void {
    o.* = t;
}
fn takeOpaque(o: *const *anyopaque) *const Target {
    return @ptrCast(@alignCast(o.*));
}
fn putArray(o: *[3]?*Target, t: *Target) void {
    o.* = .{ null, null, t };
}
fn takeArray(o: *const [3]?*Target) *const Target {
    return o[2].?;
}
fn putTagged(o: *Tagged, t: *Target) void {
    o.* = .{ .target = t };
}
fn takeTagged(o: *const Tagged) *const Target {
    return o.target;
}
fn putExternUnion(o: *ExternUnion, t: *Target) void {
    o.* = .{ .target = t };
}
fn takeExternUnion(o: *const ExternUnion) *const Target {
    return o.target;
}
fn putBareUnion(o: *BareUnion, t: *Target) void {
    o.* = .{ .target = t };
}
fn takeBareUnion(o: *const BareUnion) *const Target {
    return o.target;
}
fn putErrorUnion(o: *(error{Bad}!*Target), t: *Target) void {
    o.* = t;
}
fn takeErrorUnion(o: *const (error{Bad}!*Target)) *const Target {
    return o.* catch support.fail("layout error union: payload lost", .{});
}
fn putExtern(o: *Extern, t: *Target) void {
    o.* = .{ .a = 1, .target = t, .b = 2 };
}
fn takeExtern(o: *const Extern) *const Target {
    return o.target;
}
fn putDeep(o: *Deep, t: *Target) void {
    o.* = .{ .a = @splat(.{ .b = 1, .c = null }) };
    o.a[2].c = .{ .d = 1, .e = .{ null, t } };
}
fn takeDeep(o: *const Deep) *const Target {
    return o.a[2].c.?.e[1].?;
}
fn putInterface(o: *Interface, t: *Target) void {
    o.* = .{ .context = t, .call = &idOfContext };
}
fn takeInterface(o: *const Interface) *const Target {
    support.check(o.call(o.context) < count, "layout interface: call through the context");
    return @ptrCast(@alignCast(o.context));
}
const Tuple = struct { u8, *Target, u32 };
fn putTuple(o: *Tuple, t: *Target) void {
    o.* = .{ 1, t, 2 };
}
fn takeTuple(o: *const Tuple) *const Target {
    return o[1];
}
const Volatile = struct { a: u32, target: *volatile Target };
fn putVolatile(o: *Volatile, t: *Target) void {
    o.* = .{ .a = 1, .target = t };
}
fn takeVolatile(o: *const Volatile) *const Target {
    return @volatileCast(o.target);
}
const Atomic = std.atomic.Value(?*Target);
fn putAtomic(o: *Atomic, t: *Target) void {
    o.store(t, .release);
}
fn takeAtomic(o: *const Atomic) *const Target {
    return o.load(.acquire).?;
}
const Vector = @Vector(4, ?*Target);
fn putVector(o: *Vector, t: *Target) void {
    o.* = .{ null, null, null, t };
}
fn takeVector(o: *const Vector) *const Target {
    const items: [4]?*Target = o.*;
    return items[3].?;
}

/// Whether an address in an integer field keeps its target alive is up to the implementation, so this
/// only reports it, from the statistics.
noinline fn reportIntegers() void {
    const Hidden = struct { address: usize, more: [3]u64 };
    const many = 4 * count;
    const holders = gc.alloc(Hidden, many);
    support.collect("integers");
    for (holders, 0..) |*holder, i| holder.* = .{ .address = @intFromPtr(target(i)), .more = @splat(i) };
    const before = gc.stats().freed_objects;
    support.collect("integers");
    const freed = gc.stats().freed_objects - before;
    support.check(holders[many - 1].more[2] == many - 1, "layout: the array itself is reachable");
    support.pass("note: an address in a usize field {s} its target alive ({d} of {d} freed)", .{
        if (freed < many / 2) "keeps" else "does not keep", freed, many,
    });
}

pub fn main() void {
    Case("*T", *Target, putPointer, takePointer).run();
    Case("?*T", ?*Target, putOptional, takeOptional).run();
    Case("[]T", []Target, putSlice, takeSlice).run();
    Case("?[]const T", ?[]const Target, putOptionalSlice, takeOptionalSlice).run();
    Case("[*c]T", [*c]Target, putCPointer, takeCPointer).run();
    Case("*anyopaque", *anyopaque, putOpaque, takeOpaque).run();
    Case("array", [3]?*Target, putArray, takeArray).run();
    Case("tagged union", Tagged, putTagged, takeTagged).run();
    Case("extern union", ExternUnion, putExternUnion, takeExternUnion).run();
    Case("bare union", BareUnion, putBareUnion, takeBareUnion).run();
    Case("error union", error{Bad}!*Target, putErrorUnion, takeErrorUnion).run();
    Case("extern struct", Extern, putExtern, takeExtern).run();
    Case("nested aggregates", Deep, putDeep, takeDeep).run();
    Case("interface", Interface, putInterface, takeInterface).run();
    Case("tuple", Tuple, putTuple, takeTuple).run();
    Case("volatile pointer", Volatile, putVolatile, takeVolatile).run();
    Case("atomic", Atomic, putAtomic, takeAtomic).run();
    Case("vector of pointers", Vector, putVector, takeVector).run();
    reportIntegers();
    support.pass("pointers are found in every kind of type", .{});
}

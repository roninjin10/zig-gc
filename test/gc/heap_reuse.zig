//! Memory that the collector hands out a second time is zeroed again, as promised for `escape`, `create`
//! and `alloc`: the previous owner filled it with something else.
// gc-test: needs=heap,roots

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const Pointers = struct { a: ?*Pointers, b: ?*u8, words: [3]usize };

/// Allocate `count` objects, check that each is zeroed, and leave them behind filled.
fn round(comptime make: anytype, count: usize, comptime name: []const u8) void {
    for (0..count) |i| {
        const bytes: []u8 = @ptrCast(make());
        for (bytes) |byte| {
            if (byte != 0) support.fail("{s}: object {d} contains 0x{x} instead of zero", .{ name, i, byte });
        }
        @memset(bytes, support.poison);
    }
}

fn exercise(comptime make: anytype, count: usize, comptime name: []const u8) void {
    support.collect(name);
    const before = gc.stats().freed_objects;
    for (0..4) |_| {
        @call(.never_inline, round, .{ make, count, name });
        support.collect(name);
    }
    const freed = gc.stats().freed_objects - before;
    // Otherwise nothing could be handed out a second time, and the check above would prove nothing.
    if (freed < count * 3) support.fail("{s}: only {d} of {d} objects were freed", .{ name, freed, count * 4 });
}

fn Slice(comptime T: type, comptime len: usize) type {
    return struct {
        fn make() []T {
            return gc.alloc(T, len);
        }
    };
}

fn Single(comptime T: type) type {
    return struct {
        fn create() *[1]T {
            return gc.create(T);
        }
        fn escape() *[1]T {
            return gc.escape(T, @alignOf(T));
        }
    };
}

pub fn main() void {
    exercise(Single(u64).create, 4000, "create(u64)");
    exercise(Single(Pointers).create, 4000, "create of a type with pointers");
    exercise(Single(u64).escape, 4000, "escape(u64)");
    exercise(Single(Pointers).escape, 4000, "escape of a type with pointers");
    inline for (.{ 1, 7, 24, 100, 1000, 5000 }) |len|
        exercise(Slice(u8, len).make, 1000, std.fmt.comptimePrint("alloc(u8, {d})", .{len}));
    inline for (.{ 40_000, 300_000 }) |len|
        exercise(Slice(u8, len).make, 50, std.fmt.comptimePrint("alloc(u8, {d})", .{len}));
    exercise(Slice(?*Pointers, 200).make, 500, "alloc of pointers");
    support.pass("reused memory is zeroed", .{});
}

//! Slices of local arrays and of array literals that are returned from their function.
// gc-test: needs=lowering

const std = @import("std");
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const Buffer = [96]u8;

fn fill(buffer: []u8, seed: usize) void {
    for (buffer, 0..) |*byte, i| byte.* = @truncate(seed *% 31 +% i);
}

fn intact(slice: []const u8, seed: usize, offset: usize) bool {
    for (slice, offset..) |byte, i| {
        if (byte != @as(u8, @truncate(seed *% 31 +% i))) return false;
    }
    return true;
}

noinline fn whole(seed: usize) []u8 {
    var buffer: Buffer = undefined;
    fill(&buffer, seed);
    return &buffer;
}

noinline fn prefix(seed: usize) []u8 {
    var buffer: Buffer = undefined;
    fill(&buffer, seed);
    return buffer[0 .. 1 + seed % 95];
}

noinline fn interior(seed: usize) []const u8 {
    var buffer: Buffer = undefined;
    fill(&buffer, seed);
    const all: []const u8 = &buffer;
    return all[40..][0..16];
}

noinline fn sentinel(seed: usize) [:0]const u8 {
    var buffer: Buffer = undefined;
    fill(&buffer, seed);
    buffer[60] = 0;
    return buffer[40..60 :0];
}

noinline fn formatted(seed: usize) []const u8 {
    var buffer: [32]u8 = undefined;
    return std.fmt.bufPrint(&buffer, "item {d}", .{seed}) catch
        support.fail("bufPrint failed", .{});
}

noinline fn literalList(a: u32, b: u32, c: u32) []const u32 {
    return &.{ a, b, c };
}

noinline fn typedLiteralList(a: u32, b: u32) []const u32 {
    const items = [_]u32{ a, b, a ^ b };
    return &items;
}

noinline fn listOfLists(a: u32) []const []const u32 {
    return &.{ &.{ a, a + 1 }, &.{a + 2}, literalList(a + 3, a + 4, a + 5) };
}

noinline fn rows(seed: u32) [][4]u32 {
    var table: [8][4]u32 = undefined;
    for (&table, 0..) |*row, y| {
        for (row, 0..) |*cell, x| cell.* = seed + @as(u32, @intCast(y * 4 + x));
    }
    return table[2..6];
}

fn exerciseBytes(comptime name: []const u8, comptime make: anytype, offset: usize) void {
    const count = 64;
    var held: [count][]const u8 = undefined;
    for (&held, 0..) |*slot, i| slot.* = @call(.never_inline, make, .{i});
    support.clobberStack();
    for (held, 0..) |slice, i| {
        support.check(slice.len > 0, name ++ ": empty slice");
        support.check(intact(slice, i, offset), name ++ ": contents changed after the function returned");
    }
    support.disturb(Buffer, 4 * count);
    for (held, 0..) |slice, i| {
        support.check(intact(slice, i, offset), name ++ ": contents changed after a collection");
    }
}

pub fn main() void {
    exerciseBytes("return &array", whole, 0);
    exerciseBytes("return array[0..n]", prefix, 0);
    exerciseBytes("return array[40..][0..16]", interior, 40);

    const terminated = @call(.never_inline, sentinel, .{7});
    const text = @call(.never_inline, formatted, .{12345});
    const triple = @call(.never_inline, literalList, .{ 3, 5, 7 });
    const typed = @call(.never_inline, typedLiteralList, .{ 12, 10 });
    const nested = @call(.never_inline, listOfLists, .{100});
    const table = @call(.never_inline, rows, .{1000});
    support.disturb(Buffer, 256);
    support.check(terminated.len == 20 and intact(terminated, 7, 40), "sentinel slice contents");
    support.check(terminated[terminated.len] == 0, "sentinel slice terminator");
    support.check(std.mem.eql(u8, text, "item 12345"), "slice made by a callee from the caller's buffer");
    support.check(std.mem.eql(u32, triple, &.{ 3, 5, 7 }), "return &.{ a, b, c } as a slice");
    support.check(std.mem.eql(u32, typed, &.{ 12, 10, 6 }), "return &const_array");
    support.expectEqual(3, nested.len, "nested literal lists");
    support.check(std.mem.eql(u32, nested[0], &.{ 100, 101 }), "first nested literal list");
    support.check(std.mem.eql(u32, nested[1], &.{102}), "second nested literal list");
    support.check(std.mem.eql(u32, nested[2], &.{ 103, 104, 105 }), "third nested literal list");
    support.expectEqual(4, table.len, "slice of rows");
    for (table, 2..) |row, y| {
        for (row, 0..) |cell, x| support.check(cell == 1000 + y * 4 + x, "cell of a returned table");
    }
    support.pass("slices of local arrays stay valid", .{});
}

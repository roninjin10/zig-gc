//! Compile-time evaluation is unaffected: pointers to comptime locals become constants, nothing is
//! allocated at run time, and the results equal those of the same functions at run time.
// gc-test: needs=lowering

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const Node = struct { value: u32, next: ?*const Node };

/// Uses pointers to locals internally, but returns a value.
fn sumOfSquares(comptime_or_runtime: u32) u32 {
    var total: u32 = 0;
    const p = &total;
    for (0..comptime_or_runtime) |i| p.* += @intCast(i * i);
    return total;
}

/// A list of constants when it is called at compile time.
fn constantList(comptime n: u32) ?*const Node {
    var head: ?*const Node = null;
    for (0..n) |i| {
        const node: Node = .{ .value = i, .next = head };
        head = &node;
    }
    return head;
}

const table = blk: {
    var t: [64]u8 = undefined;
    for (&t, 0..) |*slot, i| slot.* = i * 3;
    const final = t;
    break :blk &final;
};

fn joined(comptime parts: []const []const u8) []const u8 {
    var text: []const u8 = "";
    for (parts) |part| text = text ++ part ++ ";";
    const result = text[0..text.len].*;
    return &result;
}

fn constantAddress() *const u32 {
    const constant: u32 = 99;
    return &constant;
}

noinline fn checkConstants() void {
    var it = comptime constantList(5);
    var expected: u32 = 5;
    while (it) |node| : (it = node.next) {
        expected -= 1;
        support.check(node.value == expected, "list of comptime locals");
    }
    support.check(expected == 0, "list of comptime locals: length");
    for (table, 0..) |byte, i| support.check(byte == i * 3, "comptime table");
    support.check(std.mem.eql(u8, comptime joined(&.{ "a", "bc" }), "a;bc;"), "comptime string");
    support.check(constantAddress().* == 99 and constantAddress() == constantAddress(), "address of a comptime-known const");
}

// These have no locals at run time, so not even a conservative escape analysis may allocate in them.
noinline fn runtimeList() *const Node {
    return comptime constantList(5).?;
}
noinline fn runtimeTable() []const u8 {
    return table;
}
noinline fn runtimeString() []const u8 {
    return comptime joined(&.{ "a", "bc" });
}
noinline fn runtimeConstant() *const u32 {
    return constantAddress();
}

var lists: [2]*const Node = undefined;
var slices: [2][]const u8 = undefined;
var constants: [2]*const u32 = undefined;

fn callAll() void {
    lists[0] = @call(.never_inline, runtimeList, .{});
    lists[1] = @call(.never_inline, runtimeList, .{});
    slices[0] = @call(.never_inline, runtimeTable, .{});
    slices[1] = @call(.never_inline, runtimeString, .{});
    constants[0] = @call(.never_inline, runtimeConstant, .{});
    constants[1] = @call(.never_inline, runtimeConstant, .{});
}

pub fn main() void {
    checkConstants();
    support.expectEqual(0, support.allocatedBy(callAll), "bytes allocated at run time for comptime values");
    support.check(lists[0] == lists[1] and lists[0].value == 4, "a comptime list is one constant");
    support.check(slices[0].len == 64 and slices[0][63] == 189 and slices[1].len == 5, "comptime slices");
    support.check(constants[0] == constants[1] and constants[0].* == 99, "a comptime-known const is one constant");

    comptime support.expectEqual(285, sumOfSquares(10), "at compile time");
    var n: u32 = 10;
    std.mem.doNotOptimizeAway(&n);
    support.expectEqual(comptime sumOfSquares(10), sumOfSquares(n), "same result at run time");
    support.pass("comptime is unaffected", .{});
}

//! Pointers into the garbage-collected heap are passed to C, stored by C in static data and in frames of
//! C functions, and come back unchanged.
// gc-test: needs=heap,roots csrc=ffi_helper.c

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const Record = extern struct {
    id: u64,
    next: ?*Record = null,
    text: [24]u8 = @splat('x'),
};

extern fn ffi_identity(*Record) *Record;
extern fn ffi_register(*Record) void;
extern fn ffi_registered() ?*Record;
extern fn ffi_keep(*Record) void;
extern fn ffi_kept() ?*Record;
extern fn ffi_sum([*]const u64, usize) u64;
extern fn ffi_with_callback(*const fn (u64) callconv(.c) *Record, *const fn () callconv(.c) void, u64) u64;

noinline fn record(id: u64) callconv(.c) *Record {
    const r = gc.create(Record);
    r.* = .{ .id = id };
    return r;
}

noinline fn fill(count: u64) void {
    for (0..count) |i| ffi_register(record(i));
    ffi_keep(record(4711));
}

fn collectInCallback() callconv(.c) void {
    support.collectAndReuse(Record, 500, "callback from C");
}

pub fn main() void {
    const r = record(7);
    support.check(ffi_identity(r) == r, "a pointer comes back from C unchanged");

    const count = 1_000;
    fill(count);
    support.collectAndReuse(Record, 4 * count, "pointers in C static data");
    var it = ffi_registered();
    var left: u64 = count;
    while (it) |registered| : (it = registered.next) {
        left -= 1;
        if (registered.id != left or registered.text[23] != 'x')
            support.fail("a record that only C refers to was freed (record {d})", .{left});
    }
    support.expectEqual(0, left, "records registered with C");
    const kept = ffi_kept() orelse support.fail("C lost its pointer", .{});
    support.check(kept.id == 4711, "a pointer in initialised C data");

    const numbers = gc.alloc(u64, 1000);
    for (numbers, 0..) |*number, i| number.* = i;
    support.expectEqual(999 * 500, ffi_sum(numbers.ptr, numbers.len), "a slice passed to C");

    for (0..50) |i| support.expectEqual(i, ffi_with_callback(&record, &collectInCallback, i), "a pointer held by a C frame");
    support.pass("pointers survive in C code", .{});
}

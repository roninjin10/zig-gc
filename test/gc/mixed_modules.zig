//! `-fgc` is a property of one module: a module without it, linked into the same program, allocates
//! nothing, and pointers may still be exchanged freely.
// gc-test: needs=lowering dep=mixed_lib.zig

const std = @import("std");
const builtin = @import("builtin");
const gc = std.gc;
const support = @import("support.zig");
const lib = @import("mixed_lib");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

noinline fn register(slot: *lib.Slot, value: u64) void {
    var local = value;
    lib.put(slot, &local);
}

var result: u64 = 0;

fn callOtherModule() void {
    result = lib.frameLocal(100);
}

pub fn main() void {
    support.check(builtin.gc, "this module is compiled with -fgc");
    support.check(!lib.mode, "the dependency is compiled with -fno-gc");

    support.expectEqual(0, support.allocatedBy(callOtherModule), "bytes allocated by the module without -fgc");
    support.expectEqual(5151, result, "result of the other module");

    var slots: [50]lib.Slot = @splat(.{});
    for (&slots, 0..) |*slot, i| @call(.never_inline, register, .{ slot, i * 7 });
    support.disturb(u64, 1000);
    for (slots, 0..) |slot, i| support.check(slot.value.?.* == i * 7, "local passed to the module without -fgc");
    support.pass("modules with and without -fgc work together", .{});
}

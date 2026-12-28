//! Escaping locals of types without run-time bits, and of very large types.
// gc-test: needs=lowering

const std = @import("std");
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const Empty = struct {};
const Single = enum { only };
const Huge = struct { id: u64, bytes: [3 << 20]u8, last: u64 };

noinline fn voidLocal() *void {
    var v: void = {};
    return &v;
}
noinline fn emptyStruct() *Empty {
    var e: Empty = .{};
    return &e;
}
noinline fn emptyArray() []u32 {
    var a: [0]u32 = .{};
    return &a;
}
noinline fn singleValue() *Single {
    var s: Single = .only;
    return &s;
}
noinline fn emptyRange(n: usize) []const u8 {
    var buffer: [16]u8 = @splat('q');
    return buffer[n..n];
}

/// Bigger than one could want in a frame.
noinline fn huge(id: u64) *Huge {
    var h: Huge = undefined;
    h.id = id;
    h.last = id + 1;
    @memset(&h.bytes, @truncate(id));
    return &h;
}

pub fn main() void {
    voidLocal().* = {};
    emptyStruct().* = .{};
    support.expectEqual(0, emptyArray().len, "pointer to an empty array");
    support.expectEqual(.only, singleValue().*, "pointer to a one-value enum");
    support.expectEqual(0, emptyRange(16).len, "empty slice at the end of a local array");
    const a = @call(.never_inline, huge, .{1});
    const b = @call(.never_inline, huge, .{2});
    support.clobberStack();
    support.check(a != b, "two huge locals are separate");
    support.check(a.id == 1 and a.last == 2 and a.bytes[a.bytes.len / 2] == 1, "first huge local");
    support.check(b.id == 2 and b.last == 3 and b.bytes[b.bytes.len - 1] == 2, "second huge local");
    support.pass("zero-bit and huge locals", .{});
}

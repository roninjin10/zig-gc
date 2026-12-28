//! Escaping locals that cross the C ABI, with `export fn` / `extern fn` pairs in one program.
// gc-test: needs=lowering

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const Record = extern struct { id: u64, next: ?*Record = null, text: [16]u8 = @splat('r') };

var last: ?*Record = null;

export fn gc_test_remember(r: *Record) *Record {
    last = r;
    return r;
}
export fn gc_test_make(id: u64) *Record {
    var r: Record = .{ .id = id };
    return &r;
}
export fn gc_test_link(r: *Record, id: u64) void {
    var next: Record = .{ .id = id };
    r.next = &next;
}

const c = struct {
    extern fn gc_test_remember(*Record) *Record;
    extern fn gc_test_make(u64) *Record;
    extern fn gc_test_link(*Record, u64) void;
};

noinline fn passLocal(id: u64) *Record {
    var r: Record = .{ .id = id };
    return c.gc_test_remember(&r);
}

pub fn main() void {
    const count = 100;
    var passed: [count]*Record = undefined;
    var made: [count]*Record = undefined;
    for (&passed, &made, 0..) |*p, *m, i| {
        p.* = @call(.never_inline, passLocal, .{i});
        m.* = c.gc_test_make(1000 + i);
        c.gc_test_link(m.*, 2000 + i);
        support.check(last == p.*, "C function returns the address it was given");
    }
    support.disturb(Record, 4 * count);
    for (passed, made, 0..) |p, m, i| {
        support.check(p.id == i and p.text[15] == 'r', "local passed to a C function and returned by it");
        support.check(m.id == 1000 + i and m.text[15] == 'r', "local of an exported function");
        support.check(m.next.?.id == 2000 + i, "local linked into the caller's object by an exported function");
    }
    support.pass("escaping locals cross the C ABI", .{});
}

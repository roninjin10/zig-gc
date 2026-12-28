//! `defer` and `errdefer` still run at the end of their scope, in reverse order, whether or not the
//! locals they use have moved to the garbage-collected heap. The collector never runs them.
// gc-test: needs=lowering

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

var trace_buffer: [64]u8 = undefined;
var trace_len: usize = 0;

fn log(byte: u8) void {
    trace_buffer[trace_len] = byte;
    trace_len += 1;
}

fn expectTrace(expected: []const u8, comptime name: []const u8) void {
    if (!std.mem.eql(u8, trace_buffer[0..trace_len], expected))
        support.fail(name ++ ": order is \"{s}\", expected \"{s}\"", .{ trace_buffer[0..trace_len], expected });
    trace_len = 0;
}

/// Stands for a file or a lock: closed by its scope, never by the collector.
const Resource = struct {
    name: u8,
    open: bool = true,

    fn close(r: *Resource) void {
        support.check(r.open, "resource closed twice");
        r.open = false;
        log(r.name);
    }
};

var leaked: ?*Resource = null;

noinline fn ordered() *Resource {
    var a: Resource = .{ .name = 'a' };
    defer a.close();
    var b: Resource = .{ .name = 'b' };
    defer b.close();
    {
        var inner: Resource = .{ .name = 'i' };
        defer inner.close();
        log('1');
    }
    log('2');
    leaked = &b;
    gc.collect();
    return &a;
}

noinline fn loop() void {
    for (0..3) |i| {
        var r: Resource = .{ .name = @as(u8, '0') + @as(u8, @intCast(i)) };
        defer r.close();
        leaked = &r;
        if (i == 1) continue;
        log('.');
    }
}

noinline fn failing(fail: bool) error{Oops}!*Resource {
    var a: Resource = .{ .name = 'a' };
    errdefer a.close();
    var b: Resource = .{ .name = 'b' };
    defer b.close();
    var c: Resource = .{ .name = 'c' };
    errdefer {
        gc.collect();
        c.close();
    }
    leaked = &b;
    if (fail) return error.Oops;
    return &a;
}

pub fn main() void {
    const a = ordered();
    expectTrace("1i2ba", "defer order");
    support.check(!a.open and a.name == 'a', "the returned local shows the effect of its defer");
    support.check(!leaked.?.open and leaked.?.name == 'b', "the leaked local shows the effect of its defer");

    loop();
    expectTrace(".01.2", "defer in a loop");

    const ok = failing(false) catch support.fail("unexpected error", .{});
    expectTrace("b", "errdefer must not run on success");
    support.check(ok.open, "returned resource stays open on success");
    if (failing(true)) |_| support.fail("expected an error", .{}) else |_| {}
    expectTrace("cba", "errdefer order");

    // Dropping an open resource and collecting must not close it: there are no finalizers.
    const freed = gc.stats().freed_objects;
    for (0..100) |_| {
        var open: Resource = .{ .name = 'z' };
        leaked = &open;
    }
    leaked = null;
    support.disturb(Resource, 1000);
    expectTrace("", "the collector must not run any code of the program");
    support.pass("defer and errdefer are unaffected ({d} objects freed meanwhile)", .{gc.stats().freed_objects - freed});
}

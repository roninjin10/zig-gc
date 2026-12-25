//! The boundary to memory that the collector does not know, as documented in `std.gc`:
//!  * a range given to `addRoot` keeps objects alive, exactly until `removeRoot`;
//!  * without `addRoot`, a pointer that is stored only in such memory does not count, and neither does
//!    an encoded pointer. Objects that are lost this way are never looked at here: only the statistics
//!    are, so nothing in this program depends on undefined results.
// gc-test: needs=heap,roots

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const Object = struct { id: u64, pad: [7]u64 };

const count = 4_000;

noinline fn fill(raw: []?*Object) void {
    for (raw, 0..) |*slot, i| {
        const object = gc.create(Object);
        object.* = .{ .id = i, .pad = @splat(i) };
        slot.* = object;
    }
}

fn verify(raw: []const ?*Object, comptime name: []const u8) void {
    for (raw, 0..) |slot, i| {
        if (slot.?.id != i or slot.?.pad[6] != i) support.fail(name ++ ": object {d} was freed", .{i});
    }
}

/// How many objects a collection frees now.
fn freedNow(comptime name: []const u8) u64 {
    const before = gc.stats().freed_objects;
    support.collect(name);
    return gc.stats().freed_objects - before;
}

pub fn main() void {
    const raw = support.isolatedPages(?*Object, count);
    const lo = @intFromPtr(raw.ptr);
    const hi = lo + @sizeOf(?*Object) * count;

    // Registered: everything stays alive.
    gc.addRoot(lo, hi);
    fill(raw);
    support.collectAndReuse(Object, 2 * count, "addRoot");
    verify(raw, "addRoot");

    // A second range does not disturb the first.
    const more = support.isolatedPages(?*Object, count);
    gc.addRoot(@intFromPtr(more.ptr), @intFromPtr(more.ptr) + @sizeOf(?*Object) * count);
    fill(more);
    support.collectAndReuse(Object, 2 * count, "two roots");
    verify(raw, "first of two roots");
    verify(more, "second of two roots");
    gc.removeRoot(@intFromPtr(more.ptr));
    support.collect("one root left");
    verify(raw, "root that was not removed");

    // Not registered any more: the pointers are still there, but the objects are garbage.
    _ = freedNow("settle");
    gc.removeRoot(lo);
    const freed = freedNow("removeRoot");
    if (freed < count / 10 * 9)
        support.fail("removeRoot: only {d} of {d} objects were reclaimed; is the range still scanned?", .{ freed, count });

    // Never registered.
    _ = freedNow("settle again");
    fill(raw);
    const unseen = freedNow("unregistered memory");
    if (unseen < count / 10 * 9)
        support.fail("unregistered memory: {d} of {d} objects reclaimed; the documentation says it is not scanned", .{ unseen, count });

    // Encoded pointers in an object of the heap itself.
    const encoded = gc.alloc(usize, count);
    fill(raw);
    for (encoded, raw) |*word, *slot| {
        word.* = ~@intFromPtr(slot.*);
        slot.* = null;
    }
    const hidden = freedNow("encoded pointers");
    support.check(encoded[0] != 0 and encoded[count - 1] != 0, "encoded pointers: the array itself is reachable");
    if (hidden < count / 10 * 9)
        support.fail("encoded pointers: {d} of {d} objects reclaimed; the documentation says they are not recognised", .{ hidden, count });
    support.pass("addRoot is honoured; {d}, {d} and {d} of {d} unseen objects reclaimed", .{ freed, unseen, hidden, count });
}

//! Every place in which the collector promises to find a pointer. For each place, many objects are
//! referenced from there and from nowhere else; if the place is not scanned, most of them are freed
//! and overwritten, however many stale words the conservative stack scan happens to find.
// gc-test: needs=heap,roots

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const count = 400;

const Object = struct {
    id: u64,
    pad: [7]u64,

    fn init(object: *Object, id: u64) void {
        object.* = .{ .id = id, .pad = @splat(id ^ 0x55) };
    }

    fn intact(object: *const Object, id: u64) bool {
        for (object.pad) |word| {
            if (word != id ^ 0x55) return false;
        }
        return object.id == id;
    }
};

fn new(id: u64) *Object {
    const object = gc.create(Object);
    object.init(id);
    return object;
}

/// `fill` puts the only references into the place under test. `get` reads them back.
fn exercise(comptime name: []const u8, comptime place: type) void {
    place.fill();
    support.collectAndReuse(Object, 4 * count, name);
    for (0..count) |i| {
        if (!place.get(i).intact(i)) support.fail("root {s}: object {d} was freed while it was reachable", .{ name, i });
    }
}

/// Zero-initialised writable data.
const Bss = struct {
    var places: [count]?*Object = @splat(null);
    noinline fn fill() void {
        for (&places, 0..) |*place, i| place.* = new(i);
    }
    fn get(i: usize) *Object {
        return places[i].?;
    }
};

/// Initialised writable data.
const Data = struct {
    var places: struct { magic: u64, items: [count]usize } = .{ .magic = 0x1234, .items = @splat(1) };
    noinline fn fill() void {
        for (&places.items, 0..) |*place, i| place.* = @intFromPtr(new(i));
    }
    fn get(i: usize) *Object {
        return @ptrFromInt(places.items[i]);
    }
};

const ThreadLocal = struct {
    threadlocal var places: [count]?*Object = @splat(null);
    noinline fn fill() void {
        for (&places, 0..) |*place, i| place.* = new(i);
    }
    fn get(i: usize) *Object {
        return places[i].?;
    }
};

/// Initialised thread-local data lives in another section than the zero-initialised kind.
const ThreadLocalData = struct {
    threadlocal var places: struct { magic: u64, items: [count]usize } = .{ .magic = 0x4321, .items = @splat(1) };
    noinline fn fill() void {
        for (&places.items, 0..) |*place, i| place.* = @intFromPtr(new(i));
    }
    fn get(i: usize) *Object {
        return @ptrFromInt(places.items[i]);
    }
};

/// A struct inside another object, which is itself only reachable from a global.
const Nested = struct {
    const Outer = struct {
        name: [3]u8,
        inner: struct { flag: bool, object: *Object, count: u16 },
    };
    var outers: []*Outer = &.{};
    noinline fn fill() void {
        outers = gc.alloc(*Outer, count);
        for (outers, 0..) |*slot, i| {
            const outer = gc.create(Outer);
            outer.* = .{ .name = "abc".*, .inner = .{ .flag = true, .object = new(i), .count = 7 } };
            slot.* = outer;
        }
    }
    fn get(i: usize) *Object {
        return outers[i].inner.object;
    }
};

/// Pointers to the middle of the object.
const Interior = struct {
    var places: [count]?*u64 = @splat(null);
    noinline fn fill() void {
        for (&places, 0..) |*place, i| place.* = &new(i).pad[4];
    }
    fn get(i: usize) *Object {
        const pad: *[7]u64 = @ptrCast(@as([*]u64, @ptrCast(places[i].?)) - 4);
        return @alignCast(@fieldParentPtr("pad", pad));
    }
};

/// Slices of the last bytes of the object.
const InteriorSlice = struct {
    var places: [count][]const u8 = @splat(&.{});
    noinline fn fill() void {
        for (&places, 0..) |*place, i| place.* = std.mem.asBytes(new(i))[@sizeOf(Object) - 3 ..];
    }
    fn get(i: usize) *Object {
        return @ptrCast(@alignCast(@constCast(places[i].ptr + 3 - @sizeOf(Object))));
    }
};

/// Empty slices that point one past the end of the object.
const OnePastTheEnd = struct {
    var places: [count][]u8 = @splat(&.{});
    noinline fn fill() void {
        for (&places, 0..) |*place, i| {
            const bytes = std.mem.asBytes(new(i));
            place.* = bytes[bytes.len..];
        }
    }
    fn get(i: usize) *Object {
        support.check(places[i].len == 0, "one-past-the-end slice is empty");
        return @ptrCast(@alignCast(places[i].ptr - @sizeOf(Object)));
    }
};

/// The same with sizes that fill their size class exactly, whatever the size classes are.
const OnePastTheEndSizes = struct {
    var places: [count][]u8 = @splat(&.{});
    fn len(i: usize) usize {
        return 8 * (i + 1);
    }
    noinline fn fill() void {
        for (&places, 0..) |*place, i| {
            const bytes = gc.alloc(u8, len(i));
            @memset(bytes, @truncate(i | 1));
            place.* = bytes[bytes.len..];
        }
    }
    fn run() void {
        fill();
        for (0..3) |_| {
            support.collect("one past the end, many sizes");
            for (0..4) |_| {
                for (0..count) |i| @memset(gc.alloc(u8, len(i)), support.poison);
            }
        }
        for (places, 0..) |place, i| {
            for ((place.ptr - len(i))[0..len(i)]) |byte| {
                if (byte != @as(u8, @truncate(i | 1)))
                    support.fail("root one past the end: object of {d} bytes was freed while it was reachable", .{len(i)});
            }
        }
    }
};

/// One local per stack frame, deep in a recursion.
const Stack = struct {
    noinline fn descend(depth: usize) void {
        const object = new(depth);
        if (depth + 1 < count) {
            descend(depth + 1);
        } else {
            support.collectAndReuse(Object, 4 * count, "stack");
        }
        if (!object.intact(depth)) support.fail("root stack: the object of frame {d} was freed while it was reachable", .{depth});
    }
};

/// A long chain through objects: marking must not depend on a deep native stack.
const Chain = struct {
    const Link = struct { next: ?*Link, id: u64, pad: [2]u64 };
    const length = 300_000;
    var head: ?*Link = null;
    noinline fn fill() void {
        for (0..length) |i| {
            const link = gc.create(Link);
            link.* = .{ .next = head, .id = i, .pad = @splat(i) };
            head = link;
        }
    }
    fn run() void {
        fill();
        support.collectAndReuse(Link, 1000, "long chain");
        var it = head;
        var seen: u64 = 0;
        while (it) |link| : (it = link.next) {
            seen += 1;
            if (link.id != length - seen or link.pad[1] != link.id)
                support.fail("long chain: link {d} was freed while it was reachable", .{seen});
        }
        support.expectEqual(length, seen, "long chain: length");
        head = null;
    }
};

pub fn main() void {
    exercise("global (zero-initialised)", Bss);
    exercise("global (initialised)", Data);
    exercise("threadlocal (zero-initialised)", ThreadLocal);
    exercise("threadlocal (initialised)", ThreadLocalData);
    exercise("struct inside another object", Nested);
    exercise("interior pointer", Interior);
    exercise("interior slice", InteriorSlice);
    exercise("one-past-the-end slice", OnePastTheEnd);
    OnePastTheEndSizes.run();
    Stack.descend(0);
    Chain.run();
    support.pass("every documented place is scanned", .{});
}

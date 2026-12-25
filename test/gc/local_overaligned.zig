//! Escaping locals with an explicit alignment keep it, up to the page size and beyond.
// gc-test: needs=lowering

const std = @import("std");
const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const Simd = struct { lanes: @Vector(8, f32), id: u64 };
const Line = struct { id: u64 align(64), rest: [3]u64 };

noinline fn aligned(comptime alignment: usize, value: u8) *align(alignment) u8 {
    var byte: u8 align(alignment) = value;
    return &byte;
}

noinline fn alignedBuffer(comptime alignment: usize, value: u8) []align(alignment) u8 {
    var buffer: [100]u8 align(alignment) = undefined;
    @memset(&buffer, value);
    return &buffer;
}

noinline fn simd(id: u64) *const Simd {
    const value: Simd = .{ .lanes = @splat(@floatFromInt(id)), .id = id };
    return &value;
}

noinline fn line(id: u64) *Line {
    var value: Line = .{ .id = id, .rest = @splat(id) };
    return &value;
}

noinline fn wide(value: u128) *const u128 {
    const copy = value + 1;
    return &copy;
}

fn exercise(comptime alignment: usize) void {
    const name = std.fmt.comptimePrint("align({d})", .{alignment});
    var bytes: [40]*align(alignment) u8 = undefined;
    var buffers: [40][]align(alignment) u8 = undefined;
    for (&bytes, &buffers, 0..) |*byte, *buffer, i| {
        byte.* = @call(.never_inline, aligned, .{ alignment, @as(u8, @truncate(i)) });
        buffer.* = @call(.never_inline, alignedBuffer, .{ alignment, @as(u8, @truncate(i + 100)) });
    }
    support.disturb([100]u8, 200);
    for (bytes, buffers, 0..) |byte, buffer, i| {
        // Read the address through memory, so that the declared alignment cannot fold the test.
        var byte_address = @intFromPtr(byte);
        var buffer_address = @intFromPtr(buffer.ptr);
        std.mem.doNotOptimizeAway(&byte_address);
        std.mem.doNotOptimizeAway(&buffer_address);
        support.check(byte_address % alignment == 0, name ++ ": address of a scalar");
        support.check(buffer_address % alignment == 0, name ++ ": address of an array");
        support.check(byte.* == i, name ++ ": value of a scalar");
        support.check(buffer.len == 100 and buffer[0] == i + 100 and buffer[99] == i + 100, name ++ ": contents of an array");
    }
}

pub fn main() void {
    inline for (.{ 1, 2, 8, 16, 32, 64, 128, 512, 4096, 16384 }) |alignment| exercise(alignment);

    var vectors: [20]*const Simd = undefined;
    var lines: [20]*Line = undefined;
    var wides: [20]*const u128 = undefined;
    for (&vectors, &lines, &wides, 0..) |*vector, *l, *w, i| {
        vector.* = @call(.never_inline, simd, .{i});
        l.* = @call(.never_inline, line, .{i});
        w.* = @call(.never_inline, wide, .{i});
    }
    support.disturb(Simd, 200);
    for (vectors, lines, wides, 0..) |vector, l, w, i| {
        var addresses = [_]usize{ @intFromPtr(vector), @intFromPtr(l), @intFromPtr(w) };
        std.mem.doNotOptimizeAway(&addresses);
        support.check(addresses[0] % @alignOf(Simd) == 0, "struct with a vector: alignment");
        support.check(addresses[1] % 64 == 0, "struct with an aligned field: alignment");
        support.check(addresses[2] % @alignOf(u128) == 0, "u128: alignment");
        support.check(@reduce(.Add, vector.lanes) == @as(f32, @floatFromInt(8 * i)), "struct with a vector: value");
        support.check(l.id == i and l.rest[2] == i, "struct with an aligned field: value");
        support.check(w.* == i + 1, "u128: value");
    }
    support.pass("alignment of escaping locals is kept", .{});
}

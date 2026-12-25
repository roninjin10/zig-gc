//! The explicit API: zeroed memory, alignment, sizes, distinct objects. Nothing here needs a
//! collection or the compiler's part, so it must pass with any heap.
// gc-test: needs=nothing

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

fn isZero(bytes: []const u8) bool {
    for (bytes) |byte| if (byte != 0) return false;
    return true;
}

fn checkAlignment(comptime alignment: usize) void {
    const T = extern struct { a: u8, b: [3]u8 };
    for (0..8) |_| {
        const p = gc.escape(T, alignment);
        support.check(@intFromPtr(p) % alignment == 0, "escape: alignment " ++ std.fmt.comptimePrint("{d}", .{alignment}));
        support.check(isZero(std.mem.asBytes(p)), "escape: zeroed memory");
        p.* = .{ .a = 1, .b = @splat(2) };
    }
}

pub fn main() !void {
    inline for (.{ 1, 2, 4, 8, 16, 32, 64, 128, 256, 1024, 4096 }) |alignment| checkAlignment(alignment);

    const Big = struct { items: [70_000]u64 align(64) };
    const big = gc.create(Big);
    support.check(@intFromPtr(big) % 64 == 0 and isZero(std.mem.asBytes(big)), "create: large type");

    // Neighbours must not overlap, whatever their size.
    const sizes = [_]usize{ 1, 2, 3, 7, 8, 9, 15, 16, 17, 31, 32, 33, 48, 63, 64, 65, 100, 127, 128, 129, 255, 256, 257, 500, 1023, 1024, 1025, 2047, 2048, 2049, 4095, 4096, 4097, 8192, 16384, 32767, 32768, 32769, 65536, 100_000, 1 << 20, (1 << 20) + 1 };
    var held: [sizes.len][4][]u8 = undefined;
    for (&held, sizes, 0..) |*group, size, i| {
        for (group, 0..) |*bytes, j| {
            bytes.* = gc.alloc(u8, size);
            support.expectEqual(size, bytes.len, "alloc: length");
            support.check(isZero(bytes.*), "alloc: zeroed memory");
            @memset(bytes.*, @truncate(i * 4 + j + 1));
        }
    }
    for (held, 0..) |group, i| {
        for (group, 0..) |bytes, j| {
            for (bytes) |byte| support.check(byte == @as(u8, @truncate(i * 4 + j + 1)), "alloc: objects overlap");
        }
    }

    support.expectEqual(0, gc.alloc(u32, 0).len, "alloc: no elements");
    support.expectEqual(5, gc.alloc(void, 5).len, "alloc: zero-bit elements");
    gc.create(void).* = {};
    support.check(std.mem.eql(u8, gc.dupe(u8, "copy"), "copy"), "dupe");
    support.check(gc.dupe(u8, "copy").ptr != gc.dupe(u8, "copy").ptr, "dupe: makes a copy");

    const a = gc.allocator;
    const aligned = try a.alignedAlloc(u8, .fromByteUnits(512), 1000);
    support.check(@intFromPtr(aligned.ptr) % 512 == 0, "allocator: alignment");
    @memset(aligned, 0xee);
    var grown = try a.alloc(u8, 10);
    @memcpy(grown, "0123456789");
    for (1..12) |shift| {
        grown = try a.realloc(grown, @as(usize, 10) << @intCast(shift));
        support.check(std.mem.eql(u8, grown[0..10], "0123456789"), "allocator: realloc keeps the contents");
        @memset(grown[10..], 0xcc);
    }
    grown = try a.realloc(grown, 10);
    support.check(std.mem.eql(u8, grown, "0123456789"), "allocator: shrinking keeps the contents");
    a.free(grown);
    for (aligned) |byte| support.check(byte == 0xee, "allocator: objects overlap");

    const before = gc.stats();
    const extra = gc.alloc(u8, 100_000);
    const after = gc.stats();
    std.mem.doNotOptimizeAway(extra.ptr);
    support.check(after.total_allocated >= before.total_allocated + 100_000, "stats: total_allocated counts requested bytes");
    support.check(after.live_objects > 0 and after.live_bytes > 0, "stats: live counters");
    support.pass("explicit allocation", .{});
}

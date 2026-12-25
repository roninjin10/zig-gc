//! Locals whose address is never taken cost nothing: they must not reach the garbage-collected heap.
//! This is about the quality of escape analysis, not about correctness.
// gc-test: needs=nothing

const support = @import("support.zig");

pub const std_options = support.std_options;
pub const std_options_debug_threaded_io = support.std_options_debug_threaded_io;
pub const std_options_debug_io = support.std_options_debug_io;
pub const panic = support.panic;

const Vec3 = struct { x: f64, y: f64, z: f64 };

fn add(a: Vec3, b: Vec3) Vec3 {
    return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z };
}

noinline fn scalars(n: u64) u64 {
    var a: u64 = 0;
    var b: u64 = 1;
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        const next = a +% b;
        a = b;
        b = next;
    }
    return a;
}

noinline fn aggregates(n: u64) f64 {
    var position: Vec3 = .{ .x = 0, .y = 0, .z = 0 };
    const velocity: Vec3 = .{ .x = 1, .y = 2, .z = 3 };
    for (0..@intCast(n)) |_| position = add(position, velocity);
    return position.x + position.y + position.z;
}

noinline fn arrays(n: u64) u64 {
    var counts: [16]u64 = @splat(0);
    for (0..@intCast(n)) |i| counts[i % counts.len] += i;
    var sum: u64 = 0;
    for (counts) |c| sum += c;
    return sum;
}

var results: struct { fibonacci: u64, length: f64, sum: u64 } = undefined;

fn callScalars() void {
    results.fibonacci = scalars(1000);
}
fn callAggregates() void {
    results.length = aggregates(1000);
}
fn callArrays() void {
    results.sum = arrays(1000);
}

pub fn main() void {
    support.expectEqual(0, support.allocatedBy(callScalars), "bytes allocated for scalar locals");
    support.expectEqual(0, support.allocatedBy(callAggregates), "bytes allocated for struct locals");
    support.expectEqual(0, support.allocatedBy(callArrays), "bytes allocated for array locals");
    support.check(results.fibonacci != 0 and results.length == 6000 and results.sum == 999 * 1000 / 2, "results");
    support.pass("plain locals stay in the frame", .{});
}

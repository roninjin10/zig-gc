//! Shared by the benchmark programs: measures one run and prints it as `key=value` pairs for `run.sh`.

const std = @import("std");
const linux = std.os.linux;

// Small programs with little of `std` in them, so that they compile fast.
pub const std_options: std.Options = .{
    .enable_segfault_handler = false,
    .signal_stack_size = null,
    .allow_stack_tracing = false,
    .networking = false,
};
pub const std_options_debug_threaded_io: ?*std.Io.Threaded = null;
pub const std_options_debug_io: std.Io = .failing;
pub const panic = std.debug.FullPanic(struct {
    fn panic(message: []const u8, _: ?usize) noreturn {
        print("panic: {s}\n", .{message});
        std.process.abort();
    }
}.panic);

fn print(comptime format: []const u8, args: anytype) void {
    var buffer: [1024]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, format, args) catch &buffer;
    _ = linux.write(1, text.ptr, text.len);
}

fn now() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Runs `work`, which returns a checksum of its result, and reports the run. With `uses_gc` the counters
/// of `std.gc` are reported too; without it, `std.gc` is not even linked in.
pub fn measure(comptime uses_gc: bool, comptime work: fn () u64, expected: u64) void {
    const start = now();
    const checksum = work();
    const elapsed = now() - start;
    if (checksum != expected) {
        print("wrong result: {d}, expected {d}\n", .{ checksum, expected });
        std.process.exit(1);
    }
    var usage: linux.rusage = undefined;
    _ = linux.getrusage(linux.rusage.SELF, &usage);
    print("us={d} maxrss_kib={d}", .{ elapsed / std.time.ns_per_us, usage.maxrss });
    if (uses_gc) {
        const stats = std.gc.stats();
        print(" collections={d} skipped={d} allocated_kib={d} freed={d} live={d}", .{
            stats.collections, stats.skipped_collections, stats.total_allocated >> 10, stats.freed_objects, stats.live_objects,
        });
    }
    print("\n", .{});
}

//! Helpers shared by the garbage collector test programs in this directory. This is not a test.
//!
//! Stack scanning is conservative, so a stale word in a dead frame may keep any one object alive.
//! Tests therefore never demand that a particular object is reclaimed: they drop many objects and
//! check a threshold. The opposite direction is strict: a reachable object must never be reclaimed.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const gc = std.gc;

// Most test programs pass the following four declarations on from their root file. Without the default
// `std.Io` implementation and the stack trace printer they compile ten times faster. The others, among
// them `heap_basic`, `std_containers` and `heap_threads`, are ordinary programs with a full `std`.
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

/// Not a local of `print`: that could be allocated in the garbage-collected heap, and `print` must work
/// when that is full.
threadlocal var print_buffer: [1024]u8 = undefined;

/// Print to stderr, unbuffered and without `std.Io`.
pub fn print(comptime format: []const u8, args: anytype) void {
    const text = std.fmt.bufPrint(&print_buffer, format, args) catch &print_buffer;
    _ = linux.write(2, text.ptr, text.len);
}

/// Stop with a non-zero exit code and the name of the failed check.
pub fn fail(comptime format: []const u8, args: anytype) noreturn {
    @branchHint(.cold);
    print("FAIL: " ++ format ++ "\n", args);
    std.process.exit(1);
}

var failures: usize = 0;

/// Report a failed check and go on, so that one run names every broken case. `finish` ends the program.
pub fn note(comptime format: []const u8, args: anytype) void {
    @branchHint(.cold);
    print("FAIL: " ++ format ++ "\n", args);
    failures += 1;
}

pub fn finish(comptime what: []const u8) void {
    if (failures != 0) fail(what ++ ": {d} cases failed", .{failures});
    pass(what, .{});
}

pub fn check(ok: bool, comptime name: []const u8) void {
    if (!ok) fail("{s}", .{name});
}

pub fn expectEqual(expected: anytype, actual: anytype, comptime name: []const u8) void {
    if (expected != actual) fail("{s}: expected {any}, found {any}", .{ name, expected, actual });
}

pub fn pass(comptime format: []const u8, args: anytype) void {
    print("ok: " ++ format ++ "\n", args);
}

/// Overwrite the dead stack right below the caller, so that neither a dangling pointer to an expired
/// local nor a stale pointer in a dead frame goes unnoticed. It writes below the stack pointer directly:
/// a local buffer would itself be a candidate for the garbage-collected heap. Everything that calls this
/// is `inline`, because the frame of a helper could cover, and so preserve, a part of the dead stack.
pub inline fn clobberStack() void {
    // Not merely `noinline fn`, which the C backend does not pass on to the C compiler.
    @call(.never_inline, overwriteBelowStackPointer, .{});
}

fn overwriteBelowStackPointer() void {
    if (builtin.cpu.arch != .x86_64) @compileError("TODO: clobber the stack on this architecture");
    asm volatile (
        \\leaq -65536(%%rsp), %%rdi
        \\movl $16384, %%ecx
        \\movl $0x5a5a5a5a, %%eax
        \\cld
        \\rep stosl
        ::: .{ .rax = true, .rcx = true, .rdi = true, .memory = true, .cc = true });
}

/// Run a full collection and insist that it happened.
pub inline fn collect(comptime where: []const u8) void {
    clobberStack();
    const before = gc.stats();
    gc.collect();
    const after = gc.stats();
    if (after.collections <= before.collections) fail(
        "{s}: std.gc.collect() did not run a collection (collections {d} -> {d}, skipped {d} -> {d})",
        .{ where, before.collections, after.collections, before.skipped_collections, after.skipped_collections },
    );
}

/// The byte with which `overwriteFreed` fills memory. As a word it is not a canonical address.
pub const poison = 0xdd;

/// Allocate and drop `count` poisoned objects as big as `T`. If the collector freed something that is
/// still in use, its memory is handed out again here and the damage becomes visible.
pub noinline fn overwriteFreed(comptime T: type, count: usize) void {
    for (0..count) |_| {
        const p = gc.create(T);
        @memset(@as([*]volatile u8, @ptrCast(p))[0..@sizeOf(T)], poison);
    }
}

/// Collect and reuse memory a few times. Everything reachable must be unchanged afterwards.
pub inline fn collectAndReuse(comptime T: type, count: usize, comptime where: []const u8) void {
    for (0..3) |_| {
        collect(where);
        overwriteFreed(T, count);
    }
    collect(where);
}

/// Like `collectAndReuse`, but does not insist that a collection really runs: for tests about the
/// lifetime of locals, which must hold with any runtime.
pub inline fn disturb(comptime T: type, count: usize) void {
    for (0..2) |_| {
        clobberStack();
        gc.collect();
        overwriteFreed(T, count);
    }
    clobberStack();
}

/// The number of bytes that `work` allocates. Whether the locals of this function itself are allocated is
/// up to the escape analysis and makes no difference: what one measurement costs is subtracted.
pub fn allocatedBy(comptime work: fn () void) u64 {
    const totals = &struct {
        var totals: [3]u64 = undefined;
    }.totals;
    totals[0] = @call(.never_inline, totalAllocated, .{});
    totals[1] = @call(.never_inline, totalAllocated, .{});
    @call(.never_inline, work, .{});
    totals[2] = @call(.never_inline, totalAllocated, .{});
    return (totals[2] - totals[1]) - (totals[1] - totals[0]);
}

fn totalAllocated() u64 {
    return gc.stats().total_allocated;
}

/// Memory in which the collector must not look unless it is told to: a mapping of its own, between two
/// inaccessible pages, so that the kernel cannot join it with a neighbour that is scanned, such as the
/// zero-initialised data of a library. It is never freed.
pub fn isolatedPages(comptime T: type, count: usize) []T {
    const page = 4096;
    const len = std.mem.alignForward(usize, count * @sizeOf(T), page);
    const all = std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(page), len + 2 * page) catch
        fail("cannot map {d} bytes", .{len});
    for ([_]usize{ 0, page + len }) |offset| {
        const rc = linux.mprotect(all.ptr + offset, page, .{});
        if (linux.errno(rc) != .SUCCESS) fail("cannot protect a page: {t}", .{linux.errno(rc)});
    }
    return @as([*]T, @ptrCast(@alignCast(all.ptr + page)))[0..count];
}

/// Resident set size of this process in bytes.
pub fn residentBytes() usize {
    return statm(1);
}

/// Size of the address space of this process in bytes.
pub fn virtualBytes() usize {
    return statm(0);
}

fn statm(comptime field: usize) usize {
    var buffer: [256]u8 = undefined;
    const fd = linux.open("/proc/self/statm", .{}, 0);
    if (linux.errno(fd) != .SUCCESS) fail("cannot open /proc/self/statm: {t}", .{linux.errno(fd)});
    defer _ = linux.close(@intCast(fd));
    const len = linux.read(@intCast(fd), &buffer, buffer.len);
    if (linux.errno(len) != .SUCCESS) fail("cannot read /proc/self/statm: {t}", .{linux.errno(len)});
    var it = std.mem.tokenizeScalar(u8, buffer[0..len], ' ');
    for (0..field) |_| _ = it.next();
    const pages = std.fmt.parseInt(usize, it.next() orelse "", 10) catch
        fail("cannot parse /proc/self/statm: {s}", .{buffer[0..len]});
    return pages * std.heap.pageSize();
}

/// Allow this process to map only `bytes` more than it has now.
pub fn limitMemory(bytes: usize) void {
    const limit: linux.rlimit = .{ .cur = virtualBytes() + bytes, .max = virtualBytes() + bytes };
    const rc = linux.setrlimit(.AS, &limit);
    if (linux.errno(rc) != .SUCCESS) fail("cannot limit the address space: {t}", .{linux.errno(rc)});
}

/// A small deterministic generator, so that a failure can be reproduced.
pub const Random = struct {
    state: u64,

    pub fn next(r: *Random) u64 {
        r.state +%= 0x9e3779b97f4a7c15;
        var z = r.state;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    pub fn below(r: *Random, limit: usize) usize {
        return @intCast(r.next() % limit);
    }
};

//! Finds every place outside the garbage-collected heap that may hold a pointer into it, and passes it
//! to `Heap.markRange` to be scanned conservatively:
//!
//! * the registers and the stack of the calling thread,
//! * the writable segments of the executable and of all loaded shared objects,
//! * the thread-local variables of the calling thread,
//! * the ranges given to `addRoot`.
//!
//! Collecting while some other stack holds pointers would free live objects, so `canCollect` returns
//! false whenever it cannot prove that the above is complete:
//!
//! * when any other thread exists, no matter who created it (Zig, C, or a direct system call),
//! * when another process shares the address space, as between `vfork` and `exec`,
//! * when the calling code does not run on the stack that the kernel gave to the main thread, but on
//!   the stack of a fiber or on an alternate signal stack,
//! * on targets for which this file has no implementation.
//!
//! What it cannot detect is a suspended fiber: its stack is memory like any other, and has to be given
//! to `addRoot` for as long as the fiber exists. The same is true for the global variables of a shared
//! object that `std.DynLib` loads into a program without libc.

const std = @import("../std.zig");
const builtin = @import("builtin");
const elf = std.elf;
const linux = std.os.linux;
const mem = std.mem;
const Heap = @import("Heap.zig");
const word_size = @sizeOf(usize);
const page_size = std.heap.page_size_min;

/// x86_64 is tested. aarch64 has never run, it is only known to compile with the C backend.
const supported = builtin.os.tag == .linux and word_size == 8 and switch (builtin.cpu.arch) {
    .x86_64, .aarch64 => true,
    else => false,
} and switch (builtin.object_format) {
    .elf, .c => true,
    else => false,
};

const Range = struct { lo: usize, hi: usize };

/// Not a root itself.
var state: struct {
    mutex: std.atomic.Mutex = .unlocked,
    /// Allocated with `std.heap.page_allocator`.
    extra: std.ArrayList(Range) = .empty,
} = .{};

/// Only its address is used, to check that thread-local variables were found.
threadlocal var tls_probe: u8 = 0;

/// Treat every word in `[lo, hi)` as a possible pointer into the heap until `removeRoot(lo)`.
/// Pages in the range that cannot be read are skipped.
pub fn addRoot(lo: usize, hi: usize) void {
    std.debug.assert(lo <= hi);
    lock();
    defer state.mutex.unlock();
    state.extra.append(std.heap.page_allocator, .{ .lo = lo, .hi = hi }) catch
        @panic("out of memory for garbage collection roots");
}

/// Undo the last `addRoot` with this `lo`. Does nothing if there is none.
pub fn removeRoot(lo: usize) void {
    lock();
    defer state.mutex.unlock();
    var i = state.extra.items.len;
    while (i > 0) {
        i -= 1;
        if (state.extra.items[i].lo == lo) {
            _ = state.extra.orderedRemove(i);
            return;
        }
    }
}

fn lock() void {
    while (!state.mutex.tryLock()) std.Thread.yield() catch std.atomic.spinLoopHint();
}

/// Whether `scan` can find all roots. The answer holds until the calling thread returns to its caller:
/// it is the only one, so nothing can change in the meantime.
pub fn canCollect() bool {
    if (!supported) return false;
    return isOnlyThread() and stackTop(stackPointer()) != null and staticRootsAreKnown();
}

/// Call `Heap.markRange` for all roots. `canCollect` must have returned true.
pub noinline fn scan() void {
    if (!supported) return;
    // The caller keeps some of its variables in registers which this function has to preserve. Storing
    // the registers here puts them on the part of the stack that is scanned.
    var registers: [20]usize = @splat(0);
    storeRegisters(&registers);
    defer mem.doNotOptimizeAway(&registers);

    const metadata = Heap.metadataRange();
    const signal_stack = idleSignalStack();
    const skip: []const Range = &.{
        .{ .lo = metadata[0], .hi = metadata[1] },
        .{ .lo = @intFromPtr(&state), .hi = @intFromPtr(&state) + @sizeOf(@TypeOf(state)) },
        signal_stack,
    };

    const sp = @min(stackPointer(), @intFromPtr(&registers));
    markExcept(skip, sp, stackTop(sp) orelse @panic("garbage collection on an unknown stack"));
    _ = forEachStaticRoot(skip, markExcept);
    for (state.extra.items) |range| markExcept(skip, range.lo, range.hi);
}

/// Mark `[lo, hi)` without the parts that are in `skip`.
fn markExcept(skip: []const Range, lo: usize, hi: usize) void {
    for (skip, 1..) |hole, next| {
        if (hole.lo >= hole.hi or hole.hi <= lo or hole.lo >= hi) continue;
        if (lo < hole.lo) markExcept(skip[next..], lo, hole.lo);
        if (hole.hi < hi) markExcept(skip[next..], hole.hi, hi);
        return;
    }
    markReadable(lo, hi);
}

/// Mark `[lo, hi)` without the pages that cannot be read, for example guard pages.
fn markReadable(lo: usize, hi: usize) void {
    const end = mem.alignBackward(usize, hi, word_size);
    var start = mem.alignForward(usize, lo, word_size);
    var page = mem.alignBackward(usize, start, page_size);
    while (page < end) : (page += page_size) {
        if (isReadable(page)) continue;
        if (start < page) Heap.markRange(start, page);
        start = page + page_size;
    }
    if (start < end) Heap.markRange(start, end);
}

/// Asks the kernel to read a signal set from `address`. It does so before it notices that the
/// operation is not valid, so this never changes the signal mask.
fn isReadable(address: usize) bool {
    const invalid_operation = std.math.maxInt(u32);
    const rc = linux.syscall4(.rt_sigprocmask, invalid_operation, address, 0, linux.NSIG / 8);
    return linux.errno(rc) != .FAULT;
}

/// Whether no other thread or process has access to this address space.
fn isOnlyThread() bool {
    // This never changes anything. For a process with a single thread that does not share its memory it
    // succeeds without effect, for all others it is invalid.
    switch (linux.errno(linux.unshare(linux.CLONE.VM))) {
        .SUCCESS => return true,
        .INVAL => return false,
        // Some containers do not allow this system call.
        else => {},
    }
    // One link for each thread, and two that every directory has.
    var stat: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, "/proc/self/task", 0, .{ .NLINK = true }, &stat);
    return linux.errno(rc) == .SUCCESS and stat.mask.NLINK and stat.nlink == 3;
}

/// Returns an address above all stack frames of the main thread, or null if `sp` is not in its stack.
fn stackTop(sp: usize) ?usize {
    // The kernel stores these random bytes at the start of the stack, above the arguments of the program
    // and thus above the frame of its first function.
    const top = mem.alignBackward(usize, auxiliaryValue(elf.AT.RANDOM), word_size);
    if (sp >= top) return null;
    // Every other stack is separated from this one by unmapped memory, for which `msync` returns an
    // error. It has no other effect with this flag, and unlike an access does not extend the stack.
    const bottom = mem.alignBackward(usize, sp, std.heap.pageSize());
    const rc = linux.msync(@ptrFromInt(bottom), top - bottom, linux.MSF.ASYNC);
    return if (linux.errno(rc) == .SUCCESS) top else null;
}

/// The memory of the alternate signal stack of this thread, which holds nothing of interest between
/// signals. By default `std.start` reserves a large thread-local variable for it.
fn idleSignalStack() Range {
    var stack: linux.stack_t = undefined;
    if (linux.errno(linux.sigaltstack(null, &stack)) != .SUCCESS or
        stack.flags & (linux.SS.ONSTACK | linux.SS.DISABLE) != 0) return .{ .lo = 0, .hi = 0 };
    return .{ .lo = @intFromPtr(stack.sp), .hi = @intFromPtr(stack.sp) + stack.size };
}

/// Checks that global and thread-local variables are where they are expected, using two of this file.
fn staticRootsAreKnown() bool {
    const Search = struct {
        addresses: [2]usize,
        found: [2]bool = .{ false, false },

        fn visit(search: *@This(), lo: usize, hi: usize) void {
            for (search.addresses, &search.found) |address, *found| {
                if (lo <= address and address < hi) found.* = true;
            }
        }
    };
    var search: Search = .{ .addresses = .{ @intFromPtr(&state), @intFromPtr(&tls_probe) } };
    return forEachStaticRoot(&search, Search.visit) and search.found[0] and search.found[1];
}

/// Calls `visit` for the writable segments of every loaded object, and for the memory of its
/// thread-local variables in this thread. Returns false if the objects cannot be enumerated.
fn forEachStaticRoot(context: anytype, comptime visit: fn (@TypeOf(context), lo: usize, hi: usize) void) bool {
    const Context = @TypeOf(context);
    const visitObject = struct {
        fn visitObject(ctx: Context, base: usize, phdrs: []const elf.ElfN.Phdr, tls: usize) void {
            // The initial values of thread-local variables are in a writable segment, but are only read.
            var image: Range = .{ .lo = 0, .hi = 0 };
            for (phdrs) |phdr| if (phdr.type == .TLS) {
                image = .{ .lo = base +% phdr.vaddr, .hi = base +% phdr.vaddr + phdr.filesz };
                if (tls != 0) visit(ctx, tls, tls + phdr.memsz);
            };
            for (phdrs) |phdr| if (phdr.type == .LOAD and phdr.flags.W) {
                const lo = base +% phdr.vaddr;
                const hi = lo + phdr.memsz;
                if (lo <= image.lo and image.hi <= hi) {
                    visit(ctx, lo, image.lo);
                    visit(ctx, image.hi, hi);
                } else visit(ctx, lo, hi);
            };
        }
    }.visitObject;

    if (builtin.link_libc) {
        const Info = extern struct {
            base: usize,
            name: ?[*:0]const u8,
            phdrs: [*]const elf.ElfN.Phdr,
            phnum: u16,
            adds: u64,
            subs: u64,
            tls_module: usize,
            /// Null as long as this thread has not used them, if they are allocated on demand.
            tls: ?*anyopaque,

            fn callback(info: *linux.dl_phdr_info, size: usize, data: ?*anyopaque) callconv(.c) c_int {
                if (size < @sizeOf(@This())) return 1;
                const full: *const @This() = @ptrCast(@alignCast(info));
                const ctx: *const Context = @ptrCast(@alignCast(data));
                visitObject(ctx.*, full.base, full.phdrs[0..full.phnum], @intFromPtr(full.tls));
                return 0;
            }
        };
        return std.c.dl_iterate_phdr(Info.callback, @ptrCast(@constCast(&context))) == 0;
    }

    // The executable. Without libc, its thread-local variables are the only ones.
    const phdrs = programHeaders() orelse return false;
    var base: usize = 0;
    var tls: usize = 0;
    var dynamic: ?usize = null;
    for (phdrs) |phdr| switch (phdr.type) {
        .PHDR => base = @intFromPtr(phdrs.ptr) -% phdr.vaddr,
        .DYNAMIC => dynamic = phdr.vaddr,
        .TLS => if (!builtin.single_threaded) {
            const alignment = @max(phdr.@"align", 1);
            tls = switch (builtin.cpu.arch) {
                .x86_64 => threadPointer() - mem.alignForward(usize, phdr.memsz, alignment),
                .aarch64 => threadPointer() + mem.alignForward(usize, 2 * word_size, alignment),
                else => comptime unreachable,
            };
        },
        else => {},
    };
    visitObject(context, base, phdrs, tls);
    if (builtin.link_mode == .static) return true;

    // Shared objects, from the list that the dynamic linker keeps for debuggers.
    const entries: [*]const elf.ElfN.Dyn = @ptrFromInt(base +% (dynamic orelse return true));
    var i: usize = 0;
    while (entries[i].tag.dt != .DEBUG) : (i += 1) if (entries[i].tag.dt == .NULL) return false;
    const debug: *const Debug = @ptrFromInt(if (entries[i].val == 0) return false else entries[i].val);
    var next = debug.objects;
    while (next) |object| : (next = object.next) {
        if (object.base == base) continue;
        if (!isReadable(object.base)) return false;
        const ehdr: *const elf.ElfN.Ehdr = @ptrFromInt(object.base);
        if (!mem.eql(u8, &ehdr.ident.magic, elf.MAGIC)) return false;
        const object_phdrs: [*]const elf.ElfN.Phdr = @ptrFromInt(object.base + ehdr.phoff);
        visitObject(context, object.base, object_phdrs[0..ehdr.phnum], 0);
    }
    return true;
}

/// What the dynamic linker tells debuggers.
const Debug = extern struct {
    version: c_int,
    objects: ?*const Object,

    const Object = extern struct {
        base: usize,
        name: [*:0]const u8,
        dynamic: ?*const anyopaque,
        next: ?*const Object,
    };
};

fn programHeaders() ?[]const elf.ElfN.Phdr {
    const address = auxiliaryValue(elf.AT.PHDR);
    if (address == 0 or auxiliaryValue(elf.AT.PHENT) != @sizeOf(elf.ElfN.Phdr)) return null;
    return @as([*]const elf.ElfN.Phdr, @ptrFromInt(address))[0..auxiliaryValue(elf.AT.PHNUM)];
}

/// Returns zero if there is no such value.
fn auxiliaryValue(index: u32) usize {
    if (builtin.link_libc) return std.c.getauxval(index);
    // `std.start` sets the vector. It does not run if this is a library, or if the program has its own
    // entry point.
    if (builtin.output_mode != .Exe or @hasDecl(@import("root"), "_start")) return 0;
    return linux.getauxval(index);
}

inline fn stackPointer() usize {
    return switch (builtin.cpu.arch) {
        .x86_64 => asm volatile ("movq %%rsp, %[sp]"
            : [sp] "=r" (-> usize),
        ),
        .aarch64 => asm volatile ("mov %[sp], sp"
            : [sp] "=r" (-> usize),
        ),
        else => comptime unreachable,
    };
}

inline fn threadPointer() usize {
    return switch (builtin.cpu.arch) {
        .x86_64 => asm volatile ("movq %%fs:0, %[tp]"
            : [tp] "=r" (-> usize),
        ),
        .aarch64 => asm volatile ("mrs %[tp], tpidr_el0"
            : [tp] "=r" (-> usize),
        ),
        else => comptime unreachable,
    };
}

/// Store at least all registers that a function has to preserve for its caller. All others are already
/// on the stack if they are in use.
inline fn storeRegisters(registers: *[20]usize) void {
    switch (builtin.cpu.arch) {
        .x86_64 => asm volatile (
            \\ movq %%rbx, (%%rax)
            \\ movq %%rbp, 8(%%rax)
            \\ movq %%r12, 16(%%rax)
            \\ movq %%r13, 24(%%rax)
            \\ movq %%r14, 32(%%rax)
            \\ movq %%r15, 40(%%rax)
            :
            : [registers] "{rax}" (registers),
            : .{ .memory = true }),
        .aarch64 => asm volatile (
            \\ stp x19, x20, [%[registers]]
            \\ stp x21, x22, [%[registers], #16]
            \\ stp x23, x24, [%[registers], #32]
            \\ stp x25, x26, [%[registers], #48]
            \\ stp x27, x28, [%[registers], #64]
            \\ stp x29, x30, [%[registers], #80]
            \\ stp d8, d9, [%[registers], #96]
            \\ stp d10, d11, [%[registers], #112]
            \\ stp d12, d13, [%[registers], #128]
            \\ stp d14, d15, [%[registers], #144]
            :
            : [registers] "r" (registers),
            : .{ .memory = true }),
        else => comptime unreachable,
    }
}

const testing = std.testing;

/// A joined thread can exist for a little longer from the point of view of the kernel.
fn waitUntilOnlyThread() !void {
    for (0..10_000) |_| {
        if (isOnlyThread()) return;
        std.Thread.yield() catch {};
    }
    return error.SkipZigTest; // The test runner itself has another thread.
}

test "canCollect is false as long as there is a second thread" {
    if (!supported or builtin.single_threaded) return error.SkipZigTest;
    try waitUntilOnlyThread();
    try testing.expect(canCollect());

    const Second = struct {
        ready: std.atomic.Value(bool) = .init(false),
        stop: std.atomic.Value(bool) = .init(false),
        answer: bool = true,

        fn run(second: *@This()) void {
            second.answer = canCollect();
            second.ready.store(true, .release);
            while (!second.stop.load(.acquire)) std.Thread.yield() catch {};
        }
    };
    var second: Second = .{};
    const thread = try std.Thread.spawn(.{}, Second.run, .{&second});
    while (!second.ready.load(.acquire)) std.Thread.yield() catch {};
    const answer = canCollect();
    second.stop.store(true, .release);
    thread.join();
    try testing.expect(!answer);
    try testing.expect(!second.answer);

    try waitUntilOnlyThread();
    try testing.expect(canCollect());
}

test "only the stack of the main thread is accepted" {
    if (!supported) return error.SkipZigTest;
    try waitUntilOnlyThread();
    var local: usize = 0;
    try testing.expect(stackTop(@intFromPtr(&local)).? > @intFromPtr(&local));
    try testing.expect(stackTop(@intFromPtr(&state)) == null);
    const other = try std.heap.page_allocator.alloc(u8, 4 * page_size);
    defer std.heap.page_allocator.free(other);
    try testing.expect(stackTop(@intFromPtr(other.ptr) + 2 * page_size) == null);
}

test "global and thread-local variables are found, code is not" {
    if (!supported) return error.SkipZigTest;
    try waitUntilOnlyThread();
    const S = struct {
        var data: usize = 1;
        var bss: usize = 0;
        threadlocal var tls_data: usize = 1;
        threadlocal var tls_bss: usize = 0;
    };
    const Finder = struct {
        address: usize,
        count: usize = 0,

        fn visit(finder: *@This(), lo: usize, hi: usize) void {
            finder.count += @intFromBool(lo <= finder.address and finder.address < hi);
        }
    };
    for ([_]*const usize{ &S.data, &S.bss, &S.tls_data, &S.tls_bss }) |variable| {
        var finder: Finder = .{ .address = @intFromPtr(variable) };
        try testing.expect(forEachStaticRoot(&finder, Finder.visit));
        try testing.expectEqual(1, finder.count);
    }
    var finder: Finder = .{ .address = @intFromPtr(&scan) };
    try testing.expect(forEachStaticRoot(&finder, Finder.visit));
    try testing.expectEqual(0, finder.count);
}

test "addRoot and removeRoot" {
    if (!supported) return error.SkipZigTest;
    try waitUntilOnlyThread();
    const pages = try std.posix.mmap(
        null,
        3 * page_size,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    defer std.posix.munmap(pages);
    // The page in the middle cannot be read and has to be skipped.
    try testing.expectEqual(.SUCCESS, linux.errno(linux.mprotect(pages.ptr + page_size, page_size, .{})));
    try testing.expect(isReadable(@intFromPtr(pages.ptr)));
    try testing.expect(!isReadable(@intFromPtr(pages.ptr) + page_size));

    const lo = @intFromPtr(pages.ptr);
    const before = state.extra.items.len;
    addRoot(lo, lo + page_size);
    addRoot(lo, lo + pages.len);
    Heap.collect();
    removeRoot(lo);
    try testing.expectEqual(before + 1, state.extra.items.len);
    try testing.expectEqual(lo + page_size, state.extra.items[before].hi);
    removeRoot(lo);
    removeRoot(lo);
    try testing.expectEqual(before, state.extra.items.len);
}

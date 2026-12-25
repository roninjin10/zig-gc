//! Computes at comptime which words of a type may hold pointers into the garbage-collected heap.
//!
//! The collector recognizes a pointer only by its address, stored in a word whose own address is a
//! multiple of the word size. A map lists the words that may contain such an address:
//!
//! * Pointers of every kind, also to `anyopaque` and to zero-size types, since the address can come
//!   back through `@ptrCast` or `@fieldParentPtr`. Of a slice, only the pointer and not the length.
//!   Function pointers are not listed: code is never in the garbage-collected heap.
//! * `usize` and `isize`, which are what `@intFromPtr` returns and the only way to keep an address
//!   in a `bitpack`; also non-exhaustive enums with such a tag.
//! * For a union, tagged or not, every word that is listed for at least one of its fields.
//!
//! All other data has no pointers: other integers, floats, bools, enums, vectors, arrays and structs of
//! them, and also padding, tags and error codes. An address converted to `u64` is hidden from the
//! collector. So is everything in an array or slice of `u8`, which is taken to be text or binary data.
//! A `[]u8` from `gc.alloc`, or a `[n]u8` variable that is moved to the heap, must therefore not be the
//! buffer of a `std.heap.FixedBufferAllocator`, or other raw storage, for values with pointers into the
//! garbage-collected heap. Memory from `gc.allocator` can be used for that, it is scanned conservatively.
//!
//! A type for which this gives no exact answer, or too long a list, is scanned conservatively instead:
//! every word may be a pointer.
//!
//! A pointer that is not stored at a word boundary (`align(1)` fields, a `usize` in the middle of a
//! `bitpack`) is not seen by either kind of scan and does not keep its object alive.

const std = @import("../std.zig");
const builtin = @import("builtin");
const word_size = @sizeOf(usize);

/// The C backend always puts the payload of a union or error union before the tag or error code. The
/// other backends start with whichever has the larger alignment.
const payload_first = builtin.zig_backend == .stage2_c;

pub const Layout = struct {
    kind: enum {
        /// Never scanned.
        no_pointers,
        /// Every word may be a pointer.
        conservative,
        /// Only the words in `ptr_words` may be pointers.
        precise,
    },
    /// Distance between two elements. An object is a run of elements.
    elem_size: usize,
    /// For `precise` only: which words of an element may hold a pointer, in ascending order.
    ptr_words: []const u32,
};

/// A type with more pointer words than this is scanned conservatively. Bounds the size of the maps in
/// the executable and the compile time spent on them.
pub const max_ptr_words = 256;

/// The layout of an object that is a run of one or more `T`.
pub fn of(comptime T: type) *const Layout {
    // An array is a run of its elements, so its length does not matter.
    const Elem = ArrayBase(T);
    return &struct {
        const layout = compute(if (@sizeOf(T) == 0) T else Elem);
    }.layout;
}

fn compute(comptime T: type) Layout {
    @setEvalBranchQuota(1_000_000);
    const size = @sizeOf(T);
    var map: Map = .{};
    map.add(T, 0);
    // In a run of such elements the pointers would be in different words of each element.
    if (size % word_size != 0 and map.mayHoldPointers()) map.conservative = true;
    if (map.conservative) return .{ .kind = .conservative, .elem_size = size, .ptr_words = &.{} };
    if (map.len == 0) return .{ .kind = .no_pointers, .elem_size = size, .ptr_words = &.{} };
    const words = map.words[0..map.len].*;
    return .{ .kind = .precise, .elem_size = size, .ptr_words = &words };
}

/// The words of one element that may hold pointers. Only used at comptime.
const Map = struct {
    /// Sorted, without duplicates.
    words: [max_ptr_words]u32 = undefined,
    len: usize = 0,
    /// Set when the list is not known to be complete.
    conservative: bool = false,

    fn mayHoldPointers(map: *const Map) bool {
        return map.len != 0 or map.conservative;
    }

    /// Adds the word at `offset` bytes from the start of the element.
    fn addWord(comptime map: *Map, comptime offset: usize) void {
        if (offset % word_size != 0) {
            map.conservative = true;
            return;
        }
        const word = offset / word_size;
        var i = map.len;
        while (i > 0 and map.words[i - 1] > word) i -= 1;
        if (i > 0 and map.words[i - 1] == word) return;
        if (map.len == max_ptr_words or word > std.math.maxInt(u32)) {
            map.conservative = true;
            return;
        }
        var j = map.len;
        while (j > i) : (j -= 1) map.words[j] = map.words[j - 1];
        map.words[i] = word;
        map.len += 1;
    }

    /// Adds the words of a `T` that is stored at `offset`.
    fn add(comptime map: *Map, comptime T: type, comptime offset: usize) void {
        if (map.conservative) return;
        if (isAddress(T)) return map.addWord(offset);
        switch (@typeInfo(T)) {
            .void, .bool, .noreturn, .int, .float, .error_set, .@"enum" => {},
            .type, .comptime_float, .comptime_int, .undefined, .null, .enum_literal, .@"fn" => {},
            .pointer => |pointer| if (!isFunction(pointer.child)) map.addWord(offset),
            .@"anyframe" => map.addWord(offset),
            // The payload is always first.
            .optional => |optional| map.add(optional.child, offset),
            .error_union => |error_union| map.addErrorUnion(error_union.payload, offset),
            .array => |array| map.addArray(T, array.child, offset),
            // Elements of the size of a word are stored like those of an array.
            .vector => |vector| if (isAddress(vector.child) or @typeInfo(vector.child) == .pointer or
                @typeInfo(vector.child) == .optional) map.addElements(vector.child, vector.len, offset),
            .@"struct" => |info| switch (info.layout) {
                .auto, .@"extern" => {
                    for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                        if (attrs.@"comptime" or @sizeOf(Field) == 0) continue;
                        map.add(Field, offset + @offsetOf(T, name));
                    }
                },
                .@"bitpack" => map.addBits(T, offset * 8),
            },
            .@"union" => |info| switch (info.layout) {
                .auto, .@"extern" => map.addUnion(T, info, offset),
                .@"bitpack" => map.addBits(T, offset * 8),
            },
            .@"opaque", .frame, .spirv => map.conservative = true,
        }
    }

    fn addErrorUnion(comptime map: *Map, comptime Payload: type, comptime offset: usize) void {
        if (@typeInfo(Payload) == .noreturn or @sizeOf(Payload) == 0) return;
        // The part with the larger alignment comes first, and the payload if they are equal.
        const payload_offset = if (payload_first or @alignOf(Payload) >= @alignOf(anyerror))
            0
        else
            std.mem.alignForward(usize, @sizeOf(anyerror), @alignOf(Payload));
        map.add(Payload, offset + payload_offset);
    }

    fn addArray(comptime map: *Map, comptime Array: type, comptime Child: type, comptime offset: usize) void {
        if (@sizeOf(Array) == 0) return;
        const Elem = ArrayBase(Child);
        map.addElements(Elem, @divExact(@sizeOf(Array), @sizeOf(Elem)), offset);
    }

    fn addElements(comptime map: *Map, comptime Elem: type, comptime len: usize, comptime offset: usize) void {
        if (len == 0 or @sizeOf(Elem) == 0) return;
        // Look at one element first: most arrays have no pointers, whatever their length.
        var elem: Map = .{};
        elem.add(Elem, 0);
        if (!elem.mayHoldPointers()) return;
        const uneven = len > 1 and @sizeOf(Elem) % word_size != 0;
        if (elem.conservative or uneven or elem.len > max_ptr_words / len) {
            map.conservative = true;
            return;
        }
        for (0..len) |i| map.add(Elem, offset + i * @sizeOf(Elem));
    }

    fn addUnion(
        comptime map: *Map,
        comptime Union: type,
        comptime info: std.lang.Type.Union,
        comptime offset: usize,
    ) void {
        if (@sizeOf(Union) == 0) return;
        var payload_size = 0;
        var payload_align = 1;
        for (info.field_types, info.field_attrs) |Field, attrs| {
            if (@typeInfo(Field) == .noreturn) continue;
            payload_size = @max(payload_size, @sizeOf(Field));
            payload_align = @max(payload_align, attrs.@"align" orelse @alignOf(Field));
        }
        // All fields are at the same offset. It is not zero if a tag comes first, which is the case if
        // the tag has at least the alignment of the fields.
        const payload_offset: ?usize = if (info.tag_type) |Tag| at: {
            const end = std.mem.alignForward(usize, @sizeOf(Tag) + payload_size, @alignOf(Union));
            if (@sizeOf(Union) != end) break :at null;
            break :at if (!payload_first and @alignOf(Tag) >= payload_align) @sizeOf(Tag) else 0;
        } else at: {
            // There may be a hidden tag for safety checks. Its type is unknown, but at most a `u32`.
            const has_tag = @sizeOf(Union) != std.mem.alignForward(usize, payload_size, payload_align);
            break :at if (payload_first or !has_tag or payload_align >= word_size) 0 else null;
        };
        for (info.field_types) |Field| {
            if (@typeInfo(Field) == .noreturn) continue;
            if (payload_offset) |at| {
                map.add(Field, offset + at);
            } else {
                var field: Map = .{};
                field.add(Field, 0);
                if (field.mayHoldPointers()) map.conservative = true;
            }
        }
    }

    /// Adds the words of a `T` that is part of a `bitpack`, `bit_offset` bits from the start of the
    /// element.
    fn addBits(comptime map: *Map, comptime T: type, comptime bit_offset: usize) void {
        if (isAddress(T)) {
            // The first field is in the least significant bits.
            if (builtin.cpu.arch.endian() == .little and bit_offset % 8 == 0) {
                map.addWord(bit_offset / 8);
            } else {
                map.conservative = true;
            }
            return;
        }
        switch (@typeInfo(T)) {
            .@"struct" => |info| for (info.field_names, info.field_types) |name, Field| {
                map.addBits(Field, bit_offset + @bitOffsetOf(T, name));
            },
            .@"union" => |info| for (info.field_types) |Field| map.addBits(Field, bit_offset),
            else => {},
        }
    }
};

/// Whether `T` is a number that is used for addresses.
fn isAddress(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int => T == usize or T == isize,
        .@"enum" => |info| info.mode == .nonexhaustive and isAddress(info.tag_type),
        else => false,
    };
}

/// Asking for the `@typeInfo` of a type resolves its fields and their default values, which must not
/// happen merely because there is a pointer to it. The name rules out everything but functions.
fn isFunction(comptime T: type) bool {
    const name = @typeName(T);
    if (!std.mem.startsWith(u8, name, "fn (") and !std.mem.startsWith(u8, name, "noinline fn (")) return false;
    return @typeInfo(T) == .@"fn";
}

fn ArrayBase(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .array => |array| ArrayBase(array.child),
        else => T,
    };
}

const testing = std.testing;

/// The words of a `T` that really hold a pointer, found by taking the address of every field.
const Oracle = struct {
    base: usize,
    words: std.StaticBitSet(4096) = .empty,

    fn record(oracle: *Oracle, address: usize) !void {
        try testing.expectEqual(0, (address - oracle.base) % word_size);
        oracle.words.set((address - oracle.base) / word_size);
    }

    fn walk(oracle: *Oracle, comptime T: type, ptr: anytype) !void {
        if (comptime isAddress(T)) return oracle.record(@intFromPtr(ptr));
        switch (@typeInfo(T)) {
            .pointer => |info| switch (info.size) {
                .slice => try oracle.record(@intFromPtr(&ptr.ptr)),
                else => if (@typeInfo(info.child) != .@"fn") try oracle.record(@intFromPtr(ptr)),
            },
            .optional => |info| {
                ptr.* = sample(info.child);
                try oracle.walk(info.child, &ptr.*.?);
            },
            .error_union => |info| {
                ptr.* = sample(info.payload);
                if (ptr.*) |*payload| try oracle.walk(info.payload, payload) else |_| unreachable;
            },
            // Walking over many plain numbers would only take time.
            .array => |info| if (comptime @typeInfo(ArrayBase(T)) != .int or isAddress(ArrayBase(T))) {
                for (ptr) |*elem| try oracle.walk(info.child, elem);
            },
            .@"struct" => |info| inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                if (!attrs.@"comptime") try oracle.walk(Field, &@field(ptr, name));
            },
            .@"union" => |info| inline for (info.field_names, info.field_types) |name, Field| {
                if (Field == noreturn) continue;
                ptr.* = @unionInit(T, name, sample(Field));
                try oracle.walk(Field, &@field(ptr, name));
            },
            else => {},
        }
    }

    fn sample(comptime T: type) T {
        switch (@typeInfo(T)) {
            .pointer => |info| {
                const many: [*]align(info.attrs.@"align" orelse 1) u8 = @ptrFromInt(1 << 20);
                return switch (info.size) {
                    .slice => @as([*]info.child, @ptrCast(@alignCast(many)))[0..1],
                    else => @ptrCast(@alignCast(many)),
                };
            },
            .optional => |info| return sample(info.child),
            else => {
                var value: T = undefined;
                @memset(std.mem.asBytes(&value), 0);
                return value;
            },
        }
    }
};

fn expectExact(comptime T: type) !void {
    const layout = of(T);
    const Elem = ArrayBase(T);
    var value: Elem = undefined;
    @memset(std.mem.asBytes(&value), 0);
    var oracle: Oracle = .{ .base = @intFromPtr(&value) };
    try oracle.walk(Elem, &value);
    errdefer std.debug.print("{s}: {any}\n", .{ @typeName(T), layout.* });
    try testing.expectEqual(@sizeOf(Elem), layout.elem_size);
    const any = oracle.words.count() != 0;
    try testing.expect(layout.kind == @as(@TypeOf(layout.kind), if (any) .precise else .no_pointers));
    try testing.expectEqual(oracle.words.count(), layout.ptr_words.len);
    var it = oracle.words.iterator(.{});
    for (layout.ptr_words) |word| try testing.expectEqual(it.next().?, word);
}

fn expectConservative(comptime T: type) !void {
    try testing.expectEqual(.conservative, of(T).kind);
    try testing.expectEqual(0, of(T).ptr_words.len);
}

fn expectNone(comptime T: type) !void {
    try testing.expectEqual(.no_pointers, of(T).kind);
    try testing.expectEqual(0, of(T).ptr_words.len);
}

const TestNode = struct {
    left: ?*TestNode = null,
    key: u32,
    right: ?*TestNode = null,
    value: []const u8,
    flag: bool,
};

test "numbers and other plain data have no pointers" {
    if (word_size != 8) return error.SkipZigTest; // The types below are made for this size.
    inline for (.{
        u8,
        u64,
        i64,
        f64,
        bool,
        void,
        anyerror,
        u128,
        c_long,
        [1000]u32,
        [8][8]f32,
        @Vector(4, u32),
        enum { a, b },
        enum(usize) { a, b },
        ?u32,
        anyerror!u64,
        struct { u8, u64 },
        extern struct { a: u64 },
        [7]u8,
        struct { a: [4]u8, b: u32 },
        [64]u8,
        [3][16]u8,
        struct { a: [4096]u8, b: enum { c, d }, e: bool, f: f64, g: [9]i8 },
        *const fn (*u8) void,
        ?*const fn () void,
        struct { call: *const fn () void, n: u64 },
        union(enum) { a: u64, b: void },
        extern union { a: u64, b: f64 },
        bitpack struct(u64) { a: u32, b: u32 },
        [0]*u8,
        struct {},
        struct { comptime p: ?*u8 = null },
    }) |T| try expectNone(T);
}

test "maps list exactly the words at the addresses of the pointer fields" {
    const Big = struct { data: [100_000]u32, tail: *u8 };
    inline for (.{
        *u8,
        *const anyopaque,
        [*]u8,
        [*:0]const u8,
        [*c]u8,
        *allowzero u8,
        *align(1) u8,
        *void,
        *[0]u8,
        *struct {},
        *opaque {},
        []u8,
        [:0]const u8,
        []align(64) const u8,
        ?*u8,
        ?[*]u8,
        ?[]u8,
        ?*const anyopaque,
        ?*void,
        usize,
        isize,
        ?usize,
        enum(usize) { _ },
        anyerror!*u8,
        anyerror!?*u8,
        anyerror![]u8,
        anyerror!usize,
        ?anyerror!?[]u8,
        [3]*u8,
        [3:null]?*u8,
        [2][3][]u8,
        TestNode,
        ?TestNode,
        anyerror!TestNode,
        [5]TestNode,
        struct { a: [5]TestNode, b: u8 },
        struct { u8, *u8, u16, []u8 },
        struct { a: u8, b: *u8, c: u64, d: u16, e: usize, f: ?*u8, g: [3]u32, h: *const fn () void },
        extern struct { a: u8, b: *u8, c: u16, d: ?*anyopaque, e: [2][*c]u8, f: usize },
        struct { a: *u8 align(64), b: u8 align(32), c: *u8 },
        struct { a: u8, b: struct { c: u16, d: struct { e: *u8, f: u32 } }, g: ?struct { h: u64, i: *u8 } },
        struct { a: [5]u32, b: ?u64, c: anyerror!?*u8, d: ?u8 },
        struct { a: [12]u32, b: [20]*u8, c: [20]struct { d: u64, e: []u8 } },
        struct { a: u32, b: [30]u8, c: *u8 },
        extern struct { a: u8, b: [30]u8, c: *u8 },
        extern struct { a: [3][5]u8, b: *u8 },
        struct { a: [4096]u8, b: *u8 },
        union(enum) { a: *u8, b: u64, c: struct { d: u64, e: *u8 }, f: void, g: []u8 },
        union(enum(u64)) { a: *u8, b: u64 },
        union(enum(usize)) { a: u8, b: [2]*u8 },
        union(enum) { a: *u8 },
        union(enum) { a: *u8, b: u32 align(32) },
        union(enum) { a: u32, b: noreturn, c: *u8 },
        struct { a: u32, b: union(enum) { c: u8, d: ?*u8 }, e: union(enum(u64)) { f: *u8, g: void } },
        union { a: *u8, b: u64, c: [3]usize },
        extern union { a: *u8, b: u64, c: extern struct { d: u64, e: *u8 } },
        struct { a: u8, b: union { c: u8, d: []u8 }, e: extern union { f: u32, g: [2]*u8 } },
        [max_ptr_words]*u8,
        struct { a: [max_ptr_words]*u8, b: u8 },
        std.ArrayList(u8),
        std.array_hash_map.String(*u8),
        std.atomic.Value(?*u8),
        std.mem.Allocator,
        Big,
        [1_000_000]*u8,
        [100_000][100]TestNode,
    }) |T| try expectExact(T);
    // The C backend does not support the safety check that accesses such a union.
    if (builtin.zig_backend != .stage2_c) try expectExact(union(enum(u128)) { a: *u8, b: u8 });
}

test "conservative fallback" {
    if (word_size != 8) return error.SkipZigTest; // The types below are made for this size.
    const Uneven = extern struct { a: *u8 align(4), b: u32 };
    inline for (.{
        // Pointers that are not at a word boundary, or not always.
        Uneven,
        [2]Uneven,
        struct { a: u32, b: Uneven },
        extern struct { a: u8, b: usize align(1) },
        struct { a: [1_000_000]extern struct { b: u8, c: usize align(1), d: [7]u8 }, e: *u8 },
        // Too many.
        struct { a: [max_ptr_words + 1]*u8 },
        [2]struct { a: [1_000_000]*u8 },
    }) |T| try expectConservative(T);

    // With safety checks there is a hidden tag, which can be at either end.
    const Unaligned = union { a: *u8 align(1), b: u32 align(1) };
    if (@sizeOf(Unaligned) == word_size) {
        try expectExactlyWords(Unaligned, &.{0});
    } else try expectConservative(Unaligned);
}

test "pointers in vectors and bitpacks" {
    if (word_size != 8) return error.SkipZigTest; // The types below are made for this size.
    const Vec = @Vector(4, ?*u8);
    const Outer = struct { a: u8, v: Vec, b: @Vector(2, usize) };
    var target: u8 = 0;
    const needle = @intFromPtr(&target);

    var vec: Outer = undefined;
    @memset(std.mem.asBytes(&vec), 0);
    const pointers: [4]?*u8 = @splat(&target);
    vec.v = pointers;
    vec.b = [2]usize{ needle, needle };
    try expectWordsWith(Outer, &vec, needle, 6);

    const Inner = bitpack struct(u128) { tag: u64, address: usize };
    const Pack = bitpack struct(u256) { a: usize, b: Inner, c: u32, d: u32 };
    var pack: struct { x: u64, p: Pack } = undefined;
    @memset(std.mem.asBytes(&pack), 0);
    pack.p = .{ .a = needle, .b = .{ .tag = 1, .address = needle }, .c = 1, .d = 2 };
    try expectWordsWith(@TypeOf(pack), &pack, needle, 2);
    try expectExactlyWords(bitpack union(u64) { a: usize, b: u64 }, &.{0});

    // Not at a word boundary.
    try expectConservative(bitpack struct(u128) { a: u8, address: usize, b: u56 });
}

fn expectExactlyWords(comptime T: type, words: []const u32) !void {
    try testing.expectEqual(.precise, of(T).kind);
    try testing.expectEqualSlices(u32, words, of(T).ptr_words);
}

/// The map of `T` must list exactly the words of `value` that contain `needle`.
fn expectWordsWith(comptime T: type, value: *const T, needle: usize, count: usize) !void {
    const memory: *const [@sizeOf(T) / word_size]usize = @ptrCast(@alignCast(value));
    var found: usize = 0;
    for (memory, 0..) |word, i| {
        if (word != needle) continue;
        try testing.expect(found < of(T).ptr_words.len);
        try testing.expectEqual(i, of(T).ptr_words[found]);
        found += 1;
    }
    try testing.expectEqual(count, found);
    try testing.expectEqual(count, of(T).ptr_words.len);
}

test "a pointer to a type does not resolve its fields" {
    const Unusable = struct { x: u32 = @compileError("analyzed the default value of an unrelated type") };
    try expectExactlyWords(struct { p: *Unusable }, &.{0});
}

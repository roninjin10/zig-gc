//! Growable containers in garbage-collected memory: `List`, `String`, `Map`, `StringMap`.
//!
//! They keep the names of `std.ArrayList` and `std.hash_map`, with three differences. No function
//! takes an allocator, nothing has to be freed (there is no `deinit`), and running out of memory
//! panics instead of being an error, as it does for every other implicit allocation (see `gc.escape`).
//!
//! What the collector changes about their behavior:
//!
//! * **Pointers and slices into a container never dangle.** A container that outgrows its buffer
//!   moves to a new one and leaves the old one untouched, so a slice taken earlier still reads the old
//!   contents. It is a stale copy from then on: writes to one are not seen through the other. Until
//!   the container moves, both are the same memory. The other side of this: as long as anything refers
//!   to an outgrown buffer, all that was in it stays alive.
//! * **Vacated slots are cleared** (set to zero bytes), so that a container does not keep alive what
//!   was removed from it. A slice that still covers such a slot sees the zero bytes. They are not a
//!   valid value for every type: a slot of a `List(*T)` then holds a null address.
//! * **Copying a `List` copies a view**, like a slice in Go: pointer, length and capacity. Copies share
//!   the buffer until one of them outgrows it. Appending to two copies that share spare capacity writes
//!   both items to the same slot, so the last append wins. Use `List.clone` for an independent list.
//! * **Copying a `Map` copies a reference**, like a map in Go: all copies are the same map. Use
//!   `CustomMap.clone` for an independent map.
//!
//! Elements are kept in buffers of their own type (`gc.alloc(T, n)`) and not behind `gc.allocator`,
//! which does not know the type: a list of bytes is never scanned for pointers, and a list of structs
//! is scanned only where the struct has them.
//!
//! None of these containers may be used by several threads at once without a lock.

const std = @import("../std.zig");
const gc = std.gc;
const assert = std.safety.assert;
const testing = std.testing;

/// A growable, contiguous list of items. The allocator-free counterpart of `std.ArrayList`.
///
/// To hand the contents to someone else, return `items`: there is no `toOwnedSlice` because there is
/// no owner.
pub fn List(comptime T: type) type {
    return struct {
        /// The contents. May be read, written, sliced and kept freely; see the top of this file for
        /// what a kept slice sees after the list changes. Shorten the list with `resize` or `pop`
        /// rather than by assigning `items.len`, which leaves the dropped items reachable.
        ///
        /// `.{ .items = slice }` makes a list of an existing slice without copying it. The first
        /// append then moves to a new buffer.
        items: []T = &.{},
        /// How many items fit without moving to a new buffer.
        capacity: usize = 0,

        const Self = @This();

        /// A list without items. Does not allocate.
        pub const empty: Self = .{};

        /// Add `item` at the end. Amortized O(1).
        pub fn append(self: *Self, item: T) void {
            const len = self.items.len;
            if (len >= self.capacity) self.grow(addLen(len, 1));
            self.items.len = len + 1;
            self.items[len] = item;
        }

        /// Add a copy of `items` at the end. They may be a part of this list.
        pub fn appendSlice(self: *Self, items: []const T) void {
            const len = self.items.len;
            const new_len = addLen(len, items.len);
            if (new_len > self.capacity) self.grow(new_len);
            self.items.len = new_len;
            // Not `@memcpy`: a copy of this list may have put `items` into our spare capacity.
            @memmove(self.items[len..], items);
        }

        /// Insert `item` before `items[index]`, or at the end if `index` is the length. O(n).
        /// Asserts that `index` is not greater than the length.
        pub fn insert(self: *Self, index: usize, item: T) void {
            const len = self.items.len;
            assert(index <= len);
            if (len >= self.capacity) self.grow(addLen(len, 1));
            self.items.len = len + 1;
            @memmove(self.items[index + 1 ..], self.items[index..len]);
            self.items[index] = item;
        }

        /// Remove and return `items[index]`, moving all later items down by one. O(n).
        /// Asserts that `index` is in bounds.
        pub fn orderedRemove(self: *Self, index: usize) T {
            const removed = self.items[index];
            @memmove(self.items[index .. self.items.len - 1], self.items[index + 1 ..]);
            self.dropLast();
            return removed;
        }

        /// Remove and return `items[index]`, moving the last item into its place. O(1).
        /// Asserts that `index` is in bounds.
        pub fn swapRemove(self: *Self, index: usize) T {
            const removed = self.items[index];
            self.items[index] = self.items[self.items.len - 1];
            self.dropLast();
            return removed;
        }

        /// Remove and return the last item, or return `null` if the list is empty.
        pub fn pop(self: *Self) ?T {
            if (self.items.len == 0) return null;
            const removed = self.items[self.items.len - 1];
            self.dropLast();
            return removed;
        }

        /// Return the last item without removing it, or `null` if the list is empty.
        pub fn last(self: Self) ?T {
            if (self.items.len == 0) return null;
            return self.items[self.items.len - 1];
        }

        /// Make room for `new_capacity` items in total, so that the list does not move to a new
        /// buffer until it is longer than that.
        pub fn ensureTotalCapacity(self: *Self, new_capacity: usize) void {
            if (new_capacity > self.capacity) self.grow(@max(new_capacity, self.items.len));
        }

        /// Set the length. New items are zero bytes; if that is not a valid `T`, assign them before
        /// reading them. Dropped items are cleared.
        pub fn resize(self: *Self, new_len: usize) void {
            const len = self.items.len;
            if (new_len <= len) return self.truncate(new_len);
            if (new_len > self.capacity) {
                self.grow(new_len); // to zeroed memory
            } else {
                // Another copy of this list may have written here.
                clearSlots(T, self.items.ptr[len..new_len]);
            }
            self.items.len = new_len;
        }

        /// Remove all items and let go of the buffer. O(1). Slices of the old contents stay intact.
        pub fn clear(self: *Self) void {
            self.* = .empty;
        }

        /// Remove all items but keep the buffer for reuse. Clears the items, also as seen by slices of
        /// the old contents and by copies of this list.
        pub fn clearRetainingCapacity(self: *Self) void {
            self.truncate(0);
        }

        /// Return a list with the same items in a buffer of its own.
        pub fn clone(self: Self) Self {
            return .{ .items = gc.dupe(T, self.items), .capacity = self.items.len };
        }

        /// Return a new slice with the contents of `slices` one after the other.
        pub fn concat(slices: []const []const T) []T {
            return join(&.{}, slices);
        }

        /// Return a new slice with the contents of `slices` and a `separator` between each two.
        pub fn join(separator: []const T, slices: []const []const T) []T {
            var len: usize = 0;
            for (slices, 0..) |slice, i| {
                if (i != 0) len = addLen(len, separator.len);
                len = addLen(len, slice.len);
            }
            const result = gc.alloc(T, len);
            var end: usize = 0;
            for (slices, 0..) |slice, i| {
                if (i != 0) {
                    @memcpy(result[end..][0..separator.len], separator);
                    end += separator.len;
                }
                @memcpy(result[end..][0..slice.len], slice);
                end += slice.len;
            }
            return result;
        }

        /// Append formatted text; see `std.Io.Writer.print`. Only for lists of `u8`.
        ///
        /// `args` may refer to the contents of this list. Panics if a custom `format` method fails.
        pub fn print(self: *Self, comptime fmt: []const u8, args: anytype) void {
            var w = self.writer();
            w.attach();
            w.interface.print(fmt, args) catch @panic("a format method failed while printing to a std.gc.List");
            w.publish();
        }

        /// Return formatted text in a new slice of exactly the right size. Only for lists of `u8`.
        pub fn allocPrint(comptime fmt: []const u8, args: anytype) []u8 {
            // Short texts, the usual case, are formatted on the stack and allocated once.
            var buffer: [256]u8 = undefined;
            var text: Self = .{ .items = buffer[0..0], .capacity = buffer.len };
            text.print(fmt, args);
            return gc.dupe(u8, text.items);
        }

        /// Return a writer that appends to this list, for functions that take a `*std.Io.Writer`
        /// (use the field `interface`). Only for lists of `u8`.
        ///
        /// As with every buffered writer, the text arrives when `interface.flush` is called. Do not
        /// change the list between a write and the next flush; this panics if it is noticed.
        /// The writer can be used again after a flush.
        pub fn writer(self: *Self) Writer {
            return .{ .list = self, .interface = .{ .buffer = &.{}, .vtable = &Writer.vtable } };
        }

        /// See `writer`. The errors of `std.Io.Writer` never come from this implementation.
        pub const Writer = struct {
            /// The list that is appended to.
            list: *Self,
            /// The generic writer. Its buffer is empty until the first write after a flush. Then it is
            /// the buffer of the list, starting with the text that is already there.
            interface: std.Io.Writer,
            /// Length of the list when `interface` took over its buffer.
            published: usize = 0,

            const vtable: std.Io.Writer.VTable = if (T == u8)
                .{ .drain = drain, .flush = flush, .rebase = rebase }
            else
                @compileError("only std.gc.String (a List(u8)) can be printed to, not List(" ++ @typeName(T) ++ ")");

            /// Make the written text part of the list, and give the buffer back to it.
            fn publish(w: *Writer) void {
                if (w.interface.buffer.len == 0) return;
                if (w.list.items.len != w.published)
                    @panic("a std.gc.List changed while a Writer had text for it that was not flushed");
                w.list.items = w.interface.buffered();
                w.list.capacity = w.interface.buffer.len;
                w.interface.buffer = &.{};
                w.interface.end = 0;
            }

            /// Take over the buffer of the list.
            fn attach(w: *Writer) void {
                w.published = w.list.items.len;
                w.interface.end = w.list.items.len;
                w.interface.buffer = w.list.items.ptr[0..@max(w.list.capacity, w.list.items.len)];
            }

            fn ensureUnusedCapacity(w: *Writer, additional: usize) void {
                if (w.interface.buffer.len == 0) w.attach();
                const needed = addLen(w.interface.end, additional);
                if (needed <= w.interface.buffer.len) return;
                const new_capacity = growCapacity(needed);
                w.interface.buffer = moveTo(new_capacity, w.interface.buffered()).ptr[0..new_capacity];
            }

            fn drain(interface: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
                const w: *Writer = @alignCast(@fieldParentPtr("interface", interface));
                const count = std.Io.Writer.countSplat(data, splat);
                w.ensureUnusedCapacity(count);
                for (data[0 .. data.len - 1]) |bytes| {
                    @memcpy(interface.buffer[interface.end..][0..bytes.len], bytes);
                    interface.end += bytes.len;
                }
                const pattern = data[data.len - 1];
                for (0..splat) |_| {
                    @memcpy(interface.buffer[interface.end..][0..pattern.len], pattern);
                    interface.end += pattern.len;
                }
                return count;
            }

            fn flush(interface: *std.Io.Writer) std.Io.Writer.Error!void {
                const w: *Writer = @alignCast(@fieldParentPtr("interface", interface));
                w.publish();
            }

            fn rebase(interface: *std.Io.Writer, preserve: usize, capacity: usize) std.Io.Writer.Error!void {
                const w: *Writer = @alignCast(@fieldParentPtr("interface", interface));
                // The buffer always starts with the whole text, so everything is preserved.
                w.ensureUnusedCapacity(@max(capacity, addLen(preserve, capacity) -| interface.end));
            }
        };

        fn dropLast(self: *Self) void {
            self.items.len -= 1;
            clearSlot(T, &self.items.ptr[self.items.len]);
        }

        /// Drop the items from `new_len` on.
        fn truncate(self: *Self, new_len: usize) void {
            clearSlots(T, self.items[new_len..]);
            self.items.len = new_len;
        }

        /// Move to a new buffer with room for `minimum` items and more.
        fn grow(self: *Self, minimum: usize) void {
            @branchHint(.cold);
            const new_capacity = growCapacity(minimum);
            self.items = moveTo(new_capacity, self.items);
            self.capacity = new_capacity;
        }

        /// Copy `items` to the start of a new buffer. The rest of it is zero.
        fn moveTo(new_capacity: usize, items: []const T) []T {
            const buffer = gc.alloc(T, new_capacity);
            @memcpy(buffer[0..items.len], items);
            return buffer[0..items.len];
        }

        /// The capacity to allocate when `minimum` items are needed: the same as `std.ArrayList`.
        const growCapacity = std.ArrayList(T).growCapacity;
    };
}

/// A growable string of bytes: a `List(u8)`, which has text functions such as `print`, `writer`,
/// `concat`, `join` and `allocPrint`. The text itself is `items`.
pub const String = List(u8);

/// A hash map from `K` to `V`. The allocator-free counterpart of `std.hash_map.Auto`; see `CustomMap`
/// for the functions.
///
/// Keys are compared by value, and pointers by address (addresses never change, since the collector
/// does not move objects). Use `StringMap` for keys that are text, and `CustomMap` for keys that
/// contain slices.
pub fn Map(comptime K: type, comptime V: type) type {
    if (K == []const u8 or K == []u8)
        @compileError("use std.gc.StringMap(" ++ @typeName(V) ++ ") for keys that are text");
    return CustomMap(K, V, std.hash_map.AutoContext(K));
}

/// A hash map from text to `V`. The allocator-free counterpart of `std.hash_map.String`; see
/// `CustomMap` for the functions.
///
/// Keys are **not** copied, as in `std.hash_map.String`. The map keeps the bytes of a key alive (if
/// they are garbage-collected memory), so a key never dangles. But the bytes must not change while
/// they are a key. Copy a key that is in a buffer you reuse, and only when it is new:
///
///     const entry = map.getOrPut(line);
///     if (!entry.found_existing) entry.key_ptr.* = std.gc.dupe(u8, line);
///
/// The same is useful for a short key within a large text, which would keep the whole text alive.
pub fn StringMap(comptime V: type) type {
    return CustomMap([]const u8, V, std.hash_map.StringContext);
}

/// A hash map with the hash and equality functions of `Context`, which must be a zero-size type with
/// `hash(Context, K) u64` and `eql(Context, K, K) bool`, as for `std.hash_map.Custom`.
///
/// A map is a reference: copies of it are the same map. The exception is a map to which nothing was
/// ever added. It has no table to share yet, so a copy made at that point is a separate map. Call
/// `ensureTotalCapacity(0)` first if a new, empty map must be shared.
///
/// Entries are in no particular order. The map may be changed during iteration; see `Iterator`.
pub fn CustomMap(comptime K: type, comptime V: type, comptime Context: type) type {
    if (@sizeOf(Context) != 0)
        @compileError("the context of a std.gc.CustomMap must have no state, but " ++ @typeName(Context) ++ " has");
    return struct {
        /// The entries, shared by all copies of this map. Private.
        table: ?*Table = null,

        const Self = @This();

        /// A map without entries. Does not allocate.
        pub const empty: Self = .{};

        /// Pointers to a key and its value in the map. The key must not be changed to a different one.
        ///
        /// They stay valid memory forever, but adding entries may move the map to new memory. After
        /// that they point to a stale copy.
        pub const Entry = struct { key_ptr: *K, value_ptr: *V };

        /// The result of `getOrPut`; see `Entry` for the pointers.
        pub const GetOrPutResult = struct { key_ptr: *K, value_ptr: *V, found_existing: bool };

        /// Add an entry, or replace the value if the key is present (the old key stays).
        pub fn put(self: *Self, key: K, value: V) void {
            self.getOrPut(key).value_ptr.* = value;
        }

        /// Return a copy of the value for `key`, or `null`.
        pub fn get(self: Self, key: K) ?V {
            return if (self.getPtr(key)) |value_ptr| value_ptr.* else null;
        }

        /// Return a pointer to the value for `key`, or `null`. See `Entry` for how long it is current.
        pub fn getPtr(self: Self, key: K) ?*V {
            const table = self.table orelse return null;
            const index = table.slots.find(key) orelse return null;
            return &table.slots.values[index];
        }

        /// Return whether there is an entry for `key`.
        pub fn contains(self: Self, key: K) bool {
            return self.getPtr(key) != null;
        }

        /// Find the entry for `key`, or add one. The value of a new entry is zero bytes; assign it.
        pub fn getOrPut(self: *Self, key: K) GetOrPutResult {
            const table = self.table orelse self.createTable();
            const index, const found_existing = table.findOrAdd(key);
            return .{
                .key_ptr = &table.slots.keys[index],
                .value_ptr = &table.slots.values[index],
                .found_existing = found_existing,
            };
        }

        /// Find the entry for `key`, or add one with `value`.
        pub fn getOrPutValue(self: *Self, key: K, value: V) GetOrPutResult {
            const entry = self.getOrPut(key);
            if (!entry.found_existing) entry.value_ptr.* = value;
            return entry;
        }

        /// Remove the entry for `key` and clear its memory. Return whether there was one.
        pub fn remove(self: *Self, key: K) bool {
            const table = self.table orelse return false;
            const index = table.slots.find(key) orelse return false;
            table.removeAt(index);
            return true;
        }

        /// Return the number of entries.
        pub fn count(self: Self) usize {
            return if (self.table) |table| table.count else 0;
        }

        /// Make room for `new_capacity` entries in total, so that adding entries does not move the map
        /// to new memory before it has that many. (If entries are also removed, it may move earlier.)
        pub fn ensureTotalCapacity(self: *Self, new_capacity: usize) void {
            const table = self.table orelse self.createTable();
            if (new_capacity -| table.count > table.available) table.reserve(new_capacity);
        }

        /// Remove all entries and let go of their memory. O(1).
        pub fn clear(self: *Self) void {
            if (self.table) |table| table.* = .{};
        }

        /// Remove all entries but keep the memory for reuse. O(capacity).
        pub fn clearRetainingCapacity(self: *Self) void {
            const table = self.table orelse return;
            const slots = table.slots;
            clearSlots(u8, slots.tags);
            clearSlots(K, slots.keys);
            clearSlots(V, slots.values);
            table.* = .{ .slots = slots, .available = maxCount(slots.tags.len) };
        }

        /// Return a new map with the same entries. Keys and values are copied, not what they point to.
        pub fn clone(self: Self) Self {
            var copy: Self = .empty;
            const table = self.table orelse return copy;
            const new_table = copy.createTable();
            new_table.* = .{ .slots = table.slots, .count = table.count };
            new_table.moveTo(slotsFor(table.count));
            return copy;
        }

        /// Return an iterator over the entries.
        pub fn iterator(self: Self) Iterator {
            const table = self.table orelse return .{ .table = &Table.none, .slots = .{} };
            return .{ .table = table, .slots = table.slots };
        }

        /// Return an iterator over pointers to the keys. The keys must not be changed.
        pub fn keyIterator(self: Self) KeyIterator {
            return .{ .entries = self.iterator() };
        }

        /// Return an iterator over pointers to the values.
        pub fn valueIterator(self: Self) ValueIterator {
            return .{ .entries = self.iterator() };
        }

        /// Visits every entry once, in no particular order.
        ///
        /// The map may be changed meanwhile, as in Go: an entry that is removed before it was reached
        /// is not visited, an entry that is added may or may not be visited, and the pointers returned
        /// by `next` are to the map as it is now, also when it has moved to new memory.
        pub const Iterator = struct {
            table: *const Table,
            /// The slots at the start of the iteration, whose order is followed to the end.
            slots: Slots,
            index: usize = 0,

            /// Return the next entry, or `null` at the end.
            pub fn next(it: *Iterator) ?Entry {
                while (it.index < it.slots.tags.len) {
                    const index = it.index;
                    it.index += 1;
                    if (it.slots.tags[index] < tag_used) continue;
                    const now = it.table.slots;
                    // If the map has moved, `it.slots` is a stale copy.
                    const now_index = if (now.tags.ptr == it.slots.tags.ptr)
                        index
                    else
                        now.find(it.slots.keys[index]) orelse continue;
                    return .{ .key_ptr = &now.keys[now_index], .value_ptr = &now.values[now_index] };
                }
                return null;
            }
        };

        /// See `keyIterator`.
        pub const KeyIterator = struct {
            entries: Iterator,

            /// Return a pointer to the next key, or `null` at the end.
            pub fn next(it: *KeyIterator) ?*K {
                return if (it.entries.next()) |entry| entry.key_ptr else null;
            }
        };

        /// See `valueIterator`.
        pub const ValueIterator = struct {
            entries: Iterator,

            /// Return a pointer to the next value, or `null` at the end.
            pub fn next(it: *ValueIterator) ?*V {
                return if (it.entries.next()) |entry| entry.value_ptr else null;
            }
        };

        fn createTable(self: *Self) *Table {
            @branchHint(.cold);
            const table = gc.create(Table);
            table.* = .{};
            self.table = table;
            return table;
        }

        // Open addressing with linear probing. Keys, values and tags are in separate buffers, so that
        // each is scanned according to its own type; tags never are.

        const tag_free = 0;
        const tag_removed = 1;
        /// Tags of used slots are this plus 7 bits of the hash.
        const tag_used = 0x80;

        const Slots = struct {
            /// The length is zero or a power of two. At least one slot is free, which ends a search.
            tags: []u8 = &.{},
            keys: []K = &.{},
            values: []V = &.{},

            fn find(slots: Slots, key: K) ?usize {
                if (slots.tags.len == 0) return null;
                const hash = hashKey(key);
                const tag = usedTag(hash);
                const mask = slots.tags.len - 1;
                var index = @as(usize, @truncate(hash)) & mask;
                while (true) : (index = (index + 1) & mask) {
                    if (slots.tags[index] == tag) {
                        if (eqlKeys(key, slots.keys[index])) return index;
                    } else if (slots.tags[index] == tag_free) return null;
                }
            }

            /// Fill a free slot. Only for a key that is not there, and when no slot has `tag_removed`.
            fn addNew(slots: Slots, key: K, hash: u64) usize {
                const mask = slots.tags.len - 1;
                var index = @as(usize, @truncate(hash)) & mask;
                while (slots.tags[index] != tag_free) index = (index + 1) & mask;
                slots.tags[index] = usedTag(hash);
                slots.keys[index] = key;
                return index;
            }
        };

        const Table = struct {
            slots: Slots = .{},
            count: usize = 0,
            /// How many free slots may still be filled before the map has to move.
            available: usize = 0,

            /// What an iterator of a map without a table refers to.
            const none: Table = .{};

            fn findOrAdd(table: *Table, key: K) struct { usize, bool } {
                if (table.slots.tags.len == 0) table.reserve(1);
                const slots = table.slots;
                const hash = hashKey(key);
                const tag = usedTag(hash);
                const mask = slots.tags.len - 1;
                var index = @as(usize, @truncate(hash)) & mask;
                var removed: ?usize = null;
                while (true) : (index = (index + 1) & mask) {
                    if (slots.tags[index] == tag) {
                        if (eqlKeys(key, slots.keys[index])) return .{ index, true };
                    } else if (slots.tags[index] == tag_free) {
                        break;
                    } else if (slots.tags[index] == tag_removed and removed == null) {
                        removed = index;
                    }
                }

                if (removed) |i| {
                    index = i;
                } else if (table.available != 0) {
                    table.available -= 1;
                } else {
                    table.reserve(addLen(table.count, 1));
                    table.available -= 1;
                    table.count += 1;
                    return .{ table.slots.addNew(key, hash), false };
                }
                table.count += 1;
                slots.tags[index] = tag;
                slots.keys[index] = key;
                return .{ index, false };
            }

            fn removeAt(table: *Table, index: usize) void {
                const slots = table.slots;
                clearSlot(K, &slots.keys[index]);
                clearSlot(V, &slots.values[index]);
                table.count -= 1;

                // A search may only stop here if it would stop at the next slot anyway.
                const mask = slots.tags.len - 1;
                slots.tags[index] = tag_removed;
                if (slots.tags[(index + 1) & mask] != tag_free) return;
                var i = index;
                while (slots.tags[i] == tag_removed) : (i = (i -% 1) & mask) {
                    slots.tags[i] = tag_free;
                    table.available += 1;
                }
            }

            /// Move to new slots, with room for `new_count` entries in total.
            fn reserve(table: *Table, new_count: usize) void {
                @branchHint(.cold);
                const old_len = table.slots.tags.len;
                var new_len = slotsFor(new_count);
                if (new_len <= old_len) {
                    // There is room, but removed slots use it up. If only a few of them do, grow
                    // anyway: otherwise the map would have to move again very soon.
                    new_len = if (new_count > old_len / 2) slotsFor(maxCount(old_len) + 1) else old_len;
                }
                table.moveTo(new_len);
            }

            fn moveTo(table: *Table, new_len: usize) void {
                const old = table.slots;
                const new: Slots = .{
                    .tags = gc.alloc(u8, new_len),
                    .keys = gc.alloc(K, new_len),
                    .values = gc.alloc(V, new_len),
                };
                for (old.tags, 0..) |tag, i| {
                    if (tag < tag_used) continue;
                    new.values[new.addNew(old.keys[i], hashKey(old.keys[i]))] = old.values[i];
                }
                table.slots = new;
                table.available = maxCount(new_len) - table.count;
            }
        };

        fn hashKey(key: K) u64 {
            return Context.hash(undefined, key);
        }

        fn eqlKeys(a: K, b: K) bool {
            return Context.eql(undefined, a, b);
        }

        fn usedTag(hash: u64) u8 {
            // The lowest bits select the slot, so take the highest ones.
            return tag_used | @as(u8, @intCast(hash >> 57));
        }
    };
}

/// The largest number of entries for a map with `len` slots: 80 %, as in `std.hash_map`.
fn maxCount(len: usize) usize {
    return (len / 5) * 4 + ((len % 5) * 4) / 5;
}

/// The number of slots for a map that must hold `count` entries.
fn slotsFor(count: usize) usize {
    const minimum = addLen(count, count / 4 + 1);
    return @max(8, std.math.ceilPowerOfTwo(usize, minimum) catch outOfMemory());
}

/// Like `clearSlots`, for one slot.
fn clearSlot(comptime T: type, slot: *T) void {
    @memset(@as(*[@sizeOf(T)]u8, @ptrCast(slot)), 0);
}

/// Set vacated memory to zero, so that it does not keep anything alive.
fn clearSlots(comptime T: type, slots: []T) void {
    @memset(std.mem.sliceAsBytes(slots), 0);
}

/// Add two lengths. A length that does not fit into a `usize` does not fit into memory either.
fn addLen(a: usize, b: usize) usize {
    return std.math.add(usize, a, b) catch outOfMemory();
}

fn outOfMemory() noreturn {
    @branchHint(.cold);
    @panic("garbage-collected heap is out of memory");
}

test "List: add, remove, read" {
    var list: List(u32) = .empty;
    try testing.expectEqual(null, list.pop());
    try testing.expectEqual(null, list.last());

    for (0..100) |i| list.append(@intCast(i));
    list.appendSlice(&.{ 100, 101 });
    try testing.expectEqual(102, list.items.len);
    for (list.items, 0..) |item, i| try testing.expectEqual(i, item);

    list.resize(5);
    list.insert(0, 10);
    list.insert(3, 11);
    list.insert(7, 12);
    try testing.expectEqualSlices(u32, &.{ 10, 0, 1, 11, 2, 3, 4, 12 }, list.items);
    try testing.expectEqual(0, list.orderedRemove(1));
    try testing.expectEqual(10, list.swapRemove(0));
    try testing.expectEqualSlices(u32, &.{ 12, 1, 11, 2, 3, 4 }, list.items);
    try testing.expectEqual(4, list.orderedRemove(5));
    try testing.expectEqual(3, list.swapRemove(4));
    try testing.expectEqual(2, list.last());
    try testing.expectEqual(2, list.pop());
    try testing.expectEqualSlices(u32, &.{ 12, 1, 11 }, list.items);

    list.resize(5);
    try testing.expectEqualSlices(u32, &.{ 12, 1, 11, 0, 0 }, list.items);
    list.clear();
    try testing.expectEqual(0, list.items.len);
    list.append(7);
    try testing.expectEqualSlices(u32, &.{7}, list.items);
}

test "List: initialization" {
    const Default = struct { a: List(u8) = .empty, b: List(u8) = .{} };
    var default: Default = .{};
    default.a.append('a');
    default.b.append('b');
    try testing.expectEqualStrings("a", default.a.items);
    try testing.expectEqualStrings("b", default.b.items);

    // A list of a slice that has no capacity of its own.
    var array = [_]u8{ 1, 2, 3 };
    var list: List(u8) = .{ .items = &array };
    list.items[0] = 9;
    try testing.expectEqual(9, array[0]);
    list.ensureTotalCapacity(1);
    try testing.expectEqualSlices(u8, &.{ 9, 2, 3 }, list.items);
    list = .{ .items = &array };
    list.append(4);
    list.items[0] = 1;
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, list.items);
    try testing.expectEqualSlices(u8, &.{ 9, 2, 3 }, &array);
}

test "List: a slice taken before the list moved keeps the old contents" {
    var list: List(u32) = .empty;
    list.ensureTotalCapacity(4);
    const capacity = list.capacity;
    for (0..capacity) |i| list.append(@intCast(i));
    const old = list.items;
    try testing.expectEqual(capacity, list.capacity);

    // Within the capacity, both are the same memory.
    list.items[0] = 100;
    try testing.expectEqual(100, old[0]);

    list.append(0);
    try testing.expect(list.items.ptr != old.ptr);
    list.items[0] = 200;
    old[1] = 300;
    try testing.expectEqual(100, old[0]);
    try testing.expectEqual(1, list.items[1]);
    for (0..1000) |i| list.append(@intCast(i));
    gc.collect();
    try testing.expectEqual(100, old[0]);
    try testing.expectEqual(300, old[1]);
    for (old[2..], 2..) |item, i| try testing.expectEqual(i, item);

    // Letting go of the buffer does not change it either.
    const kept = list.items;
    list.clear();
    gc.collect();
    try testing.expectEqual(200, kept[0]);
    try testing.expectEqual(999, kept[kept.len - 1]);
}

test "List: copies share the buffer until one of them moves" {
    var a: List(u8) = .empty;
    a.appendSlice("ab");
    try testing.expect(a.capacity >= 4);
    var b = a;
    a.append('x');
    b.append('y');
    // The last append wins.
    try testing.expectEqualStrings("aby", a.items);
    try testing.expectEqualStrings("aby", b.items);

    b.resize(b.capacity);
    b.append('!');
    b.items[0] = 'B';
    try testing.expectEqualStrings("aby", a.items);

    var c = a.clone();
    c.append('c');
    a.append('a');
    c.items[0] = 'C';
    try testing.expectEqualStrings("Cbyc", c.items);
    try testing.expectEqualStrings("abya", a.items);
}

test "List: vacated slots are cleared" {
    const Item = struct { ptr: ?*const u8, len: usize };
    const byte: u8 = 0;
    const full: Item = .{ .ptr = &byte, .len = 1 };

    const S = struct {
        fn expectCleared(list: List(Item)) !void {
            const spare = list.items.ptr[list.items.len..list.capacity];
            try testing.expect(std.mem.allEqual(u8, std.mem.sliceAsBytes(spare), 0));
        }
    };

    var list: List(Item) = .empty;
    for (0..20) |_| list.append(full);
    try S.expectCleared(list);
    _ = list.pop();
    try S.expectCleared(list);
    _ = list.orderedRemove(3);
    try S.expectCleared(list);
    _ = list.swapRemove(3);
    try S.expectCleared(list);
    _ = list.swapRemove(list.items.len - 1);
    try S.expectCleared(list);
    list.resize(5);
    try testing.expectEqual(5, list.items.len);
    try S.expectCleared(list);
    for (list.items) |item| try testing.expectEqual(full, item);

    // New items are zero even where another copy of the list has written.
    var copy = list;
    copy.append(full);
    list.resize(6);
    try testing.expectEqual(null, list.items[5].ptr);

    const kept = list.items;
    list.clearRetainingCapacity();
    try testing.expectEqual(0, list.items.len);
    try testing.expect(list.capacity != 0);
    try S.expectCleared(list);
    try testing.expectEqual(null, kept[0].ptr);
}

test "List: adding items of the list itself" {
    const Large = struct { data: [20]u64 };
    var list: List(Large) = .empty;
    list.ensureTotalCapacity(8);
    for (0..4) |i| list.append(.{ .data = @splat(i) });
    // `items[2]` moves while it is inserted.
    list.insert(0, list.items[2]);
    try testing.expectEqual(2, list.items[0].data[19]);
    try testing.expectEqual(1, list.items[2].data[0]);
    while (list.items.len < list.capacity) list.append(list.items[0]);
    list.append(list.items[1]);
    try testing.expectEqual(0, list.last().?.data[7]);
    while (list.items.len < list.capacity) list.append(list.items[0]);
    list.insert(1, list.items[4]);
    try testing.expectEqual(3, list.items[1].data[7]);

    var text: String = .empty;
    text.appendSlice("abc");
    for (0..10) |_| text.appendSlice(text.items); // moves several times
    try testing.expectEqual(3 << 10, text.items.len);
    for (text.items, 0..) |c, i| try testing.expectEqual("abc"[i % 3], c);

    // The source overlaps the destination, because a copy has used our spare capacity.
    var a: String = .empty;
    a.appendSlice("ab");
    var b = a;
    b.appendSlice("cdef");
    a.appendSlice(b.items[3..]);
    try testing.expectEqualStrings("abdef", a.items);
}

test "List: zero-size and over-aligned items" {
    var nothing: List(void) = .empty;
    for (0..1000) |_| nothing.append({});
    nothing.appendSlice(&@as([5]void, @splat({})));
    nothing.insert(3, {});
    try testing.expectEqual({}, nothing.pop().?);
    _ = nothing.orderedRemove(0);
    _ = nothing.swapRemove(0);
    try testing.expectEqual(1003, nothing.items.len);
    nothing.resize(std.math.maxInt(usize));
    try testing.expectEqual(std.math.maxInt(usize), nothing.items.len);
    nothing.clearRetainingCapacity();
    nothing.append({});
    try testing.expectEqual(1, nothing.clone().items.len);

    const Aligned = struct { x: u8 align(256) };
    var list: List(Aligned) = .empty;
    for (0..50) |i| list.append(.{ .x = @intCast(i) });
    list.insert(0, .{ .x = 255 });
    try testing.expectEqual(0, @intFromPtr(list.items.ptr) % 256);
    try testing.expectEqual(255, list.orderedRemove(0).x);
    for (list.items, 0..) |*item, i| {
        try testing.expectEqual(0, @intFromPtr(item) % 256);
        try testing.expectEqual(i, item.x);
    }
}

test "List: concat and join" {
    try testing.expectEqualStrings("", String.concat(&.{}));
    try testing.expectEqualStrings("abcd", String.concat(&.{ "ab", "", "cd" }));
    try testing.expectEqualStrings("", String.join(", ", &.{}));
    try testing.expectEqualStrings("a", String.join(", ", &.{"a"}));
    try testing.expectEqualStrings("a, , b", String.join(", ", &.{ "a", "", "b" }));
    try testing.expectEqualSlices(u32, &.{ 1, 0, 2, 3 }, List(u32).join(&.{0}, &.{ &.{1}, &.{ 2, 3 } }));
}

test "String: print" {
    var text: String = .empty;
    text.print("{d}-{s}", .{ 12, "ab" });
    text.append('!');
    text.print("{s}", .{text.items}); // the text itself
    try testing.expectEqualStrings("12-ab!12-ab!", text.items);
    text.clear();
    for (0..500) |i| text.print("{d},", .{i % 10});
    try testing.expectEqual(1000, text.items.len);
    for (0..500) |i| try testing.expectEqual('0' + i % 10, text.items[2 * i]);

    try testing.expectEqualStrings("", String.allocPrint("", .{}));
    const short = String.allocPrint("{d}+{d}", .{ 1, 2 });
    const long = String.allocPrint("{s:->1000}", .{"x"});
    gc.collect();
    try testing.expectEqualStrings("1+2", short);
    try testing.expectEqual(1000, long.len);
    try testing.expectEqual('-', long[0]);
    try testing.expectEqual('x', long[999]);
}

test "String: writer" {
    var text: String = .empty;
    text.appendSlice("json: ");
    var w = text.writer();
    // Nothing is written yet, so the list may change.
    text.appendSlice("> ");
    try std.json.Stringify.value(.{ .a = @as(u8, 1), .b = "x\n", .c = [_]bool{ true, false } }, .{}, &w.interface);
    try w.interface.flush();
    try testing.expectEqualStrings(
        \\json: > {"a":1,"b":"x\n","c":[true,false]}
    , text.items);

    // It can be used again after a flush, also when the list has changed.
    text.clear();
    text.append('<');
    try w.interface.splatByteAll('=', 300);
    try w.interface.writeAll(">");
    (try w.interface.writableArray(2)).* = "ab".*;
    const tail = try w.interface.writableSliceGreedyPreserve(5, 1000);
    try testing.expect(tail.len >= 1000);
    tail[0] = 'c';
    w.interface.advance(1);
    try w.interface.flush();
    text.append('.');
    try testing.expectEqual(1 + 300 + 5, text.items.len);
    try testing.expectEqualStrings("<==", text.items[0..3]);
    try testing.expectEqualStrings("=>abc.", text.items[300..]);
    try w.interface.flush(); // nothing to do

    var source: std.Io.Reader = .fixed("from a reader");
    text.clear();
    try testing.expectEqual(13, try source.streamRemaining(&w.interface));
    try w.interface.flush();
    try testing.expectEqualStrings("from a reader", text.items);
}

test "capacity arithmetic" {
    for ([_]usize{ 8, 16, 32, 64, 1 << 20 }) |len| {
        try testing.expectEqual(len * 4 / 5, maxCount(len));
        try testing.expectEqual(len, slotsFor(maxCount(len)));
        try testing.expectEqual(2 * len, slotsFor(maxCount(len) + 1));
    }
    try testing.expectEqual(8, slotsFor(0));
    // No overflow for any length, and room for one more than was asked for.
    const max = std.math.maxInt(usize);
    try testing.expectEqual((max / 5) * 4, maxCount(max)); // `max` is a multiple of 5
    try testing.expectEqual(max, List(u32).growCapacity(max));
    try testing.expectEqual(max, List(void).growCapacity(1));
}

test "Map: basic use" {
    var map: Map(u32, u32) = .empty;
    try testing.expectEqual(0, map.count());
    try testing.expectEqual(null, map.get(1));
    try testing.expect(!map.contains(1));
    try testing.expect(!map.remove(1));
    map.clear();
    map.clearRetainingCapacity();
    var none = map.iterator();
    try testing.expectEqual(null, none.next());

    for (0..1000) |i| map.put(@intCast(i), @intCast(i * i));
    try testing.expectEqual(1000, map.count());
    for (0..1000) |i| try testing.expectEqual(i * i, map.get(@intCast(i)).?);
    try testing.expectEqual(null, map.get(1000));

    map.put(3, 33);
    try testing.expectEqual(33, map.get(3).?);
    map.getPtr(3).?.* += 1;
    try testing.expectEqual(34, map.get(3).?);
    const old = map.getOrPut(3);
    try testing.expect(old.found_existing);
    try testing.expectEqual(34, old.value_ptr.*);
    try testing.expectEqual(3, old.key_ptr.*);
    const new = map.getOrPut(5000);
    try testing.expect(!new.found_existing);
    try testing.expectEqual(5000, new.key_ptr.*);
    new.value_ptr.* = 1;
    map.getOrPutValue(5000, 7).value_ptr.* += 1;
    map.getOrPutValue(5001, 7).value_ptr.* += 1;
    try testing.expectEqual(2, map.get(5000).?);
    try testing.expectEqual(8, map.get(5001).?);
    try testing.expectEqual(1002, map.count());

    var keys: usize = 0;
    var key_iterator = map.keyIterator();
    while (key_iterator.next()) |key| keys += key.*;
    try testing.expectEqual(999 * 1000 / 2 + 5000 + 5001, keys);
    var values = map.valueIterator();
    while (values.next()) |value| value.* = 0;
    try testing.expectEqual(0, map.get(999).?);

    try testing.expect(map.remove(999));
    try testing.expect(!map.remove(999));
    try testing.expectEqual(1001, map.count());
    map.clear();
    try testing.expectEqual(0, map.count());
    try testing.expectEqual(null, map.get(0));
    map.put(1, 2);
    try testing.expectEqual(2, map.get(1).?);
    map.clearRetainingCapacity();
    try testing.expectEqual(0, map.count());
    try testing.expectEqual(null, map.get(1));
}

/// Apply random operations to a map and to a `std.hash_map`, and compare them.
fn fuzzMap(comptime Context: type, seed: u64, key_count: u32, operations: usize) !void {
    const gpa = testing.allocator;
    var expected: std.hash_map.Auto(u32, u64) = .empty;
    defer expected.deinit(gpa);
    var map: CustomMap(u32, u64, Context) = .empty;
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();

    for (0..operations) |i| {
        const key = random.uintLessThan(u32, key_count);
        // Phases of growing and shrinking.
        const add = random.uintLessThan(u32, 100) < @as(u32, if ((i / 1000) % 2 == 0) 70 else 30);
        if (add) {
            const value = random.int(u64);
            const a = try expected.getOrPut(gpa, key);
            const b = map.getOrPut(key);
            try testing.expectEqual(a.found_existing, b.found_existing);
            if (a.found_existing) {
                try testing.expectEqual(a.value_ptr.*, b.value_ptr.*);
            } else {
                try testing.expectEqual(0, b.value_ptr.*); // also in a slot that was used before
            }
            a.value_ptr.* = value;
            b.value_ptr.* = value;
        } else {
            try testing.expectEqual(expected.remove(key), map.remove(key));
        }
        try testing.expectEqual(expected.count(), map.count());
        if (i % 97 == 0) try testing.expectEqual(expected.get(key), map.get(key));
        if (random.uintLessThan(u32, 5000) == 0) {
            expected.clearRetainingCapacity();
            if (random.boolean()) map.clear() else map.clearRetainingCapacity();
        }
        if (random.uintLessThan(u32, 1000) == 0) map.ensureTotalCapacity(random.uintLessThan(u32, 2 * key_count));
        if (random.uintLessThan(u32, 1000) == 0) map = map.clone();
        if (i % 500 != 0) continue;

        var seen: usize = 0;
        var it = map.iterator();
        while (it.next()) |entry| : (seen += 1) {
            try testing.expectEqual(expected.get(entry.key_ptr.*).?, entry.value_ptr.*);
        }
        try testing.expectEqual(expected.count(), seen);

        // The invariants that keep searches short and make them end.
        const table = map.table orelse continue;
        var used: usize = 0;
        var free: usize = 0;
        for (table.slots.tags) |tag| {
            used += @intFromBool(tag >= 0x80);
            free += @intFromBool(tag == 0);
        }
        try testing.expectEqual(table.count, used);
        const len = table.slots.tags.len;
        try testing.expectEqual(maxCount(len) - table.available, len - free);
    }
}

test "Map: random operations agree with std.hash_map" {
    const Auto = std.hash_map.AutoContext(u32);
    try fuzzMap(Auto, 1, 10, 20_000);
    try fuzzMap(Auto, 2, 300, 20_000);
    try fuzzMap(Auto, 3, 20_000, 20_000);
    // Only four hash values, at the end of the slots: long searches that wrap around.
    const Colliding = struct {
        pub fn hash(_: @This(), key: u32) u64 {
            return @as(u64, std.math.maxInt(u64)) - key % 4;
        }
        pub fn eql(_: @This(), a: u32, b: u32) bool {
            return a == b;
        }
    };
    try fuzzMap(Colliding, 4, 60, 20_000);
}

test "Map: adding and removing does not grow the map" {
    var map: Map(u64, void) = .empty;
    for (0..100) |i| map.put(i, {});
    const len = map.table.?.slots.tags.len;
    for (100..50_000) |i| {
        map.put(i, {});
        try testing.expect(map.remove(i - 100));
    }
    try testing.expectEqual(100, map.count());
    try testing.expect(map.table.?.slots.tags.len <= 2 * len);
    for (50_000 - 100..50_000) |i| try testing.expect(map.contains(i));
}

test "Map: ensureTotalCapacity" {
    var map: Map(u32, u32) = .empty;
    map.ensureTotalCapacity(100);
    const slots = map.table.?.slots.tags.ptr;
    const first = map.getOrPutValue(0, 5).value_ptr;
    for (1..100) |i| map.put(@intCast(i), 0);
    try testing.expectEqual(slots, map.table.?.slots.tags.ptr);
    first.* += 1;
    try testing.expectEqual(6, map.get(0).?);
}

test "Map: a pointer taken before the map moved keeps the old contents" {
    var map: Map(u32, [3]u64) = .empty;
    map.put(1, .{ 1, 2, 3 });
    const old = map.getPtr(1).?;
    for (2..1000) |i| map.put(@intCast(i), @splat(i));
    try testing.expect(old != map.getPtr(1).?);
    map.getPtr(1).?.* = @splat(0);
    gc.collect();
    try testing.expectEqual([3]u64{ 1, 2, 3 }, old.*);
    // A value of the map itself, which moves at some point.
    for (1000..5000) |i| map.put(@intCast(i), map.getPtr(2).?.*);
    try testing.expectEqual([3]u64{ 2, 2, 2 }, map.get(4999).?);
}

test "Map: copies are the same map" {
    var a: Map(u32, u32) = .empty;
    a.put(1, 1);
    var b = a;
    for (2..1000) |i| if (i % 2 == 0) a.put(@intCast(i), 0) else b.put(@intCast(i), 0);
    try testing.expectEqual(999, a.count());
    try testing.expectEqual(999, b.count());
    for (1..1000) |i| try testing.expect(a.contains(@intCast(i)) and b.contains(@intCast(i)));
    var c = a.clone();
    try testing.expect(b.remove(1));
    try testing.expect(!a.contains(1));
    try testing.expect(c.contains(1));
    c.put(5000, 0);
    try testing.expect(!a.contains(5000));
    a.clear();
    try testing.expectEqual(0, b.count());
    try testing.expectEqual(1000, c.count());

    // A map to which nothing was ever added is not shared ...
    var d: Map(u32, u32) = .empty;
    const e = d;
    d.put(1, 1);
    try testing.expectEqual(0, e.count());
    // ... unless it has a table.
    var f: Map(u32, u32) = .empty;
    f.ensureTotalCapacity(0);
    const g = f;
    f.put(1, 1);
    try testing.expectEqual(1, g.count());
}

test "Map: removed entries are cleared" {
    var map: Map(u32, ?*const u32) = .empty;
    const x: u32 = 0;
    for (0..500) |i| map.put(@intCast(i), &x);
    for (0..500) |i| if (i % 3 != 0) try testing.expect(map.remove(@intCast(i)));
    const slots = map.table.?.slots;
    for (slots.tags, slots.keys, slots.values) |tag, key, value| {
        if (tag >= 0x80) {
            try testing.expectEqual(&x, value);
        } else {
            try testing.expectEqual(0, key);
            try testing.expectEqual(null, value);
        }
    }
    map.clearRetainingCapacity();
    for (slots.values) |value| try testing.expectEqual(null, value);
}

test "Map: change during iteration" {
    // Remove every entry when it is reached.
    var map: Map(u32, u32) = .empty;
    for (0..300) |i| map.put(@intCast(i), 1);
    var visited: usize = 0;
    var it = map.iterator();
    while (it.next()) |entry| : (visited += 1) try testing.expect(map.remove(entry.key_ptr.*));
    try testing.expectEqual(300, visited);
    try testing.expectEqual(0, map.count());

    // Add entries, so that the map moves several times. Each old entry is visited exactly once, and
    // the pointers are to the current map.
    for (0..300) |i| map.put(@intCast(i), 1);
    var added: u32 = 1000;
    it = map.iterator();
    while (it.next()) |entry| {
        entry.value_ptr.* += 1;
        for (0..5) |_| {
            map.put(added, 1);
            added += 1;
        }
    }
    try testing.expectEqual(300 + (added - 1000), map.count());
    for (0..300) |i| try testing.expectEqual(2, map.get(@intCast(i)).?);

    // An entry that is removed before it is reached is not visited, also after the map has moved.
    map.clear();
    for (0..300) |i| map.put(@intCast(i), 1);
    it = map.iterator();
    const first = it.next().?.key_ptr.*;
    for (1000..5000) |i| map.put(@intCast(i), 1);
    for (0..300) |i| {
        if (i != first) try testing.expect(map.remove(@intCast(i)));
    }
    while (it.next()) |entry| try testing.expect(entry.key_ptr.* >= 1000);

    it = map.iterator();
    try testing.expect(it.next() != null);
    map.clear();
    try testing.expectEqual(null, it.next());
}

test "Map: zero-size and over-aligned types" {
    var set: Map(u64, void) = .empty;
    for (0..100) |i| set.put(i * i, {});
    try testing.expect(set.contains(81));
    try testing.expect(!set.contains(80));

    var unit: Map(void, u32) = .empty;
    unit.put({}, 1);
    unit.put({}, 2);
    try testing.expectEqual(1, unit.count());
    try testing.expectEqual(2, unit.get({}).?);
    try testing.expect(unit.remove({}));
    try testing.expectEqual(null, unit.get({}));

    const Aligned = struct { x: u32 align(128) };
    var map: Map(Aligned, Aligned) = .empty;
    for (0..100) |i| map.put(.{ .x = @intCast(i) }, .{ .x = @intCast(2 * i) });
    for (0..100) |i| {
        const value = map.getPtr(.{ .x = @intCast(i) }).?;
        try testing.expectEqual(0, @intFromPtr(value) % 128);
        try testing.expectEqual(2 * i, value.x);
    }
}

test "StringMap: keys are compared by contents and not copied" {
    var map: StringMap(u32) = .empty;
    var buffer = "key".*;
    map.put(&buffer, 1);
    try testing.expectEqual(1, map.get("key").?);
    const entry = map.getOrPut("key");
    try testing.expect(entry.found_existing);
    try testing.expectEqual(@as([*]const u8, &buffer), entry.key_ptr.ptr);

    // Reading into the same buffer again and again.
    map.clear();
    var line: [8]u8 = undefined;
    for (0..1000) |i| {
        const word = try std.mem.print(&line, "w{d}", .{i % 50});
        const slot = map.getOrPutValue(word, 0);
        if (!slot.found_existing) slot.key_ptr.* = gc.dupe(u8, word);
        slot.value_ptr.* += 1;
    }
    gc.collect();
    try testing.expectEqual(50, map.count());
    for (0..50) |i| try testing.expectEqual(20, map.get(String.allocPrint("w{d}", .{i})).?);
}

test "containers in containers" {
    var index: StringMap(List(u32)) = .empty;
    for (0..1000) |i| {
        index.getOrPutValue(String.allocPrint("{d}", .{i % 7}), .empty).value_ptr.append(@intCast(i));
    }
    gc.collect();
    try testing.expectEqual(7, index.count());
    var total: usize = 0;
    var it = index.iterator();
    while (it.next()) |entry| {
        for (entry.value_ptr.items, 0..) |item, i| {
            try testing.expectEqualStrings(entry.key_ptr.*, String.allocPrint("{d}", .{item % 7}));
            if (i != 0) try testing.expectEqual(entry.value_ptr.items[i - 1] + 7, item);
        }
        total += entry.value_ptr.items.len;
    }
    try testing.expectEqual(1000, total);
}

// The tests below need a heap that really collects. They count many objects and allow for some that
// a conservative collector keeps by accident. Where it cannot collect, they are skipped.

const Node = struct {
    id: usize,
    neighbors: List(*Node) = .empty,
    padding: [6]usize = @splat(0),

    fn new(id: usize) *Node {
        const node = gc.create(Node);
        node.* = .{ .id = id };
        return node;
    }
};

/// Collect, and return how many objects are left, or `error.SkipZigTest` if this is not possible.
fn liveObjects() !usize {
    overwriteStack();
    const before = gc.stats().collections;
    gc.collect();
    const after = gc.stats();
    if (after.collections == before) return error.SkipZigTest;
    return after.live_objects;
}

/// Remove stale pointers from the unused part of the stack.
noinline fn overwriteStack() void {
    var unused: [16 * 1024]u8 = undefined;
    @memset(@as(*volatile [unused.len]u8, &unused), 0);
}

fn expectReclaimed(before: usize, after: usize, count: usize) !void {
    if (after + count * 9 / 10 <= before) return;
    std.debug.print("expected about {d} fewer live objects than {d}, but there are {d}\n", .{ count, before, after });
    return error.TestExpectedReclaimed;
}

test "collection: what is in a container stays, what was removed goes" {
    const S = struct {
        noinline fn fillList(list: *List(*Node), count: usize) void {
            for (0..count) |i| list.append(.new(i));
        }
        noinline fn removeHalf(list: *List(*Node)) void {
            for (0..100) |_| _ = list.orderedRemove(1000);
            for (0..100) |_| _ = list.swapRemove(1000);
            for (0..300) |_| _ = list.pop();
            list.resize(1000);
        }
        noinline fn fillMap(map: *Map(*Node, *Node), nodes: []const *Node) void {
            for (nodes) |node| map.put(node, .new(node.id));
        }
    };

    // Reserve, so that there are no outgrown buffers: they still refer to the removed items, and one
    // stale pointer on the stack is enough to keep such a buffer.
    var list: List(*Node) = .empty;
    list.ensureTotalCapacity(2000);
    S.fillList(&list, 2000);
    const full = try liveObjects();
    S.removeHalf(&list);
    const half = try liveObjects();
    try expectReclaimed(full, half, 1000);
    for (list.items, 0..) |node, i| try testing.expectEqual(i, node.id);

    var map: Map(*Node, *Node) = .empty;
    map.ensureTotalCapacity(1000);
    S.fillMap(&map, list.items);
    const with_map = try liveObjects();
    for (list.items) |node| try testing.expectEqual(node.id, map.get(node).?.id);
    for (list.items) |node| try testing.expect(map.remove(node));
    const without = try liveObjects();
    try expectReclaimed(with_map, without, 1000);
    for (list.items, 0..) |node, i| try testing.expectEqual(i, node.id);

    // The buffer stays, but not what was in it.
    list.clearRetainingCapacity();
    const cleared = try liveObjects();
    try expectReclaimed(without, cleared, 1000);
    S.fillMap(&map, &.{ .new(1), .new(2) });
    map.clearRetainingCapacity();
    try testing.expectEqual(0, list.items.len + map.count());
}

// In the next two tests a stale pointer on the stack may keep a whole container or cycle alive, so
// there are many of them, each with a few objects.

test "collection: cleared containers go" {
    const S = struct {
        lists: [200]List(*Node) = @splat(.empty),
        maps: [200]Map(usize, *Node) = @splat(.empty),

        noinline fn fill(s: *@This()) void {
            for (&s.lists, &s.maps) |*list, *map| {
                for (0..10) |i| {
                    list.append(.new(i));
                    map.put(i, .new(i));
                }
            }
        }
        noinline fn clear(s: *@This()) void {
            for (&s.lists, &s.maps) |*list, *map| {
                list.clear();
                map.clear();
            }
        }
        noinline fn expectIntact(s: *@This()) !void {
            for (&s.lists, &s.maps) |list, map| {
                try testing.expectEqual(10, list.items.len);
                try testing.expectEqual(10, map.count());
                for (list.items, 0..) |node, i| {
                    try testing.expectEqual(i, node.id);
                    try testing.expectEqual(i, map.get(i).?.id);
                }
            }
        }
    };
    var s: S = .{};
    s.fill();
    const full = try liveObjects();
    try s.expectIntact();
    s.clear();
    // The nodes, the buffer of each list, and the three buffers of each map.
    try expectReclaimed(full, try liveObjects(), 200 * (20 + 1 + 3));
    s.fill();
    try s.expectIntact();
}

test "collection: cycles through containers go" {
    const S = struct {
        noinline fn addRings(rings: *List(*Node), count: usize) void {
            for (0..count) |_| rings.append(ring(4));
        }
        fn ring(count: usize) *Node {
            const first: *Node = .new(0);
            var previous = first;
            for (1..count) |i| {
                const node: *Node = .new(i);
                node.neighbors.append(previous);
                previous.neighbors.append(node);
                previous = node;
            }
            first.neighbors.append(previous);
            previous.neighbors.append(first);
            return first;
        }
        noinline fn sum(first: *Node) usize {
            var seen: Map(*Node, void) = .empty;
            var todo: List(*Node) = .empty;
            todo.append(first);
            var result: usize = 0;
            while (todo.pop()) |node| {
                if (seen.getOrPut(node).found_existing) continue;
                result += node.id;
                todo.appendSlice(node.neighbors.items);
            }
            return result;
        }
    };
    var rings: List(*Node) = .empty;
    rings.ensureTotalCapacity(500);
    S.addRings(&rings, 500);
    const full = try liveObjects();
    for (rings.items) |first| try testing.expectEqual(0 + 1 + 2 + 3, S.sum(first));
    rings.resize(100);
    // Four nodes, each with a list of neighbors.
    try expectReclaimed(full, try liveObjects(), 400 * 4 * 2);
    for (rings.items) |first| try testing.expectEqual(0 + 1 + 2 + 3, S.sum(first));
}

test "collection: discarded buffers go" {
    const S = struct {
        noinline fn churn() !void {
            for (0..200) |i| {
                var list: List(u64) = .empty;
                var map: Map(u64, u64) = .empty;
                for (0..200) |j| {
                    list.append(i * j);
                    map.put(j, i * j);
                    if (j == 100) gc.collect();
                }
                for (list.items, 0..) |item, j| try testing.expectEqual(i * j, item);
                for (0..200) |j| try testing.expectEqual(i * j, map.get(j).?);
            }
        }
    };
    const before = try liveObjects();
    try S.churn();
    const after = try liveObjects();
    try testing.expect(after < before + 200);
}

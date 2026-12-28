//! `std.gc.allocator` with code that knows nothing about garbage collection: lists, maps and JSON, with
//! collections in between and without a single `deinit`.
// gc-test: needs=heap,roots timeout=120

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

const Person = struct {
    name: []const u8,
    age: u32,
    tags: []const []const u8 = &.{},
    friend: ?*const Person = null,
};

fn lists() !*std.ArrayList([]const u8) {
    const list = gc.create(std.ArrayList([]const u8));
    list.* = .empty;
    for (0..20_000) |i| {
        try list.append(gc.allocator, try gc.allocator.print("entry {d}", .{i}));
        if (i % 5_000 == 0) support.collect("ArrayList");
    }
    return list;
}

fn verifyList(list: *const std.ArrayList([]const u8)) void {
    var buffer: [32]u8 = undefined;
    support.expectEqual(20_000, list.items.len, "ArrayList: length");
    for (list.items, 0..) |item, i| {
        const expected = std.fmt.bufPrint(&buffer, "entry {d}", .{i}) catch unreachable;
        if (!std.mem.eql(u8, item, expected)) support.fail("ArrayList: item {d} was overwritten", .{i});
    }
}

const Map = std.StringHashMap(u64);

fn maps() !Map {
    var map: Map = .empty;
    for (0..10_000) |i| {
        try map.put(gc.allocator, try gc.allocator.print("key {d}", .{i * 7}), i);
        if (i % 2_500 == 0) support.collect("StringHashMap");
    }
    for (0..10_000) |i| {
        if (i % 3 == 0) {
            var buffer: [32]u8 = undefined;
            _ = map.remove(std.fmt.bufPrint(&buffer, "key {d}", .{i * 7}) catch unreachable);
        }
    }
    return map;
}

fn verifyMap(map: *Map) void {
    var buffer: [32]u8 = undefined;
    for (0..10_000) |i| {
        const key = std.fmt.bufPrint(&buffer, "key {d}", .{i * 7}) catch unreachable;
        const found = map.get(key);
        if (i % 3 == 0) {
            support.check(found == null, "StringHashMap: a removed key came back");
        } else if (found != i) support.fail("StringHashMap: key {d} is lost or wrong", .{i * 7});
    }
}

const document =
    \\{
    \\  "name": "Ada \"the first\" L\u00f6velace",
    \\  "age": 36,
    \\  "tags": ["math", "poetry", "engines"],
    \\  "friend": { "name": "Charles", "age": 44, "tags": [] }
    \\}
;

fn json() !void {
    var kept: std.ArrayList(Person) = .empty;
    for (0..500) |i| {
        const person = try std.json.parseFromSliceLeaky(Person, gc.allocator, document, .{});
        try kept.append(gc.allocator, person);
        if (i % 100 == 0) support.collect("json");
    }
    support.collectAndReuse([4]u64, 5_000, "json");
    var expected: ?[]const u8 = null;
    for (kept.items) |person| {
        support.check(std.mem.eql(u8, person.name, "Ada \"the first\" Lövelace"), "json: string");
        support.check(person.age == 36 and person.tags.len == 3, "json: numbers and arrays");
        support.check(std.mem.eql(u8, person.tags[2], "engines"), "json: array element");
        support.check(std.mem.eql(u8, person.friend.?.name, "Charles"), "json: nested object");
        const text = try std.json.Stringify.valueAlloc(gc.allocator, person, .{});
        if (expected) |e| {
            support.check(std.mem.eql(u8, e, text), "json: same text every time");
        } else expected = text;
    }
    const again = try std.json.parseFromSliceLeaky(Person, gc.allocator, expected.?, .{});
    support.check(std.mem.eql(u8, again.name, kept.items[0].name) and again.friend.?.age == 44, "json: round trip");

    const dynamic = try std.json.parseFromSliceLeaky(std.json.Value, gc.allocator, document, .{});
    support.collectAndReuse([4]u64, 5_000, "json value");
    support.check(dynamic.object.get("age").?.integer == 36, "json: dynamic value");
    support.check(std.mem.eql(u8, dynamic.object.get("tags").?.array.items[1].string, "poetry"), "json: dynamic array");
}

pub fn main() !void {
    const list = try lists();
    var map = try maps();
    support.collectAndReuse([4]u64, 20_000, "containers");
    verifyList(list);
    verifyMap(&map);
    try json();
    verifyList(list);
    verifyMap(&map);
    support.pass("std containers and std.json work with std.gc.allocator", .{});
}

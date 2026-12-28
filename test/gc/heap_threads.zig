//! Several threads allocate, build lists and collect at the same time. The collector may refuse to run
//! while it cannot scan every stack, but nothing may be corrupted, and objects that only a sleeping
//! thread can see must survive.
// gc-test: needs=nothing timeout=120

const std = @import("std");
const gc = std.gc;
const support = @import("support.zig");

const Node = struct { thread: u32, id: u32, next: ?*Node, pad: [4]u64 };

const thread_count = 4;
const rounds = 60;
const list_len = 500;

var handed_over: [thread_count]?*Node = @splat(null);
var start_line: std.atomic.Value(u32) = .init(0);
var parked: std.atomic.Value(u32) = .init(0);
var wake_up: std.atomic.Value(bool) = .init(false);

fn wait() void {
    std.Thread.yield() catch {};
}

noinline fn build(thread: u32, round: u32) *Node {
    var head: ?*Node = null;
    for (0..list_len) |i| {
        const node = gc.create(Node);
        node.* = .{ .thread = thread, .id = round * list_len + @as(u32, @intCast(i)), .next = head, .pad = @splat(thread) };
        head = node;
    }
    return head.?;
}

fn verify(head: *Node, thread: u32, round: u32) void {
    var it: ?*Node = head;
    var left: u32 = list_len;
    while (it) |node| : (it = node.next) {
        left -= 1;
        if (node.thread != thread or node.id != round * list_len + left or node.pad[3] != thread)
            support.fail("threads: a node of thread {d}, round {d} was overwritten", .{ thread, round });
    }
    support.check(left == 0, "threads: a list lost nodes");
}

fn work(thread: u32) void {
    _ = start_line.fetchAdd(1, .seq_cst);
    while (start_line.load(.seq_cst) < thread_count) wait();
    for (0..rounds) |i| {
        const round: u32 = @intCast(i);
        const list = build(thread, round);
        if (round % 5 == thread) gc.collect();
        verify(list, thread, round);
    }
    // Leave one list to the main thread through a global and keep another one on this stack only.
    handed_over[thread] = build(thread, rounds);
    const mine = build(thread, rounds + 1);
    _ = parked.fetchAdd(1, .seq_cst);
    while (!wake_up.load(.seq_cst)) wait();
    verify(mine, thread, rounds + 1);
}

pub fn main() !void {
    const own = build(99, 0);
    var threads: [thread_count]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| thread.* = try std.Thread.spawn(.{}, work, .{@as(u32, @intCast(i))});
    while (parked.load(.seq_cst) < thread_count) wait();

    // All threads are parked with a list that only their stack refers to.
    const before = gc.stats();
    for (0..3) |_| {
        support.clobberStack();
        gc.collect();
        support.overwriteFreed(Node, 4 * thread_count * list_len);
    }
    const after = gc.stats();
    support.check(
        after.collections + after.skipped_collections >= before.collections + before.skipped_collections + 3,
        "threads: every collect() must be counted, as run or as skipped",
    );
    wake_up.store(true, .seq_cst);
    for (threads) |thread| thread.join();

    for (handed_over, 0..) |list, i| verify(list.?, @intCast(i), rounds);
    verify(own, 99, 0);

    const joined = gc.stats();
    gc.collect();
    const end = gc.stats();
    for (handed_over, 0..) |list, i| verify(list.?, @intCast(i), rounds);
    support.pass("no corruption; while threads ran {d} collections, {d} skipped; after joining a collection {s}", .{
        joined.collections,
        joined.skipped_collections,
        if (end.collections > joined.collections) "runs again" else "is still skipped",
    });
}

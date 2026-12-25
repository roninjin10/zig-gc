//! The part of `mixed_modules.zig` that is compiled without `-fgc`.
const builtin = @import("builtin");

pub const mode = builtin.gc;

pub const Slot = struct { value: ?*u64 = null };

/// Does not escape, and must behave exactly as in any other program.
pub noinline fn frameLocal(depth: u64) u64 {
    var local: u64 = depth;
    const p = &local;
    p.* += 1;
    return if (depth == 0) local else local + frameLocal(depth - 1);
}

/// Keeps a pointer that the garbage-collected module passes in.
pub fn put(slot: *Slot, value: *u64) void {
    slot.value = value;
}

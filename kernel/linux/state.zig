//! Per-process Linux compatibility state; no ownership of VMM or VFS objects.
pub const SignalAction = extern struct {
    handler: u64 = 0,
    flags: u64 = 0,
    restorer: u64 = 0,
    mask: u64 = 0,
};

pub const State = struct {
    memory_lock: @import("root").SpinLock = .{},
    signal_lock: @import("root").SpinLock = .{},
    stack_random: [16]u8 = @splat(0),
    brk_base: u64 = 0,
    brk_current: u64 = 0,
    brk_mapped: u64 = 0,
    mmap_next: u64 = 0x20000000,
    signal_mask: u64 = 0,
    actions: [64]SignalAction = @splat(.{}),
    clear_child_tid: u64 = 0,
};

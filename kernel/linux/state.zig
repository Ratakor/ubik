//! Per-process Linux compatibility state and owned descriptor references.
const std = @import("std");
const root = @import("root");
const io = @import("io.zig");
pub const SignalAction = extern struct {
    handler: u64 = 0,
    flags: u64 = 0,
    restorer: u64 = 0,
    mask: u64 = 0,
};

pub const State = struct {
    memory_lock: root.SpinLock = .{},
    signal_lock: root.SpinLock = .{},
    stack_random: [16]u8 = @splat(0),
    brk_base: u64 = 0,
    brk_current: u64 = 0,
    brk_mapped: u64 = 0,
    mmap_next: u64 = 0x20000000,
    signal_mask: u64 = 0,
    actions: [64]SignalAction = @splat(.{}),
    clear_child_tid: u64 = 0,
    fds: io.Table = .{},

    /// Caller holds memory_lock across this and the address-space snapshot.
    pub fn forkCopy(self: *State, allocator: std.mem.Allocator) !*State {
        const child = try allocator.create(State);
        child.* = .{
            .stack_random = self.stack_random,
            .brk_base = self.brk_base,
            .brk_current = self.brk_current,
            .brk_mapped = self.brk_mapped,
            .mmap_next = self.mmap_next,
        };
        self.signal_lock.lock();
        child.signal_mask = self.signal_mask;
        child.actions = self.actions;
        self.signal_lock.unlock();
        self.fds.cloneInto(&child.fds);
        return child;
    }

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        _ = allocator;
        self.fds.closeAll();
    }
};

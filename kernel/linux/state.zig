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

/// Standard signals coalesce; the first siginfo is retained until dequeue.
pub const SignalInfo = extern struct {
    signo: i32 = 0,
    errno: i32 = 0,
    code: i32 = 0,
    pad: i32 = 0,
    pid: i32 = 0,
    uid: u32 = 0,
    status: i32 = 0,
    reserved: [100]u8 = @splat(0),
};

pub const max_signal_depth = 8;
pub const SignalFrame = struct {
    address: u64 = 0,
    fpu: ?[]align(64) u8 = null,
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
    return_mask: ?u64 = null,
    actions: [64]SignalAction = @splat(.{}),
    pending: u64 = 0,
    pending_info: [31]SignalInfo = @splat(.{}),
    signal_depth: usize = 0,
    signal_frames: [max_signal_depth]SignalFrame = @splat(.{}),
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
        errdefer {
            child.deinit(allocator);
            allocator.destroy(child);
        }
        {
            self.signal_lock.lock();
            defer self.signal_lock.unlock();
            child.signal_mask = self.signal_mask;
            child.actions = self.actions;
            // Pending signals are not inherited. Active frames are: fork inside a
            // handler must let both processes return through their private copies.
            for (self.signal_frames[0..self.signal_depth], 0..) |frame, index| {
                const source = frame.fpu.?;
                const copy = try allocator.alignedAlloc(u8, .fromByteUnits(64), source.len);
                @memcpy(copy, source);
                child.signal_frames[index] = .{ .address = frame.address, .fpu = copy };
                child.signal_depth += 1;
            }
        }
        self.fds.cloneInto(&child.fds);
        return child;
    }

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        for (self.signal_frames[0..self.signal_depth]) |frame| {
            if (frame.fpu) |storage| allocator.free(storage);
        }
        self.signal_depth = 0;
        self.fds.closeAll();
    }
};

//! Bounded select for the 64-slot Linux descriptor table. Polling yields without
//! retaining descriptor, terminal, or address-space locks across a context switch.
const std = @import("std");
const root = @import("root");
const user = @import("../user_memory.zig");
const ubik = @import("ubik");
const signals = @import("signals.zig");

pub fn pselect(nfds: u64, readfds: u64, writefds: u64, exceptfds: u64, timeout: u64, sigarg: u64) i64 {
    if (nfds > 64) return -22;
    const bytes: usize = if (nfds == 0) 0 else 8;
    var masks: [3]u64 = @splat(0);
    const pointers = [_]u64{ readfds, writefds, exceptfds };
    for (pointers, &masks) |address, *mask| {
        if (address == 0) continue;
        user.read(address, std.mem.asBytes(mask)[0..bytes]) catch return -14;
        user.validate(address, bytes, true) catch return -14;
        if (nfds < 64) mask.* &= (@as(u64, 1) << @intCast(nfds)) - 1;
    }
    var duration: ubik.timespec = .{};
    if (timeout != 0) {
        user.read(timeout, std.mem.asBytes(&duration)) catch return -14;
        if (duration.sec < 0 or duration.nsec < 0 or duration.nsec >= std.time.ns_per_s) return -22;
    }
    const start = root.time.snapshot(.monotonic);
    const state = root.sched.currentProcess().linux_state.?;
    var temporary: ?u64 = null;
    var interrupted = false;
    if (sigarg != 0) {
        var arg: extern struct { address: u64, size: u64 } = undefined;
        user.read(sigarg, std.mem.asBytes(&arg)) catch return -14;
        if (arg.address != 0) {
            if (arg.size != 8) return -22;
            var mask: u64 = undefined;
            user.read(arg.address, std.mem.asBytes(&mask)) catch return -14;
            state.signal_lock.lock();
            temporary = state.signal_mask;
            state.signal_mask = mask & ~signals.unmaskable;
            state.signal_lock.unlock();
        }
    }
    defer if (temporary) |mask| {
        state.signal_lock.lock();
        if (interrupted) state.return_mask = mask else state.signal_mask = mask;
        state.signal_lock.unlock();
    };
    while (true) {
        var ready: [3]u64 = @splat(0);
        var count: i64 = 0;
        for (0..@intCast(nfds)) |fd| {
            const bit = @as(u64, 1) << @intCast(fd);
            if ((masks[0] | masks[1] | masks[2]) & bit == 0) continue;
            const file = state.fds.acquire(fd) catch return -9;
            const events = file.poll();
            file.release();
            if (masks[0] & bit != 0 and events & (1 | 0x10 | 8) != 0) {
                ready[0] |= bit;
                count += 1;
            }
            if (masks[1] & bit != 0 and events & (4 | 8) != 0) {
                ready[1] |= bit;
                count += 1;
            }
        }
        if (count != 0 or (timeout != 0 and expired(start, duration))) {
            for (pointers, &ready) |address, *mask| {
                if (address != 0) user.write(address, std.mem.asBytes(mask)[0..bytes]) catch return -14;
            }
            return count;
        }
        if (root.sched.linuxSignalPending()) {
            interrupted = true;
            return -4;
        }
        root.sched.yield();
    }
}

fn expired(start: ubik.timespec, duration: ubik.timespec) bool {
    const now = root.time.snapshot(.monotonic);
    const elapsed = (@as(i128, now.sec) - start.sec) * std.time.ns_per_s + now.nsec - start.nsec;
    return elapsed >= @as(i128, duration.sec) * std.time.ns_per_s + duration.nsec;
}

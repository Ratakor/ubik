//! Allocation-free Linux environment queries and signal disposition/mask ABI.
//! Lock order: signal_lock -> user-memory address-space lock. VFS nodes are pinned.
const std = @import("std");
const root = @import("root");
const ubik = @import("ubik");
const memory = @import("../user_memory.zig");
const SignalAction = @import("state.zig").SignalAction;
pub const signals = @import("signals.zig");
const io = @import("io.zig");

const path_max = 4096; // Includes the terminating NUL.
const unmaskable = signals.unmaskable;
const supported_action_flags = signals.supported_action_flags;

const LinuxStat = extern struct {
    dev: u64 = 0,
    ino: u64 = 0,
    nlink: u64 = 0,
    mode: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    pad: u32 = 0,
    rdev: u64 = 0,
    size: i64 = 0,
    blksize: i64 = 0,
    blocks: i64 = 0,
    atime: i64 = 0,
    atime_nsec: i64 = 0,
    mtime: i64 = 0,
    mtime_nsec: i64 = 0,
    ctime: i64 = 0,
    ctime_nsec: i64 = 0,
    unused: [3]i64 = @splat(0),
};

const Limit = extern struct {
    current: u64,
    maximum: u64,
};

comptime {
    std.debug.assert(@sizeOf(LinuxStat) == 144);
    std.debug.assert(@offsetOf(LinuxStat, "mode") == 24);
    std.debug.assert(@offsetOf(LinuxStat, "rdev") == 40);
    std.debug.assert(@offsetOf(LinuxStat, "atime") == 72);
    std.debug.assert(@offsetOf(LinuxStat, "unused") == 120);
    std.debug.assert(@sizeOf(SignalAction) == 32);
    std.debug.assert(@sizeOf(Limit) == 16);
}

fn errno(err: anyerror) i64 {
    return switch (err) {
        error.Fault => -14,
        error.BadFileDescriptor => -9,
        error.NameTooLong => -36,
        error.FileNotFound => -2,
        error.NotDirectory => -20,
        error.InvalidPath => -22,
        error.AccessDenied, error.PermissionDenied => -13,
        error.SymLinkLoop => -40,
        error.OutOfMemory => -12,
        error.OperationNotSupported => -95,
        error.ReadOnlyFileSystem => -30,
        else => -5,
    };
}

/// Resolve lexically against the only supported cwd, '/'. Empty input stays
/// empty so pathname syscalls can report ENOENT rather than looking up root.
/// Both input and NUL-terminated output are bounded by 4096 bytes.
pub fn path(address: u64, buffer: []u8) memory.Error![]const u8 {
    var source: [path_max]u8 = undefined;
    const input = try memory.string(address, &source);
    const capacity = @min(buffer.len, path_max);
    if (capacity == 0) return error.NameTooLong;
    if (input.len == 0) {
        buffer[0] = 0;
        return buffer[0..0];
    }
    if (capacity < 2) return error.NameTooLong;
    buffer[0] = '/';
    var used: usize = 1;
    var components = std.mem.tokenizeScalar(u8, input, '/');
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, ".")) continue;
        if (std.mem.eql(u8, component, "..")) {
            while (used > 1 and buffer[used - 1] != '/') used -= 1;
            if (used > 1) used -= 1;
            continue;
        }
        const separator: usize = if (used > 1) 1 else 0;
        if (component.len + separator >= capacity - used) return error.NameTooLong;
        if (separator != 0) {
            buffer[used] = '/';
            used += 1;
        }
        @memcpy(buffer[used..][0..component.len], component);
        used += component.len;
    }
    buffer[used] = 0;
    return buffer[0..used];
}

fn statValue(value: ubik.Stat) LinuxStat {
    return .{
        .dev = value.dev,
        .ino = value.ino,
        .nlink = value.nlink,
        .mode = value.mode,
        .uid = value.uid,
        .gid = value.gid,
        .rdev = value.rdev,
        .size = value.size,
        .blksize = value.blksize,
        .blocks = @intCast(value.blocks),
        .atime = value.atim.sec,
        .atime_nsec = value.atim.nsec,
        .mtime = value.mtim.sec,
        .mtime_nsec = value.mtim.nsec,
        .ctime = value.ctim.sec,
        .ctime_nsec = value.ctim.nsec,
    };
}

pub fn statAt(dirfd: i32, address: u64, out: u64, flags: u64) i64 {
    if (flags & ~@as(u64, 0x1900) != 0) return -22;
    var buffer: [path_max]u8 = undefined;
    const name = memory.string(address, &buffer) catch |err| return errno(err);
    if (name.len == 0 and flags & 0x1000 != 0 and dirfd != -100) return fstat(@bitCast(@as(i64, dirfd)), out);
    if (name.len != 0 and (dirfd == -100 or name[0] == '/')) return stat(address, out);
    if (name.len == 0 and flags & 0x1000 != 0) {
        const info = io.statPath("/") catch |err| return errno(err);
        const value = statValue(info);
        memory.write(out, std.mem.asBytes(&value)) catch |err| return errno(err);
        return 0;
    }
    return if (name.len == 0) -2 else -95;
}

pub fn stat(address: u64, out: u64) i64 {
    var buffer: [path_max]u8 = undefined;
    const normalized = path(address, &buffer) catch |err| return errno(err);
    if (normalized.len == 0) return -2;
    const info = io.statPath(normalized) catch |err| return errno(err);
    const value = statValue(info);
    memory.write(out, std.mem.asBytes(&value)) catch |err| return errno(err);
    return 0;
}

pub fn fstat(fd: u64, out: u64) i64 {
    const interrupts = root.arch.toggleInterrupts(false);
    defer _ = root.arch.toggleInterrupts(interrupts);
    const file = root.sched.currentProcess().linux_state.?.fds.acquire(fd) catch |err| return errno(err);
    defer file.release();
    const value = statValue(file.stat() catch |err| return errno(err));
    memory.write(out, std.mem.asBytes(&value)) catch |err| return errno(err);
    return 0;
}

pub fn uname(out: u64) i64 {
    var fields: [6][65]u8 = @splat(@splat(0));
    const names = .{ "Linux", "ubik", "0.1.0-ubik", "Ubik Linux ABI subset", "x86_64", "(none)" };
    inline for (names, 0..) |name, index| {
        @memcpy(fields[index][0..name.len], name);
    }
    memory.write(out, std.mem.asBytes(&fields)) catch |err| return errno(err);
    return 0;
}

pub fn getcwd(out: u64, size: u64) i64 {
    if (size < 2) return -34;
    memory.write(out, "/\x00") catch |err| return errno(err);
    return 2;
}

fn credentials(real: u64, effective: u64, saved: u64, id: u32) i64 {
    // Preflight every destination before producing any of the three results.
    for ([_]u64{ real, effective, saved }) |address| {
        memory.validate(address, @sizeOf(u32), true) catch |err| return errno(err);
    }
    for ([_]u64{ real, effective, saved }) |address| {
        memory.write(address, std.mem.asBytes(&id)) catch |err| return errno(err);
    }
    return 0;
}

pub fn getresuid(real: u64, effective: u64, saved: u64) i64 {
    return credentials(real, effective, saved, root.sched.currentProcess().user);
}

pub fn getresgid(real: u64, effective: u64, saved: u64) i64 {
    return credentials(real, effective, saved, root.sched.currentProcess().group);
}

/// Fixed query bounds only; unsupported resources have no invented infinity.
pub fn prlimit(pid: u64, resource: u64, newptr: u64, oldptr: u64) i64 {
    const process = root.sched.currentProcess();
    if (pid != 0 and pid != @as(u64, @intCast(process.id))) return -3;
    if (newptr != 0) return -1;
    const bound: u64 = switch (resource) {
        2 => 64 * 1024 * 1024, // DATA: brk allocation ceiling.
        3 => @import("../user_stack.zig").size,
        4 => 0, // CORE: no core dumps.
        6 => 1024, // NPROC: compatibility bound, not a new enforcement policy.
        7 => io.max_open,
        9 => 256 * 1024 * 1024, // AS: compatibility bound, not aggregate accounting.
        else => return -22,
    };
    if (oldptr != 0) {
        const value: Limit = .{ .current = bound, .maximum = bound };
        memory.write(oldptr, std.mem.asBytes(&value)) catch |err| return errno(err);
    }
    return 0;
}

/// Linux kernel sigaction layout, with an explicit userspace restorer required
/// for delivery of caught signals (checked at delivery, like bad handler
/// addresses). Unsupported altstack/auto-reap flags fail with EINVAL.
pub fn sigaction(signal: u64, newptr: u64, oldptr: u64, size: u64) i64 {
    if (size != 8 or signal == 0 or signal > 64) return -22;
    if (newptr != 0 and (signal == 9 or signal == 19)) return -22;
    const state = root.sched.currentProcess().linux_state.?;
    const interrupts = root.arch.toggleInterrupts(false);
    defer _ = root.arch.toggleInterrupts(interrupts);
    state.signal_lock.lock();
    defer state.signal_lock.unlock();

    var next: SignalAction = .{};
    if (newptr != 0) {
        memory.read(newptr, std.mem.asBytes(&next)) catch |err| return errno(err);
        if (next.flags & ~supported_action_flags != 0) return -22;
        next.mask &= ~unmaskable;
    }
    if (oldptr != 0) {
        memory.validate(oldptr, @sizeOf(SignalAction), true) catch |err| return errno(err);
        const previous = state.actions[@intCast(signal - 1)];
        memory.write(oldptr, std.mem.asBytes(&previous)) catch |err| return errno(err);
    }
    // Copyout precedes commit, including when input and output overlap.
    if (newptr != 0) {
        state.actions[@intCast(signal - 1)] = next;
        if (next.handler == 1 or (next.handler == 0 and signals.defaultIgnored(@intCast(signal)))) {
            state.pending &= ~(@as(u64, 1) << @intCast(signal - 1));
        }
    }
    return 0;
}

pub fn sigprocmask(how: u64, newptr: u64, oldptr: u64, size: u64) i64 {
    if (size != 8) return -22;
    if (newptr != 0 and how > 2) return -22;
    const state = root.sched.currentProcess().linux_state.?;
    const interrupts = root.arch.toggleInterrupts(false);
    defer _ = root.arch.toggleInterrupts(interrupts);
    state.signal_lock.lock();
    defer state.signal_lock.unlock();

    var requested: u64 = 0;
    if (newptr != 0) memory.read(newptr, std.mem.asBytes(&requested)) catch |err| return errno(err);
    const previous = state.signal_mask;
    if (oldptr != 0) {
        memory.validate(oldptr, @sizeOf(u64), true) catch |err| return errno(err);
        memory.write(oldptr, std.mem.asBytes(&previous)) catch |err| return errno(err);
    }
    if (newptr != 0) {
        state.signal_mask = (switch (how) {
            0 => previous | requested,
            1 => previous & ~requested,
            2 => requested,
            else => unreachable,
        }) & ~unmaskable;
    }
    return 0;
}

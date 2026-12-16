//! Linux descriptor operations. Operation references survive blocking I/O;
//! user mappings are validated/copied without holding descriptor or pipe locks.
const std = @import("std");
const root = @import("root");
const user = @import("../user_memory.zig");
const io = @import("io.zig");
const environment = @import("environment.zig");

pub fn errno(err: anyerror) i64 {
    return -@as(i64, switch (err) {
        error.FileNotFound => 2,
        error.Interrupted => 4,
        error.BadFileDescriptor => 9,
        error.WouldBlock => 11,
        error.OutOfMemory => 12,
        error.AccessDenied => 13,
        error.Fault => 14,
        error.FileExists => 17,
        error.NotDirectory => 20,
        error.IsDir => 21,
        error.InvalidArgument, error.InvalidPath, error.InvalidOffset => 22,
        error.NoDescriptors => 24,
        error.FileTooBig => 27,
        error.IllegalSeek => 29,
        error.ReadOnlyFileSystem => 30,
        error.BrokenPipe => 32,
        error.NameTooLong => 36,
        error.Overflow => 75,
        error.OperationNotSupported => 95,
        else => 5,
    });
}

fn outputError(err: anyerror) i64 {
    if (err == error.BrokenPipe) {
        const process = root.sched.currentProcess();
        _ = @import("signals.zig").post(process.linux_state.?, 13, .{ .pid = process.id, .uid = process.user });
    }
    return errno(err);
}

fn table() *io.Table {
    return &root.sched.currentProcess().linux_state.?.fds;
}

pub fn open(address: u64, flags: u64, mode: u64) i64 {
    var buffer: [4096]u8 = undefined;
    const path = environment.path(address, &buffer) catch |err| return errno(err);
    const permissions = @as(@import("ubik").mode_t, @truncate(mode)) & ~root.sched.currentProcess().umask;
    return @intCast(table().open(path, flags, permissions) catch |err| return errno(err));
}

pub fn close(fd: u64) i64 {
    table().close(fd) catch |err| return errno(err);
    return 0;
}

pub fn read(fd: u64, address: u64, length: u64) i64 {
    if (length > 65536) return -22;
    const file = table().acquire(fd) catch |err| return errno(err);
    defer file.release();
    if (length == 0) return 0;
    user.validate(address, length, true) catch |err| return errno(err);
    var buffer: [io.max_chunk]u8 = undefined;
    const count = file.read(buffer[0..@intCast(@min(length, buffer.len))]) catch |err| return errno(err);
    // A concurrent unmap can make this fail after consuming a pipe record. No
    // user frame or address-space lock is retained across a blocking wait.
    user.write(address, buffer[0..count]) catch |err| return errno(err);
    return @intCast(count);
}

pub fn write(fd: u64, address: u64, length: u64) i64 {
    if (length > 65536) return -22;
    const file = table().acquire(fd) catch |err| return errno(err);
    defer file.release();
    if (length == 0) return 0;
    user.validate(address, length, false) catch |err| return errno(err);
    var buffer: [io.max_chunk]u8 = undefined;
    const count: usize = @intCast(@min(length, buffer.len));
    user.read(address, buffer[0..count]) catch |err| return errno(err);
    return @intCast(file.write(buffer[0..count]) catch |err| return outputError(err));
}

const Iovec = extern struct { base: u64, length: u64 };

pub fn readv(fd: u64, address: u64, count: u64) i64 {
    if (count > 1024) return -22;
    const file = table().acquire(fd) catch |err| return errno(err);
    defer file.release();
    var storage: [1024]Iovec = undefined;
    const vectors = storage[0..@intCast(count)];
    user.read(address, std.mem.sliceAsBytes(vectors)) catch |err| return errno(err);
    var wanted: usize = 0;
    for (vectors) |vector| {
        user.validate(vector.base, vector.length, true) catch |err| return errno(err);
        wanted += @min(io.max_chunk - wanted, vector.length);
    }
    if (wanted == 0) return 0;
    var buffer: [io.max_chunk]u8 = undefined;
    const received = file.read(buffer[0..wanted]) catch |err| return errno(err);
    var copied: usize = 0;
    for (vectors) |vector| {
        if (copied == received) break;
        const length = @min(received - copied, vector.length);
        user.write(vector.base, buffer[copied..][0..length]) catch |err| return if (copied == 0) errno(err) else @intCast(copied);
        copied += length;
    }
    return @intCast(copied);
}

pub fn writev(fd: u64, address: u64, count: u64) i64 {
    if (count > 1024) return -22;
    const file = table().acquire(fd) catch |err| return errno(err);
    defer file.release();
    var storage: [1024]Iovec = undefined;
    const vectors = storage[0..@intCast(count)];
    user.read(address, std.mem.sliceAsBytes(vectors)) catch |err| return errno(err);
    var total: u64 = 0;
    for (vectors) |vector| {
        if (vector.length > 65536 - total) return -22;
        user.validate(vector.base, vector.length, false) catch |err| return errno(err);
        total += vector.length;
    }
    var written: i64 = 0;
    var buffer: [io.max_chunk]u8 = undefined;
    if (total <= io.PIPE_BUF) {
        var offset: usize = 0;
        for (vectors) |vector| {
            const length: usize = @intCast(vector.length);
            user.read(vector.base, buffer[offset..][0..length]) catch |err| return errno(err);
            offset += length;
        }
        return @intCast(file.write(buffer[0..offset]) catch |err| return outputError(err));
    }
    for (vectors) |vector| {
        var cursor: u64 = 0;
        while (cursor < vector.length) {
            const length: usize = @intCast(@min(buffer.len, vector.length - cursor));
            user.read(vector.base + cursor, buffer[0..length]) catch |err| return if (written == 0) errno(err) else written;
            const progress = file.write(buffer[0..length]) catch |err| {
                const code = outputError(err);
                return if (written == 0) code else written;
            };
            if (progress == 0) return written;
            cursor += progress;
            written += @intCast(progress);
        }
    }
    return written;
}

pub fn getdents(fd: u64, address: u64, length: u64) i64 {
    const file = table().acquire(fd) catch |err| return errno(err);
    defer file.release();
    var buffer: [io.max_chunk]u8 = undefined;
    const chunk = buffer[0..@min(length, buffer.len)];
    user.validate(address, chunk.len, true) catch |err| return errno(err);
    const count = file.getdents(chunk) catch |err| return errno(err);
    user.write(address, chunk[0..count]) catch |err| return errno(err);
    return @intCast(count);
}

pub fn seek(fd: u64, offset: u64, whence: u64) i64 {
    const file = table().acquire(fd) catch |err| return errno(err);
    defer file.release();
    return file.seek(@bitCast(offset), whence) catch |err| return errno(err);
}

pub fn dup(fd: u64) i64 {
    return @intCast(table().dup(fd, 0, false) catch |err| return errno(err));
}

pub fn dup2(old: u64, new: u64, flags: u64, third: bool) i64 {
    if (flags & ~io.O.CLOEXEC != 0 or (third and old == new)) return -22;
    return @intCast(table().dup2(old, new, flags & io.O.CLOEXEC != 0) catch |err| return errno(err));
}

pub fn fcntl(fd: u64, command: u64, arg: u64) i64 {
    return table().fcntl(fd, command, arg) catch |err| return errno(err);
}

pub fn pipe(address: u64, flags: u64) i64 {
    user.validate(address, 8, true) catch |err| return errno(err);
    var numbers: [2]u64 = undefined;
    table().pipe(&numbers, flags) catch |err| return errno(err);
    const result = [2]u32{ @intCast(numbers[0]), @intCast(numbers[1]) };
    user.write(address, std.mem.asBytes(&result)) catch |err| {
        table().close(numbers[0]) catch unreachable;
        table().close(numbers[1]) catch unreachable;
        return errno(err);
    };
    return 0;
}

pub fn ioctl(fd: u64, request: u64, arg: u64) i64 {
    const file = table().acquire(fd) catch |err| return errno(err);
    defer file.release();
    if (file.backing != .console) return -25;
    return @import("terminal.zig").ioctl(request, arg);
}

pub fn access(address: u64, mode: u64) i64 {
    if (mode & ~@as(u64, 7) != 0) return -22;
    var buffer: [4096]u8 = undefined;
    const path = environment.path(address, &buffer) catch |err| return errno(err);
    const value = io.statPath(path) catch |err| return errno(err);
    if (mode & 1 != 0 and value.mode & 0o111 == 0) return -13;
    if (mode & 2 != 0 and !@import("ramfs.zig").contains(path)) return -30;
    return 0;
}

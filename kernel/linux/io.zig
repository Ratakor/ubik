//! Linux descriptor foundation. acquire() returns an owned operation pin; callers
//! must keep it until read/write (including event-wait cleanup) has returned.
//! No user pointers enter this module. Root VFS nodes are immutable and pinned.
const std = @import("std");
const root = @import("root");
const ubik = @import("ubik");
const events = @import("../event.zig");
const ramfs = @import("ramfs.zig");
const terminal = @import("terminal.zig");
const vfs = @import("../vfs.zig");

pub const max_open = 64;
pub const PIPE_BUF = 4096;
pub const max_chunk = 4096;
pub const O = struct {
    pub const RDONLY: u64 = 0;
    pub const WRONLY: u64 = 1;
    pub const RDWR: u64 = 2;
    pub const CREAT: u64 = 64;
    pub const EXCL: u64 = 128;
    pub const NOCTTY: u64 = 0x100;
    pub const TRUNC: u64 = 512;
    pub const APPEND: u64 = 1024;
    pub const NONBLOCK: u64 = 0x800;
    pub const LARGEFILE: u64 = 0x8000;
    pub const DIRECTORY: u64 = 0x10000;
    pub const NOFOLLOW: u64 = 0x20000;
    pub const CLOEXEC: u64 = 0x80000;
};
pub const Error = vfs.LookupError || vfs.ReadError || ramfs.Error || terminal.Error || error{
    BadFileDescriptor,
    NoDescriptors,
    WouldBlock,
    BrokenPipe,
    InvalidArgument,
    InvalidRead,
    IllegalSeek,
    Overflow,
    AccessDenied,
};

pub const Descriptor = struct { file: *OpenFile, cloexec: bool = false };

pub const OpenFile = struct {
    refs: std.atomic.Value(usize) = .init(1),
    // Serializes offsets and flags; never held while awaiting a pipe event.
    lock: root.SpinLock = .{},
    offset: i64 = 0,
    flags: u64,
    backing: union(enum) {
        console,
        null_device,
        node: *vfs.Node,
        ram: *ramfs.File,
        pipe_read: *Pipe,
        pipe_write: *Pipe,
    },

    pub fn retain(self: *OpenFile) void {
        const previous = self.refs.fetchAdd(1, .monotonic);
        std.debug.assert(previous != 0 and previous != std.math.maxInt(usize));
    }

    pub fn release(self: *OpenFile) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        switch (self.backing) {
            .ram => |file| file.release(),
            .pipe_read => |pipe_file| pipe_file.releaseEndpoint(true),
            .pipe_write => |pipe_file| pipe_file.releaseEndpoint(false),
            else => {},
        }
        root.allocator.destroy(self);
    }

    pub fn read(self: *OpenFile, buffer: []u8) Error!usize {
        self.lock.lock();
        if (self.flags & 3 == O.WRONLY) {
            self.lock.unlock();
            return error.BadFileDescriptor;
        }
        const nonblock = self.flags & O.NONBLOCK != 0;
        switch (self.backing) {
            .console => {
                self.lock.unlock();
                return terminal.read(buffer, nonblock);
            },
            .null_device => {
                self.lock.unlock();
                return 0;
            },
            .pipe_read => |pipe_file| {
                self.lock.unlock();
                return pipe_file.read(buffer, nonblock);
            },
            .pipe_write => {
                self.lock.unlock();
                return error.BadFileDescriptor;
            },
            else => {},
        }
        defer self.lock.unlock();
        const chunk = buffer[0..@min(buffer.len, max_chunk)];
        const count = switch (self.backing) {
            .node => |node| try node.vtable.read(node, chunk, self.offset),
            .ram => |file| file.read(chunk, @intCast(self.offset)),
            else => unreachable,
        };
        if (count > chunk.len) return error.InvalidRead;
        self.offset = std.math.add(i64, self.offset, @intCast(count)) catch return error.Overflow;
        return count;
    }

    pub fn write(self: *OpenFile, buffer: []const u8) Error!usize {
        self.lock.lock();
        if (self.flags & 3 == O.RDONLY) {
            self.lock.unlock();
            return error.BadFileDescriptor;
        }
        const nonblock = self.flags & O.NONBLOCK != 0;
        switch (self.backing) {
            .console => {
                self.lock.unlock();
                return terminal.write(buffer[0..@min(buffer.len, max_chunk)]);
            },
            .pipe_write => |pipe_file| {
                self.lock.unlock();
                return pipe_file.write(buffer, nonblock);
            },
            .pipe_read => {
                self.lock.unlock();
                return error.BadFileDescriptor;
            },
            else => {},
        }
        defer self.lock.unlock();
        const chunk = buffer[0..@min(buffer.len, max_chunk)];
        switch (self.backing) {
            .null_device => return chunk.len,
            .node => return error.ReadOnlyFileSystem,
            .ram => |file| {
                const result = try file.write(chunk, @intCast(self.offset), self.flags & O.APPEND != 0);
                self.offset = @intCast(result.end);
                return result.count;
            },
            else => unreachable,
        }
    }

    pub fn seek(self: *OpenFile, off: i64, whence: u64) Error!i64 {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.backing == .node and self.backing.node.kind == .directory) {
            if (whence == 1 and off == 0) return self.offset;
            if (whence != 0 or off != 0) return error.InvalidArgument;
            self.offset = 0;
            return 0;
        }
        const size = switch (self.backing) {
            .node => |node| node.stat.size,
            .ram => |file| file.stat().size,
            else => return error.IllegalSeek,
        };
        const base: i64 = switch (whence) {
            0 => 0,
            1 => self.offset,
            2 => size,
            else => return error.InvalidArgument,
        };
        const result = std.math.add(i64, base, off) catch return error.Overflow;
        if (result < 0) return error.InvalidOffset;
        self.offset = result;
        return result;
    }

    pub fn getdents(self: *OpenFile, bytes: []u8) Error!usize {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.backing != .node or self.backing.node.kind != .directory) return error.NotDirectory;
        const node = self.backing.node;
        const next = node.vtable.next_child orelse return error.OperationNotSupported;
        var used: usize = 0;
        while (true) {
            var cookie: usize = @intCast(self.offset);
            const child = switch (cookie) {
                0 => node,
                1 => node.parent,
                else => blk: {
                    cookie -= 2;
                    const entry = next(node, &cookie) orelse break;
                    cookie += 1;
                    break :blk entry;
                },
            };
            const name = switch (self.offset) {
                0 => ".",
                1 => "..",
                else => child.name,
            };
            cookie += 1;
            const length = std.mem.alignForward(usize, 19 + name.len + 1, 8);
            if (length > bytes.len - used) {
                if (used == 0) return error.InvalidArgument;
                break;
            }
            const record = bytes[used..][0..length];
            @memset(record, 0);
            std.mem.writeInt(u64, record[0..8], @intCast(child.stat.ino), .little);
            std.mem.writeInt(u64, record[8..16], cookie, .little);
            std.mem.writeInt(u16, record[16..18], @intCast(length), .little);
            record[18] = if (child.kind == .directory) 4 else 8;
            @memcpy(record[19..][0..name.len], name);
            self.offset = @intCast(cookie);
            used += length;
        }
        return used;
    }

    pub fn poll(self: *OpenFile) u16 {
        switch (self.backing) {
            .console => return terminal.poll(),
            .pipe_read => |pipe_file| {
                pipe_file.lock.lock();
                defer pipe_file.lock.unlock();
                return @as(u16, if (pipe_file.used != 0) 1 else 0) | @as(u16, if (pipe_file.writers == 0) 0x10 else 0);
            },
            .pipe_write => |pipe_file| {
                pipe_file.lock.lock();
                defer pipe_file.lock.unlock();
                return @as(u16, if (pipe_file.used < PIPE_BUF) 4 else 0) | @as(u16, if (pipe_file.readers == 0) 8 else 0);
            },
            else => return 1 | 4,
        }
    }

    pub fn stat(self: *OpenFile) Error!ubik.Stat {
        return switch (self.backing) {
            .node => |node| node.stat,
            .ram => |file| file.stat(),
            .console, .null_device => specialStat(ubik.S.IFCHR | 0o666),
            .pipe_read, .pipe_write => specialStat(ubik.S.IFIFO | 0o600),
        };
    }
};

pub const Table = struct {
    lock: root.SpinLock = .{},
    slots: [max_open]?Descriptor = @splat(null),

    /// Atomic initialization; an occupied stdio slot leaves the table unchanged.
    pub fn initConsole(self: *Table) Error!void {
        var files: [3]*OpenFile = undefined;
        var initialized: usize = 0;
        errdefer for (files[0..initialized]) |file| file.release();
        for (&files, 0..) |*file, i| {
            file.* = try root.allocator.create(OpenFile);
            file.*.* = .{ .flags = if (i == 0) O.RDONLY else O.WRONLY, .backing = .console };
            initialized += 1;
        }
        self.lock.lock();
        defer self.lock.unlock();
        for (self.slots[0..3]) |slot| if (slot != null) return error.InvalidArgument;
        for (files, 0..) |file, i| self.slots[i] = .{ .file = file };
    }

    pub fn acquire(self: *Table, fd: u64) Error!*OpenFile {
        self.lock.lock();
        defer self.lock.unlock();
        const descriptor = try self.getLocked(fd);
        descriptor.file.retain();
        return descriptor.file;
    }

    pub fn close(self: *Table, fd: u64) Error!void {
        self.lock.lock();
        const descriptor = self.getLocked(fd) catch |err| {
            self.lock.unlock();
            return err;
        };
        self.slots[@intCast(fd)] = null;
        self.lock.unlock();
        descriptor.file.release();
    }

    pub fn open(self: *Table, path: []const u8, flags: u64, mode: ubik.mode_t) Error!u64 {
        try validatePath(path);
        const allowed = 3 | O.CREAT | O.EXCL | O.NOCTTY | O.TRUNC | O.APPEND | O.NONBLOCK | O.LARGEFILE | O.DIRECTORY | O.NOFOLLOW | O.CLOEXEC;
        if (flags & ~@as(u64, allowed) != 0 or flags & 3 == 3) return error.InvalidArgument;
        if (flags & O.TRUNC != 0 and flags & 3 == O.RDONLY) return error.InvalidArgument;
        // Allocate before creating/truncating a persistent RAM entry.
        const file = try root.allocator.create(OpenFile);
        errdefer root.allocator.destroy(file);
        const status = flags & (3 | O.APPEND | O.NONBLOCK | O.LARGEFILE);
        if (std.mem.eql(u8, path, "/dev/tty") or std.mem.eql(u8, path, "/dev/console")) {
            if (flags & O.DIRECTORY != 0) return error.NotDirectory;
            file.* = .{ .flags = status, .backing = .console };
        } else if (std.mem.eql(u8, path, "/dev/null")) {
            if (flags & O.DIRECTORY != 0) return error.NotDirectory;
            file.* = .{ .flags = status, .backing = .null_device };
        } else if (ramfs.contains(path)) {
            if (flags & O.DIRECTORY != 0) return if (std.mem.eql(u8, path, "/tmp")) error.OperationNotSupported else error.NotDirectory;
            const ram = try ramfs.open(path, flags & O.CREAT != 0, flags & O.EXCL != 0, mode);
            file.* = .{ .flags = status, .backing = .{ .ram = ram } };
        } else {
            if (flags & (O.CREAT | O.TRUNC) != 0 or flags & 3 != O.RDONLY) return error.ReadOnlyFileSystem;
            const node = try vfs.lookup(path);
            if (flags & O.DIRECTORY != 0 and node.kind != .directory) return error.NotDirectory;
            if (node.kind != .file and node.kind != .directory) return error.OperationNotSupported;
            if (node.stat.size < 0) return error.InvalidOffset;
            file.* = .{ .flags = status, .backing = .{ .node = node } };
        }
        // errdefer above owns the allocation; release only its backing on failure.
        errdefer if (file.backing == .ram) file.backing.ram.release();
        self.lock.lock();
        const fd = self.freeLocked(0) catch |err| {
            self.lock.unlock();
            return err;
        };
        self.slots[fd] = .{ .file = file, .cloexec = flags & O.CLOEXEC != 0 };
        // Truncate before publishing the descriptor to another table operation.
        // RAM data allocation is not needed for truncate.
        if (flags & O.TRUNC != 0 and file.backing == .ram) file.backing.ram.truncate();
        self.lock.unlock();
        return @intCast(fd);
    }

    pub fn dup(self: *Table, old: u64, min: u64, cloexec: bool) Error!u64 {
        self.lock.lock();
        defer self.lock.unlock();
        const descriptor = try self.getLocked(old);
        if (min >= max_open) return error.InvalidArgument;
        const fd = try self.freeLocked(@intCast(min));
        descriptor.file.retain();
        self.slots[fd] = .{ .file = descriptor.file, .cloexec = cloexec };
        return @intCast(fd);
    }

    /// dup2 semantics: old == new validates old and leaves FD_CLOEXEC unchanged.
    pub fn dup2(self: *Table, old: u64, new: u64, cloexec: bool) Error!u64 {
        self.lock.lock();
        const descriptor = self.getLocked(old) catch |err| {
            self.lock.unlock();
            return err;
        };
        if (new >= max_open) {
            self.lock.unlock();
            return error.BadFileDescriptor;
        }
        if (old == new) {
            self.lock.unlock();
            return new;
        }
        const replaced = self.slots[@intCast(new)];
        descriptor.file.retain();
        self.slots[@intCast(new)] = .{ .file = descriptor.file, .cloexec = cloexec };
        self.lock.unlock();
        if (replaced) |slot| slot.file.release();
        return new;
    }

    /// Also supports replacing a nonempty destination without releasing under lock.
    pub fn cloneInto(self: *Table, destination: *Table) void {
        if (self == destination) return;
        const first_table = if (@intFromPtr(self) < @intFromPtr(destination)) self else destination;
        const second_table = if (first_table == self) destination else self;
        first_table.lock.lock();
        second_table.lock.lock();
        const replaced = destination.slots;
        for (self.slots) |slot| if (slot) |descriptor| descriptor.file.retain();
        destination.slots = self.slots;
        second_table.lock.unlock();
        first_table.lock.unlock();
        for (replaced) |slot| if (slot) |descriptor| descriptor.file.release();
    }

    pub fn closeAll(self: *Table) void {
        self.closeSelected(false);
    }

    pub fn closeExec(self: *Table) void {
        self.closeSelected(true);
    }

    fn closeSelected(self: *Table, exec_only: bool) void {
        var removed: [max_open]?Descriptor = @splat(null);
        self.lock.lock();
        for (&self.slots, 0..) |*slot, i| {
            if (slot.*) |descriptor| {
                if (!exec_only or descriptor.cloexec) {
                    removed[i] = descriptor;
                    slot.* = null;
                }
            }
        }
        self.lock.unlock();
        for (removed) |slot| if (slot) |descriptor| descriptor.file.release();
    }

    pub fn fcntl(self: *Table, fd: u64, cmd: u64, arg: u64) Error!i64 {
        if (cmd == 0 or cmd == 1030) return @intCast(try self.dup(fd, arg, cmd == 1030));
        if (cmd == 1 or cmd == 2) {
            self.lock.lock();
            defer self.lock.unlock();
            const descriptor = try self.getLocked(fd);
            if (cmd == 1) return @intFromBool(descriptor.cloexec);
            self.slots[@intCast(fd)].?.cloexec = arg & 1 != 0;
            return 0;
        }
        const file = try self.acquire(fd);
        defer file.release();
        file.lock.lock();
        defer file.lock.unlock();
        return switch (cmd) {
            3 => @intCast(file.flags),
            // Ignore access-mode/creation bits, but reject unimplemented status
            // semantics (e.g. O_DIRECT/O_ASYNC) rather than claiming support.
            4 => blk: {
                const accepted = 3 | O.APPEND | O.NONBLOCK | O.LARGEFILE | O.CREAT | O.EXCL | O.NOCTTY | O.TRUNC | O.CLOEXEC;
                if (arg & ~@as(u64, accepted) != 0) return error.InvalidArgument;
                file.flags = (file.flags & ~(O.APPEND | O.NONBLOCK)) | (arg & (O.APPEND | O.NONBLOCK));
                break :blk 0;
            },
            else => error.InvalidArgument,
        };
    }

    pub fn pipe(self: *Table, descriptors: *[2]u64, flags: u64) Error!void {
        if (flags & ~(O.CLOEXEC | O.NONBLOCK) != 0) return error.InvalidArgument;
        const pipe_file = try root.allocator.create(Pipe);
        errdefer root.allocator.destroy(pipe_file);
        const reader = try root.allocator.create(OpenFile);
        errdefer root.allocator.destroy(reader);
        const writer = try root.allocator.create(OpenFile);
        errdefer root.allocator.destroy(writer);
        pipe_file.* = .{};
        reader.* = .{ .flags = O.RDONLY | (flags & O.NONBLOCK), .backing = .{ .pipe_read = pipe_file } };
        writer.* = .{ .flags = O.WRONLY | (flags & O.NONBLOCK), .backing = .{ .pipe_write = pipe_file } };
        self.lock.lock();
        defer self.lock.unlock();
        const a = try self.freeLocked(0);
        // No slot is published until both reservations succeed.
        const b = try self.freeLocked(a + 1);
        self.slots[a] = .{ .file = reader, .cloexec = flags & O.CLOEXEC != 0 };
        self.slots[b] = .{ .file = writer, .cloexec = flags & O.CLOEXEC != 0 };
        descriptors.* = .{ @intCast(a), @intCast(b) };
    }

    fn getLocked(self: *Table, fd: u64) Error!Descriptor {
        if (fd >= max_open) return error.BadFileDescriptor;
        return self.slots[@intCast(fd)] orelse error.BadFileDescriptor;
    }

    fn freeLocked(self: *Table, min: usize) Error!usize {
        for (self.slots[min..], min..) |slot, i| if (slot == null) return i;
        return error.NoDescriptors;
    }
};

const Pipe = struct {
    refs: std.atomic.Value(usize) = .init(2),
    lock: root.SpinLock = .{},
    read_waiters: ?*Waiter = null,
    write_waiters: ?*Waiter = null,

    data: [PIPE_BUF]u8 = undefined,
    head: usize = 0,
    used: usize = 0,
    readers: usize = 1,
    writers: usize = 1,

    const Waiter = struct {
        event: events.Event = .{},
        next: ?*Waiter = null,
    };

    fn releaseEndpoint(self: *Pipe, reader: bool) void {
        self.lock.lock();
        if (reader) self.readers -= 1 else self.writers -= 1;
        notify(self.read_waiters);
        notify(self.write_waiters);
        self.lock.unlock();
        // Each live operation pins its endpoint description, so the final pipe
        // reference cannot disappear until awaitEvents has removed its waiter.
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            std.debug.assert(self.read_waiters == null and self.write_waiters == null);
            root.allocator.destroy(self);
        }
    }

    fn read(self: *Pipe, buffer: []u8, nonblock: bool) Error!usize {
        if (buffer.len == 0) return 0;
        while (true) {
            self.lock.lock();
            if (self.used != 0) {
                const count = @min(buffer.len, self.used, max_chunk);
                for (buffer[0..count]) |*byte| {
                    byte.* = self.data[self.head];
                    self.head = (self.head + 1) % PIPE_BUF;
                }
                self.used -= count;
                notify(self.write_waiters);
                self.lock.unlock();
                return count;
            }
            if (self.writers == 0) {
                self.lock.unlock();
                return 0;
            }
            if (nonblock) {
                self.lock.unlock();
                return error.WouldBlock;
            }
            try self.waitLocked(&self.read_waiters);
        }
    }

    fn write(self: *Pipe, buffer: []const u8, nonblock: bool) Error!usize {
        if (buffer.len == 0) return 0;
        const wanted = @min(buffer.len, max_chunk);
        const atomic_write = buffer.len <= PIPE_BUF;
        while (true) {
            self.lock.lock();
            if (self.readers == 0) {
                self.lock.unlock();
                return error.BrokenPipe;
            }
            const available = PIPE_BUF - self.used;
            if (available != 0 and (!atomic_write or available >= wanted)) {
                const count = @min(wanted, available);
                for (buffer[0..count], 0..) |byte, i| self.data[(self.head + self.used + i) % PIPE_BUF] = byte;
                self.used += count;
                notify(self.read_waiters);
                self.lock.unlock();
                return count;
            }
            if (nonblock) {
                self.lock.unlock();
                return error.WouldBlock;
            }
            try self.waitLocked(&self.write_waiters);
        }
    }

    fn notify(waiters: ?*Waiter) void {
        var current = waiters;
        while (current) |waiter| : (current = waiter.next) waiter.event.notify();
    }

    /// Enter with the pipe locked, return unlocked. Each operation owns its
    /// event until awaitEvents has finished cleanup and it has unlinked itself.
    /// Registration and condition checks use the same lock as notifications.
    fn waitLocked(self: *Pipe, list: *?*Waiter) Error!void {
        var waiter: Waiter = .{ .next = list.* };
        list.* = &waiter;
        self.lock.unlock();
        var wait_set = [_]*events.Event{ &waiter.event, &root.sched.currentProcess().event };
        if (!root.sched.linuxSignalPending()) _ = events.awaitEvents(&wait_set, true);
        self.lock.lock();
        var link = list;
        while (link.*) |entry| {
            if (entry == &waiter) {
                link.* = entry.next;
                break;
            }
            link = &entry.next;
        }
        std.debug.assert(waiter.event.waiter_count == 0);
        self.lock.unlock();
        if (root.sched.linuxSignalPending()) return error.Interrupted;
    }
};

pub fn read(file: *OpenFile, buffer: []u8) Error!usize {
    return file.read(buffer);
}
pub fn write(file: *OpenFile, buffer: []const u8) Error!usize {
    return file.write(buffer);
}
pub fn seek(file: *OpenFile, off: i64, whence: u64) Error!i64 {
    return file.seek(off, whence);
}
pub fn stat(file: *OpenFile) Error!ubik.Stat {
    return file.stat();
}
pub fn release(file: *OpenFile) void {
    file.release();
}

pub fn statPath(path: []const u8) Error!ubik.Stat {
    try validatePath(path);
    if (std.mem.eql(u8, path, "/dev/tty") or std.mem.eql(u8, path, "/dev/console") or std.mem.eql(u8, path, "/dev/null")) return specialStat(ubik.S.IFCHR | 0o666);
    if (ramfs.contains(path)) return ramfs.statPath(path);
    return (try vfs.lookup(path)).stat;
}

fn specialStat(mode: ubik.mode_t) ubik.Stat {
    var value = std.mem.zeroes(ubik.Stat);
    value.mode = mode;
    value.nlink = 1;
    value.blksize = PIPE_BUF;
    return value;
}

fn validatePath(path: []const u8) Error!void {
    if (path.len == 0 or path[0] != '/' or path.len > ubik.PATH_MAX or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    if (path.len == 1) return;
    const end = path.len - @intFromBool(path[path.len - 1] == '/');
    var components = std.mem.splitScalar(u8, path[1..end], '/');
    while (components.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return error.InvalidPath;
    }
}

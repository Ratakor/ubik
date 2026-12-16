//! Persistent, flat /tmp namespace. Registry -> data is the only nested lock order.
//! The registry owns one reference for kernel lifetime (or until host fixture reset).
const std = @import("std");
const root = @import("root");
const ubik = @import("ubik");

pub const max_size = 16 * 1024 * 1024;
pub const Error = std.mem.Allocator.Error || error{ FileNotFound, FileExists, NotDirectory, IsDir, InvalidPath, FileTooBig, InvalidOffset };
var registry_lock: root.SpinLock = .{};
var first: ?*File = null;
var next_ino: u64 = 0x100000;

pub const File = struct {
    next: ?*File,
    name: []u8,
    refs: std.atomic.Value(usize) = .init(1),
    lock: root.SpinLock = .{},
    data: []u8 = &.{},
    size: usize = 0,
    ino: u64,
    mode: ubik.mode_t,

    pub fn retain(self: *File) void {
        const previous = self.refs.fetchAdd(1, .monotonic);
        std.debug.assert(previous != 0 and previous != std.math.maxInt(usize));
    }

    pub fn release(self: *File) void {
        // The persistent registry reference is never released.
        const previous = self.refs.fetchSub(1, .release);
        std.debug.assert(previous > 1);
    }

    pub fn read(self: *File, buffer: []u8, offset: usize) usize {
        self.lock.lock();
        defer self.lock.unlock();
        if (offset >= self.size) return 0;
        const count = @min(buffer.len, self.size - offset);
        @memcpy(buffer[0..count], self.data[offset..][0..count]);
        return count;
    }

    /// Append selection and data modification are atomic across descriptions.
    pub fn write(self: *File, buffer: []const u8, offset: usize, append: bool) Error!struct { count: usize, end: usize } {
        self.lock.lock();
        defer self.lock.unlock();
        const start = if (append) self.size else offset;
        if (buffer.len == 0) return .{ .count = 0, .end = offset };
        if (start > max_size or buffer.len > max_size - start) return error.FileTooBig;
        const end = start + buffer.len;
        if (end > self.data.len) {
            const capacity = @min(max_size, @max(end, @max(@as(usize, 4096), self.data.len * 2)));
            const replacement = try root.allocator.alloc(u8, capacity);
            @memcpy(replacement[0..self.size], self.data[0..self.size]);
            root.allocator.free(self.data);
            self.data = replacement;
        }
        if (start > self.size) @memset(self.data[self.size..start], 0);
        @memcpy(self.data[start..end], buffer);
        self.size = @max(self.size, end);
        return .{ .count = buffer.len, .end = end };
    }

    pub fn truncate(self: *File) void {
        self.lock.lock();
        defer self.lock.unlock();
        self.size = 0;
    }

    pub fn stat(self: *File) ubik.Stat {
        self.lock.lock();
        defer self.lock.unlock();
        var value = std.mem.zeroes(ubik.Stat);
        value.ino = @intCast(self.ino);
        value.mode = ubik.S.IFREG | self.mode;
        value.nlink = 1;
        value.size = @intCast(self.size);
        value.blksize = 4096;
        value.blocks = @intCast((self.size + 511) / 512);
        return value;
    }
};

/// Host fixtures only: callers must quiesce all users, close every descriptor,
/// and release operation pins first. Refuse live references without changing
/// anything; checking the entire list before freeing makes failure atomic.
pub fn resetForTesting() error{Busy}!void {
    if (!@import("builtin").is_test) @compileError("RAM registry reset is test-only");
    registry_lock.lock();
    defer registry_lock.unlock();
    var current = first;
    while (current) |file| : (current = file.next) {
        if (file.refs.load(.acquire) != 1) return error.Busy;
    }
    while (first) |file| {
        first = file.next;
        root.allocator.free(file.data);
        root.allocator.free(file.name);
        root.allocator.destroy(file);
    }
    next_ino = 0x100000;
}

pub fn contains(path: []const u8) bool {
    return std.mem.eql(u8, path, "/tmp") or std.mem.startsWith(u8, path, "/tmp/");
}

fn basename(path: []const u8) Error![]const u8 {
    if (std.mem.eql(u8, path, "/tmp") or std.mem.eql(u8, path, "/tmp/")) return error.IsDir;
    if (!std.mem.startsWith(u8, path, "/tmp/") or path.len <= 5) return error.InvalidPath;
    const name = path[5..];
    if (std.mem.indexOfScalar(u8, name, '/') != null) return error.NotDirectory;
    if (std.mem.indexOfScalar(u8, name, 0) != null or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidPath;
    return name;
}

/// Returns a retained registry entry. All fallible initialization precedes publish.
pub fn open(path: []const u8, create: bool, exclusive: bool, mode: ubik.mode_t) Error!*File {
    const name = try basename(path);
    registry_lock.lock();
    defer registry_lock.unlock();
    var current = first;
    while (current) |file| : (current = file.next) {
        if (std.mem.eql(u8, file.name, name)) {
            if (create and exclusive) return error.FileExists;
            file.retain();
            return file;
        }
    }
    if (!create) return error.FileNotFound;
    const file = try root.allocator.create(File);
    errdefer root.allocator.destroy(file);
    const owned_name = try root.allocator.dupe(u8, name);
    file.* = .{ .next = first, .name = owned_name, .ino = next_ino, .mode = mode & 0o777 };
    next_ino += 1;
    first = file;
    file.retain();
    return file;
}

pub fn statPath(path: []const u8) Error!ubik.Stat {
    if (std.mem.eql(u8, path, "/tmp") or std.mem.eql(u8, path, "/tmp/")) {
        var value = std.mem.zeroes(ubik.Stat);
        value.ino = 0xfffff;
        value.mode = ubik.S.IFDIR | 0o777;
        value.nlink = 2;
        value.blksize = 4096;
        return value;
    }
    const file = try open(path, false, false, 0);
    defer file.release();
    return file.stat();
}

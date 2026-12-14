//! Host-only immutable filesystem tests, with no global/root allocator.
const std = @import("std");
const ubik = @import("ubik");
const initramfs = @import("../../fs/initramfs.zig");
const vfs = @import("../../vfs.zig");
const tar = @import("../host/tar.zig");
const testing = std.testing;

pub const arch = struct {};
pub const vmm = struct {};
pub const SpinLock = struct {
    pub fn lock(_: *SpinLock) void {}
    pub fn unlock(_: *SpinLock) void {}
};
pub const time = struct {
    pub const realtime: ubik.timespec = .{};
};

fn lookup(node: *vfs.Node, name: []const u8) !*vfs.Node {
    return node.vtable.lookup(node, name);
}

fn sampleArchive() [3584]u8 {
    var bytes: [3584]u8 = @splat(0);
    @memcpy(bytes[0..512], &tar.makeHeader(.{ .name = "usr/bin/hello", .size = 5, .mode = 0o4751 }));
    @memcpy(bytes[512..517], "hello");
    @memcpy(bytes[1024..1536], &tar.makeHeader(.{ .name = "usr/", .kind = '5', .mode = 0o700 }));
    @memcpy(bytes[1536..2048], &tar.makeHeader(.{ .name = "empty" }));
    @memcpy(bytes[2048..2560], &tar.makeHeader(.{ .name = "./", .kind = '5', .mode = 0o750 }));
    return bytes;
}

test "read borrowed contents, offsets, EOF, empty files, and negative offsets" {
    const bytes = sampleArchive();
    var fs = try initramfs.FileSystem.init(testing.allocator, &bytes);
    defer fs.deinit();
    const usr = try lookup(fs.root, "usr");
    const bin = try lookup(usr, "bin");
    const file = try lookup(bin, "hello");
    var buf: [16]u8 = @splat(0xaa);
    try testing.expectEqual(@as(usize, 5), try file.vtable.read(file, &buf, 0));
    try testing.expectEqualStrings("hello", buf[0..5]);
    try testing.expectEqual(@as(u8, 0xaa), buf[5]);
    try testing.expectEqual(@as(usize, 3), try file.vtable.read(file, &buf, 2));
    try testing.expectEqualStrings("llo", buf[0..3]);
    try testing.expectEqual(@as(usize, 2), try file.vtable.read(file, buf[0..2], 1));
    try testing.expectEqualStrings("el", buf[0..2]);
    try testing.expectEqual(@as(usize, 0), try file.vtable.read(file, buf[0..0], 0));
    for ([_]ubik.off_t{ 5, 6, std.math.maxInt(ubik.off_t) }) |offset|
        try testing.expectEqual(@as(usize, 0), try file.vtable.read(file, &buf, offset));
    try testing.expectError(error.InvalidOffset, file.vtable.read(file, &buf, -1));
    try testing.expectError(error.InvalidOffset, file.vtable.read(file, &buf, std.math.minInt(ubik.off_t)));
    const empty = try lookup(fs.root, "empty");
    try testing.expectEqual(@as(usize, 0), try empty.vtable.read(empty, &buf, 0));
    // The implementation retains the module slice, not an allocated payload.
    for (fs.owned.items) |inode| {
        if (&inode.node == file) try testing.expect(inode.data.ptr == bytes[512..].ptr);
    }
    try testing.expectEqual(@as(ubik.off_t, 5), file.stat.size);
    try testing.expectEqual(@as(ubik.mode_t, ubik.S.IFREG | 0o4751), file.stat.mode);
    try testing.expectEqual(@as(usize, 0), file.refcount);
    try testing.expect(file.parent == bin);
}

test "root, implicit directories, and later explicit directory permissions" {
    const bytes = sampleArchive();
    var fs = try initramfs.FileSystem.init(testing.allocator, &bytes);
    defer fs.deinit();
    try testing.expect(fs.root.parent == fs.root);
    try testing.expectEqual(.directory, fs.root.kind);
    try testing.expectEqual(@as(ubik.mode_t, ubik.S.IFDIR | 0o750), fs.root.stat.mode);
    const usr = try lookup(fs.root, "usr");
    const bin = try lookup(usr, "bin");
    const file = try lookup(bin, "hello");
    try testing.expectEqual(@as(ubik.mode_t, ubik.S.IFDIR | 0o700), usr.stat.mode);
    try testing.expectEqual(@as(ubik.mode_t, ubik.S.IFDIR | 0o755), bin.stat.mode);
    try testing.expect(usr.parent == fs.root);
    try testing.expect(bin.parent == usr);
    const nodes = [_]*vfs.Node{ fs.root, usr, bin, file };
    for (nodes, 0..) |node, i| {
        try testing.expectEqual(@as(@TypeOf(node.stat.blksize), 512), node.stat.blksize);
        try testing.expectEqual(@as(ubik.nlink_t, 1), node.stat.nlink);
        try testing.expect(node.stat.ino != 0);
        for (nodes[0..i]) |other| try testing.expect(node.stat.ino != other.stat.ino);
    }
    var buf: [1]u8 = undefined;
    try testing.expectError(error.IsDir, bin.vtable.read(bin, &buf, 0));
    try testing.expectError(error.IsDir, fs.root.vtable.read(fs.root, &buf, 0));
    try testing.expectError(error.FileNotFound, lookup(fs.root, "missing"));
    try testing.expectError(error.NotDirectory, lookup(file, "child"));
    for ([_][]const u8{ "", ".", "..", "usr/bin", "bad\x00name", "/usr" }) |name|
        try testing.expectError(error.InvalidPath, lookup(fs.root, name));
}

test "empty archive still has an implicit root" {
    const bytes: [1024]u8 = @splat(0);
    var fs = try initramfs.FileSystem.init(testing.allocator, &bytes);
    defer fs.deinit();
    try testing.expectEqual(@as(ubik.mode_t, ubik.S.IFDIR | 0o755), fs.root.stat.mode);
    try testing.expect(fs.root.parent == fs.root);
}

test "writes are read only and open close never change refcounts" {
    const bytes = sampleArchive();
    var fs = try initramfs.FileSystem.init(testing.allocator, &bytes);
    defer fs.deinit();
    const file = try lookup(try lookup(try lookup(fs.root, "usr"), "bin"), "hello");
    for ([_]*vfs.Node{ fs.root, file }) |node| {
        try testing.expectError(error.ReadOnlyFileSystem, node.vtable.write(node, "changed", 0));
        try testing.expectError(error.ReadOnlyFileSystem, node.vtable.write(node, "", -1));
        try testing.expectError(error.OperationNotSupported, node.vtable.open(node, 0));
        try testing.expectError(error.OperationNotSupported, node.vtable.open(node, std.math.maxInt(u64)));
        node.vtable.close(node);
        try testing.expectEqual(@as(usize, 0), node.refcount);
    }
    var buf: [5]u8 = undefined;
    _ = try file.vtable.read(file, &buf, 0);
    try testing.expectEqualStrings("hello", &buf);
}

fn conflictArchive(first: tar.HeaderOptions, second: tar.HeaderOptions) [2048]u8 {
    var bytes: [2048]u8 = @splat(0);
    @memcpy(bytes[0..512], &tar.makeHeader(first));
    @memcpy(bytes[512..1024], &tar.makeHeader(second));
    return bytes;
}

test "duplicate files directories roots and file directory conflicts fail" {
    const cases = [_][2]tar.HeaderOptions{
        .{ .{ .name = "file" }, .{ .name = "./file" } },
        .{ .{ .name = "dir/", .kind = '5' }, .{ .name = "dir", .kind = '5' } },
        .{ .{ .name = ".", .kind = '5' }, .{ .name = "./", .kind = '5' } },
        .{ .{ .name = "file" }, .{ .name = "file/", .kind = '5' } },
        .{ .{ .name = "dir", .kind = '5' }, .{ .name = "dir" } },
        .{ .{ .name = "dir/child" }, .{ .name = "dir" } },
    };
    for (cases) |case| {
        const bytes = conflictArchive(case[0], case[1]);
        try testing.expectError(error.DuplicatePath, initramfs.FileSystem.init(testing.allocator, &bytes));
    }
    const bytes = conflictArchive(.{ .name = "file" }, .{ .name = "file/child" });
    try testing.expectError(error.NotDirectory, initramfs.FileSystem.init(testing.allocator, &bytes));
}

test "a directory can only be explicitly declared once after implicit creation" {
    var bytes: [2560]u8 = @splat(0);
    @memcpy(bytes[0..512], &tar.makeHeader(.{ .name = "dir/file" }));
    @memcpy(bytes[512..1024], &tar.makeHeader(.{ .name = "dir", .kind = '5' }));
    @memcpy(bytes[1024..1536], &tar.makeHeader(.{ .name = "dir/", .kind = '5' }));
    try testing.expectError(error.DuplicatePath, initramfs.FileSystem.init(testing.allocator, &bytes));
}

test "a malformed later header and invalid archive ending discard the whole tree" {
    var bytes = conflictArchive(.{ .name = "valid/file" }, .{ .name = "broken" });
    bytes[512] ^= 1;
    try testing.expectError(error.InvalidChecksum, initramfs.FileSystem.init(testing.allocator, &bytes));
    const valid = sampleArchive();
    try testing.expectError(error.MissingEndMarker, initramfs.FileSystem.init(testing.allocator, valid[0..2560]));
    var trailing = valid;
    trailing[trailing.len - 1] = 1;
    try testing.expectError(error.MissingEndMarker, initramfs.FileSystem.init(testing.allocator, &trailing));
    var padded: [4096]u8 = @splat(0);
    @memcpy(padded[0..valid.len], &valid);
    padded[padded.len - 1] = 1;
    try testing.expectError(error.NonzeroTrailingData, initramfs.FileSystem.init(testing.allocator, &padded));
}

test "VFS resolves absolute paths and bounds whole-file reads" {
    const bytes = sampleArchive();
    var fs = try initramfs.FileSystem.init(testing.allocator, &bytes);
    defer fs.deinit();
    try testing.expect(try vfs.lookupAt(fs.root, "/") == fs.root);
    try testing.expectEqual(.directory, (try vfs.lookupAt(fs.root, "/usr/bin/")).kind);
    for ([_][]const u8{ "", "relative", "//", "/usr//bin", "/usr/./bin", "/usr/../bin", "/usr\x00/bin" }) |path|
        try testing.expectError(error.InvalidPath, vfs.lookupAt(fs.root, path));
    try testing.expectError(error.FileNotFound, vfs.lookupAt(fs.root, "/bin/init"));
    try testing.expectError(error.NotDirectory, vfs.lookupAt(fs.root, "/usr/bin/hello/"));
    try testing.expectError(error.NotDirectory, vfs.lookupAt(fs.root, "/usr/bin/hello/child"));
    try testing.expectError(error.IsDir, vfs.readFileAt(testing.allocator, fs.root, "/usr", 5));
    try testing.expectError(error.FileTooBig, vfs.readFileAt(testing.allocator, fs.root, "/usr/bin/hello", 4));
    const content = try vfs.readFileAt(testing.allocator, fs.root, "/usr/bin/hello", 5);
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("hello", content);
    const empty = try vfs.readFileAt(testing.allocator, fs.root, "/empty", 0);
    defer testing.allocator.free(empty);
    try testing.expectEqual(@as(usize, 0), empty.len);
}

fn shortRead(_: *vfs.Node, buf: []u8, offset: ubik.off_t) vfs.ReadError!usize {
    const start: usize = @intCast(offset);
    const count = @min(@as(usize, 2), @min(buf.len, 5 - start));
    @memcpy(buf[0..count], "hello"[start..][0..count]);
    return count;
}

fn prematureEof(_: *vfs.Node, _: []u8, _: ubik.off_t) vfs.ReadError!usize {
    return 0;
}

fn readFailure(_: *vfs.Node, _: []u8, _: ubik.off_t) vfs.ReadError!usize {
    return error.Unexpected;
}

test "VFS retries short reads and frees buffers on EOF or read errors" {
    const bytes = sampleArchive();
    var fs = try initramfs.FileSystem.init(testing.allocator, &bytes);
    defer fs.deinit();
    const file = try vfs.lookupAt(fs.root, "/usr/bin/hello");
    const original = file.vtable;
    var vtable = original.*;
    file.vtable = &vtable;
    defer file.vtable = original;
    vtable.read = shortRead;
    const content = try vfs.readFileAt(testing.allocator, fs.root, "/usr/bin/hello", 5);
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("hello", content);
    vtable.read = prematureEof;
    try testing.expectError(error.UnexpectedEndOfFile, vfs.readFileAt(testing.allocator, fs.root, "/usr/bin/hello", 5));
    vtable.read = readFailure;
    try testing.expectError(error.Unexpected, vfs.readFileAt(testing.allocator, fs.root, "/usr/bin/hello", 5));
}

fn mountWithAllocator(allocator: std.mem.Allocator) !void {
    const bytes = sampleArchive();
    var fs = try initramfs.FileSystem.init(allocator, &bytes);
    defer fs.deinit();
    const file = try lookup(try lookup(try lookup(fs.root, "usr"), "bin"), "hello");
    var buf: [5]u8 = undefined;
    try testing.expectEqual(@as(usize, 5), try file.vtable.read(file, &buf, 0));
    try testing.expectEqualStrings("hello", &buf);
    const content = try vfs.readFileAt(allocator, fs.root, "/usr/bin/hello", 5);
    defer allocator.free(content);
    try testing.expectEqualStrings("hello", content);
}

fn failedMountWithAllocator(allocator: std.mem.Allocator, malformed: bool) !void {
    var bytes = conflictArchive(.{ .name = "nested/valid" }, .{ .name = "nested/valid" });
    if (malformed) bytes[512] ^= 1;
    var fs = initramfs.FileSystem.init(allocator, &bytes) catch |err| {
        if (err == error.OutOfMemory) return err;
        try testing.expect(err == (if (malformed) error.InvalidChecksum else error.DuplicatePath));
        return;
    };
    defer fs.deinit();
    return error.TestUnexpectedResult;
}

test "all mount allocation failures clean up nodes names and child maps" {
    try testing.checkAllAllocationFailures(testing.allocator, mountWithAllocator, .{});
    try testing.checkAllAllocationFailures(testing.allocator, failedMountWithAllocator, .{false});
    try testing.checkAllAllocationFailures(testing.allocator, failedMountWithAllocator, .{true});
}

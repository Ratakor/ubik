//! Host-only descriptor tests using stable mock nodes and no root allocator.
const std = @import("std");
const ubik = @import("ubik");
const fd = @import("../../fd.zig");
const vfs = @import("../../vfs.zig");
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

const Fixture = struct {
    node: vfs.Node = undefined,
    read_calls: usize = 0,
    open_calls: usize = 0,
    close_calls: usize = 0,
    last_offset: ubik.off_t = -1,
    behavior: enum { bytes, short, eof, failure, invalid, one } = .bytes,

    // Initialize in place: the node context and parent must remain pinned.
    fn init(self: *Fixture) void {
        self.* = .{};
        self.node = .{
            .name = &.{},
            .context = self,
            .vtable = &vtable,
            .kind = .file,
            .stat = std.mem.zeroes(ubik.Stat),
            .refcount = 7,
            .parent = &self.node,
        };
        self.node.stat.size = 5;
    }

    fn from(node: *vfs.Node) *Fixture {
        return @ptrCast(@alignCast(node.context));
    }

    const vtable: vfs.Node.VTable = .{
        .open = open,
        .close = close,
        .read = read,
    };

    fn open(node: *vfs.Node, _: u64) vfs.OpenError!void {
        from(node).open_calls += 1;
        return error.OperationNotSupported;
    }

    fn close(node: *vfs.Node) void {
        from(node).close_calls += 1;
    }

    fn read(node: *vfs.Node, buffer: []u8, offset: ubik.off_t) vfs.ReadError!usize {
        const self = from(node);
        self.read_calls += 1;
        self.last_offset = offset;
        switch (self.behavior) {
            .failure => return error.Unexpected,
            .invalid => return buffer.len + 1,
            .eof => return 0,
            .one => return 1,
            .bytes, .short => {},
        }
        if (offset < 0) return error.InvalidOffset;
        if (offset >= 5) return 0;
        const start: usize = @intCast(offset);
        const count = @min(buffer.len, @min(5 - start, if (self.behavior == .short) @as(usize, 2) else 5));
        @memcpy(buffer[0..count], "hello"[start..][0..count]);
        return count;
    }
};

test "opens borrow nodes and maintain independent offsets" {
    var fixture: Fixture = undefined;
    fixture.init();
    var table: fd.Table = .{};
    try testing.expect(table.isEmpty());
    const first = try table.open(&fixture.node);
    const second = try table.open(&fixture.node);
    try testing.expectEqual(fd.first_fd, first);
    try testing.expectEqual(fd.first_fd + 1, second);
    try testing.expect(!table.isEmpty());
    try testing.expect((try table.get(first)).node == &fixture.node);
    try testing.expectEqual(@as(ubik.off_t, 0), (try table.get(first)).offset);
    var buffer: [8]u8 = @splat(0xaa);
    try testing.expectEqual(@as(usize, 2), try table.read(first, buffer[0..2]));
    try testing.expectEqualStrings("he", buffer[0..2]);
    try testing.expectEqual(@as(ubik.off_t, 2), (try table.get(first)).offset);
    try testing.expectEqual(@as(ubik.off_t, 0), (try table.get(second)).offset);
    try testing.expectEqual(@as(usize, 3), try table.read(first, &buffer));
    try testing.expectEqualStrings("llo", buffer[0..3]);
    try testing.expectEqual(@as(u8, 0xaa), buffer[3]);
    try testing.expectEqual(@as(ubik.off_t, 2), fixture.last_offset);
    try testing.expectEqual(@as(usize, 5), try table.read(second, &buffer));
    try testing.expectEqualStrings("hello", buffer[0..5]);
    try testing.expectEqual(@as(usize, 0), try table.read(first, &buffer));
    try testing.expectEqual(@as(ubik.off_t, 5), (try table.get(first)).offset);
    try testing.expectEqual(@as(usize, 4), fixture.read_calls);
    try testing.expectEqual(@as(usize, 0), fixture.open_calls);
    try testing.expectEqual(@as(usize, 7), fixture.node.refcount);
}

test "short reads EOF zero buffers and failures each use one positional read" {
    var fixture: Fixture = undefined;
    fixture.init();
    var table: fd.Table = .{};
    const number = try table.open(&fixture.node);
    var buffer: [8]u8 = undefined;
    fixture.behavior = .short;
    try testing.expectEqual(@as(usize, 2), try table.read(number, &buffer));
    try testing.expectEqualStrings("he", buffer[0..2]);
    try testing.expectEqual(@as(usize, 1), fixture.read_calls);
    try testing.expectEqual(@as(ubik.off_t, 2), (try table.get(number)).offset);
    try testing.expectEqual(@as(usize, 0), try table.read(number, buffer[0..0]));
    try testing.expectEqual(@as(usize, 2), fixture.read_calls);
    fixture.behavior = .eof;
    try testing.expectEqual(@as(usize, 0), try table.read(number, &buffer));
    try testing.expectEqual(@as(usize, 3), fixture.read_calls);
    fixture.behavior = .failure;
    try testing.expectError(error.Unexpected, table.read(number, &buffer));
    try testing.expectEqual(@as(usize, 4), fixture.read_calls);
    fixture.behavior = .invalid;
    try testing.expectError(error.InvalidRead, table.read(number, &buffer));
    try testing.expectEqual(@as(usize, 5), fixture.read_calls);
    try testing.expectEqual(@as(ubik.off_t, 2), (try table.get(number)).offset);
    try testing.expectEqual(@as(ubik.off_t, 2), fixture.last_offset);
}

test "negative offsets and overflow never change the descriptor offset" {
    var fixture: Fixture = undefined;
    fixture.init();
    var table: fd.Table = .{};
    const number = try table.open(&fixture.node);
    const descriptor = try table.get(number);
    var buffer: [1]u8 = undefined;
    for ([_]ubik.off_t{ -1, std.math.minInt(ubik.off_t) }) |offset| {
        descriptor.offset = offset;
        try testing.expectError(error.InvalidOffset, table.read(number, &buffer));
        try testing.expectEqual(offset, descriptor.offset);
    }
    try testing.expectEqual(@as(usize, 0), fixture.read_calls);
    descriptor.offset = std.math.maxInt(ubik.off_t) - 1;
    fixture.behavior = .one;
    try testing.expectEqual(@as(usize, 1), try table.read(number, &buffer));
    try testing.expectEqual(std.math.maxInt(ubik.off_t), descriptor.offset);
    try testing.expectError(error.InvalidOffset, table.read(number, &buffer));
    try testing.expectEqual(std.math.maxInt(ubik.off_t), descriptor.offset);
    try testing.expectEqual(@as(usize, 2), fixture.read_calls);
    fixture.behavior = .eof;
    try testing.expectEqual(@as(usize, 0), try table.read(number, &buffer));
    try testing.expectEqual(std.math.maxInt(ubik.off_t), descriptor.offset);
    try testing.expectEqual(@as(usize, 3), fixture.read_calls);
}

test "only regular files with nonnegative sizes can be opened" {
    var fixture: Fixture = undefined;
    fixture.init();
    var table: fd.Table = .{};
    for (std.meta.tags(vfs.Node.Kind)) |kind| {
        fixture.node.kind = kind;
        if (kind == .file) continue;
        try testing.expectError(if (kind == .directory) error.IsDir else error.OperationNotSupported, table.open(&fixture.node));
        try testing.expect(table.isEmpty());
    }
    fixture.node.kind = .file;
    fixture.node.stat.size = -1;
    try testing.expectError(error.InvalidOffset, table.open(&fixture.node));
    try testing.expect(table.isEmpty());
    for ([_]ubik.off_t{ 0, std.math.maxInt(ubik.off_t) }) |size| {
        fixture.node.stat.size = size;
        const number = try table.open(&fixture.node);
        try testing.expectEqual(fd.first_fd, number);
        try table.close(number);
    }
    try testing.expectEqual(@as(usize, 0), fixture.open_calls);
    try testing.expectEqual(@as(usize, 0), fixture.close_calls);
    try testing.expectEqual(@as(usize, 7), fixture.node.refcount);
}

test "capacity is 32 and close reuses the lowest free slot" {
    var fixture: Fixture = undefined;
    fixture.init();
    var table: fd.Table = .{};
    try testing.expectEqual(@as(usize, 32), fd.max_open);
    for (0..fd.max_open) |i|
        try testing.expectEqual(fd.first_fd + @as(u64, @intCast(i)), try table.open(&fixture.node));
    try testing.expectError(error.NoDescriptors, table.open(&fixture.node));
    try table.close(fd.first_fd + 7);
    try table.close(fd.first_fd + 2);
    try testing.expectError(error.BadFileDescriptor, table.get(fd.first_fd + 2));
    try testing.expectError(error.BadFileDescriptor, table.close(fd.first_fd + 2));
    try testing.expectEqual(fd.first_fd + 2, try table.open(&fixture.node));
    try testing.expectEqual(fd.first_fd + 7, try table.open(&fixture.node));
    try testing.expectError(error.NoDescriptors, table.open(&fixture.node));
    try testing.expectEqual(@as(usize, 0), fixture.close_calls);
    try testing.expectEqual(@as(usize, 7), fixture.node.refcount);
}

test "invalid descriptor bounds and empty slots fail without VFS calls" {
    var fixture: Fixture = undefined;
    fixture.init();
    var table: fd.Table = .{};
    _ = try table.open(&fixture.node);
    var buffer: [1]u8 = undefined;
    for ([_]u64{ 0, 1, 2, fd.first_fd + 1, fd.first_fd + fd.max_open - 1, fd.first_fd + fd.max_open, std.math.maxInt(u64) }) |number| {
        try testing.expectError(error.BadFileDescriptor, table.get(number));
        try testing.expectError(error.BadFileDescriptor, table.read(number, &buffer));
        try testing.expectError(error.BadFileDescriptor, table.close(number));
    }
    try testing.expectEqual(@as(usize, 0), fixture.read_calls);
    try testing.expectEqual(@as(usize, 0), fixture.close_calls);
}

test "clear is idempotent and never calls VFS close or changes refcounts" {
    var first: Fixture = undefined;
    first.init();
    var second: Fixture = undefined;
    second.init();
    var table: fd.Table = .{};
    table.clear();
    try testing.expect(table.isEmpty());
    for (0..fd.max_open) |i| {
        _ = try table.open(if (i % 2 == 0) &first.node else &second.node);
    }
    table.clear();
    table.clear();
    try testing.expect(table.isEmpty());
    for (0..fd.max_open) |i|
        try testing.expectError(error.BadFileDescriptor, table.get(fd.first_fd + @as(u64, @intCast(i))));
    for ([_]*Fixture{ &first, &second }) |fixture| {
        try testing.expectEqual(@as(usize, 0), fixture.open_calls);
        try testing.expectEqual(@as(usize, 0), fixture.close_calls);
        try testing.expectEqual(@as(usize, 7), fixture.node.refcount);
    }
    try testing.expectEqual(fd.first_fd, try table.open(&first.node));
    try testing.expectEqual(@as(ubik.off_t, 0), (try table.get(fd.first_fd)).offset);
}

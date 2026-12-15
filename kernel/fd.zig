//! Allocation-free descriptors borrowing immutable, pinned VFS file nodes.
const std = @import("std");
const ubik = @import("ubik");
const vfs = @import("vfs.zig");

pub const first_fd: u64 = 3;
pub const max_open: usize = 32;

pub const Error = error{
    BadFileDescriptor,
    NoDescriptors,
    IsDir,
    OperationNotSupported,
    InvalidRead,
    InvalidOffset,
};

/// Callers serialize all access (including returned descriptor pointers) with
/// Process.fds_lock. Nodes must outlive the table; no VFS references are acquired.
pub const Table = struct {
    slots: [max_open]?vfs.FileDescriptor = @splat(null),

    pub fn open(self: *Table, node: *vfs.Node) Error!u64 {
        switch (node.kind) {
            .file => {},
            .directory => return error.IsDir,
            else => return error.OperationNotSupported,
        }
        if (node.stat.size < 0) return error.InvalidOffset;
        for (&self.slots, 0..) |*slot, i| {
            if (slot.* == null) {
                slot.* = .{ .node = node, .offset = 0 };
                return first_fd + @as(u64, @intCast(i));
            }
        }
        return error.NoDescriptors;
    }

    pub fn get(self: *Table, fd: u64) Error!*vfs.FileDescriptor {
        if (fd < first_fd or fd - first_fd >= max_open) return error.BadFileDescriptor;
        return if (self.slots[@intCast(fd - first_fd)]) |*descriptor|
            descriptor
        else
            error.BadFileDescriptor;
    }

    /// Syscalls also hold the address-space lock while copying to user memory.
    /// The node's positional reader must not allocate or fault under those locks.
    pub fn read(self: *Table, fd: u64, buffer: []u8) (vfs.ReadError || Error)!usize {
        const descriptor = try self.get(fd);
        if (descriptor.offset < 0) return error.InvalidOffset;
        const count = try descriptor.node.vtable.read(descriptor.node, buffer, descriptor.offset);
        if (count > buffer.len) return error.InvalidRead;
        const advance = std.math.cast(ubik.off_t, count) orelse return error.InvalidOffset;
        const next = @addWithOverflow(descriptor.offset, advance);
        if (next[1] != 0) return error.InvalidOffset;
        descriptor.offset = next[0];
        return count;
    }

    pub fn close(self: *Table, fd: u64) Error!void {
        _ = try self.get(fd);
        self.slots[@intCast(fd - first_fd)] = null;
    }

    pub fn clear(self: *Table) void {
        self.slots = @splat(null);
    }

    pub fn isEmpty(self: *const Table) bool {
        for (self.slots) |slot| {
            if (slot != null) return false;
        }
        return true;
    }
};

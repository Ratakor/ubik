//! Immutable USTAR filesystem. Archive bytes are borrowed and must outlive the
//! filesystem and all uses of its nodes. The caller must not copy ownership or
//! retain nodes after deinit.
const std = @import("std");
const ubik = @import("ubik");
const vfs = @import("../vfs.zig");
const tar = @import("tar.zig");

const Inode = struct {
    node: vfs.Node,
    children: std.StringHashMapUnmanaged(*Inode) = .{},
    data: []const u8 = "",
    declared: bool = false,

    const vtable: vfs.Node.VTable = .{
        .lookup = lookup,
        .next_child = nextChild,
        .read = read,
        .open = open,
        .close = close,
        .write = write,
    };

    fn fromNode(node: *vfs.Node) *Inode {
        return @ptrCast(@alignCast(node.context));
    }

    fn nextChild(node: *vfs.Node, cookie: *usize) ?*vfs.Node {
        var iterator = fromNode(node).children.iterator();
        iterator.index = @intCast(cookie.*);
        const entry = iterator.next() orelse return null;
        cookie.* = iterator.index;
        return &entry.value_ptr.*.node;
    }

    fn lookup(node: *vfs.Node, name: []const u8) vfs.LookupError!*vfs.Node {
        if (node.kind != .directory) return error.NotDirectory;
        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or
            std.mem.indexOfAny(u8, name, "/\x00") != null) return error.InvalidPath;
        const child = fromNode(node).children.get(name) orelse return error.FileNotFound;
        return &child.node;
    }

    fn read(node: *vfs.Node, buf: []u8, offset: ubik.off_t) vfs.ReadError!usize {
        if (node.kind == .directory) return error.IsDir;
        const start = std.math.cast(usize, offset) orelse return error.InvalidOffset;
        const data = fromNode(node).data;
        if (start >= data.len) return 0;
        const len = @min(buf.len, data.len - start);
        @memcpy(buf[0..len], data[start..][0..len]);
        return len;
    }

    fn open(_: *vfs.Node, _: u64) vfs.OpenError!void {
        return error.OperationNotSupported;
    }

    fn close(_: *vfs.Node) void {}

    fn write(_: *vfs.Node, _: []const u8, _: ubik.off_t) vfs.WriteError!usize {
        return error.ReadOnlyFileSystem;
    }
};

pub const FileSystem = struct {
    root: *vfs.Node,
    allocator: std.mem.Allocator,
    owned: std.ArrayList(*Inode) = .empty,

    /// Only publish the tree after the iterator validates the entire archive,
    /// including the end marker and any trailing record padding.
    pub fn init(allocator: std.mem.Allocator, bytes: []const u8) !FileSystem {
        var self: FileSystem = .{ .root = undefined, .allocator = allocator };
        errdefer self.deinit();
        const root = try self.create(null, "/", .directory);
        self.root = &root.node;
        var iterator = tar.Iterator.init(bytes);
        while (try iterator.next()) |entry| try self.insert(root, &entry);
        return self;
    }

    pub fn deinit(self: *FileSystem) void {
        // Do not traverse parents/children: partial construction can leave
        // unlinked inodes, and other inodes may already have been freed.
        for (self.owned.items) |inode| {
            inode.children.deinit(self.allocator);
            self.allocator.free(inode.node.name);
            self.allocator.destroy(inode);
        }
        self.owned.deinit(self.allocator);
        self.* = undefined;
    }

    fn create(self: *FileSystem, parent: ?*Inode, name: []const u8, kind: vfs.Node.Kind) !*Inode {
        const inode = try self.allocator.create(Inode);
        errdefer self.allocator.destroy(inode);
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        inode.* = .{ .node = .{
            .name = owned_name,
            .context = inode,
            .vtable = &Inode.vtable,
            .kind = kind,
            .stat = std.mem.zeroes(ubik.Stat),
            .open_flags = 0,
            .refcount = 0,
            .parent = if (parent) |p| &p.node else &inode.node,
        } };
        inode.node.stat.mode = mode(kind, 0o755);
        inode.node.stat.blksize = 512;
        inode.node.stat.nlink = 1;
        inode.node.stat.ino = std.math.cast(ubik.ino_t, self.owned.items.len + 1) orelse return error.NumericOverflow;
        try self.owned.append(self.allocator, inode);
        return inode;
    }

    fn mode(kind: vfs.Node.Kind, permissions: u32) ubik.mode_t {
        return (if (kind == .directory) @as(ubik.mode_t, ubik.S.IFDIR) else ubik.S.IFREG) |
            @as(ubik.mode_t, @intCast(permissions & 0o7777));
    }

    fn insert(self: *FileSystem, root: *Inode, entry: *const tar.Entry) !void {
        if (entry.data.len > std.math.maxInt(ubik.off_t)) return error.InvalidOffset;
        const kind: vfs.Node.Kind = if (entry.kind == .directory) .directory else .file;
        var inode = root;
        if (entry.path().len != 0) {
            var components = std.mem.splitScalar(u8, entry.path(), '/');
            while (components.next()) |name| {
                if (name.len > 255) return error.NameTooLong;
                if (inode.node.kind != .directory) return error.NotDirectory;
                const child_kind: vfs.Node.Kind = if (components.index == null) kind else .directory;
                if (inode.children.get(name)) |child| {
                    inode = child;
                } else {
                    const child = try self.create(inode, name, child_kind);
                    // create has transferred ownership to the flat list, even
                    // if allocating this directory's map now fails.
                    try inode.children.put(self.allocator, child.node.name, child);
                    inode = child;
                }
            }
        }
        if (inode.declared or inode.node.kind != kind) return error.DuplicatePath;
        inode.declared = true;
        inode.data = entry.data;
        inode.node.stat.mode = mode(kind, entry.mode);
        inode.node.stat.size = @intCast(entry.data.len);
    }
};

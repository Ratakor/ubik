//! Boot archive ownership is permanent: VFS nodes borrow Limine module bytes.
const std = @import("std");
const root = @import("root");
const initramfs = @import("fs/initramfs.zig");
const vfs = @import("vfs.zig");

pub const max_archive_size = 64 * 1024 * 1024;
var filesystem: ?initramfs.FileSystem = null;

pub fn init() !void {
    if (filesystem != null) return error.AlreadyMounted;
    const response = root.module_request.response orelse return error.MissingBootArchive;
    var archive: ?[]const u8 = null;
    for (response.modules()) |module| {
        const path = std.mem.span(module.path);
        if (!std.mem.eql(u8, path, "base.tar") and !std.mem.endsWith(u8, path, "/base.tar")) continue;
        if (archive != null) return error.DuplicateBootArchive;
        const size = std.math.cast(usize, module.size) orelse return error.BootArchiveTooLarge;
        if (size > max_archive_size) return error.BootArchiveTooLarge;
        archive = module.address[0..size];
    }
    filesystem = try initramfs.FileSystem.init(root.allocator, archive orelse return error.MissingBootArchive);
    vfs.init(filesystem.?.root);
    root.serial.print("UBIK BOOT archive mounted: base.tar\n", .{});
}

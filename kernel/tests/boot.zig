//! Boot-path regressions share the production filesystem and process loader.

const root = @import("root");
const initramfs = @import("../fs/initramfs.zig");
const userspace = @import("../userspace.zig");
const fixture = @import("archive.zig");
const fail = @import("guest.zig").fail;

fn check(ok: bool, reason: []const u8) void {
    if (!ok) fail(reason);
}

pub fn run() void {
    const processes = root.sched.processes.items.len;
    const threads = root.sched.kernel_process.threads.items.len;
    const init = root.vfs.lookup("/bin/init") catch fail("boot VFS init lookup");
    check(init.kind == .file and init.stat.size > 0, "boot VFS init metadata");

    const empty: [1024]u8 = @splat(0);
    var missing = initramfs.FileSystem.init(root.allocator, &empty) catch fail("empty boot archive");
    defer missing.deinit();
    if (userspace.createFromFile(missing.root, "/bin/init", &.{"init"}, &.{"UBIK=1"})) |_| {
        fail("missing init unexpectedly loaded");
    } else |err| check(err == error.FileNotFound, "missing init diagnostic");
    check(root.sched.processes.items.len == processes, "missing init leaked process");

    var bytes: [2048]u8 = @splat(0);
    const payload = "not an ELF";
    @memcpy(bytes[0..512], &fixture.makeHeader(.{ .name = "bin/init", .size = payload.len, .mode = 0o755 }));
    @memcpy(bytes[512..][0..payload.len], payload);
    var malformed = initramfs.FileSystem.init(root.allocator, &bytes) catch fail("malformed ELF fixture mount");
    defer malformed.deinit();
    if (userspace.createFromFile(malformed.root, "/bin/init", &.{"init"}, &.{"UBIK=1"})) |_| {
        fail("malformed init unexpectedly loaded");
    } else |err| check(err == error.InvalidElf, "malformed init diagnostic");
    check(root.sched.processes.items.len == processes, "malformed init leaked process");

    if (initramfs.FileSystem.init(root.allocator, bytes[0 .. 512 + payload.len])) |_| {
        fail("truncated boot archive unexpectedly mounted");
    } else |err| check(err == error.TruncatedPadding, "truncated archive diagnostic");
    if (initramfs.FileSystem.init(root.allocator, bytes[0..1024])) |_| {
        fail("unterminated boot archive unexpectedly mounted");
    } else |err| check(err == error.MissingEndMarker, "missing archive ending diagnostic");

    // Exercise successful construction/cancellation through the same file path,
    // before the userspace suite actually runs and reaps this archived program.
    const process = userspace.createFromFile(root.vfs.root_node, "/bin/init", &.{"init"}, &.{"UBIK=1"}) catch fail("archive init construction");
    process.threads.items[0].deinit() catch fail("archive init cancellation");
    process.deinit() catch fail("archive init cancellation reap");
    check(root.sched.processes.items.len == processes and
        root.sched.kernel_process.threads.items.len == threads, "boot rollback registry leak");
    root.serial.print("UBIK SELFTEST boot/archive/VFS/rollback PASS\n", .{});
}

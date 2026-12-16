const sched = @import("sched.zig");
const elf = @import("elf.zig");
const root = @import("root");
const vfs = @import("vfs.zig");
const std = @import("std");

pub const max_image_size = 16 * 1024 * 1024;

pub fn createLinuxFromFile(start: *vfs.Node, path: []const u8, argv: []const []const u8, environ: []const []const u8) !*sched.Process {
    const image = try vfs.readFileAt(root.allocator, start, path, max_image_size);
    defer root.allocator.free(image);
    return createLinux(image, argv, environ);
}

/// Construct an exclusively owned Linux image from VFS or RAM-file bytes.
/// The first user thread is unstarted and unqueued, suitable for exec transfer.
pub fn createLinux(image: []const u8, argv: []const []const u8, environ: []const []const u8) !*sched.Process {
    const process = try sched.Process.init(null, null);
    errdefer process.deinit() catch unreachable;
    const state = try root.allocator.create(@import("linux/state.zig").State);
    state.* = .{};
    process.linux_state = state;
    try state.fds.initConsole();
    const aux = try elf.loadLinux(image, process.addr_space);
    var image_end: u64 = 0;
    for (process.addr_space.mmap_ranges.items) |range| image_end = @max(image_end, range.base + range.length);
    state.brk_base = std.mem.alignForward(u64, image_end, 4096);
    state.brk_current = state.brk_base;
    state.brk_mapped = state.brk_base;
    try randomBytes(&state.stack_random);
    _ = try sched.Thread.initUser(process, aux, argv, environ, 1);
    return process;
}

// Fail closed when no hardware entropy source is available; never give libc a
// constant canary. Linux test guests explicitly enable RDRAND with -cpu max.
fn randomBytes(bytes: *[16]u8) !void {
    if (root.arch.cpuid(1, 0).ecx & (1 << 30) == 0) return error.NoHardwareRandom;
    for (0..2) |word| {
        var random: u64 = undefined;
        var ready: u8 = 0;
        for (0..16) |_| {
            asm volatile ("rdrand %%rax; setc %%dl"
                : [_] "={rax}" (random),
                  [_] "={dl}" (ready),
                :
                : .{ .memory = true });
            if (ready != 0) break;
        } else return error.NoHardwareRandom;
        std.mem.writeInt(u64, bytes[word * 8 ..][0..8], random, .little);
    }
}

/// The immutable filesystem root stays pinned throughout the read. ELF loading
/// copies backing data, so the temporary image can be freed before returning.
pub fn createFromFile(start: *vfs.Node, path: []const u8, argv: []const []const u8, environ: []const []const u8) !*sched.Process {
    const image = try vfs.readFileAt(root.allocator, start, path, max_image_size);
    defer root.allocator.free(image);
    return create(image, argv, environ);
}

pub fn spawnFromFile(start: *vfs.Node, path: []const u8, argv: []const []const u8, environ: []const []const u8) !*sched.Process {
    return enqueue(try createFromFile(start, path, argv, environ));
}

/// Construct an exclusively owned process and its first, unqueued user thread.
/// The caller may inspect it before enqueueing, or cancel the thread then reap.
pub fn create(image: []const u8, argv: []const []const u8, environ: []const []const u8) !*sched.Process {
    const process = try sched.Process.init(null, null);
    errdefer process.deinit() catch unreachable;
    const aux = try elf.load(image, process.addr_space);
    _ = try sched.Thread.initUser(process, aux, argv, environ, 1);
    return process;
}

/// Ownership transfers to the caller; waitExited and deinit reap the process.
pub fn spawn(image: []const u8, argv: []const []const u8, environ: []const []const u8) !*sched.Process {
    return enqueue(try create(image, argv, environ));
}

fn enqueue(process: *sched.Process) !*sched.Process {
    errdefer {
        process.threads.items[0].deinit() catch unreachable;
        process.deinit() catch unreachable;
    }
    try sched.enqueue(process.threads.items[0]);
    return process;
}

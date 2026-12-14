const sched = @import("sched.zig");
const elf = @import("elf.zig");
const root = @import("root");
const vfs = @import("vfs.zig");

pub const max_image_size = 16 * 1024 * 1024;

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

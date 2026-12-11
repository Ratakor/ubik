const sched = @import("sched.zig");
const elf = @import("elf.zig");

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
    const process = try create(image, argv, environ);
    errdefer {
        process.threads.items[0].deinit() catch unreachable;
        process.deinit() catch unreachable;
    }
    try sched.enqueue(process.threads.items[0]);
    return process;
}

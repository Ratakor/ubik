//! Single-threaded Linux fork/exec/wait. Published children stay parent-owned
//! until wait reaps them or parent exit transfers them to the orphan reaper.
//! No descriptor or lifecycle lock is held while sleeping.
const std = @import("std");
const root = @import("root");
const user = @import("../user_memory.zig");
const userspace = @import("../userspace.zig");
const event = @import("../event.zig");
const io = @import("io.zig");
const files = @import("files.zig");
const environment = @import("environment.zig");

fn failure(err: anyerror) i64 {
    return switch (err) {
        error.InvalidElf, error.UnsupportedElf, error.OverlappingSegments, error.InvalidEntry => -8,
        error.InvalidProcess, error.UnsupportedInheritance => -11,
        error.TooManyStrings, error.StackOverflow => -7,
        else => files.errno(err),
    };
}

pub fn fork(ctx: *const root.arch.Context, vfork: bool) i64 {
    const parent = root.sched.currentProcess();
    if (parent.children.items.len >= 32) return -11;
    const child = root.sched.Process.forkLinux(parent) catch |err| return failure(err);
    const thread = root.sched.Thread.forkUser(root.sched.currentThread(), ctx, child) catch |err| {
        child.deinit() catch unreachable;
        return failure(err);
    };
    root.sched.enqueue(thread) catch |err| {
        thread.deinit() catch unreachable;
        child.deinit() catch unreachable;
        return failure(err);
    };
    if (vfork) {
        while (!child.exited.load(.acquire) and child.exec_epoch.load(.acquire) == 0) root.sched.yield();
    }
    return child.id;
}

fn readVector(pointer: u64, strings: *std.ArrayList([]const u8)) !void {
    if (pointer == 0) return;
    for (0..65) |i| {
        const address = std.math.add(u64, pointer, i * 8) catch return error.Fault;
        var entry: u64 = 0;
        try user.read(address, std.mem.asBytes(&entry));
        if (entry == 0) return;
        if (strings.items.len == 64) return error.TooManyStrings;
        var buffer: [4096]u8 = undefined;
        const value = try user.string(entry, &buffer);
        const owned = try root.allocator.dupe(u8, value);
        errdefer root.allocator.free(owned);
        try strings.append(root.allocator, owned);
    }
    return error.TooManyStrings;
}

fn freeVector(strings: *std.ArrayList([]const u8)) void {
    for (strings.items) |string| root.allocator.free(string);
    strings.deinit(root.allocator);
}

pub fn execve(ctx: *root.arch.Context, address: u64, argv: u64, environ: u64) i64 {
    var path_storage: [4096]u8 = undefined;
    const path = environment.path(address, &path_storage) catch |err| return failure(err);
    var temporary: io.Table = .{};
    defer temporary.closeAll();
    const number = temporary.open(path, 0, 0) catch |err| return failure(err);
    const file = temporary.acquire(number) catch unreachable;
    defer file.release();
    const stat = file.stat() catch |err| return failure(err);
    if (stat.mode & 0o111 == 0) return -13;
    const length = std.math.cast(usize, stat.size) orelse return -8;
    if (length > userspace.max_image_size) return -7;
    const image = root.allocator.alloc(u8, length) catch return -12;
    defer root.allocator.free(image);
    var copied: usize = 0;
    while (copied < image.len) {
        const count = file.read(image[copied..]) catch |err| return failure(err);
        if (count == 0) return -8;
        copied += count;
    }
    var args: std.ArrayList([]const u8) = .empty;
    defer freeVector(&args);
    var env: std.ArrayList([]const u8) = .empty;
    defer freeVector(&env);
    readVector(argv, &args) catch |err| return failure(err);
    readVector(environ, &env) catch |err| return failure(err);
    if (args.items.len + env.items.len > 64) return -7;
    const replacement = userspace.createLinux(image, args.items, env.items) catch |err| return failure(err);
    const next = root.sched.installLinuxExec(replacement) catch |err| {
        replacement.threads.items[0].deinit() catch unreachable;
        replacement.deinit() catch unreachable;
        return failure(err);
    };
    ctx.* = next;
    return 0;
}

pub fn wait4(pid_bits: u64, status: u64, options: u64, usage: u64) i64 {
    const pid: i64 = @bitCast(pid_bits);
    if (options & ~@as(u64, 1) != 0) return -22;
    if (pid == 0 or pid < -1) return -95; // Process-group waits need a real group model.
    if (status != 0) user.validate(status, 4, true) catch return -14;
    if (usage != 0) user.validate(usage, 144, true) catch return -14;
    const parent = root.sched.currentProcess();
    while (true) {
        var matching = false;
        // The single parent thread owns child registration/reap. Children only
        // publish completion; they never remove themselves from these lists.
        for (parent.children.items) |child| {
            if (pid > 0 and child.id != pid) continue;
            matching = true;
            if (!child.exited.load(.acquire)) continue;
            const code: u32 = (@as(u32, @bitCast(child.exit_status)) & 255) << 8;
            if (status != 0) user.write(status, std.mem.asBytes(&code)) catch return -14;
            if (usage != 0) {
                const zero: [144]u8 = @splat(0);
                user.write(usage, &zero) catch return -14;
            }
            const id = child.id;
            child.deinit() catch return -16;
            return id;
        }
        if (!matching) return -10;
        if (options & 1 != 0) return 0;
        if (parent.child_events.items.len > 32) return -11;
        _ = event.awaitEvents(parent.child_events.items, true);
    }
}

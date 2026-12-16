//! Bounded Linux x86-64 compatibility for static musl programs. int80 is separate.
const std = @import("std");
const root = @import("root");
const native = @import("syscall.zig");
const user = @import("user_memory.zig");
const memory = @import("linux/memory.zig");
const environment = @import("linux/environment.zig");

fn fault(err: user.Error) i64 {
    return if (err == error.NameTooLong) -36 else -14;
}

fn open(address: u64, flags: u64) i64 {
    var buffer: [4096]u8 = undefined;
    const path = environment.path(address, &buffer) catch |err| return fault(err);
    const node = root.vfs.lookup(path) catch |err| return switch (err) {
        error.FileNotFound => -2,
        error.NotDirectory => -20,
        else => -22,
    };
    if (flags & (3 | 0x40 | 0x200 | 0x400) != 0) return -30;
    if (flags & ~@as(u64, 0x80000 | 0x8000 | 0x800 | 0x100) != 0) return -22;
    const process = root.sched.currentProcess();
    process.fds_lock.lock();
    defer process.fds_lock.unlock();
    return @intCast(process.fds.open(node) catch |err| return switch (err) {
        error.NoDescriptors => -24,
        error.IsDir => -21,
        else => -22,
    });
}

fn writev(fd: u64, pointer: u64, count: u64) i64 {
    if (fd != 1 and fd != 2) return -9;
    if (count > 1024) return -22;
    const Iovec = extern struct { base: u64, length: u64 };
    var storage: [1024]Iovec = undefined;
    const vectors = storage[0..@intCast(count)];
    user.read(pointer, std.mem.sliceAsBytes(vectors)) catch return -14;
    var total: u64 = 0;
    for (vectors) |vector| {
        if (vector.length > native.max_write - total) return -22;
        user.validate(vector.base, vector.length, false) catch return -14;
        total += vector.length;
    }
    var written: i64 = 0;
    for (vectors) |vector| {
        const result = native.write(fd, vector.base, vector.length);
        if (result < 0) return if (written == 0) result else written;
        written += result;
    }
    return written;
}

fn archPrctl(code: u64, address: u64) i64 {
    switch (code) {
        0x1002 => { // ARCH_SET_FS
            if (address >= native.user_end) return -1;
            root.sched.currentThread().fs_base = address;
            root.arch.wrmsr(.fs_base, address);
            return 0;
        },
        0x1003 => {
            var value = root.sched.currentThread().fs_base;
            user.write(address, std.mem.asBytes(&value)) catch return -14;
            return 0;
        },
        else => return -22,
    }
}

fn exit(status: u64) noreturn {
    const state = root.sched.currentProcess().linux_state.?;
    if (state.clear_child_tid != 0) {
        const zero: u32 = 0;
        user.write(state.clear_child_tid, std.mem.asBytes(&zero)) catch {};
    }
    root.sched.exit(@bitCast(@as(u32, @truncate(status))));
}

pub export fn linuxSyscallDispatch(ctx: *root.arch.Context) callconv(.{ .x86_64_sysv = .{} }) void {
    if (ctx.cs & 3 != 3 or root.sched.currentProcess().linux_state == null) {
        ctx.rax = @bitCast(@as(i64, -38));
        return;
    }
    // Never let an untrusted return address fault after the final SWAPGS.
    if (ctx.rip >= native.user_end or ctx.rsp >= native.user_end) exit(139);
    const process = root.sched.currentProcess();
    const state = process.linux_state.?;
    const number = ctx.rax;
    const value: i64 = switch (number) {
        0 => if (ctx.rdi == 0) 0 else native.read(ctx.rdi, ctx.rsi, ctx.rdx),
        1 => native.write(ctx.rdi, ctx.rsi, ctx.rdx),
        2 => open(ctx.rdi, ctx.rsi),
        3 => native.close(ctx.rdi),
        4, 6 => environment.stat(ctx.rdi, ctx.rsi),
        5 => environment.fstat(ctx.rdi, ctx.rsi),
        9 => memory.mmap(ctx.rdi, ctx.rsi, ctx.rdx, ctx.r10, ctx.r8, ctx.r9),
        11 => memory.munmap(ctx.rdi, ctx.rsi),
        12 => memory.brk(ctx.rdi),
        13 => environment.sigaction(ctx.rdi, ctx.rsi, ctx.rdx, ctx.r10),
        14 => environment.sigprocmask(ctx.rdi, ctx.rsi, ctx.rdx, ctx.r10),
        16 => if (ctx.rdi <= 2) -25 else blk: {
            process.fds_lock.lock();
            defer process.fds_lock.unlock();
            _ = process.fds.get(ctx.rdi) catch break :blk -9;
            break :blk -25; // No controlling terminal in the noninteractive target.
        },
        20 => writev(ctx.rdi, ctx.rsi, ctx.rdx),
        24 => blk: {
            root.sched.yield();
            break :blk 0;
        },
        39, 186 => process.id,
        60, 231 => exit(ctx.rdi),
        63 => environment.uname(ctx.rdi),
        79 => environment.getcwd(ctx.rdi, ctx.rsi),
        102, 107 => process.user,
        104, 108 => process.group,
        110 => if (process.parent) |parent| parent.id else 1,
        111 => process.id,
        118 => environment.getresuid(ctx.rdi, ctx.rsi, ctx.rdx),
        120 => environment.getresgid(ctx.rdi, ctx.rsi, ctx.rdx),
        121 => if (ctx.rdi == 0 or ctx.rdi == @as(u64, @intCast(process.id))) process.id else -3,
        158 => archPrctl(ctx.rdi, ctx.rsi),
        204 => blk: {
            if (ctx.rdi != 0 and ctx.rdi != @as(u64, @intCast(process.id))) break :blk -3;
            var mask: [128]u8 = @splat(0);
            const bytes = std.mem.alignForward(usize, (root.smp.cpus.len + 7) / 8, 8);
            if (bytes > mask.len or ctx.rsi < bytes) break :blk -22;
            for (0..root.smp.cpus.len) |cpu| mask[cpu / 8] |= @as(u8, 1) << @intCast(cpu % 8);
            user.write(ctx.rdx, mask[0..bytes]) catch break :blk -14;
            break :blk @intCast(bytes);
        },
        218 => blk: {
            state.clear_child_tid = ctx.rdi;
            break :blk process.id;
        },
        302 => environment.prlimit(ctx.rdi, ctx.rsi, ctx.rdx, ctx.r10),
        else => blk: {
            root.serial.print("UBIK LINUX unsupported nr={d} args=0x{x},0x{x},0x{x},0x{x},0x{x},0x{x}\n", .{
                number, ctx.rdi, ctx.rsi, ctx.rdx, ctx.r10, ctx.r8, ctx.r9,
            });
            break :blk -38;
        },
    };
    ctx.rax = @bitCast(value);
}

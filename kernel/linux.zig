//! Bounded Linux x86-64 compatibility for static musl programs. int80 is separate.
const std = @import("std");
const root = @import("root");
const native = @import("syscall.zig");
const user = @import("user_memory.zig");
const memory = @import("linux/memory.zig");
const environment = @import("linux/environment.zig");
const files = @import("linux/files.zig");
const process_ops = @import("linux/process.zig");
const signals = @import("linux/signals.zig");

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

/// Called only on the current thread's own kernel stack with its CR3/FPU live.
pub fn deliverSignals(ctx: *root.arch.Context) void {
    while (true) {
        const epoch = root.sched.linuxContinueEpoch();
        switch (signals.deliver(ctx)) {
            .none, .handler => return,
            .continued => continue,
            .fatal => |signal| {
                root.sched.currentProcess().exit_signal = signal;
                exit(128 + @as(u64, signal));
            },
            .stop => |signal| root.sched.stopLinux(signal, epoch),
        }
    }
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
    if (number == 15) {
        if (!signals.rt_sigreturn(ctx)) {
            process.exit_signal = 11;
            exit(139);
        }
        deliverSignals(ctx);
        return;
    }
    const value: i64 = switch (number) {
        0 => files.read(ctx.rdi, ctx.rsi, ctx.rdx),
        1 => files.write(ctx.rdi, ctx.rsi, ctx.rdx),
        2 => files.open(ctx.rdi, ctx.rsi, ctx.rdx),
        3 => files.close(ctx.rdi),
        4, 6 => environment.stat(ctx.rdi, ctx.rsi),
        5 => environment.fstat(ctx.rdi, ctx.rsi),
        8 => files.seek(ctx.rdi, ctx.rsi, ctx.rdx),
        9 => memory.mmap(ctx.rdi, ctx.rsi, ctx.rdx, ctx.r10, ctx.r8, ctx.r9),
        11 => memory.munmap(ctx.rdi, ctx.rsi),
        12 => memory.brk(ctx.rdi),
        13 => environment.sigaction(ctx.rdi, ctx.rsi, ctx.rdx, ctx.r10),
        14 => environment.sigprocmask(ctx.rdi, ctx.rsi, ctx.rdx, ctx.r10),
        16 => files.ioctl(ctx.rdi, ctx.rsi, ctx.rdx),
        19 => files.readv(ctx.rdi, ctx.rsi, ctx.rdx),
        20 => files.writev(ctx.rdi, ctx.rsi, ctx.rdx),
        21 => files.access(ctx.rdi, ctx.rsi),
        22 => files.pipe(ctx.rdi, 0),
        24 => blk: {
            root.sched.yield();
            break :blk 0;
        },
        32 => files.dup(ctx.rdi),
        33 => files.dup2(ctx.rdi, ctx.rsi, 0, false),
        39, 186 => process.id,
        56 => if (ctx.rdi == 17 and ctx.rsi == 0) process_ops.fork(ctx, false) else -22,
        57 => process_ops.fork(ctx, false),
        58 => process_ops.fork(ctx, true),
        59 => process_ops.execve(ctx, ctx.rdi, ctx.rsi, ctx.rdx),
        60, 231 => exit(ctx.rdi),
        61 => process_ops.wait4(ctx.rdi, ctx.rsi, ctx.rdx, ctx.r10),
        62 => root.sched.linuxKill(@bitCast(ctx.rdi), ctx.rsi),
        63 => environment.uname(ctx.rdi),
        72 => files.fcntl(ctx.rdi, ctx.rsi, ctx.rdx),
        79 => environment.getcwd(ctx.rdi, ctx.rsi),
        96 => blk: {
            const now = root.time.snapshot(.realtime);
            const tv = [2]i64{ now.sec, @divTrunc(now.nsec, 1000) };
            if (ctx.rdi != 0) user.write(ctx.rdi, std.mem.asBytes(&tv)) catch break :blk -14;
            if (ctx.rsi != 0) {
                const zone = [2]i32{ 0, 0 };
                user.write(ctx.rsi, std.mem.asBytes(&zone)) catch break :blk -14;
            }
            break :blk 0;
        },
        95 => blk: {
            const previous = process.umask;
            process.umask = @truncate(ctx.rdi & 0o777);
            break :blk previous;
        },
        97 => environment.prlimit(0, ctx.rdi, 0, ctx.rsi),
        102, 107 => process.user,
        104, 108 => process.group,
        109 => root.sched.linuxSetpgid(@bitCast(ctx.rdi), @bitCast(ctx.rsi)),
        110 => root.sched.currentParentId(),
        111 => root.sched.linuxGetpgid(0, false),
        112 => root.sched.linuxSetsid(),
        124 => root.sched.linuxGetsid(@bitCast(ctx.rdi)),
        118 => environment.getresuid(ctx.rdi, ctx.rsi, ctx.rdx),
        120 => environment.getresgid(ctx.rdi, ctx.rsi, ctx.rdx),
        121 => root.sched.linuxGetpgid(@bitCast(ctx.rdi), false),
        127 => signals.sigpending(ctx.rdi, ctx.rsi),
        158 => archPrctl(ctx.rdi, ctx.rsi),
        217 => files.getdents(ctx.rdi, ctx.rsi, ctx.rdx),
        262 => environment.statAt(@bitCast(@as(u32, @truncate(ctx.rdi))), ctx.rsi, ctx.rdx, ctx.r10),
        257 => if (@as(i32, @truncate(@as(i64, @bitCast(ctx.rdi)))) == -100) files.open(ctx.rsi, ctx.rdx, ctx.r10) else -95,
        204 => blk: {
            if (ctx.rdi != 0 and ctx.rdi != @as(u64, @intCast(process.id))) break :blk -3;
            var mask: [128]u8 = @splat(0);
            const bytes = std.mem.alignForward(usize, (root.smp.cpus.len + 7) / 8, 8);
            if (bytes > mask.len or ctx.rsi < bytes) break :blk -22;
            for (0..root.smp.cpus.len) |cpu| mask[cpu / 8] |= @as(u8, 1) << @intCast(cpu % 8);
            user.write(ctx.rdx, mask[0..bytes]) catch break :blk -14;
            break :blk @intCast(bytes);
        },
        228 => blk: {
            const now = switch (ctx.rdi) {
                0 => root.time.snapshot(.realtime),
                1 => root.time.snapshot(.monotonic),
                else => break :blk -22,
            };
            user.write(ctx.rsi, std.mem.asBytes(&now)) catch break :blk -14;
            break :blk 0;
        },
        269, 439 => if (@as(i64, @bitCast(ctx.rdi)) == -100 and
            (if (number == 439) ctx.r10 & ~@as(u64, 0x300) == 0 else ctx.r10 == 0))
            files.access(ctx.rsi, ctx.rdx)
        else
            -95,
        270 => @import("linux/wait.zig").pselect(ctx.rdi, ctx.rsi, ctx.rdx, ctx.r10, ctx.r8, ctx.r9),
        218 => blk: {
            state.clear_child_tid = ctx.rdi;
            break :blk process.id;
        },
        292 => files.dup2(ctx.rdi, ctx.rsi, ctx.rdx, true),
        293 => files.pipe(ctx.rdi, ctx.rsi),
        302 => environment.prlimit(ctx.rdi, ctx.rsi, ctx.rdx, ctx.r10),
        else => blk: {
            root.serial.print("UBIK LINUX unsupported nr={d} args=0x{x},0x{x},0x{x},0x{x},0x{x},0x{x}\n", .{
                number, ctx.rdi, ctx.rsi, ctx.rdx, ctx.r10, ctx.r8, ctx.r9,
            });
            break :blk -38;
        },
    };
    ctx.rax = @bitCast(value);
    deliverSignals(ctx);
}

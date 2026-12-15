//! Bounded guest-only descriptor reuse; the parent runner enforces 60 seconds.
const root = @import("root");
const common = @import("common.zig");
const syscall = @import("../../syscall.zig");

const waves = 4;
const cycles = 24;
const sentinel: u64 = 0xd15c_a4de_f00d_beef;

const Context = struct {
    owner: *root.sched.Process,
    buffers: [2]common.Buffer,
    node_b: *root.vfs.Node,
    barrier: common.Barrier = .{ .participants = 2 },
    read_done: common.Atomic(bool) = .init(false),
    reopen_done: common.Atomic(bool) = .init(false),
    // Published by the post-read / closed-end barrier generations, respectively.
    result: i64 = 0,
    value: u64 = 0,
    closed_result: i64 = 0,
    closed_value: u64 = 0,
    old_reads: usize = 0,
    new_reads: usize = 0,
    bad_reads: usize = 0,
    forced_old: usize = 0,
    forced_new: usize = 0,
    free_outcomes: usize = 0,
    closed_checks: usize = 0,
};

fn context(arg: ?*anyopaque) *Context {
    return @ptrCast(@alignCast(arg orelse common.fail("reuse missing context")));
}

fn wait(done: *common.Atomic(bool)) void {
    while (!done.load(.acquire)) root.sched.yield();
}

fn reader(arg: ?*anyopaque) callconv(.c) void {
    const ctx = context(arg);
    const buffer = ctx.buffers[1];
    common.checkWorker(ctx.owner, 1);
    for (0..cycles) |cycle| {
        ctx.barrier.wait(); // A is open and both ordering flags have been reset.
        if (cycle % 3 == 2) wait(&ctx.reopen_done);
        buffer.sentinel(sentinel);
        ctx.result = buffer.read(3);
        ctx.value = buffer.value();
        ctx.read_done.store(true, .release);
        ctx.barrier.wait(); // Mutator may now inspect the result and B's offset.

        ctx.barrier.wait(); // Mutator has closed B; no open until closed-end.
        buffer.sentinel(sentinel);
        ctx.closed_result = buffer.read(3);
        ctx.closed_value = buffer.value();
        ctx.barrier.wait();
    }
    common.checkWorker(ctx.owner, 1);
}

fn checkReopened(ctx: *Context, expected_offset: usize) void {
    const old = root.arch.toggleInterrupts(false);
    defer _ = root.arch.toggleInterrupts(old);
    ctx.owner.fds_lock.lock();
    defer ctx.owner.fds_lock.unlock();
    // The borrowed descriptor never leaves this IRQ-off, locked scope.
    const descriptor = ctx.owner.fds.get(3) catch common.fail("reuse missing reopened fd 3");
    common.check(descriptor.node == ctx.node_b, "reuse reopened fd 3 is not B");
    common.check(descriptor.offset == expected_offset, "reuse reopened B offset");
}

fn checkRead(ctx: *Context, cycle: usize) void {
    var expected_offset: usize = 0;
    if (ctx.result == common.record_size) {
        if (ctx.value == common.value(0, 0)) {
            ctx.old_reads += 1;
        } else if (ctx.value == common.value(1, 0)) {
            ctx.new_reads += 1;
            expected_offset = common.record_size;
        } else {
            common.fail("reuse read returned torn/stale record");
        }
    } else {
        common.check(ctx.result == -syscall.Errno.badf, "reuse unexpected read result");
        common.check(ctx.value == sentinel, "reuse EBADF changed buffer");
        ctx.bad_reads += 1;
    }
    switch (cycle % 3) {
        0 => ctx.free_outcomes += 1,
        1 => {
            common.check(ctx.result == common.record_size and ctx.value == common.value(0, 0), "reuse forced old read");
            ctx.forced_old += 1;
        },
        2 => {
            common.check(ctx.result == common.record_size and ctx.value == common.value(1, 0), "reuse forced new read");
            ctx.forced_new += 1;
        },
        else => unreachable,
    }
    checkReopened(ctx, expected_offset);
}

fn mutator(arg: ?*anyopaque) callconv(.c) void {
    const ctx = context(arg);
    const buffer = ctx.buffers[0];
    common.checkWorker(ctx.owner, 0);
    for (0..cycles) |cycle| {
        common.check(buffer.open(0) == 3, "reuse open A did not reuse fd 3");
        ctx.read_done.store(false, .monotonic);
        ctx.reopen_done.store(false, .monotonic);
        ctx.barrier.wait();
        if (cycle % 3 == 1) wait(&ctx.read_done);
        common.check(syscall.close(3) == 0, "reuse close A");
        common.check(buffer.open(1) == 3, "reuse open B did not reuse fd 3");
        ctx.reopen_done.store(true, .release);
        ctx.barrier.wait();
        checkRead(ctx, cycle);

        common.check(syscall.close(3) == 0, "reuse close B");
        ctx.barrier.wait();
        ctx.barrier.wait();
        common.check(ctx.closed_result == -syscall.Errno.badf, "reuse forced closed read did not return EBADF");
        common.check(ctx.closed_value == sentinel, "reuse forced closed read changed buffer");
        ctx.closed_checks += 1;
    }
    common.checkWorker(ctx.owner, 0);
}

pub fn run() void {
    var fixture = common.Fixture.init();
    defer fixture.deinit();
    const node_b = root.vfs.lookup("/records-b") catch common.fail("reuse lookup B");
    root.serial.print("UBIK SELFTEST descriptors/reuse START waves={d} cycles={d} mode={s}\n", .{ waves, cycles, common.mode() });
    for (0..waves) |wave| {
        const owner = common.process();
        var ctx: Context = .{
            .owner = owner,
            .buffers = .{ common.buffer(owner, 0), common.buffer(owner, 1) },
            .node_b = node_b,
        };
        var completions: [2]root.sched.TestCompletion = @splat(.{});
        common.spawn(owner, &mutator, &ctx, 0, &completions[0]);
        common.spawn(owner, &reader, &ctx, 1, &completions[1]);
        for (&completions) |*done| common.join(done);
        // Both stacks are reclaimed before inspecting counters or reusing storage.
        common.check(ctx.forced_old >= 8 and ctx.forced_new >= 8, "reuse missing forced ordering coverage");
        common.check(ctx.closed_checks == cycles, "reuse missing closed-window coverage");
        common.check(ctx.free_outcomes == 8 and ctx.old_reads + ctx.new_reads + ctx.bad_reads == cycles, "reuse unaccounted race outcome");
        common.reap(owner, 0);
        root.serial.print("UBIK SELFTEST descriptors/reuse wave={d}/{d} old={d} new={d} badf={d} forced-old={d} forced-new={d} closed={d} reclaimed\n", .{
            wave + 1, waves, ctx.old_reads, ctx.new_reads, ctx.bad_reads, ctx.forced_old, ctx.forced_new, ctx.closed_checks,
        });
    }
    root.serial.print("UBIK SELFTEST descriptors/reuse PASS mode={s}\n", .{common.mode()});
}

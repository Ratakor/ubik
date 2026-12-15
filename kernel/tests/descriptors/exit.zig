//! Four bounded waves; the parent guest runner enforces the 60-second limit.
const root = @import("root");
const common = @import("common.zig");
const event = @import("../../event.zig");
const syscall = @import("../../syscall.zig");

const waves = 4;
const slots = 32;
const first_fd = 3;
const last_fd = 34;

const Context = struct {
    owner: *root.sched.Process,
    buffers: [2]common.Buffer,
    node_a: *root.vfs.Node,
    node_b: *root.vfs.Node,
    start: common.Barrier = .{ .participants = 2 },
    allow_read: common.Atomic(bool) = .init(false),
    read_done: common.Atomic(bool) = .init(false),
    allow_exit: common.Atomic(bool) = .init(false),
    observed: common.Atomic(bool) = .init(false),
    allow_observer_check: common.Atomic(bool) = .init(false),
};

fn context(arg: ?*anyopaque) *Context {
    return @ptrCast(@alignCast(arg orelse common.fail("exit missing context")));
}

fn wait(flag: *common.Atomic(bool)) void {
    while (!flag.load(.acquire)) root.sched.yield();
}

fn early(arg: ?*anyopaque) callconv(.c) void {
    const ctx = context(arg);
    common.checkWorker(ctx.owner, 0);
    ctx.start.wait();
    common.check(ctx.buffers[0].read(first_fd) == common.record_size, "exit early read count");
    common.check(ctx.buffers[0].value() == common.value(0, 0), "exit early read is not A0");
    root.sched.exit(17);
}

fn survivor(arg: ?*anyopaque) callconv(.c) void {
    const ctx = context(arg);
    const buffer = ctx.buffers[1];
    common.checkWorker(ctx.owner, 1);
    ctx.start.wait();
    wait(&ctx.allow_read);
    common.check(buffer.open(0) == -syscall.Errno.mfile, "exit early worker cleared/full table lost");
    common.check(buffer.read(first_fd) == common.record_size, "exit survivor read count");
    common.check(buffer.value() == common.value(0, 1), "exit survivor read is not A1");
    common.check(syscall.close(last_fd) == 0, "exit survivor close fd 34");
    common.check(buffer.open(1) == last_fd, "exit survivor reopen B did not reuse fd 34");
    ctx.read_done.store(true, .release);
    wait(&ctx.allow_exit);
    common.checkWorker(ctx.owner, 1);
    root.sched.exit(42);
}

fn checkEmpty(owner: *root.sched.Process, at_completion: bool) void {
    const old = root.arch.toggleInterrupts(false);
    defer _ = root.arch.toggleInterrupts(old);
    if (at_completion) {
        // The observer is gated and no application thread remains: completion
        // must not expose an in-progress descriptor mutation behind this lock.
        common.check(owner.fds_lock.tryLock(), "exit completion published while descriptors locked");
    } else owner.fds_lock.lock();
    defer owner.fds_lock.unlock();
    common.check(owner.fds.isEmpty(), "exit completion published before descriptor clearing");
}

fn observer(arg: ?*anyopaque) callconv(.c) void {
    const ctx = context(arg);
    common.checkWorker(root.sched.kernel_process, 2);
    var events = [_]*event.Event{&ctx.owner.event};
    const result = event.awaitEvents(&events, true) orelse common.fail("exit observer blocking wait returned null");
    // Registration is confirmed before final exit, so the result uses the .i arm.
    common.check(result.i == 0, "exit observer wrong event");
    // awaitEvents has ended its event borrow; the controller still owns the process.
    common.check(ctx.owner.exited.load(.acquire), "exit event preceded process completion");
    common.check(ctx.owner.exit_status == 42, "exit observer final status is not 42");
    wait(&ctx.allow_observer_check);
    checkEmpty(ctx.owner, false);
    ctx.observed.store(true, .release);
}

fn inspect(ctx: *Context, after_read: bool) void {
    const old = root.arch.toggleInterrupts(false);
    defer _ = root.arch.toggleInterrupts(old);
    ctx.owner.fds_lock.lock();
    defer ctx.owner.fds_lock.unlock();
    common.check(!ctx.owner.exited.load(.acquire), "exit process completed with survivor alive");
    for (0..slots) |index| {
        const number: u64 = first_fd + @as(u64, @intCast(index));
        const descriptor = ctx.owner.fds.get(number) catch common.fail("exit live descriptor missing");
        const reopened = after_read and number == last_fd;
        common.check(descriptor.node == (if (reopened) ctx.node_b else ctx.node_a), "exit live descriptor wrong node");
        const expected: i64 = if (number == first_fd) (if (after_read) 16 else 8) else 0;
        common.check(descriptor.offset == expected, "exit live descriptor wrong offset");
    }
}

fn expectBusy(owner: *root.sched.Process) void {
    owner.deinit() catch |err| {
        common.check(err == error.Busy, "exit live process deinit wrong error");
        return;
    };
    common.fail("exit destroyed process with survivor alive");
}

fn waitRegistered(owner: *root.sched.Process) void {
    while (true) {
        const old = root.arch.toggleInterrupts(false);
        owner.event.lock.lock();
        const registered = owner.event.listener_count == 1 and owner.event.waiter_count == 1;
        common.check(owner.event.pending == 0, "exit unexpected pending process event");
        owner.event.lock.unlock();
        _ = root.arch.toggleInterrupts(old);
        if (registered) return;
        root.sched.yield();
    }
}

pub fn run() void {
    root.serial.print("UBIK SELFTEST descriptors/exit START waves={d} workers=2 observers=1 slots={d} records={d} mode={s}\n", .{
        waves, slots, common.records, common.mode(),
    });
    var fixture = common.Fixture.init();
    const node_a = root.vfs.lookup("/records-a") catch common.fail("exit lookup A");
    const node_b = root.vfs.lookup("/records-b") catch common.fail("exit lookup B");
    for (0..waves) |wave| {
        root.serial.print("UBIK SELFTEST descriptors/exit wave={d}/{d} START\n", .{ wave + 1, waves });
        const owner = common.process();
        var ctx: Context = .{
            .owner = owner,
            .buffers = .{ common.buffer(owner, 0), common.buffer(owner, 1) },
            .node_a = node_a,
            .node_b = node_b,
        };
        // Exclusive offline setup, with both user mappings complete before spawn.
        for (0..slots) |index| {
            const opened = owner.fds.open(node_a) catch common.fail("exit offline open A");
            common.check(opened == first_fd + index, "exit offline descriptor order");
        }
        var completions: [3]root.sched.TestCompletion = @splat(.{});
        common.spawn(owner, &early, &ctx, 0, &completions[0]);
        common.spawn(owner, &survivor, &ctx, 1, &completions[1]);
        common.join(&completions[0]);
        common.check(!owner.exited.load(.acquire), "exit early status completed process");
        inspect(&ctx, false);
        expectBusy(owner);
        ctx.allow_read.store(true, .release);
        wait(&ctx.read_done);
        inspect(&ctx, true);

        common.spawn(root.sched.kernel_process, &observer, &ctx, 2, &completions[2]);
        waitRegistered(owner);
        ctx.allow_exit.store(true, .release);
        common.check(owner.waitExited() == 42, "exit final status is not 42");
        // Inspect at process completion, without waiting for the observer completion.
        checkEmpty(owner, true);
        ctx.allow_observer_check.store(true, .release);
        common.join(&completions[1]);
        common.join(&completions[2]);
        common.check(ctx.observed.load(.acquire), "exit observer did not verify clearing");
        // Both the event borrow and all thread lifetimes have ended before reap.
        common.reap(owner, 42);
        root.serial.print("UBIK SELFTEST descriptors/exit wave={d}/{d} early=17 final=42 slots={d} observer=1 reclaimed=3\n", .{
            wave + 1, waves, slots,
        });
    }
    fixture.deinit();
    root.serial.print("UBIK SELFTEST descriptors/exit PASS mode={s}\n", .{common.mode()});
}

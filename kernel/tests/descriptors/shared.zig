//! Real kernel workers exercise syscall copies; the guest driver bounds runtime.
const root = @import("root");
const common = @import("common.zig");
const serial = @import("../../serial.zig");

const waves = 4;
const workers = 3;
const shared_fd = 3;
const sentinel = 0xffff_ffff_ffff_ffff;

const Wave = struct {
    start: common.Barrier = .{ .participants = workers },
    first_read: common.Barrier = .{ .participants = workers },
    seen: [common.records]common.Atomic(usize) = @splat(.init(0)),
    total: common.Atomic(usize) = .init(0),
    done: common.Atomic(usize) = .init(0),
    release: common.Atomic(bool) = .init(false),
};

const Context = struct {
    owner: *root.sched.Process,
    wave: *Wave,
    buffer: common.Buffer,
    id: usize,
    independent_fd: u64 = 0,
    shared_records: usize = 0,
};

fn readShared(context: *Context) bool {
    context.buffer.sentinel(sentinel);
    const count = context.buffer.read(shared_fd);
    if (count == 0) {
        common.check(context.buffer.value() == sentinel, "shared EOF changed user buffer");
        return false;
    }
    common.check(count == common.record_size, "shared read returned short record/error");
    const record = context.buffer.value();
    common.check(record < common.records, "shared read invalid record value");
    common.check(context.wave.seen[@intCast(record)].fetchAdd(1, .acq_rel) == 0, "shared duplicate record");
    _ = context.wave.total.fetchAdd(1, .acq_rel);
    context.shared_records += 1;
    root.sched.yield();
    return true;
}

fn worker(arg: ?*anyopaque) callconv(.c) void {
    const context: *Context = @ptrCast(@alignCast(arg orelse common.fail("shared missing worker context")));
    common.checkWorker(context.owner, context.id);
    context.wave.start.wait();
    common.check(readShared(context), "shared worker did not read a first record");
    context.wave.first_read.wait();
    // Even a broken stream cannot keep a worker reading indefinitely.
    for (0..common.records) |_| {
        if (!readShared(context)) break;
    } else common.fail("shared stream did not reach EOF");

    const opened = context.buffer.open(0);
    common.check(opened >= 4 and opened < 4 + workers, "shared independent open returned unexpected fd");
    context.independent_fd = @intCast(opened);
    for (0..common.records) |record| {
        context.buffer.sentinel(sentinel);
        common.check(context.buffer.read(context.independent_fd) == common.record_size, "shared independent read count");
        common.check(context.buffer.value() == common.value(0, record), "shared independent stream position/value");
        root.sched.yield();
    }
    context.buffer.sentinel(sentinel);
    common.check(context.buffer.read(context.independent_fd) == 0, "shared independent EOF count");
    common.check(context.buffer.value() == sentinel, "shared independent EOF changed user buffer");
    common.checkWorker(context.owner, context.id);
    _ = context.wave.done.fetchAdd(1, .acq_rel);
    // Keep every descriptor and the process live until the controller inspects them.
    while (!context.wave.release.load(.acquire)) root.sched.yield();
    root.sched.exit(0);
}

fn inspect(owner: *root.sched.Process, wave: *Wave, contexts: *const [workers]Context) void {
    common.check(wave.total.load(.acquire) == common.records, "shared total record count");
    for (&wave.seen) |*seen| {
        common.check(seen.load(.acquire) == 1, "shared record hole/duplicate");
    }
    var total: usize = 0;
    for (contexts, 0..) |context, id| {
        common.check(context.shared_records >= 1, "shared worker made no progress");
        total += context.shared_records;
        for (contexts[0..id]) |previous| {
            common.check(context.independent_fd != previous.independent_fd, "shared independent fd reused");
        }
    }
    common.check(total == common.records, "shared worker record counts");

    const old = root.arch.toggleInterrupts(false);
    defer _ = root.arch.toggleInterrupts(old);
    owner.fds_lock.lock();
    defer owner.fds_lock.unlock();
    common.check(!owner.exited.load(.acquire), "shared process exited before release");
    const shared = owner.fds.get(shared_fd) catch common.fail("shared fd missing before release");
    common.check(shared.offset == common.file_size, "shared final offset");
    for (contexts) |context| {
        const independent = owner.fds.get(context.independent_fd) catch common.fail("shared independent fd missing");
        common.check(independent.offset == common.file_size, "shared independent final offset");
        common.check(independent.node == shared.node, "shared independent opened wrong node");
    }
}

pub fn run() void {
    serial.print("UBIK SELFTEST descriptors/shared START waves={d} workers={d} records={d} mode={s}\n", .{
        waves, workers, common.records, common.mode(),
    });
    var fixture = common.Fixture.init();
    for (0..waves) |index| {
        serial.print("UBIK SELFTEST descriptors/shared wave={d}/{d} START\n", .{ index + 1, waves });
        const owner = common.process();
        const node = root.vfs.lookup("/records-a") catch common.fail("shared fixture lookup");
        // Exclusive offline setup: no worker has been constructed or enqueued yet.
        const opened = owner.fds.open(node) catch common.fail("shared offline open");
        common.check(opened == shared_fd, "shared offline fd is not 3");
        var wave: Wave = .{};
        var contexts: [workers]Context = undefined;
        var completions: [workers]root.sched.TestCompletion = @splat(.{});
        // Finish all mappings before workers can use this address space.
        for (&contexts, 0..) |*context, id| {
            context.* = .{ .owner = owner, .wave = &wave, .buffer = common.buffer(owner, id), .id = id };
        }
        for (&contexts, &completions, 0..) |*context, *done, id| {
            common.spawn(owner, &worker, context, id, done);
        }
        while (wave.done.load(.acquire) != workers) root.sched.yield();
        inspect(owner, &wave, &contexts);
        serial.print("UBIK SELFTEST descriptors/shared wave={d}/{d} records={d} independent={d} offsets={d} verified\n", .{
            index + 1, waves, common.records, workers, common.file_size,
        });
        wave.release.store(true, .release);
        for (&completions) |*done| common.join(done);
        common.reap(owner, 0);
        serial.print("UBIK SELFTEST descriptors/shared wave={d}/{d} reclaimed\n", .{ index + 1, waves });
    }
    fixture.deinit();
    serial.print("UBIK SELFTEST descriptors/shared PASS mode={s}\n", .{common.mode()});
}

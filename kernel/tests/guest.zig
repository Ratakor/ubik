//! In-guest tests only: production builds never import this module.
const std = @import("std");
const root = @import("root");
const arch = root.arch;
const sched = root.sched;
const smp = root.smp;
const pmm = root.pmm;
const vmm = root.vmm;
const serial = @import("../serial.zig");
const event = @import("../event.zig");
const ubik = @import("ubik");
const Atomic = std.atomic.Value;

// Outside the identity map, HHDM, and linked kernel; all kernel threads share CR3.
const scratch: u64 = 0xffffe00000000000;
const present: u64 = 1;
const writable: u64 = 2;
const nx: u64 = 1 << 63;
const first: u64 = 0x123456789abcdef0;
const second: u64 = 0xfedcba9876543210;
var gate: event.Event = .{};
var preempt_started: Atomic(bool) = .init(false);
var preempt_stop: Atomic(bool) = .init(false);
var reader_ready: Atomic(bool) = .init(false);
var reader_cpu: Atomic(usize) = .init(std.math.maxInt(usize));
var phase: Atomic(u32) = .init(0);
var acknowledged: Atomic(u32) = .init(99);
var reads: Atomic(usize) = .init(0);
var yielded: Atomic(usize) = .init(0);
var completions: [10]sched.TestCompletion = @splat(.{});

pub fn fail(reason: []const u8) noreturn {
    arch.disableInterrupts();
    serial.print("UBIK SELFTEST FAIL: {s}\n", .{reason});
    arch.out(u32, 0xf4, 0x11);
    arch.halt();
}

fn check(ok: bool, reason: []const u8) void {
    if (!ok) fail(reason);
}

fn cpuId() usize {
    const old = arch.toggleInterrupts(false);
    defer _ = arch.toggleInterrupts(old);
    return smp.thisCpu().id;
}

fn spawn(entry: sched.Thread.KernelEntry, cpu: usize, done: *sched.TestCompletion) *sched.Thread {
    const thread = sched.Thread.initKernel(entry, null, 1) catch fail("thread allocation");
    thread.self_test_cpu = cpu;
    thread.self_test_completion = done;
    sched.enqueue(thread) catch fail("thread enqueue");
    return thread;
}

fn join(done: *sched.TestCompletion) void {
    while (!done.reclaimed.load(.acquire)) sched.yield();
    check(done.stack_pages == 2 * sched.Thread.stack_pages, "physical stack reclamation");
}

fn preemptWorker(_: ?*anyopaque) callconv(.c) void {
    preempt_started.store(true, .release);
    // Neither side yields: on CPU 0 both must make progress by preemption.
    while (!preempt_stop.load(.acquire)) std.atomic.spinLoopHint();
}

fn yieldWorker(_: ?*anyopaque) callconv(.c) void {
    for (0..8) |_| {
        _ = yielded.fetchAdd(1, .monotonic);
        sched.yield();
    }
}

fn reader(_: ?*anyopaque) callconv(.c) void {
    reader_cpu.store(cpuId(), .release);
    var events = [_]*event.Event{&gate};
    const result = event.awaitEvents(&events, true) orelse fail("blocking event returned null");
    // The controller waits for a parked listener before triggering; this is the
    // blocking arm of the event API's untagged result union, not pending .ev.
    check(result.i == 0, "event was not delivered to blocked listener");
    check(arch.readRegister("cr3") == vmm.kaddr_space.cr3(), "reader address space");
    reader_ready.store(true, .release);
    while (true) {
        const command = phase.load(.acquire);
        switch (command) {
            0, 2 => {}, // Access only shared control data while scratch is absent.
            1, 3 => {
                const word: *const volatile u64 = @ptrFromInt(scratch);
                check(word.* == (if (command == 1) first else second), "stale remote translation/data");
                _ = reads.fetchAdd(1, .release);
            },
            4 => return,
            else => fail("invalid reader phase"),
        }
        acknowledged.store(command, .release);
        // On SMP keep the remote CPU actively accessing this address space.
        if (smp.cpus.len == 1) sched.yield() else std.atomic.spinLoopHint();
    }
}

fn waitPhase(command: u32) void {
    phase.store(command, .release);
    while (acknowledged.load(.acquire) != command) sched.yield();
}

fn checkAcks() void {
    for (smp.cpus) |*cpu| {
        check(@atomicLoad(u64, &cpu.tlb_shootdown_cr3, .acquire) == 0, "outstanding TLB acknowledgement");
    }
}

fn permissions(write: bool) void {
    const pte = vmm.kaddr_space.virt2pte(scratch, false) catch fail("scratch PTE lookup");
    check(pte.present and pte.writable == write and !pte.user and pte.execute_disable, "scratch permission bits");
}

fn unmap() void {
    vmm.kaddr_space.unmapPage(scratch, true) catch fail("scratch unmap");
    checkAcks();
    if (vmm.kaddr_space.virt2phys(scratch)) |_| {
        fail("unmap left translation present");
    } else |err| check(err == error.NotMapped, "unexpected unmap error");
}

var ticket_gate: event.Event = .{};
var ticket_done: sched.TestCompletion = .{};

fn ticketWaiter(_: ?*anyopaque) callconv(.c) void {
    var events = [_]*event.Event{&ticket_gate};
    _ = event.awaitEvents(&events, true);
}

fn ticketTests(remote: usize) void {
    check(sched.kernel_process.threads.items.len == 1, "ticket test requires only the controller");
    const old = arch.toggleInterrupts(false);
    const weight = std.math.maxInt(usize) - sched.currentThread().tickets;
    _ = arch.toggleInterrupts(old);
    // Repeat at the limit: reclamation must release the previous reservation.
    for (0..2) |_| {
        ticket_done.reclaimed.store(false, .release);
        const waiter = sched.Thread.initKernel(&ticketWaiter, null, weight) catch fail("ticket-limit waiter");
        waiter.self_test_cpu = remote;
        waiter.self_test_completion = &ticket_done;
        sched.enqueue(waiter) catch fail("ticket-limit enqueue");
        while (true) {
            const previous = arch.toggleInterrupts(false);
            ticket_gate.lock.lock();
            const registered = ticket_gate.listener_count == 1;
            ticket_gate.lock.unlock();
            const parked = registered and waiter.lock.tryLock();
            if (parked) waiter.lock.unlock();
            _ = arch.toggleInterrupts(previous);
            if (parked) break;
            sched.yield();
        }
        if (sched.Thread.initKernel(&ticketWaiter, null, 1)) |unexpected| {
            unexpected.deinit() catch fail("ticket-limit cleanup");
            fail("blocked thread lost its ticket reservation");
        } else |err| check(err == error.Overflow, "ticket-limit admission wrong error");
        ticket_gate.trigger(false);
        join(&ticket_done);
        check(ticket_gate.listener_count == 0 and ticket_gate.waiter_count == 0, "ticket-limit stale waiter");
    }
    const cancelled = sched.Thread.initKernel(&ticketWaiter, null, weight) catch fail("cancelled ticket-limit waiter");
    cancelled.deinit() catch fail("ticket-limit cancellation");
    const replacement = sched.Thread.initKernel(&ticketWaiter, null, weight) catch fail("cancelled ticket reservation leaked");
    replacement.deinit() catch fail("replacement ticket-limit cancellation");
    serial.print("UBIK SELFTEST tickets/block/wake/reclaim PASS\n", .{});
}

const owned_address: u64 = 0x400000;
var lifecycle_gate: event.Event = .{};
var lifecycle_started: Atomic(bool) = .init(false);
var lifecycle_done: sched.TestCompletion = .{};
var early_done: sched.TestCompletion = .{};
var event_done: sched.TestCompletion = .{};
var exit_event: ?*event.Event = null;

fn expectBusy(process: *sched.Process) void {
    process.deinit() catch |err| {
        check(err == error.Busy, "process destruction wrong error");
        return;
    };
    fail("destroyed live process");
}

fn lifecycleWorker(_: ?*anyopaque) callconv(.c) void {
    const old = arch.toggleInterrupts(false);
    const process = sched.currentProcess();
    _ = arch.toggleInterrupts(old);
    check(process != sched.kernel_process, "worker process attachment");
    check(arch.readRegister("cr3") == process.addr_space.cr3(), "owned worker CR3");
    const word: *volatile u64 = @ptrFromInt(owned_address);
    check(word.* == first, "fork initial contents");
    word.* = second;
    lifecycle_started.store(true, .release);
    var events = [_]*event.Event{&lifecycle_gate};
    _ = event.awaitEvents(&events, true);
    sched.exit(37);
}

fn earlyExit(_: ?*anyopaque) callconv(.c) void {
    sched.exit(19);
}

fn exitObserver(_: ?*anyopaque) callconv(.c) void {
    var events = [_]*event.Event{exit_event.?};
    _ = event.awaitEvents(&events, true);
}

fn lifecycleTests(remote: usize) void {
    const process_count = sched.processes.items.len;
    const kernel_threads = sched.kernel_process.threads.items.len;
    expectBusy(sched.kernel_process);
    const parent = sched.Process.init(null, null) catch fail("fresh process");
    check(parent.addr_space != vmm.kaddr_space, "fresh space ownership");
    check(parent.cwd == null and parent.fds.isEmpty() and parent.user == 0 and parent.group == 0, "process initialized resources");
    check(parent.event.pending == 0 and parent.event.listener_count == 0, "process initialized event");
    const physical = pmm.alloc(1, true) orelse fail("process map allocation");
    @as(*u64, @ptrFromInt(physical + vmm.hhdm_offset)).* = first;
    parent.addr_space.mmapRange(owned_address, physical, pmm.page_size, ubik.PROT.READ | ubik.PROT.WRITE, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }) catch fail("process owned map");
    const init_node = root.vfs.lookup("/bin/init") catch fail("descriptor inheritance fixture");
    const descriptor = parent.fds.open(init_node) catch fail("descriptor inheritance open");
    if (sched.Process.init(parent, null)) |_| fail("inherited unsupported file descriptors") else |err| check(err == error.UnsupportedInheritance, "descriptor inheritance wrong error");
    parent.fds.close(descriptor) catch fail("descriptor inheritance close");
    const child = sched.Process.init(parent, null) catch fail("process fork");
    check(child.parent == parent and parent.children.items.len == 1 and
        parent.child_events.items[0] == &child.event, "child publication");
    check(child.addr_space != parent.addr_space, "fork space isolation");

    const worker = sched.Thread.initKernelForProcess(child, &lifecycleWorker, null, 1) catch fail("owned worker");
    worker.self_test_cpu = remote;
    worker.self_test_completion = &lifecycle_done;
    const early = sched.Thread.initKernelForProcess(child, &earlyExit, null, 1) catch fail("second process thread");
    early.self_test_cpu = remote;
    early.self_test_completion = &early_done;
    check(child.threads.items.len == 2 and child.threads.items[0] == worker and
        worker.tid != early.tid, "thread registration/TID");
    expectBusy(child); // Includes registered but never-enqueued threads.
    sched.enqueue(worker) catch fail("owned enqueue");
    sched.enqueue(early) catch fail("early enqueue");
    join(&early_done);
    check(!child.exited.load(.acquire), "non-final thread completed process");
    while (!lifecycle_started.load(.acquire)) sched.yield();
    while (true) {
        const old = arch.toggleInterrupts(false);
        lifecycle_gate.lock.lock();
        const parked = lifecycle_gate.listener_count == 1;
        lifecycle_gate.lock.unlock();
        _ = arch.toggleInterrupts(old);
        if (parked) break;
        sched.yield();
    }
    expectBusy(child); // A blocked worker is live, not permission to free.
    if (worker.deinit()) |_| fail("destroyed blocked thread") else |err| check(err == error.Busy, "blocked thread destruction wrong error");
    check(!child.exited.load(.acquire), "premature process completion");
    check(@as(*u64, @ptrFromInt(physical + vmm.hhdm_offset)).* == first, "fork changed parent map");

    // Hold a listener on the embedded exit event. Completion must wake it and
    // reap must reject it until the resumed wait scope releases the event.
    exit_event = &child.event;
    _ = spawn(&exitObserver, 0, &event_done);
    while (true) {
        const old = arch.toggleInterrupts(false);
        child.event.lock.lock();
        const registered = child.event.waiter_count == 1;
        child.event.lock.unlock();
        _ = arch.toggleInterrupts(old);
        if (registered) break;
        sched.yield();
    }
    lifecycle_gate.trigger(false);
    check(child.waitExited() == 37, "process exit status");
    join(&lifecycle_done);
    join(&event_done);
    check(child.threads.items.len == 0, "completion before thread detachment");
    check(lifecycle_gate.listener_count == 0 and lifecycle_gate.waiter_count == 0, "stale thread event listener");
    check(child.event.waiter_count == 0, "exit event wait not released");
    child.deinit() catch fail("child reap");
    check(parent.children.items.len == 0 and parent.child_events.items.len == 0, "child/event unlink");
    parent.deinit() catch fail("parent owned map reap");

    const orphan_parent = sched.Process.init(null, null) catch fail("orphan parent");
    const orphan = sched.Process.init(orphan_parent, null) catch fail("orphan fork");
    orphan_parent.deinit() catch fail("orphan parent reap");
    check(orphan.parent == null, "parent dangling after reap");
    // Cancellation exercises complete stack/FPU cleanup without entering CR3.
    const cancelled = sched.Thread.initKernelForProcess(orphan, &yieldWorker, null, 1) catch fail("cancelled thread");
    cancelled.deinit() catch fail("unstarted thread cancellation");
    check(orphan.waitExited() == 0 and orphan.threads.items.len == 0, "cancelled thread detach");
    // A completed, threadless process is still Busy while its embedded event
    // is borrowed by a blocking waiter (not just while it has live threads).
    var orphan_events = [_]*event.Event{&orphan.event};
    check(event.awaitEvents(&orphan_events, false) != null, "cancel completion event");
    event_done.reclaimed.store(false, .release);
    exit_event = &orphan.event;
    _ = spawn(&exitObserver, 0, &event_done);
    while (true) {
        const old = arch.toggleInterrupts(false);
        orphan.event.lock.lock();
        const registered = orphan.event.waiter_count == 1;
        orphan.event.lock.unlock();
        _ = arch.toggleInterrupts(old);
        if (registered) break;
        sched.yield();
    }
    expectBusy(orphan);
    orphan.event.trigger(false);
    join(&event_done);
    orphan.deinit() catch fail("orphan reap");
    check(sched.processes.items.len == process_count, "process registry leak");
    check(sched.kernel_process.threads.items.len == kernel_threads, "kernel thread registry leak");
    serial.print("UBIK SELFTEST process/create/fork/exit/reap PASS\n", .{});
}

var user_done: sched.TestCompletion = .{};
var user_peer_done: sched.TestCompletion = .{};
var user_peer_ready: Atomic(bool) = .init(false);
var user_peer_stop: Atomic(bool) = .init(false);

fn userPeer(_: ?*anyopaque) callconv(.c) void {
    user_peer_ready.store(true, .release);
    while (!user_peer_stop.load(.acquire)) std.atomic.spinLoopHint();
}

fn userspaceTests(remote: usize) void {
    const userspace = @import("../userspace.zig");
    const count = sched.processes.items.len;
    if (userspace.createFromFile(root.vfs.root_node, "/bin/init", &.{"invalid\x00argument"}, &.{})) |_| {
        fail("accepted invalid user stack string");
    } else |err| check(err == error.EmbeddedNul, "user construction rollback error");
    check(sched.processes.items.len == count, "failed user construction leaked process");
    // Stack validation fails after thread allocation reserved its tickets.
    const old = arch.toggleInterrupts(false);
    const weight = std.math.maxInt(usize) - sched.currentThread().tickets;
    _ = arch.toggleInterrupts(old);
    const probe = sched.Thread.initKernel(&ticketWaiter, null, weight) catch fail("failed user construction leaked ticket reservation");
    probe.deinit() catch fail("rollback ticket probe cancellation");
    const Case = struct { mode: ?[]const u8, status: i32 };
    const cases = [_]Case{
        .{ .mode = null, .status = 0 },
        .{ .mode = "write-text", .status = 142 },
        .{ .mode = "nx-stack", .status = 142 },
        .{ .mode = "kernel-memory", .status = 142 },
        .{ .mode = "io-port", .status = 141 },
    };
    for (cases) |case| {
        var argv = [_][]const u8{ "init", case.mode orelse "" };
        const process = userspace.createFromFile(root.vfs.root_node, "/bin/init", argv[0..if (case.mode == null) @as(usize, 1) else 2], &.{"UBIK=1"}) catch fail("user ELF/stack construction");
        const thread = process.threads.items[0];
        thread.self_test_cpu = remote;
        user_done = .{};
        thread.self_test_completion = &user_done;
        check(thread.ctx.cs & 3 == 3 and thread.ctx.ss & 3 == 3 and thread.ctx.rsp % 16 == 0, "user context selectors/alignment");
        const stack_pte = process.addr_space.virt2pte(thread.ctx.rsp, false) catch fail("user stack PTE");
        check(stack_pte.present and stack_pte.user and stack_pte.writable and stack_pte.execute_disable, "user stack permissions");
        const code = process.addr_space.virt2pte(thread.ctx.rip, false) catch fail("user entry PTE");
        check(code.present and code.user and !code.writable and !code.execute_disable, "user code permissions");
        if (case.mode == null) {
            _ = spawn(&userPeer, remote, &user_peer_done);
            while (!user_peer_ready.load(.acquire)) sched.yield();
        }
        sched.enqueue(thread) catch fail("user thread enqueue");
        check(process.waitExited() == case.status, "user exit/fault status");
        join(&user_done);
        if (case.mode == null) {
            user_peer_stop.store(true, .release);
            join(&user_peer_done);
        }
        check(process.threads.items.len == 0, "user thread not reclaimed");
        check(process.fds.isEmpty(), "exited user process retained descriptors");
        process.deinit() catch fail("user process reap");
    }
    check(sched.processes.items.len == count, "user process registry leak");
    serial.print("UBIK SELFTEST userspace/ELF/stack/syscalls/protection/reap PASS\n", .{});
}

pub fn run(_: ?*anyopaque) callconv(.c) void {
    check(cpuId() == 0, "controller CPU pinning");
    @import("../boot.zig").init() catch fail("boot archive mount");
    serial.print("UBIK SELFTEST START cpus={d} fpu={s}\n", .{
        smp.cpus.len, if (arch.cpu.use_xsave) @as([]const u8, "XSAVE") else "FXSAVE",
    });

    _ = spawn(&preemptWorker, 0, &completions[0]);
    while (!preempt_started.load(.acquire)) std.atomic.spinLoopHint();
    preempt_stop.store(true, .release);
    join(&completions[0]);
    serial.print("UBIK SELFTEST preemption PASS\n", .{});

    for (completions[1..9]) |*done| _ = spawn(&yieldWorker, 0, done);
    for (completions[1..9]) |*done| join(done);
    check(yielded.load(.acquire) == 64, "yield progress");
    serial.print("UBIK SELFTEST threads/yield/exit/reclaim PASS\n", .{});

    const remote: usize = if (smp.cpus.len > 1) 1 else 0;
    ticketTests(remote);
    const worker = spawn(&reader, remote, &completions[9]);
    // Observe both listener registration and release of the running-thread lock.
    // Thus trigger cannot take the pending-event shortcut or race a still-running waiter.
    while (true) {
        const old = arch.toggleInterrupts(false);
        gate.lock.lock();
        const registered = gate.listener_count == 1;
        gate.lock.unlock();
        const parked = registered and worker.lock.tryLock();
        if (parked) worker.lock.unlock();
        _ = arch.toggleInterrupts(old);
        if (parked) break;
        sched.yield();
    }
    check(reader_cpu.load(.acquire) == remote, "waiter CPU pinning");
    if (smp.cpus.len > 1) check(reader_cpu.load(.acquire) != cpuId(), "event not cross-CPU");
    gate.trigger(false);
    while (!reader_ready.load(.acquire)) sched.yield();
    serial.print("UBIK SELFTEST event PASS mode={s} waiter={d} waker={d}\n", .{
        if (smp.cpus.len > 1) @as([]const u8, "cross-CPU") else "local", remote, cpuId(),
    });

    serial.print("UBIK SELFTEST scratch allocation\n", .{});
    const physical = pmm.alloc(1, true) orelse fail("scratch allocation");
    const alias: *u64 = @ptrFromInt(physical + vmm.hhdm_offset);
    check(alias.* == 0, "zeroed physical allocation");
    alias.* = first;
    vmm.kaddr_space.mapPage(scratch, physical, present | writable | nx) catch fail("scratch mapping");
    serial.print("UBIK SELFTEST scratch mapped\n", .{});
    checkAcks();
    permissions(true);
    waitPhase(1);
    serial.print("UBIK SELFTEST scratch reader active\n", .{});
    const before = reads.load(.acquire);
    for (0..32) |_| {
        vmm.kaddr_space.remapPage(scratch, present | nx) catch fail("read-only remap");
        checkAcks();
        permissions(false);
        vmm.kaddr_space.remapPage(scratch, present | writable | nx) catch fail("writable remap");
        checkAcks();
        permissions(true);
    }
    while (reads.load(.acquire) == before) sched.yield();
    serial.print("UBIK SELFTEST scratch remaps complete\n", .{});
    waitPhase(2); // No further scratch reads until the next publication.
    unmap();
    pmm.free(physical, 1); // Only after every shootdown ack and reader quiescence.

    const replacement = pmm.alloc(1, true) orelse fail("replacement allocation");
    @as(*u64, @ptrFromInt(replacement + vmm.hhdm_offset)).* = second;
    vmm.kaddr_space.mapPage(scratch, replacement, present | nx) catch fail("replacement mapping");
    checkAcks();
    permissions(false);
    waitPhase(3);
    waitPhase(2);
    unmap();
    pmm.free(replacement, 1);
    phase.store(4, .release);
    join(&completions[9]);
    serial.print("UBIK SELFTEST mapping/remap/unmap/TLB/reclaim PASS mode={s}\n", .{
        if (smp.cpus.len > 1) @as([]const u8, "cross-CPU") else "local",
    });
    lifecycleTests(remote);
    @import("boot.zig").run();
    userspaceTests(remote);
    @import("scheduler.zig").run();
    @import("vmm.zig").run();
    @import("descriptors/shared.zig").run();
    @import("descriptors/reuse.zig").run();
    @import("descriptors/exit.zig").run();
    for (&completions) |*done| check(done.reclaimed.load(.acquire), "live worker at PASS");
    arch.disableInterrupts();
    serial.print("UBIK SELFTEST PASS\n", .{});
    arch.out(u32, 0xf4, 0x10);
    arch.halt();
}

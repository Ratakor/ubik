//! In-guest tests only: production builds never import this module.
const std = @import("std");
const root = @import("root");
const arch = root.arch;
const sched = root.sched;
const smp = root.smp;
const pmm = root.pmm;
const vmm = root.vmm;
const serial = @import("serial.zig");
const event = @import("event.zig");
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

pub fn run(_: ?*anyopaque) callconv(.c) void {
    check(cpuId() == 0, "controller CPU pinning");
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
    for (&completions) |*done| check(done.reclaimed.load(.acquire), "live worker at PASS");
    arch.disableInterrupts();
    serial.print("UBIK SELFTEST PASS\n", .{});
    arch.out(u32, 0xf4, 0x10);
    arch.halt();
}

//! Bounded guest-only stress; the outer driver supplies the 60-second deadline.
const std = @import("std");
const root = @import("root");
const arch = root.arch;
const sched = root.sched;
const smp = root.smp;
const event = @import("../event.zig");
const serial = @import("../serial.zig");
const fail = @import("guest.zig").fail;
const Atomic = std.atomic.Value;

const thread_waves = 8;
const wave_workers = 3; // Including the controller: at most four 16 MiB threads.
const yields_per_worker = 16;
const event_rounds = 12;
const event_workers = 2;

var wave_ready: Atomic(usize) = .init(0);
var wave_go: Atomic(bool) = .init(false);
var wave_steps: Atomic(usize) = .init(0);

fn check(ok: bool, reason: []const u8) void {
    if (!ok) fail(reason);
}

fn cpuId() usize {
    const old = arch.toggleInterrupts(false);
    defer _ = arch.toggleInterrupts(old);
    return smp.thisCpu().id;
}

fn spawn(entry: sched.Thread.KernelEntry, arg: ?*anyopaque, cpu: ?usize, done: *sched.TestCompletion) *sched.Thread {
    const thread = sched.Thread.initKernel(entry, arg, 1) catch fail("stress thread allocation");
    thread.self_test_cpu = cpu;
    thread.self_test_completion = done;
    sched.enqueue(thread) catch fail("stress thread enqueue");
    return thread;
}

fn join(done: *sched.TestCompletion) void {
    while (!done.reclaimed.load(.acquire)) sched.yield();
    check(done.stack_pages == 2 * sched.Thread.stack_pages, "stress physical stack reclamation");
}

fn yieldWorker(_: ?*anyopaque) callconv(.c) void {
    _ = wave_ready.fetchAdd(1, .release);
    while (!wave_go.load(.acquire)) sched.yield();
    for (0..yields_per_worker) |_| {
        _ = wave_steps.fetchAdd(1, .monotonic);
        sched.yield();
    }
}

fn threadStress() void {
    serial.print("UBIK SELFTEST stress/threads START waves={d} workers={d} yields={d}\n", .{
        thread_waves, wave_workers, yields_per_worker,
    });
    for (0..thread_waves) |wave| {
        // Previous completions have all been acquired before any shared reuse.
        wave_ready.store(0, .release);
        wave_go.store(false, .release);
        wave_steps.store(0, .release);
        var completions: [wave_workers]sched.TestCompletion = @splat(.{});
        for (&completions) |*done| {
            // Unpinned workers exercise scheduling eligibility, not guaranteed migration.
            _ = spawn(&yieldWorker, null, null, done);
        }
        while (wave_ready.load(.acquire) != wave_workers) sched.yield();
        wave_go.store(true, .release);
        for (&completions) |*done| join(done);
        check(wave_steps.load(.acquire) == wave_workers * yields_per_worker, "stress yield progress");
        serial.print("UBIK SELFTEST stress/threads wave={d}/{d} reclaimed\n", .{ wave + 1, thread_waves });
    }
    serial.print("UBIK SELFTEST stress/threads PASS\n", .{});
}

const WaitContext = struct {
    events: *[2]event.Event,
    winner: usize,
    cpu: usize,
};

fn eventWorker(arg: ?*anyopaque) callconv(.c) void {
    const context: *const WaitContext = @ptrCast(@alignCast(arg orelse fail("stress missing wait context")));
    check(cpuId() == context.cpu, "stress waiter initial CPU pinning");
    var wait_set = [_]*event.Event{ &context.events[0], &context.events[1] };
    const result = event.awaitEvents(&wait_set, true) orelse fail("stress blocking wait returned null");
    // Registration and parking are observed before triggering, so this is .i,
    // never the untagged union's pending-event .ev arm.
    check(result.i == context.winner, "stress wrong event winner");
    check(cpuId() == context.cpu, "stress waiter resumed CPU pinning");
}

fn waitParked(events: *[2]event.Event, threads: *const [event_workers]*sched.Thread) void {
    while (true) {
        const old = arch.toggleInterrupts(false);
        // Array order is address order, matching awaitEvents' lock ordering.
        events[0].lock.lock();
        events[1].lock.lock();
        const registered = events[0].listener_count == event_workers and
            events[1].listener_count == event_workers and
            events[0].waiter_count == event_workers and
            events[1].waiter_count == event_workers;
        check(events[0].pending == 0 and events[1].pending == 0, "stress pending event before wake");
        events[1].lock.unlock();
        events[0].lock.unlock();

        var parked = registered;
        if (registered) {
            for (threads) |thread| {
                if (thread.lock.tryLock()) {
                    thread.lock.unlock();
                } else {
                    parked = false;
                }
            }
        }
        _ = arch.toggleInterrupts(old);
        // No other actor triggers these private events: registered, parked
        // threads cannot exit, so borrowed pointers are safe until the trigger.
        if (parked) return;
        sched.yield();
    }
}

fn checkClean(events: *[2]event.Event) void {
    for (events) |*ev| {
        const old = arch.toggleInterrupts(false);
        ev.lock.lock();
        const clean = ev.listener_count == 0 and ev.waiter_count == 0 and ev.pending == 0;
        ev.lock.unlock();
        _ = arch.toggleInterrupts(old);
        check(clean, "stress stale event listener/waiter or pending event");
    }
}

fn eventStress(controller_cpu: usize) void {
    const remote = if (smp.cpus.len > 1) (controller_cpu + 1) % smp.cpus.len else controller_cpu;
    const mode: []const u8 = if (smp.cpus.len > 1) "cross-CPU" else "local";
    serial.print("UBIK SELFTEST stress/events START rounds={d} waiters={d} mode={s}\n", .{
        event_rounds, event_workers, mode,
    });
    var events: [2]event.Event = @splat(.{});
    for (0..event_rounds) |round| {
        checkClean(&events);
        var context: WaitContext = .{ .events = &events, .winner = round % 2, .cpu = remote };
        var completions: [event_workers]sched.TestCompletion = @splat(.{});
        var threads: [event_workers]*sched.Thread = undefined;
        for (&threads, &completions) |*thread, *done| {
            thread.* = spawn(&eventWorker, &context, remote, done);
        }
        waitParked(&events, &threads);
        check(cpuId() == controller_cpu, "stress controller CPU changed");
        events[context.winner].trigger(false);
        // Never access threads after this first trigger: they may already exit.
        // Repeated winner and alternate-event triggers must not leave pending
        // tokens, whether they race cleanup or arrive after both workers exit.
        events[context.winner].trigger(true);
        events[1 - context.winner].trigger(true);
        events[1 - context.winner].trigger(true);
        for (&completions) |*done| join(done);
        checkClean(&events);
        // Also exercise repeated triggers with no listeners, then verify reuse.
        events[0].trigger(true);
        events[1].trigger(true);
        checkClean(&events);
        if ((round + 1) % 4 == 0) {
            serial.print("UBIK SELFTEST stress/events round={d}/{d} clean\n", .{ round + 1, event_rounds });
        }
    }
    serial.print("UBIK SELFTEST stress/events PASS mode={s}\n", .{mode});
}

/// Run from the guest's sole controller; on SMP it must remain CPU-pinned.
/// No scheduler/process registry is sampled while workers may mutate it.
pub fn run() void {
    const old = arch.toggleInterrupts(false);
    const controller_cpu = smp.thisCpu().id;
    const pinned = sched.currentThread().self_test_cpu == controller_cpu;
    _ = arch.toggleInterrupts(old);
    check(smp.cpus.len == 1 or pinned, "stress requires pinned SMP controller");
    threadStress();
    eventStress(controller_cpu);
}

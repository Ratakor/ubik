//! Concurrent lower-half mutations in a shared, active process address space.
const std = @import("std");
const root = @import("root");
const arch = root.arch;
const sched = root.sched;
const smp = root.smp;
const pmm = root.pmm;
const vmm = root.vmm;
const serial = @import("../serial.zig");
const fail = @import("guest.zig").fail;
const Atomic = std.atomic.Value;

const workers = 3;
const rounds = 4;
const iterations = 8;
const present: u64 = 1;
const writable: u64 = 2;
const nx: u64 = 1 << 63;
const replacement_mask: u64 = 0xff00000000000000;

const Context = struct {
    space: *vmm.AddressSpace,
    id: usize,
    cpu: usize,
};

var ready: Atomic(usize) = .init(0);
var go: Atomic(bool) = .init(false);
var arrivals: Atomic(usize) = .init(0);
var generation: Atomic(usize) = .init(0);
var allocated: Atomic(usize) = .init(0);
var freed: Atomic(usize) = .init(0);
var completed: Atomic(usize) = .init(0);
var cpu_mask: Atomic(usize) = .init(0);

fn check(ok: bool, reason: []const u8) void {
    if (!ok) fail(reason);
}

fn address(id: usize) u64 {
    // Distinct PML3 branches exercise independent pruning under the same root.
    return 0x200000 + @as(u64, @intCast(id)) * (1 << 30);
}

fn tag(id: usize, iteration: usize) u64 {
    return (@as(u64, @intCast(id + 1)) << 32) | @as(u64, @intCast(iteration + 1));
}

fn read(address_: u64) u64 {
    const word: *const volatile u64 = @ptrFromInt(address_);
    return word.*;
}

fn rendezvous() void {
    const previous = generation.load(.acquire);
    if (arrivals.fetchAdd(1, .acq_rel) + 1 == workers) {
        arrivals.store(0, .monotonic);
        _ = generation.fetchAdd(1, .release);
    } else {
        while (generation.load(.acquire) == previous) {
            // Four-CPU guests give each worker its own CPU. Avoid voluntary
            // CR3 reloads that would hide stale translations between reads.
            if (smp.cpus.len > workers) std.atomic.spinLoopHint() else sched.yield();
        }
    }
}

fn worker(arg: ?*anyopaque) callconv(.c) void {
    const context: *const Context = @ptrCast(@alignCast(arg orelse fail("VMM stress missing context")));
    const old = arch.toggleInterrupts(false);
    check(smp.thisCpu().id == context.cpu, "VMM stress CPU pinning");
    check(arch.readRegister("cr3") == context.space.cr3(), "VMM stress initial CR3");
    _ = arch.toggleInterrupts(old);
    _ = cpu_mask.fetchOr(@as(usize, 1) << @intCast(context.cpu), .monotonic);
    _ = ready.fetchAdd(1, .release);
    while (!go.load(.acquire)) sched.yield();

    const own = address(context.id);
    const neighbor = (context.id + 1) % workers;
    for (0..iterations) |iteration| {
        sched.yield();
        check(arch.readRegister("cr3") == context.space.cr3(), "VMM stress restored CR3");
        const physical = pmm.alloc(1, true) orelse fail("VMM stress allocation");
        const replacement = pmm.alloc(1, true) orelse fail("VMM stress replacement allocation");
        _ = allocated.fetchAdd(2, .monotonic);
        @as(*u64, @ptrFromInt(physical + vmm.hhdm_offset)).* = tag(context.id, iteration);
        @as(*u64, @ptrFromInt(replacement + vmm.hhdm_offset)).* = tag(context.id, iteration) ^ replacement_mask;
        rendezvous();
        context.space.mapPage(own, physical, present | writable | nx) catch fail("VMM stress mapping");
        rendezvous();
        check(read(own) == tag(context.id, iteration), "VMM stress local contents");
        check(read(address(neighbor)) == tag(neighbor, iteration), "VMM stress remote contents");
        rendezvous(); // No reader may touch the old mappings below this point.
        context.space.remapPage(own, present | nx) catch fail("VMM stress read-only remap");
        const pte = context.space.virt2pte(own, false) catch fail("VMM stress permission lookup");
        check(pte.present and !pte.writable and !pte.user and pte.execute_disable, "VMM stress permissions");
        context.space.unmapPage(own, true) catch fail("VMM stress unmap");
        context.space.mapPage(own, replacement, present | nx) catch fail("VMM stress replacement mapping");
        rendezvous();
        check(read(own) == (tag(context.id, iteration) ^ replacement_mask), "VMM stress local replacement");
        check(read(address(neighbor)) == (tag(neighbor, iteration) ^ replacement_mask), "VMM stress stale remote translation");
        rendezvous(); // Keep both backing pages alive until all readers quiesce.
        context.space.unmapPage(own, true) catch fail("VMM stress replacement unmap");
        // Software walkers are not retired by a TLB shootdown. Finish all
        // pruning before inspecting absent branches without the VMM lock.
        rendezvous();
        if (context.space.virt2phys(own)) |_| {
            fail("VMM stress translation retained");
        } else |err| check(err == error.NotMapped, "VMM stress unexpected lookup error");
        pmm.free(physical, 1);
        pmm.free(replacement, 1);
        _ = freed.fetchAdd(2, .monotonic);
        _ = completed.fetchAdd(1, .release);
    }
}

pub fn run() void {
    check(smp.cpus.len == 1 or smp.cpus.len > workers, "VMM stress requires one or at least four CPUs");
    const mode: []const u8 = if (smp.cpus.len > 1) "cross-CPU" else "local";
    serial.print("UBIK SELFTEST stress/VMM START rounds={d} workers={d} iterations={d} mode={s}\n", .{
        rounds, workers, iterations, mode,
    });
    const process_count = sched.processes.items.len;
    for (0..rounds) |round| {
        ready.store(0, .release);
        go.store(false, .release);
        arrivals.store(0, .release);
        generation.store(0, .release);
        allocated.store(0, .release);
        freed.store(0, .release);
        completed.store(0, .release);
        cpu_mask.store(0, .release);
        const process = sched.Process.init(null, null) catch fail("VMM stress process allocation");
        var contexts: [workers]Context = undefined;
        var completions: [workers]sched.TestCompletion = @splat(.{});
        var expected_cpus: usize = 0;
        for (&contexts, &completions, 0..) |*context, *done, id| {
            const cpu = if (smp.cpus.len > 1) (id + 1) % smp.cpus.len else 0;
            expected_cpus |= @as(usize, 1) << @intCast(cpu);
            context.* = .{ .space = process.addr_space, .id = id, .cpu = cpu };
            const thread = sched.Thread.initKernelForProcess(process, &worker, context, 1) catch fail("VMM stress thread allocation");
            thread.self_test_cpu = cpu;
            thread.self_test_completion = done;
            sched.enqueue(thread) catch fail("VMM stress enqueue");
        }
        while (ready.load(.acquire) != workers) sched.yield();
        check(cpu_mask.load(.acquire) == expected_cpus, "VMM stress worker CPU coverage");
        go.store(true, .release);
        for (&completions) |*done| {
            while (!done.reclaimed.load(.acquire)) sched.yield();
            check(done.stack_pages == 2 * sched.Thread.stack_pages, "VMM stress stack reclamation");
        }
        check(completed.load(.acquire) == workers * iterations, "VMM stress operation progress");
        check(allocated.load(.acquire) == workers * iterations * 2 and
            freed.load(.acquire) == allocated.load(.acquire), "VMM stress backing reclamation");
        check(process.waitExited() == 0 and process.threads.items.len == 0, "VMM stress process retirement");
        for (process.addr_space.pml4[0..256]) |entry| {
            check(@as(u64, @bitCast(entry)) == 0, "VMM stress retained user page tables");
        }
        process.deinit() catch fail("VMM stress process reap");
        check(sched.processes.items.len == process_count, "VMM stress process registry leak");
        serial.print("UBIK SELFTEST stress/VMM round={d}/{d} iterations={d} backing_pages={d} reclaimed\n", .{
            round + 1, rounds, completed.load(.acquire), freed.load(.acquire),
        });
    }
    serial.print("UBIK SELFTEST stress/VMM PASS mode={s}\n", .{mode});
}

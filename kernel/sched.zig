const std = @import("std");
const root = @import("root");
const ubik = @import("ubik");
const target = @import("arch.zig");
const arch = root.arch;
const gdt = arch.gdt;
const idt = arch.idt;
const apic = arch.apic;
const rand = @import("rand.zig");
const smp = root.smp;
const pmm = root.pmm;
const vmm = root.vmm;
const vfs = @import("vfs.zig");
const fd = @import("fd.zig");
const Event = @import("event.zig").Event;
const UserStack = @import("user_stack.zig");
const ElfAux = @import("elf.zig").AuxVal;
const SpinLock = root.SpinLock;
const self_test = if (@hasDecl(root, "kernel_self_test")) root.kernel_self_test else false;

/// Test-only publication after IST-stack reclamation; never a borrowed Thread pointer.
pub const TestCompletion = struct {
    reclaimed: std.atomic.Value(bool) = .init(false),
    stack_pages: usize = 0,
};

// TODO: merge Process and Thread

// TODO: if a process create a lot of thread it can suck all the cpu
//       -> check the process of the chosen thread smh to fix that

pub const Process = struct {
    id: ubik.pid_t,
    // Lifecycle-locked identity and coalesced, independently consumable wait reports.
    pgid: ubik.pid_t = 0,
    sid: ubik.pid_t = 0,
    stopped: bool = false,
    stop_report: u7 = 0,
    continued_report: bool = false,
    continue_epoch: usize = 0,
    name: [127:0]u8,
    parent: ?*Process,
    addr_space: *vmm.AddressSpace,
    mmap_anon_base: usize, // TODO
    thread_stack_top: usize, // TODO
    threads: std.ArrayListUnmanaged(*Thread),
    children: std.ArrayListUnmanaged(*Process),
    child_events: std.ArrayListUnmanaged(*Event),
    event: Event,
    // running_time: usize, // TODO
    // status: enum { running, ready, blocked (io) }, // TODO: in threads? + atomic (replace lock)
    user: ubik.uid_t,
    group: ubik.gid_t,

    // I/O context
    cwd: ?*vfs.Node,
    umask: ubik.mode_t,
    fds_lock: SpinLock,
    fds: fd.Table,

    exited: std.atomic.Value(bool),
    exit_status: i32,
    exit_signal: u7 = 0,
    exec_epoch: std.atomic.Value(usize) = .init(0),
    linux_state: ?*@import("linux/state.zig").State = null,
    // Only forkLinux transfers ownership to the orphan reaper when parent is null.
    linux_fork_child: bool = false,
    orphan_next: ?*Process = null,

    var next_pid = std.atomic.Value(ubik.pid_t).init(0);

    /// Null creates an owned space (or forks parent). The only borrowed space
    /// accepted is the immortal kernel space; arbitrary sharing needs refcounts.
    pub fn init(parent: ?*Process, addr_space: ?*vmm.AddressSpace) !*Process {
        return initWithPolicy(parent, addr_space, false);
    }

    /// Fork only a single-threaded Linux process; no shared-space/CLONE_THREAD mode.
    /// The caller owns the published child until it installs and enqueues a thread.
    pub fn forkLinux(parent: *Process) !*Process {
        return initWithPolicy(parent, null, true);
    }

    fn initWithPolicy(parent: ?*Process, addr_space: ?*vmm.AddressSpace, allow_linux_parent: bool) !*Process {
        const old = lockLifecycle();
        defer unlockLifecycle(old);
        if (addr_space != null and (parent != null or addr_space.? != vmm.kaddr_space))
            return error.UnsupportedAddressSpace;
        if (parent) |p| {
            if (p.exited.load(.acquire)) return error.ProcessExited;
            p.fds_lock.lock();
            const has_descriptors = !p.fds.isEmpty();
            p.fds_lock.unlock();
            if (p.cwd != null or has_descriptors or (!allow_linux_parent and p.linux_state != null))
                return error.UnsupportedInheritance;
            if (allow_linux_parent and (p.linux_state == null or p.threads.items.len != 1))
                return error.UnsupportedInheritance;
        }
        const process = try root.allocator.create(Process);
        errdefer root.allocator.destroy(process);
        // Reserve every publication slot before creating an address space.
        try processes.ensureUnusedCapacity(root.allocator, 1);
        if (parent) |p| {
            try p.children.ensureUnusedCapacity(root.allocator, 1);
            try p.child_events.ensureUnusedCapacity(root.allocator, 1);
        }
        // State.forkCopy locks signals and descriptors, but not memory_lock: the
        // address-space snapshot and brk/mmap bookkeeping must be one transaction.
        const parent_state = if (parent) |p| p.linux_state else null;
        if (parent_state) |state| state.memory_lock.lock();
        defer if (parent_state) |state| state.memory_lock.unlock();
        const space = if (parent) |p| try p.addr_space.fork() else addr_space orelse try vmm.AddressSpace.init();
        errdefer if (space != vmm.kaddr_space) space.deinit();
        const child_state = if (parent_state) |state| try state.forkCopy(root.allocator) else null;
        // All fallible work precedes publication of either the process or state.
        process.* = .{
            .id = next_pid.fetchAdd(1, .monotonic),
            .name = if (parent) |p| p.name else @splat(0),
            .parent = parent,
            .addr_space = space,
            .mmap_anon_base = if (parent) |p| p.mmap_anon_base else 0x0800_0000_0000,
            .thread_stack_top = if (parent) |p| p.thread_stack_top else 0x0700_0000_0000,
            .threads = .empty,
            .children = .empty,
            .child_events = .empty,
            .event = .{},
            .user = if (parent) |p| p.user else 0,
            .group = if (parent) |p| p.group else 0,
            .cwd = null,
            .umask = if (parent) |p| p.umask else ubik.S.IWGRP | ubik.S.IWOTH,
            .fds_lock = .{},
            .fds = .{},
            .exited = .init(false),
            .exit_status = 0,
            .linux_state = child_state,
            .linux_fork_child = allow_linux_parent,
        };
        process.pgid = if (parent) |p| p.pgid else process.id;
        process.sid = if (parent) |p| p.sid else process.id;
        if (parent) |p| {
            p.children.appendAssumeCapacity(process);
            p.child_events.appendAssumeCapacity(&process.event);
        }
        processes.appendAssumeCapacity(process);
        return process;
    }

    /// Caller owns the process lifetime: do not race this call with reap.
    /// A release/acquire completion includes stacks/FPU and CR3 retirement.
    pub fn waitExited(self: *Process) i32 {
        while (!self.exited.load(.acquire)) yield();
        return self.exit_status;
    }

    /// Never kills threads. Even blocked and not-yet-enqueued threads are Busy.
    /// Linux fork children transfer to the orphan reaper; other children retain
    /// their explicit kernel owner.
    pub fn deinit(self: *Process) !void {
        const old = arch.toggleInterrupts(false);
        defer _ = arch.toggleInterrupts(old);
        const lifecycle_old = lockLifecycle();
        defer unlockLifecycle(lifecycle_old);
        return self.deinitLocked();
    }

    // lifecycle_lock held; the caller owns this process or its orphan queue entry.
    fn deinitLocked(self: *Process) !void {
        self.event.lock.lock();
        var event_locked = true;
        defer if (event_locked) self.event.lock.unlock();
        if (self == kernel_process or self.threads.items.len != 0 or
            self.event.waiter_count != 0 or self.event.listener_count != 0)
            return error.Busy;
        // Working-directory ownership is still unsupported.
        if (self.cwd != null) return error.UnsupportedResources;
        if (self.parent) |parent| {
            removePointer(*Process, &parent.children, self);
            removePointer(*Event, &parent.child_events, &self.event);
        }
        self.orphanLinuxChildren();
        for (self.children.items) |child| child.parent = null;
        removePointer(*Process, &processes, self);
        if (self.addr_space != vmm.kaddr_space) self.addr_space.deinit();
        self.threads.deinit(root.allocator);
        self.children.deinit(root.allocator);
        self.child_events.deinit(root.allocator);
        self.fds.clear();
        if (self.linux_state) |state| {
            state.deinit(root.allocator);
            root.allocator.destroy(state);
        }
        // Unlock the embedded event before releasing its backing allocation.
        self.event.lock.unlock();
        event_locked = false;
        root.allocator.destroy(self);
        return;
    }

    // lifecycle_lock held. Remove the parent's event borrows before queueing
    // completed children; live children queue themselves after CR3 retirement.
    fn orphanLinuxChildren(self: *Process) void {
        var i: usize = 0;
        while (i < self.children.items.len) {
            const child = self.children.items[i];
            if (!child.linux_fork_child) {
                i += 1;
                continue;
            }
            _ = self.children.orderedRemove(i);
            removePointer(*Event, &self.child_events, &child.event);
            child.parent = null;
            if (child.exited.load(.acquire)) queueOrphan(child);
        }
    }
};

pub const Thread = struct {
    tid: usize,
    self_test_cpu: if (self_test) ?usize else void = if (self_test) null else {},
    self_test_completion: if (self_test) ?*TestCompletion else void = if (self_test) null else {},
    lock: SpinLock = .{},
    process: *Process,
    ctx: arch.Context,

    // Immutable after construction; capacity remains reserved while blocked.
    tickets: usize,

    enqueued: bool,
    started: bool = false,
    run_prev: ?*Thread = null,
    run_next: ?*Thread = null,
    // enqueued_by_signal: bool, // TODO: for events
    reschedule_pending: bool = false,
    dying: bool = false,
    stopped: bool = false,
    exit_status: i32 = 0,
    // gs_base
    fs_base: u64,
    cr3: u64,
    fpu_storage: u64,
    stacks: std.ArrayListUnmanaged(u64) = .empty,
    pf_stack: u64,
    kernel_stack: u64,
    user_stack_base: u64 = 0,
    user_stack_length: usize = 0,

    which_event: usize,
    waiting_event: bool = false,

    // running_time: usize, // TODO

    pub const stack_size = 8 * 1024 * 1024; // 8MiB
    pub const stack_pages = stack_size / pmm.page_size;

    pub const KernelEntry = *const fn (?*anyopaque) callconv(.c) void;

    // TODO: merge initUser and initKernel?
    pub fn initKernel(func: KernelEntry, arg: ?*anyopaque, tickets: usize) !*Thread {
        return initKernelForProcess(kernel_process, func, arg, tickets);
    }

    pub fn initKernelForProcess(process: *Process, func: KernelEntry, arg: ?*anyopaque, tickets: usize) !*Thread {
        const old = lockLifecycle();
        defer unlockLifecycle(old);
        const thread = try allocate(process, tickets);
        errdefer thread.destroyStorage();
        thread.ctx.cs = gdt.kernel_code;
        thread.ctx.ds = gdt.kernel_data;
        thread.ctx.es = gdt.kernel_data;
        thread.ctx.ss = gdt.kernel_data;
        thread.ctx.rip = @intFromPtr(&kernelEntry);
        thread.ctx.rdi = @intFromPtr(func);
        thread.ctx.rsi = @intFromPtr(arg);
        // A function entered by IRET still needs the SysV CALL-entry alignment.
        thread.ctx.rsp = thread.kernel_stack - @sizeOf(u64);
        @as(*u64, @ptrFromInt(thread.ctx.rsp)).* = 0;
        try process.threads.append(root.allocator, thread);
        return thread;
    }

    /// First thread of an exclusively owned, already-loaded userspace process.
    /// Nothing is published or transferred to VMM until stack construction succeeds.
    pub fn initUser(process: *Process, aux: ElfAux, argv: []const []const u8, environ: []const []const u8, tickets: usize) !*Thread {
        const old = lockLifecycle();
        defer unlockLifecycle(old);
        if (process.addr_space == vmm.kaddr_space or process.threads.items.len != 0)
            return error.InvalidProcess;
        if (aux.entry == 0 or aux.entry >= 0x800000000000) return error.InvalidEntry;
        const entry = process.addr_space.virt2pte(aux.entry, false) catch return error.InvalidEntry;
        if (!entry.present or !entry.user or entry.execute_disable) return error.InvalidEntry;
        const base = std.math.sub(u64, process.thread_stack_top, UserStack.size) catch return error.InvalidStack;
        const next_top = std.math.sub(u64, base, pmm.page_size) catch return error.InvalidStack;
        const thread = try allocate(process, tickets);
        errdefer thread.destroyStorage();
        try process.threads.ensureUnusedCapacity(root.allocator, 1);
        const physical = pmm.alloc(UserStack.size / pmm.page_size, true) orelse return error.OutOfMemory;
        errdefer pmm.free(physical, UserStack.size / pmm.page_size);
        const storage: [*]u8 = @ptrFromInt(physical + vmm.hhdm_offset);
        const rsp = if (process.linux_state) |state|
            try UserStack.buildLinux(storage[0..UserStack.size], base, argv, environ, aux, state.stack_random)
        else
            try UserStack.build(storage[0..UserStack.size], base, argv, environ, aux);
        try process.addr_space.mmapRange(base, physical, UserStack.size, ubik.PROT.READ | ubik.PROT.WRITE, .{ .TYPE = .PRIVATE, .ANONYMOUS = true });
        // No fallible work remains after VMM takes physical-page ownership.
        thread.user_stack_base = base;
        thread.user_stack_length = UserStack.size;
        thread.ctx.cs = gdt.user_code | 3;
        thread.ctx.ds = gdt.user_data | 3;
        thread.ctx.es = gdt.user_data | 3;
        thread.ctx.ss = gdt.user_data | 3;
        thread.ctx.rip = aux.entry;
        thread.ctx.rsp = rsp;
        process.thread_stack_top = next_top;
        process.threads.appendAssumeCapacity(thread);
        return thread;
    }

    /// Snapshot the calling Linux thread's syscall frame and live FPU state.
    /// child_process must be the exclusively owned result of Process.forkLinux.
    pub fn forkUser(parent_thread: *Thread, ctx: *const arch.Context, child_process: *Process) !*Thread {
        const old = lockLifecycle();
        defer unlockLifecycle(old);
        const parent = parent_thread.process;
        if (smp.thisCpu().current_thread != parent_thread or parent.linux_state == null or
            parent.threads.items.len != 1 or parent.threads.items[0] != parent_thread or
            parent.exited.load(.acquire) or parent_thread.dying or
            child_process.parent != parent or child_process.linux_state == null or
            child_process.addr_space == parent.addr_space or child_process.addr_space == vmm.kaddr_space or
            child_process.threads.items.len != 0 or parent_thread.user_stack_length == 0)
            return error.InvalidProcess;
        if (ctx.cs != (gdt.user_code | 3) or ctx.ss != (gdt.user_data | 3))
            return error.InvalidContext;
        const thread = try allocate(child_process, parent_thread.tickets);
        errdefer thread.destroyStorage();
        try child_process.threads.ensureUnusedCapacity(root.allocator, 1);
        thread.ctx = ctx.*;
        thread.ctx.rax = 0;
        thread.fs_base = arch.rdmsr(.fs_base);
        arch.cpu.fpuSave(thread.fpu_storage);
        // These mappings already belong to the child's private cloned space.
        // Transfer stack cleanup responsibility only after the last failure point.
        thread.user_stack_base = parent_thread.user_stack_base;
        thread.user_stack_length = parent_thread.user_stack_length;
        child_process.threads.appendAssumeCapacity(thread);
        return thread;
    }

    // lifecycle_lock held; the caller owns the unpublished allocation on success.
    fn allocate(process: *Process, tickets: usize) !*Thread {
        if (process.exited.load(.acquire)) return error.ProcessExited;
        if (tickets == 0) return error.InvalidTickets;
        const reservation = try std.math.add(usize, reserved_tickets, tickets);
        const thread = try root.allocator.create(Thread);
        errdefer root.allocator.destroy(thread);
        thread.* = .{
            .tid = next_tid.fetchAdd(1, .monotonic),
            .process = process,
            .ctx = std.mem.zeroes(arch.Context),
            .tickets = tickets,
            .enqueued = false,
            .fs_base = 0,
            .cr3 = process.addr_space.cr3(),
            .fpu_storage = undefined,
            .pf_stack = undefined,
            .kernel_stack = undefined,
            .which_event = undefined,
        };
        errdefer {
            for (thread.stacks.items) |stack| pmm.free(stack, stack_pages);
            thread.stacks.deinit(root.allocator);
        }
        const fpu = try root.allocator.alignedAlloc(u8, .fromByteUnits(arch.cpu.fpu_storage_alignment), arch.cpu.fpu_storage_size);
        errdefer root.allocator.free(fpu);
        @memset(fpu, 0);
        std.mem.writeInt(u16, fpu[0..2], 0x037f, .little);
        std.mem.writeInt(u32, fpu[24..28], 0x1f80, .little);
        thread.fpu_storage = @intFromPtr(fpu.ptr);
        thread.ctx.rflags = @bitCast(arch.RFlags{ .IF = 1 });
        thread.kernel_stack = try thread.allocateStack();
        thread.pf_stack = try thread.allocateStack();
        reserved_tickets = reservation;
        return thread;
    }

    fn destroyStorage(self: *Thread) void {
        if (self.user_stack_length != 0)
            self.process.addr_space.munmap(self.user_stack_base, self.user_stack_length) catch unreachable;
        for (self.stacks.items) |stack| pmm.free(stack, stack_pages);
        self.stacks.deinit(root.allocator);
        const fpu: [*]align(arch.cpu.fpu_storage_alignment) u8 = @ptrFromInt(self.fpu_storage);
        root.allocator.free(fpu[0..arch.cpu.fpu_storage_size]);
        reserved_tickets -= self.tickets;
        root.allocator.destroy(self);
    }

    fn allocateStack(self: *Thread) !u64 {
        const physical = pmm.alloc(stack_pages, true) orelse return error.OutOfMemory;
        errdefer pmm.free(physical, stack_pages);
        try self.stacks.append(root.allocator, physical);
        return physical + stack_size + vmm.hhdm_offset;
    }

    fn kernelEntry(entry: KernelEntry, arg: ?*anyopaque) callconv(.{ .x86_64_sysv = .{} }) noreturn {
        entry(arg);
        die();
    }

    /// Cancel only an unstarted, unqueued thread. A borrowed running pointer is
    /// never a reclamation handle; running threads exit themselves on IST1.
    pub fn deinit(self: *Thread) !void {
        const old = lockLifecycle();
        defer unlockLifecycle(old);
        sched_lock.lock();
        if (self.started or self.enqueued or self.waiting_event or self.dying or !self.lock.tryLock()) {
            sched_lock.unlock();
            return error.Busy;
        }
        sched_lock.unlock();
        self.reclaim();
    }

    // lifecycle_lock held; CPU already detached, on IST1 and kernel CR3.
    fn reclaim(self: *Thread) void {
        const process = self.process;
        const status = self.exit_status;
        removePointer(*Thread, &process.threads, self);
        self.destroyStorage();
        if (process.threads.items.len == 0 and process != kernel_process) {
            process.fds_lock.lock();
            process.fds.clear();
            process.fds_lock.unlock();
            if (process.linux_state) |state| state.fds.closeAll();
            process.orphanLinuxChildren();
            process.exit_status = status;
            process.exited.store(true, .release);
            if (process.parent) |parent| {
                if (parent.linux_state) |state| {
                    _ = @import("linux/signals.zig").post(state, 17, .{
                        .code = if (process.exit_signal == 0) 1 else 2,
                        .pid = process.id,
                        .uid = process.user,
                        .status = if (process.exit_signal == 0) status else process.exit_signal,
                    });
                }
            }
            process.event.trigger(false);
            if (process.parent) |parent| parent.event.notify();
            if (process.linux_fork_child and process.parent == null) queueOrphan(process);
        }
    }
};

var next_tid: std.atomic.Value(usize) = .init(0);
// lifecycle_lock protects admission through destruction, not just runnable work.
// A blocked thread must always be able to rejoin the runnable ticket total.
var reserved_tickets: usize = 0;
// Lifecycle lists are not protected by sched_lock. Never acquire this lock
// while holding sched_lock; waiters must service synchronous VMM shootdowns.
var lifecycle_lock: SpinLock = .{};
// Intrusive, allocation-free queue of completed Linux orphans, lifecycle-locked.
var orphan_processes: ?*Process = null;

fn queueOrphan(process: *Process) void {
    std.debug.assert(process.linux_fork_child and process.parent == null);
    std.debug.assert(process.exited.load(.acquire) and process.threads.items.len == 0);
    process.orphan_next = orphan_processes;
    orphan_processes = process;
}

// Called on the scheduler's IST stack. Only fully retired processes enter this
// queue; no active CR3 or thread stack can be freed here. An event borrow defers
// destruction until a later scheduler pass rather than waiting for its holder.
fn reapOrphans() void {
    const old = lockLifecycle();
    defer unlockLifecycle(old);
    var pending = orphan_processes;
    orphan_processes = null;
    while (pending) |process| {
        pending = process.orphan_next;
        process.orphan_next = null;
        process.deinitLocked() catch |err| switch (err) {
            error.Busy => queueOrphan(process),
            else => unreachable,
        };
    }
}

fn lockLifecycle() bool {
    const old = arch.toggleInterrupts(false);
    while (!lifecycle_lock.tryLock()) {
        vmm.serviceShootdown();
        std.atomic.spinLoopHint();
    }
    return old;
}

fn unlockLifecycle(old: bool) void {
    lifecycle_lock.unlock();
    _ = arch.toggleInterrupts(old);
}

fn removePointer(comptime T: type, list: *std.ArrayListUnmanaged(T), value: T) void {
    for (list.items, 0..) |item, i| {
        if (item == value) {
            _ = list.orderedRemove(i);
            return;
        }
    }
    unreachable;
}

/// reschedule every 50ms
const quantum = 50_000;

pub var kernel_process: *Process = undefined;
pub var processes: std.ArrayListUnmanaged(*Process) = .empty; // TODO: hashmap with pid?
// Intrusive links avoid allocation (and allocator lock inversion) under sched_lock.
var running_threads: ?*Thread = null;

var total_tickets: usize = 0;

var sched_vector: u8 = undefined;
var sched_lock: SpinLock = .{};
var pcg: rand.Pcg = undefined;

pub fn init() void {
    pcg = rand.Pcg.init(rand.getSeedSlow());
    kernel_process = Process.init(null, vmm.kaddr_space) catch unreachable;
    sched_vector = idt.allocVector();
    idt.registerHandler(sched_vector, schedHandler);
    idt.setIST(sched_vector, 1);
}

pub inline fn currentThread() *Thread {
    return smp.thisCpu().current_thread.?;
}

pub inline fn currentProcess() *Process {
    return currentThread().process;
}

/// Snapshot the ID while reparenting and parent destruction are excluded.
pub fn currentParentId() ubik.pid_t {
    const old = lockLifecycle();
    defer unlockLifecycle(old);
    return if (currentProcess().parent) |parent| parent.id else 1;
}

/// Consume an exclusively owned createLinux result on success, leaving the
/// current PID, family, and kernel/PF/FPU allocations intact. On error the caller
/// still owns replacement. The syscall caller must install the returned user
/// frame; current.ctx may describe a suspended kernel continuation until saved.
/// Only single-threaded Linux exec is supported; replacement must never be queued.
pub fn installLinuxExec(replacement: *Process) !arch.Context {
    const interrupt_state = arch.toggleInterrupts(false);
    defer _ = arch.toggleInterrupts(interrupt_state);
    const context = blk: {
        const old = lockLifecycle();
        defer unlockLifecycle(old);
        const current = smp.thisCpu().current_thread orelse return error.InvalidProcess;
        const process = current.process;
        if (process == replacement or process == kernel_process or
            process.exited.load(.acquire) or replacement.exited.load(.acquire) or
            process.threads.items.len != 1 or process.threads.items[0] != current or
            current.user_stack_length == 0 or replacement.threads.items.len != 1 or replacement.parent != null or
            replacement.children.items.len != 0 or replacement.cwd != null or process.cwd != null or
            replacement.addr_space == vmm.kaddr_space or replacement.addr_space == process.addr_space)
            return error.InvalidProcess;
        const old_state = process.linux_state orelse return error.InvalidProcess;
        const new_state = replacement.linux_state orelse return error.InvalidProcess;
        if (old_state == new_state) return error.InvalidProcess;
        process.fds_lock.lock();
        const native_fds_empty = process.fds.isEmpty();
        process.fds_lock.unlock();
        replacement.fds_lock.lock();
        const replacement_fds_empty = replacement.fds.isEmpty();
        replacement.fds_lock.unlock();
        if (!native_fds_empty or !replacement_fds_empty) return error.UnsupportedResources;

        const thread = replacement.threads.items[0];
        if (thread.ctx.cs != (gdt.user_code | 3) or thread.ctx.ss != (gdt.user_data | 3) or
            thread.user_stack_length == 0 or thread.cr3 != replacement.addr_space.cr3())
            return error.InvalidContext;
        replacement.event.lock.lock();
        const has_observers = replacement.event.waiter_count != 0 or replacement.event.listener_count != 0;
        replacement.event.lock.unlock();
        if (has_observers) return error.Busy;
        sched_lock.lock();
        if (current.dying or current.waiting_event or thread.started or thread.enqueued or
            thread.waiting_event or thread.dying or !thread.lock.tryLock())
        {
            sched_lock.unlock();
            return error.Busy;
        }
        sched_lock.unlock();
        defer thread.lock.unlock();

        // No fallible work remains. Table releases happen outside descriptor
        // locks, allowing pipe close to wake waiters through event -> sched_lock.
        new_state.fds.closeAll();
        old_state.fds.cloneInto(&new_state.fds);
        new_state.fds.closeExec();
        old_state.signal_lock.lock();
        @import("linux/signals.zig").execTransferLocked(old_state, new_state);
        old_state.signal_lock.unlock();
        new_state.clear_child_tid = 0;

        const user_context = thread.ctx;
        std.mem.swap(*vmm.AddressSpace, &process.addr_space, &replacement.addr_space);
        std.mem.swap(@TypeOf(process.linux_state), &process.linux_state, &replacement.linux_state);
        std.mem.swap(usize, &process.mmap_anon_base, &replacement.mmap_anon_base);
        std.mem.swap(usize, &process.thread_stack_top, &replacement.thread_stack_top);
        current.user_stack_base = thread.user_stack_base;
        current.user_stack_length = thread.user_stack_length;
        // The replacement thread now points at the old space, not its stack.
        thread.user_stack_length = 0;
        current.cr3 = process.addr_space.cr3();
        current.fs_base = 0;
        arch.wrmsr(.fs_base, 0);
        vmm.switchPageTable(current.cr3);
        arch.cpu.fpuRestore(thread.fpu_storage);
        _ = process.exec_epoch.fetchAdd(1, .release);
        break :blk user_context;
    };
    // Both destructors acquire lifecycle_lock themselves. Exclusive ownership,
    // the checks above, and transferred stack ownership make failure impossible.
    replacement.threads.items[0].deinit() catch unreachable;
    replacement.deinit() catch unreachable;
    return context;
}

fn nextThread() ?*Thread {
    sched_lock.lock();
    defer sched_lock.unlock();
    if (total_tickets == 0) return null;

    const ticket = pcg.random().uintLessThan(usize, total_tickets);
    var sum: usize = 0;
    var cursor = running_threads;
    while (cursor) |thread| : (cursor = thread.run_next) {
        sum += thread.tickets;
        if (ticket < sum) {
            // A running winner cannot migrate until its outgoing context is saved.
            // Walk the queue once so a busy winner cannot hide runnable work.
            var candidate = thread;
            while (true) {
                const eligible = if (comptime self_test)
                    candidate.self_test_cpu == null or candidate.self_test_cpu.? == smp.thisCpu().id
                else
                    true;
                if (eligible and candidate.lock.tryLock()) {
                    candidate.started = true;
                    return candidate;
                }
                candidate = candidate.run_next orelse running_threads.?;
                if (candidate == thread) return null;
            }
        }
    }
    unreachable;
}

pub fn enqueue(thread: *Thread) !void {
    const interrupt_state = arch.toggleInterrupts(false);
    defer _ = arch.toggleInterrupts(interrupt_state);
    sched_lock.lock();
    enqueueLocked(thread) catch |err| {
        sched_lock.unlock();
        return err;
    };
    sched_lock.unlock();
    notifyRunnable();
}

fn enqueueLocked(thread: *Thread) !void {
    if (thread.dying) return error.ThreadExiting;
    if (thread.stopped or thread.waiting_event) return;
    if (thread.enqueued) return;
    if (thread.tickets == 0) return error.InvalidTickets;
    const tickets = try std.math.add(usize, total_tickets, thread.tickets);
    thread.run_prev = null;
    thread.run_next = running_threads;
    if (running_threads) |head| head.run_prev = thread;
    running_threads = thread;
    total_tickets = tickets;
    thread.enqueued = true;
}

fn notifyRunnable() void {
    // Do not race another CPU's current_thread just to choose an idle target.
    apic.sendIPI(undefined, .{ .vector = sched_vector, .destination_shorthand = .all_including_self });
}

pub fn dequeue(thread: *Thread) void {
    const interrupt_state = arch.toggleInterrupts(false);
    defer _ = arch.toggleInterrupts(interrupt_state);
    sched_lock.lock();
    defer sched_lock.unlock();
    dequeueLocked(thread);
}

fn dequeueLocked(thread: *Thread) void {
    if (!thread.enqueued) return;
    if (thread.run_prev) |previous| {
        previous.run_next = thread.run_next;
    } else {
        running_threads = thread.run_next;
    }
    if (thread.run_next) |next| next.run_prev = thread.run_prev;
    total_tickets -= thread.tickets;
    thread.enqueued = false;
    thread.run_prev = null;
    thread.run_next = null;
}

fn isEnqueued(thread: *Thread) bool {
    sched_lock.lock();
    defer sched_lock.unlock();
    return thread.enqueued;
}

pub fn die() noreturn {
    exit(0);
}

/// Exit the current thread. The final reclaimed thread completes its process.
pub fn exit(status: i32) noreturn {
    arch.disableInterrupts();
    const thread = currentThread();
    sched_lock.lock();
    std.debug.assert(!thread.waiting_event);
    thread.exit_status = status;
    thread.dying = true;
    dequeueLocked(thread);
    sched_lock.unlock();
    // The handler owns a per-CPU IST stack; only it may reclaim this stack.
    yield();
    unreachable;
}

fn schedHandler(ctx: *arch.Context) callconv(.{ .x86_64_sysv = .{} }) void {
    apic.timerStop();
    reapOrphans();

    const cpu = smp.thisCpu();

    // if (cpu.scheduling_disabled) {
    //     apic.eoi();
    //     apic.timerOneShot(quantum, sched_vector);
    //     return;
    // }

    const maybe_next_thread = nextThread();

    if (cpu.current_thread) |current_thread| {
        sched_lock.lock();
        current_thread.reschedule_pending = false;
        const dying = current_thread.dying;
        sched_lock.unlock();

        if (maybe_next_thread == null and !dying and isEnqueued(current_thread)) {
            apic.eoi();
            apic.timerOneShot(quantum, sched_vector);
            if (ctx.cs & 3 == 3 and current_thread.process.linux_state != null) {
                current_thread.ctx = ctx.*;
                ctx.* = linuxReturnContext(current_thread);
            }
            return;
        }

        current_thread.ctx = ctx.*;

        if (target.arch == .x86_64) {
            current_thread.fs_base = arch.rdmsr(.fs_base);
            current_thread.cr3 = arch.readRegister("cr3");
            arch.cpu.fpuSave(current_thread.fpu_storage);
        }

        // The interrupt already switched to IST1. Nothing below may access the
        // outgoing thread after publishing its saved context to another CPU.
        cpu.current_thread = null;
        cpu.syscall_kernel_rsp = cpu.interrupt_stack;
        cpu.tss.rsp0 = cpu.interrupt_stack;
        cpu.tss.ist2 = cpu.interrupt_stack;
        cpu.tss.ist3 = cpu.interrupt_stack;
        // Retire CR3 before releasing the running lock, including on migration:
        // another CPU may run and finish the final thread immediately.
        vmm.switchPageTable(vmm.kaddr_space.cr3());
        if (dying) {
            const completion = if (comptime self_test) current_thread.self_test_completion else null;
            const pages = if (comptime self_test) current_thread.stacks.items.len * Thread.stack_pages else 0;
            const lifecycle_old = lockLifecycle();
            current_thread.reclaim();
            unlockLifecycle(lifecycle_old);
            if (comptime self_test) {
                if (completion) |done| {
                    done.stack_pages = pages;
                    done.reclaimed.store(true, .release);
                }
            }
        } else {
            current_thread.lock.unlock();
        }
    }

    if (maybe_next_thread) |next_thread| {
        if (target.arch == .x86_64) {
            arch.wrmsr(.fs_base, next_thread.fs_base);
            cpu.current_thread = next_thread;

            cpu.syscall_kernel_rsp = next_thread.kernel_stack;
            cpu.tss.rsp0 = next_thread.kernel_stack;
            cpu.tss.ist3 = next_thread.kernel_stack;
            cpu.tss.ist2 = next_thread.pf_stack;

            vmm.switchPageTable(next_thread.cr3);

            arch.cpu.fpuRestore(next_thread.fpu_storage);
        }

        apic.eoi();
        apic.timerOneShot(quantum, sched_vector);
        if (next_thread.ctx.cs & 3 == 3 and next_thread.process.linux_state != null) {
            var boundary = linuxReturnContext(next_thread);
            contextSwitch(&boundary);
        }
        contextSwitch(&next_thread.ctx);
    } else {
        cpu.current_thread = null;
        vmm.switchPageTable(vmm.kaddr_space.cr3());
        apic.eoi();
        apic.timerOneShot(quantum, sched_vector);
        // STI's interrupt shadow closes the wakeup window before HLT.
        while (true) asm volatile ("sti; hlt" ::: .{ .memory = true });
    }
    unreachable;
}

pub fn yield() void {
    const interrupt_state = arch.toggleInterrupts(false);
    defer _ = arch.toggleInterrupts(interrupt_state);
    const thread = currentThread();
    sched_lock.lock();
    thread.reschedule_pending = true;
    sched_lock.unlock();

    apic.timerStop();
    apic.sendIPI(undefined, .{ .vector = sched_vector, .destination_shorthand = .self });
    while (true) {
        sched_lock.lock();
        const pending = thread.reschedule_pending;
        sched_lock.unlock();
        if (!pending) break;
        asm volatile ("sti; hlt; cli" ::: .{ .memory = true });
    }
}

// Lock order is event locks (ascending address), then sched_lock. These
// transitions never acquire an event lock or allocate while holding sched_lock.
pub fn beginEventWait(thread: *Thread) void {
    std.debug.assert(!arch.interruptState());
    sched_lock.lock();
    defer sched_lock.unlock();
    std.debug.assert(!thread.waiting_event and !thread.dying);
    thread.waiting_event = true;
    thread.which_event = std.math.maxInt(usize);
    dequeueLocked(thread);
}

pub fn wakeEventWait(thread: *Thread, which: usize) bool {
    sched_lock.lock();
    if (!thread.waiting_event or thread.dying) {
        sched_lock.unlock();
        return false;
    }
    thread.waiting_event = false;
    thread.which_event = which;
    enqueueLocked(thread) catch unreachable;
    sched_lock.unlock();
    notifyRunnable();
    return true;
}

pub fn eventWaitResult(thread: *Thread) usize {
    sched_lock.lock();
    defer sched_lock.unlock();
    std.debug.assert(!thread.waiting_event);
    return thread.which_event;
}

// The caller has already removed the thread while holding its event locks.
// Never dequeue here: a trigger may have re-enqueued it before this call.
pub fn yieldAwait() void {
    std.debug.assert(!arch.interruptState());
    yield();
}

// This frame only redirects a ring-3 return. Never call signal delivery on IST1:
// stop/exit may yield, and signal frames require the selected process's live CR3/FPU.
fn linuxReturnContext(thread: *Thread) arch.Context {
    var frame = thread.ctx;
    frame.cs = gdt.kernel_code;
    frame.ss = gdt.kernel_data;
    frame.ds = gdt.kernel_data;
    frame.es = gdt.kernel_data;
    frame.rip = @intFromPtr(&linuxUserReturn);
    frame.rsp = thread.kernel_stack - @sizeOf(u64);
    frame.rflags = 2; // Copy the saved user frame before allowing preemption.
    return frame;
}

fn linuxUserReturn() callconv(.c) noreturn {
    var frame = currentThread().ctx;
    @import("linux.zig").deliverSignals(&frame);
    arch.disableInterrupts();
    contextSwitch(&frame);
}

pub const JobIdentity = struct { pgid: ubik.pid_t, sid: ubik.pid_t };

/// The terminal owns its foreground PGID; these APIs return values, never borrows.
/// Do not hold a terminal lock while calling lifecycle APIs.
pub fn currentJobIdentity() JobIdentity {
    const old = lockLifecycle();
    defer unlockLifecycle(old);
    const process = currentProcess();
    return .{ .pgid = process.pgid, .sid = process.sid };
}

pub fn groupInSession(pgid: i64, sid: i64) bool {
    const old = lockLifecycle();
    defer unlockLifecycle(old);
    for (processes.items) |process| {
        if (process.linux_state != null and !process.exited.load(.acquire) and
            process.pgid == pgid and process.sid == sid) return true;
    }
    return false;
}

fn findLinuxProcess(pid: i64) ?*Process {
    for (processes.items) |process| {
        if (process.id == pid and process.linux_state != null and !process.exited.load(.acquire)) return process;
    }
    return null;
}

pub fn linuxGetpgid(pid: i64, session: bool) i64 {
    if (pid < 0) return -22;
    const old = lockLifecycle();
    defer unlockLifecycle(old);
    const process = if (pid == 0) currentProcess() else findLinuxProcess(pid) orelse return -3;
    return if (session) process.sid else process.pgid;
}

pub fn linuxGetsid(pid: i64) i64 {
    return linuxGetpgid(pid, true);
}

pub fn linuxSetpgid(pid: i64, group_id: i64) i64 {
    if (pid < 0 or group_id < 0 or group_id > std.math.maxInt(ubik.pid_t)) return -22;
    const old = lockLifecycle();
    defer unlockLifecycle(old);
    const caller = currentProcess();
    const process = if (pid == 0) caller else findLinuxProcess(pid) orelse return -3;
    if (process != caller and process.parent != caller) return -3;
    if (process != caller and process.exec_epoch.load(.acquire) != 0) return -13;
    if (process.sid != caller.sid or process.sid == process.id) return -1;
    const pgid = if (group_id == 0) process.id else group_id;
    if (pgid != process.id) {
        var found = false;
        for (processes.items) |member| {
            if (member.linux_state != null and !member.exited.load(.acquire) and
                member.pgid == pgid and member.sid == caller.sid) found = true;
        }
        if (!found) return -1;
    }
    process.pgid = @intCast(pgid);
    return 0;
}

pub fn linuxSetsid() i64 {
    const old = lockLifecycle();
    defer unlockLifecycle(old);
    const caller = currentProcess();
    for (processes.items) |process| {
        if (process.linux_state != null and process.pgid == caller.id) return -1;
    }
    caller.sid = caller.id;
    caller.pgid = caller.id;
    return caller.sid;
}

fn childJobEvent(process: *Process, code: i32, status: i32) void {
    if (process.parent) |parent| {
        if (parent.linux_state) |state| {
            // SA_NOCLDSTOP suppresses SIGCHLD, not wait reports.
            state.signal_lock.lock();
            const suppressed = state.actions[16].flags & 1 != 0;
            state.signal_lock.unlock();
            if (!suppressed) _ = @import("linux/signals.zig").post(state, 17, .{
                .code = code,
                .pid = process.id,
                .uid = process.user,
                .status = status,
            });
        }
        parent.event.notify();
    }
}

// lifecycle -> signal (released) -> sched; never take lifecycle from sched_lock.
fn resumeLinuxLocked(process: *Process, continued: bool) void {
    if (continued) process.continue_epoch +%= 1;
    const was_stopped = process.stopped;
    process.stopped = false;
    sched_lock.lock();
    for (process.threads.items) |thread| {
        thread.stopped = false;
        if (!thread.dying and !thread.waiting_event) enqueueLocked(thread) catch unreachable;
    }
    sched_lock.unlock();
    if (was_stopped and continued) {
        process.continued_report = true;
        childJobEvent(process, 6, 18); // CLD_CONTINUED
    }
}

fn postLinuxLocked(sender: *Process, recipient: *Process, signal: u64) i64 {
    const result = @import("linux/signals.zig").post(recipient.linux_state.?, signal, .{
        .pid = sender.id,
        .uid = sender.user,
    });
    if (result != 0 or signal == 0) return result;
    if (signal == 18 or signal == 9) resumeLinuxLocked(recipient, signal == 18);
    // wait4 sleeps on this event; notification is retained across registration.
    recipient.event.notify();
    return 0;
}

/// kill selectors and permissions are resolved while both sender and targets are pinned.
pub fn linuxKill(pid: i64, signal: u64) i64 {
    if (signal > 64) return -22;
    if (signal > 31) return -95;
    const old = lockLifecycle();
    defer unlockLifecycle(old);
    const sender = currentProcess();
    var found = false;
    var permitted = false;
    for (processes.items) |target_process| {
        if (target_process.linux_state == null or target_process.exited.load(.acquire)) continue;
        const matches = if (pid > 0) target_process.id == pid else if (pid == 0)
            target_process.pgid == sender.pgid
        else if (pid == -1)
            target_process.id != 1 and target_process != sender
        else
            -@as(i64, target_process.pgid) == pid;
        if (!matches) continue;
        found = true;
        if (sender.user != 0 and sender.user != target_process.user and
            !(signal == 18 and sender.sid == target_process.sid)) continue;
        permitted = true;
        const result = postLinuxLocked(sender, target_process, signal);
        if (result != 0) return result;
    }
    if (permitted and signal != 0) notifyRunnable();
    return if (permitted) 0 else if (found) -1 else -3;
}

/// Trusted terminal-generated signal, restricted to the terminal's owning session.
/// Call after releasing the terminal lock. No user pointer or target borrow escapes.
pub fn signalGroup(pgid: i64, sid: i64, signal: u64) i64 {
    if (pgid <= 0 or signal > 31) return -22;
    const old = lockLifecycle();
    defer unlockLifecycle(old);
    var found = false;
    for (processes.items) |process| {
        if (process.linux_state == null or process.exited.load(.acquire) or
            process.pgid != pgid or process.sid != sid) continue;
        found = true;
        const result = postLinuxLocked(currentProcess(), process, signal);
        if (result != 0) return result;
    }
    if (found and signal != 0) notifyRunnable();
    return if (found) 0 else -3;
}

pub fn linuxContinueEpoch() usize {
    const old = lockLifecycle();
    defer unlockLifecycle(old);
    return currentProcess().continue_epoch;
}

pub fn stopLinux(signal: u7, observed_epoch: usize) void {
    const old = lockLifecycle();
    const process = currentProcess();
    const state = process.linux_state.?;
    state.signal_lock.lock();
    const killed = state.pending & (@as(u64, 1) << 8) != 0;
    state.signal_lock.unlock();
    if (!killed and process.continue_epoch == observed_epoch) {
        process.stopped = true;
        process.stop_report = signal;
        sched_lock.lock();
        for (process.threads.items) |thread| {
            thread.stopped = true;
            dequeueLocked(thread);
        }
        sched_lock.unlock();
        childJobEvent(process, 5, signal); // CLD_STOPPED
    }
    unlockLifecycle(old);
    // Reservation remains owned. A racing CONT/KILL may already have queued us.
    while (true) {
        const interrupts = arch.toggleInterrupts(false);
        sched_lock.lock();
        const stopped = currentThread().stopped;
        sched_lock.unlock();
        _ = arch.toggleInterrupts(interrupts);
        if (!stopped) return;
        yield();
    }
}

pub fn linuxSignalPending() bool {
    const state = currentProcess().linux_state.?;
    const old = arch.toggleInterrupts(false);
    defer _ = arch.toggleInterrupts(old);
    state.signal_lock.lock();
    defer state.signal_lock.unlock();
    return state.pending & ~(state.signal_mask & ~@import("linux/signals.zig").unmaskable) != 0;
}

/// Poll/consume one wait report while group identity and child lifetime are pinned.
pub fn linuxWaitChild(pid: i64, options: u64, status: u64, usage: u64) i64 {
    const old = lockLifecycle();
    defer unlockLifecycle(old);
    const parent = currentProcess();
    var matching = false;
    for (parent.children.items) |child| {
        if (pid > 0 and child.id != pid) continue;
        if (pid == 0 and child.pgid != parent.pgid) continue;
        if (pid < -1 and -@as(i64, child.pgid) != pid) continue;
        matching = true;
        const exited = child.exited.load(.acquire);
        const stopped = !exited and options & 2 != 0 and child.stop_report != 0;
        const continued = !exited and !stopped and options & 8 != 0 and child.continued_report;
        if (!exited and !stopped and !continued) continue;
        const code: u32 = if (exited)
            (if (child.exit_signal != 0) child.exit_signal else (@as(u32, @bitCast(child.exit_status)) & 255) << 8)
        else if (stopped)
            (@as(u32, child.stop_report) << 8) | 0x7f
        else
            0xffff;
        const memory = @import("user_memory.zig");
        if (status != 0) memory.write(status, std.mem.asBytes(&code)) catch return -14;
        if (usage != 0) {
            const zero: [144]u8 = @splat(0);
            memory.write(usage, &zero) catch return -14;
        }
        const id = child.id;
        if (exited) child.deinitLocked() catch return -16 else if (stopped) {
            child.stop_report = 0;
        } else child.continued_report = false;
        return id;
    }
    return if (matching) 0 else -10;
}

fn contextSwitch(ctx: *arch.Context) noreturn {
    std.debug.assert(ctx.cs == gdt.kernel_code or ctx.cs == (gdt.user_code | 3));
    asm volatile (
        \\mov %[ctx], %rsp
        \\pop %rax
        \\mov %ax, %ds
        \\pop %rax
        \\mov %ax, %es
        \\pop %rax
        \\pop %rbx
        \\pop %rcx
        \\pop %rdx
        \\pop %rsi
        \\pop %rdi
        \\pop %rbp
        \\pop %r8
        \\pop %r9
        \\pop %r10
        \\pop %r11
        \\pop %r12
        \\pop %r13
        \\pop %r14
        \\pop %r15
        \\cmpq %[kcode], 0x18(%rsp)
        \\je 1f
        \\swapgs
        \\1:
        \\add $16, %rsp
        \\iretq
        :
        : [ctx] "rm" (ctx),
          [kcode] "i" (gdt.kernel_code),
        : .{ .memory = true });
    unreachable;
}

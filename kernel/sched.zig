const std = @import("std");
const root = @import("root");
const ubik = @import("ubik");
const target = @import("arch.zig");
const arch = target.native;
const gdt = arch.gdt;
const idt = arch.idt;
const apic = arch.apic;
const rand = @import("rand.zig");
const smp = @import("smp.zig");
const pmm = root.pmm;
const vmm = root.vmm;
const vfs = @import("vfs.zig");
const Event = @import("event.zig").Event;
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
    fds: std.ArrayListUnmanaged(*vfs.FileDescriptor),

    exited: std.atomic.Value(bool),
    exit_status: i32,

    var next_pid = std.atomic.Value(ubik.pid_t).init(0);

    /// Null creates an owned space (or forks parent). The only borrowed space
    /// accepted is the immortal kernel space; arbitrary sharing needs refcounts.
    pub fn init(parent: ?*Process, addr_space: ?*vmm.AddressSpace) !*Process {
        const old = lockLifecycle();
        defer unlockLifecycle(old);
        if (addr_space != null and (parent != null or addr_space.? != vmm.kaddr_space))
            return error.UnsupportedAddressSpace;
        if (parent) |p| {
            if (p.exited.load(.acquire)) return error.ProcessExited;
            if (p.cwd != null or p.fds.items.len != 0) return error.UnsupportedInheritance;
        }
        const process = try root.allocator.create(Process);
        errdefer root.allocator.destroy(process);
        // Reserve every publication slot before creating an address space.
        try processes.ensureUnusedCapacity(root.allocator, 1);
        if (parent) |p| {
            try p.children.ensureUnusedCapacity(root.allocator, 1);
            try p.child_events.ensureUnusedCapacity(root.allocator, 1);
        }
        const space = if (parent) |p| try p.addr_space.fork() else addr_space orelse try vmm.AddressSpace.init();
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
            .fds = .empty,
            .exited = .init(false),
            .exit_status = 0,
        };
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
    /// Children are orphaned, not destroyed; their explicit owner must reap them.
    pub fn deinit(self: *Process) !void {
        const old = arch.toggleInterrupts(false);
        defer _ = arch.toggleInterrupts(old);
        const lifecycle_old = lockLifecycle();
        defer unlockLifecycle(lifecycle_old);
        self.event.lock.lock();
        var event_locked = true;
        defer if (event_locked) self.event.lock.unlock();
        if (self == kernel_process or self.threads.items.len != 0 or
            self.event.waiter_count != 0 or self.event.listener_count != 0)
            return error.Busy;
        // VFS has no descriptor/cwd release API yet.
        if (self.cwd != null or self.fds.items.len != 0) return error.UnsupportedResources;
        if (self.parent) |parent| {
            removePointer(*Process, &parent.children, self);
            removePointer(*Event, &parent.child_events, &self.event);
        }
        for (self.children.items) |child| child.parent = null;
        removePointer(*Process, &processes, self);
        if (self.addr_space != vmm.kaddr_space) self.addr_space.deinit();
        self.threads.deinit(root.allocator);
        self.children.deinit(root.allocator);
        self.child_events.deinit(root.allocator);
        self.fds.deinit(root.allocator);
        // Unlock the embedded event before releasing its backing allocation.
        self.event.lock.unlock();
        event_locked = false;
        root.allocator.destroy(self);
        return;
    }
};

pub const Thread = struct {
    tid: usize,
    self_test_cpu: if (self_test) ?usize else void = if (self_test) null else {},
    self_test_completion: if (self_test) ?*TestCompletion else void = if (self_test) null else {},
    lock: SpinLock = .{},
    process: *Process,
    ctx: arch.Context,

    tickets: usize,

    enqueued: bool,
    started: bool = false,
    run_prev: ?*Thread = null,
    run_next: ?*Thread = null,
    // enqueued_by_signal: bool, // TODO: for events
    reschedule_pending: bool = false,
    dying: bool = false,
    exit_status: i32 = 0,
    // gs_base
    fs_base: u64,
    cr3: u64,
    fpu_storage: u64,
    stacks: std.ArrayListUnmanaged(u64) = .empty,
    pf_stack: u64,
    kernel_stack: u64,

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
        if (process.exited.load(.acquire)) return error.ProcessExited;
        if (tickets == 0) return error.InvalidTickets;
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
            .fpu_storage = undefined, // defined after
            .pf_stack = undefined,
            .kernel_stack = undefined,
            .which_event = undefined,
        };

        errdefer {
            for (thread.stacks.items) |stack| pmm.free(stack, stack_pages);
            thread.stacks.deinit(root.allocator);
        }

        const fpu_storage = try root.allocator.alignedAlloc(u8, .fromByteUnits(arch.cpu.fpu_storage_alignment), arch.cpu.fpu_storage_size);
        errdefer root.allocator.free(fpu_storage);
        @memset(fpu_storage, 0);
        // The legacy FXSAVE region also supplies defaults when XSAVE is unavailable.
        std.mem.writeInt(u16, fpu_storage[0..2], 0x037f, .little);
        std.mem.writeInt(u32, fpu_storage[24..28], 0x1f80, .little);
        thread.fpu_storage = @intFromPtr(fpu_storage.ptr);

        thread.ctx.cs = gdt.kernel_code;
        thread.ctx.ds = gdt.kernel_data;
        thread.ctx.es = gdt.kernel_data;
        thread.ctx.ss = gdt.kernel_data;
        thread.ctx.rflags = @bitCast(arch.RFlags{ .IF = 1 });
        thread.ctx.rip = @intFromPtr(&kernelEntry);
        thread.ctx.rdi = @intFromPtr(func);
        thread.ctx.rsi = @intFromPtr(arg);
        thread.kernel_stack = try thread.allocateStack();
        thread.pf_stack = try thread.allocateStack();
        // IRET enters a function as if CALL had pushed an eight-byte return address.
        thread.ctx.rsp = thread.kernel_stack - @sizeOf(u64);
        @as(*u64, @ptrFromInt(thread.ctx.rsp)).* = 0;

        try process.threads.append(root.allocator, thread);

        return thread;
    }

    // TODO: idk if this should be in kernel or userspace
    pub fn initUser(
        process: *Process,
        func: *const anyopaque,
        args: ?*anyopaque,
        stack_ptr: ?*anyopaque,
        argv: [][*:0]u8,
        environ: [][*:0]u8,
        tickets: usize,
    ) !*Thread {
        const thread = try root.allocator.create(Thread);
        errdefer thread.deinit();
        @memset(std.mem.asBytes(thread), 0);

        thread.process = process;
        thread.tickets = tickets;
        thread.lock = .{};
        thread.enqueued = false;
        thread.reschedule_pending = false;
        thread.dying = false;
        thread.stacks = .empty;

        // TODO: ugly + save in threads.stacks so it's easily freed on deinit?
        var stack: u64 = undefined;
        var stack_vma: u64 = undefined;
        if (stack_ptr) |sp| {
            stack = @intFromPtr(sp);
            stack_vma = @intFromPtr(sp);
        } else {
            const stack_phys = pmm.alloc(stack_pages, true) orelse return error.OutOfMemory;
            errdefer pmm.free(stack_phys, stack_pages);

            stack = stack_phys + stack_size + vmm.hhdm_offset;
            stack_vma = process.thread_stack_top;
            try process.addr_space.mmapRange(
                process.thread_stack_top - stack_size,
                stack_phys,
                stack_size,
                ubik.PROT.READ | ubik.PROT.WRITE,
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            );
            process.thread_stack_top -= stack_size - pmm.page_size;
        }

        thread.kernel_stack = blk: {
            const stack_phys = pmm.alloc(stack_pages, true) orelse return error.OutOfMemory;
            errdefer pmm.free(stack_phys, stack_pages);
            try thread.stacks.append(root.allocator, stack_phys);
            break :blk stack_phys + stack_size + vmm.hhdm_offset;
        };

        thread.pf_stack = blk: {
            const stack_phys = pmm.alloc(stack_pages, true) orelse return error.OutOfMemory;
            errdefer pmm.free(stack_phys, stack_pages);
            try thread.stacks.append(root.allocator, stack_phys);
            break :blk stack_phys + stack_size + vmm.hhdm_offset;
        };

        thread.ctx.cs = gdt.user_code;
        thread.ctx.ds = gdt.user_data;
        thread.ctx.es = gdt.user_data;
        thread.ctx.ss = gdt.user_data;
        thread.ctx.rflags = @bitCast(arch.RFlags{ .IF = 1 });
        thread.ctx.rip = @intFromPtr(func);
        thread.ctx.rdi = @intFromPtr(args);
        thread.ctx.rsp = stack_vma;
        thread.cr3 = process.addr_space.cr3();

        // const fpu_storage_phys = pmm.alloc(arch.cpu.fpu_storage_pages, true) orelse return error.OutOfMemory;
        // thread.fpu_storage = fpu_storage_phys + vmm.hhdm_offset;

        // TODO: set up FPU control word and MXCSR based on SysV ABI
        arch.cpu.fpuRestore(thread.fpu_storage);
        const default_fcw: u16 = 0b1100111111;
        asm volatile (
            \\fldcw %[fcw]
            :
            : [fcw] "m" (default_fcw),
            : .{ .memory = true });
        const default_mxcsr: u32 = 0b1111110000000;
        asm volatile (
            \\ldmxcsr %[mxcsr]
            :
            : [mxcsr] "m" (default_mxcsr),
            : .{ .memory = true });
        arch.cpu.fpuSave(thread.fpu_storage);

        thread.tid = process.threads.items.len; // TODO?

        if (process.threads.items.len == 0) {
            const stack_top = stack;
            _ = stack_top;

            for (environ) |entry| {
                const len = std.mem.len(entry);
                stack = stack - len - 1;
                @memcpy(@as(u8, @ptrFromInt(stack)), entry[0..len]);
            }

            for (argv) |arg| {
                const len = std.mem.len(arg);
                stack = stack - len - 1;
                @memcpy(@as(u8, @ptrFromInt(stack)), arg[0..len]);
            }

            // TODO
            stack = std.mem.alignBackward(stack, 16);
            if ((argv.len + environ.len + 1) & 1 != 0) {
                stack -= @sizeOf(u64);
            }

            // TODO: elf
            // TODO: stuff
        }

        try process.threads.append(root.allocator, thread);

        @compileError("not finished yet");
        // return thread;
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
        for (self.stacks.items) |stack| {
            pmm.free(stack, stack_pages);
        }
        self.stacks.deinit(root.allocator);
        const fpu_storage: [*]align(arch.cpu.fpu_storage_alignment) u8 = @ptrFromInt(self.fpu_storage);
        root.allocator.free(fpu_storage[0..arch.cpu.fpu_storage_size]);
        root.allocator.destroy(self);
        if (process.threads.items.len == 0 and process != kernel_process) {
            process.exit_status = status;
            process.exited.store(true, .release);
            process.event.trigger(false);
        }
    }
};

var next_tid: std.atomic.Value(usize) = .init(0);
// Lifecycle lists are not protected by sched_lock. Never acquire this lock
// while holding sched_lock; waiters must service synchronous VMM shootdowns.
var lifecycle_lock: SpinLock = .{};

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
        cpu.tss.ist2 = cpu.tss.rsp0;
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

            // TODO: SYSENTER: syscall
            // if (sysenter) {
            //     arch.wrmsr(0x175, @intFromPtr(next_thread.kernel_stack));
            // } else {
            //     cpu.tss.ist3 = @intFromPtr(next_thread.kernel_stack);
            // }

            cpu.tss.ist2 = next_thread.pf_stack;

            vmm.switchPageTable(next_thread.cr3);

            arch.cpu.fpuRestore(next_thread.fpu_storage);
        }

        apic.eoi();
        apic.timerOneShot(quantum, sched_vector);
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

fn contextSwitch(ctx: *arch.Context) noreturn {
    std.debug.assert(ctx.cs == gdt.kernel_code);
    // TODO: switch page table?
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

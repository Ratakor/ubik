//! Real scheduler/VMM/stack-builder rollback tests with a minimal CPU model
//! and fake physical allocation. Guest tests cover real context layout/execution.
const std = @import("std");
const ubik = @import("ubik");

const UserStack = @import("../../user_stack.zig");
const ElfAux = @import("../../elf.zig").AuxVal;
pub const sched = @import("../../sched.zig");
pub const vmm = @import("../../mm/vmm.zig");
pub const SpinLock = @import("lock").SpinLock;
pub const time = struct {
    pub const realtime: ubik.timespec = .{};
};

var failing: std.testing.FailingAllocator = undefined;
// The allocator's context points at stable storage even when its counters reset.
pub const allocator = failing.allocator();

pub const arch = struct {
    pub const Context = struct {
        cs: u64,
        ds: u64,
        es: u64,
        ss: u64,
        rip: u64,
        rdi: u64,
        rsi: u64,
        rsp: u64,
        rflags: u64,
    };
    pub const RFlags = packed struct(u64) { reserved: u9 = 2, IF: u1 = 0, rest: u54 = 0 };
    pub const gdt = struct {
        pub const kernel_code = 0x08;
        pub const kernel_data = 0x10;
        pub const user_code = 0x18;
        pub const user_data = 0x20;
    };
    pub const idt = struct {};
    pub const cpu = struct {
        pub const fpu_storage_size = 512;
        pub const fpu_storage_alignment = 64;
    };
    pub const apic = struct {
        pub const lapic_base = 0;
        pub fn sendIPI(_: u32, _: struct {
            vector: u8,
            destination_shorthand: enum { self, all_including_self } = .self,
        }) void {}
        pub fn timerStop() void {}
    };
    var interrupts = true;
    var cr3: u64 = 0;
    pub fn toggleInterrupts(enabled: bool) bool {
        const old = interrupts;
        interrupts = enabled;
        return old;
    }
    pub fn disableInterrupts() void {
        interrupts = false;
    }
    pub fn interruptState() bool {
        return interrupts;
    }
    pub fn readRegister(comptime name: []const u8) u64 {
        std.debug.assert(std.mem.eql(u8, name, "cr3"));
        return cr3;
    }
    pub fn writeRegister(comptime name: []const u8, value: u64) void {
        std.debug.assert(std.mem.eql(u8, name, "cr3"));
        cr3 = value;
    }
    pub fn invlpg(_: u64) void {}
};

pub const smp = struct {
    pub var initialized = false;
    const Cpu = struct {
        current_thread: ?*sched.Thread = null,
        tlb_shootdown_cr3: u64 = 0,
        lapic_id: u32 = 0,
    };
    var storage: [1]Cpu = .{.{}};
    pub var cpus: []Cpu = &storage;
    pub fn thisCpu() *Cpu {
        return &cpus[0];
    }
};

pub const pmm = struct {
    pub const page_size = 4096;
    const count = 48 * 1024 * 1024 / page_size;
    var storage: [count][page_size]u8 align(page_size) = undefined;
    var used: [count]bool = @splat(false);
    var live: usize = 0;
    // Budget counts allocation calls, not pages: stacks are contiguous runs.
    var budget: ?usize = null;
    var calls: usize = 0;
    var failed_pages: ?usize = null;

    pub fn alloc(pages: usize, comptime zero: bool) ?u64 {
        calls += 1;
        if (budget) |remaining| {
            if (remaining == 0) {
                failed_pages = pages;
                return null;
            }
            budget = remaining - 1;
        }
        std.debug.assert(pages != 0);
        var run: usize = 0;
        for (used, 0..) |busy, i| {
            run = if (busy) 0 else run + 1;
            if (run != pages) continue;
            const first = i + 1 - pages;
            @memset(used[first .. i + 1], true);
            live += pages;
            const address = @intFromPtr(&storage[first]);
            if (zero) @memset(@as([*]u8, @ptrFromInt(address))[0 .. pages * page_size], 0);
            return address;
        }
        @panic("host physical storage exhausted (not an injected failure)");
    }
    pub fn free(address: u64, pages: usize) void {
        const start = @intFromPtr(&storage);
        std.debug.assert(address >= start and address % page_size == 0);
        const first = (address - start) / page_size;
        for (used[first .. first + pages]) |*busy| {
            std.debug.assert(busy.*);
            busy.* = false;
        }
        live -= pages;
    }
};

const entry = 0x400000;
const aux: ElfAux = .{ .entry = entry, .phdr = entry + 64, .phent = 56, .phnum = 1 };
const argv = [_][]const u8{ "/bin/init", "argument" };
const environ = [_][]const u8{"PATH=/bin"};
const flags: ubik.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
var kernel: vmm.AddressSpace = undefined;
var dummy_process: sched.Process = undefined;

fn kernelEntry(_: ?*anyopaque) callconv(.c) void {}

fn heapLive() usize {
    return failing.allocated_bytes - failing.freed_bytes;
}

fn retained(process: *sched.Process) usize {
    return process.threads.capacity * @sizeOf(*sched.Thread) +
        process.addr_space.mmap_ranges.capacity * @sizeOf(@TypeOf(process.addr_space.mmap_ranges.items[0]));
}

fn expectUnlocked(lock: *SpinLock, enabled: bool) !void {
    try std.testing.expectEqual(enabled, arch.interrupts);
    try std.testing.expect(lock.tryLock());
    lock.unlock();
    try std.testing.expectEqual(enabled, arch.interrupts);
}

const Case = struct {
    process: *sched.Process,
    enabled: bool,
    user: bool,
    pages: usize,
    heap_without_capacity: usize,
    stack_top: usize,
    code_physical: u64 = 0,
    code_pte: u64 = 0,

    fn init(user: bool, enabled: bool) !Case {
        try std.testing.expectEqual(@as(usize, 0), pmm.live);
        try std.testing.expectEqual(@as(usize, 0), sched.processes.capacity);
        failing = .init(std.testing.allocator, .{});
        pmm.budget = null;
        pmm.failed_pages = null;
        arch.interrupts = enabled;
        arch.cr3 = 0;
        smp.initialized = false;
        smp.storage = .{.{}};
        smp.cpus = &smp.storage;
        vmm.hhdm_offset = 0;
        kernel = .{ .pml4 = @ptrFromInt(pmm.alloc(1, true).?) };
        vmm.kaddr_space = &kernel;
        // Identity comparisons only; this dummy must never be dereferenced.
        sched.kernel_process = &dummy_process;
        const process = try sched.Process.init(null, null);
        var result: Case = .{
            .process = process,
            .enabled = enabled,
            .user = user,
            .pages = undefined,
            .heap_without_capacity = undefined,
            .stack_top = process.thread_stack_top,
        };
        if (user) {
            const physical = pmm.alloc(1, true).?;
            errdefer pmm.free(physical, 1);
            try process.addr_space.mmapRange(entry, physical, pmm.page_size, ubik.PROT.READ | ubik.PROT.EXEC, flags);
            @as(*u8, @ptrFromInt(physical)).* = 0xa5;
            result.code_physical = physical;
            result.code_pte = @bitCast((try process.addr_space.virt2pte(entry, false)).*);
        }
        result.pages = pmm.live;
        result.heap_without_capacity = heapLive() - retained(process);
        pmm.calls = 0;
        return result;
    }

    fn construct(self: Case, tickets: usize) !*sched.Thread {
        return if (self.user)
            sched.Thread.initUser(self.process, aux, &argv, &environ, tickets)
        else
            sched.Thread.initKernelForProcess(self.process, kernelEntry, null, tickets);
    }

    fn checkCode(self: Case) !void {
        if (!self.user) return;
        try std.testing.expectEqual(self.code_physical, try self.process.addr_space.virt2phys(entry));
        try std.testing.expectEqual(self.code_pte, @as(u64, @bitCast((try self.process.addr_space.virt2pte(entry, false)).*)));
        try std.testing.expectEqual(@as(u8, 0xa5), @as(*u8, @ptrFromInt(self.code_physical)).*);
        try std.testing.expectEqual(@as(u64, entry), self.process.addr_space.mmap_ranges.items[0].base);
    }

    fn checkRollback(self: Case) !void {
        try std.testing.expectEqual(self.pages, pmm.live);
        // ensureUnusedCapacity may retain empty publication/range arrays.
        try std.testing.expectEqual(self.heap_without_capacity + retained(self.process), heapLive());
        try std.testing.expectEqual(@as(usize, 0), self.process.threads.items.len);
        try std.testing.expectEqual(@as(usize, @intFromBool(self.user)), self.process.addr_space.mmap_ranges.items.len);
        try std.testing.expectEqual(self.stack_top, self.process.thread_stack_top);
        try std.testing.expect(!self.process.exited.load(.acquire));
        try self.checkCode();
        const stack_base = self.stack_top - UserStack.size;
        if (self.process.addr_space.virt2pte(stack_base, false)) |pte| {
            try std.testing.expect(!pte.present);
        } else |err| {
            try std.testing.expectEqual(error.NotMapped, err);
        }
        try expectUnlocked(&self.process.addr_space.lock, self.enabled);
        try expectUnlocked(&self.process.event.lock, self.enabled);
        try expectUnlocked(&self.process.fds_lock, self.enabled);
        try std.testing.expectEqual(@as(u64, 0), arch.cr3);
        // Lifecycle/scheduler/range locks are private: subsequent real operations
        // (including this last probe) exercise their release without test hooks.
    }

    fn probeReservation(self: Case) !void {
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        pmm.budget = null;
        const probe = try sched.Thread.initKernelForProcess(self.process, kernelEntry, null, std.math.maxInt(usize));
        try std.testing.expectEqual(@as(usize, 1), self.process.threads.items.len);
        try expectUnlocked(&probe.lock, self.enabled);
        try probe.deinit();
        try std.testing.expect(self.process.exited.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), self.process.threads.items.len);
        try std.testing.expectEqual(self.pages, pmm.live);
        try std.testing.expectEqual(self.heap_without_capacity + retained(self.process), heapLive());
        try self.checkCode();
        try expectUnlocked(&self.process.event.lock, self.enabled);
    }

    fn checkSuccess(self: Case, thread: *sched.Thread) !void {
        try std.testing.expectEqual(@as(usize, 1), self.process.threads.items.len);
        try std.testing.expectEqual(thread, self.process.threads.items[0]);
        try std.testing.expect(!thread.enqueued and !thread.started);
        try std.testing.expectEqual(@as(usize, 2), thread.stacks.items.len);
        try expectUnlocked(&thread.lock, self.enabled);
        try self.checkCode();
        if (self.user) {
            try std.testing.expectEqual(self.stack_top - UserStack.size - pmm.page_size, self.process.thread_stack_top);
            try std.testing.expectEqual(self.stack_top - UserStack.size, thread.user_stack_base);
            try std.testing.expectEqual(UserStack.size, thread.user_stack_length);
            try std.testing.expectEqual(@as(u64, entry), thread.ctx.rip);
            try std.testing.expectEqual(@as(u64, 0), thread.ctx.rsp % 16);
            const physical = try self.process.addr_space.virt2phys(thread.ctx.rsp);
            const words: [*]const u64 = @ptrFromInt(physical + thread.ctx.rsp % pmm.page_size);
            try std.testing.expectEqual(@as(u64, argv.len), words[0]);
            const arg_physical = try self.process.addr_space.virt2phys(words[1]);
            const string: [*]const u8 = @ptrFromInt(arg_physical + words[1] % pmm.page_size);
            try std.testing.expectEqualStrings(argv[0], string[0..argv[0].len]);
            try std.testing.expectEqual(@as(usize, 2), self.process.addr_space.mmap_ranges.items.len);
        }
        try thread.deinit();
        try std.testing.expectEqual(self.pages, pmm.live);
        try std.testing.expectEqual(self.heap_without_capacity + retained(self.process), heapLive());
        try std.testing.expectEqual(@as(usize, 0), self.process.threads.items.len);
        try std.testing.expectEqual(@as(usize, @intFromBool(self.user)), self.process.addr_space.mmap_ranges.items.len);
        try std.testing.expect(self.process.exited.load(.acquire));
        try self.checkCode();
        try expectUnlocked(&self.process.addr_space.lock, self.enabled);
        try expectUnlocked(&self.process.event.lock, self.enabled);
    }

    fn finish(self: Case) void {
        pmm.budget = null;
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        self.process.deinit() catch @panic("process cleanup failed");
        sched.processes.deinit(allocator);
        sched.processes = .empty;
        pmm.free(@intFromPtr(kernel.pml4), 1);
        std.testing.expectEqual(@as(usize, 0), pmm.live) catch @panic("PMM leak");
        std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes) catch @panic("heap leak");
        std.testing.expectEqual(self.enabled, arch.interrupts) catch @panic("IRQ state leaked");
    }
};

test "kernel construction sweeps every heap allocation through registration" {
    for ([_]bool{ true, false }) |enabled| {
        var budget: usize = 0;
        while (budget < 32) : (budget += 1) {
            const case = try Case.init(false, enabled);
            defer case.finish();
            failing.fail_index = failing.alloc_index + budget;
            failing.resize_fail_index = 0;
            if (case.construct(1)) |thread| {
                try std.testing.expect(!failing.has_induced_failure);
                // Thread, aligned FPU, stack records, process.threads.
                try std.testing.expectEqual(@as(usize, 4), budget);
                try case.checkSuccess(thread);
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expect(failing.has_induced_failure);
                try case.checkRollback();
                try case.probeReservation();
            }
        } else return error.NoSuccessfulConstruction;
    }
}

test "user construction sweeps heap failures including VMM mapping metadata" {
    for ([_]bool{ true, false }) |enabled| {
        var budget: usize = 0;
        while (budget < 32) : (budget += 1) {
            const case = try Case.init(true, enabled);
            defer case.finish();
            failing.fail_index = failing.alloc_index + budget;
            failing.resize_fail_index = 0;
            if (case.construct(1)) |thread| {
                try std.testing.expect(!failing.has_induced_failure);
                try std.testing.expect(budget > 4);
                try case.checkSuccess(thread);
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expect(failing.has_induced_failure);
                try case.checkRollback();
                try case.probeReservation();
            }
        } else return error.NoSuccessfulConstruction;
    }
}

test "PMM stack zero and one failures unwind actual kernel construction" {
    for ([_]bool{ true, false }) |enabled| {
        for (0..2) |budget| {
            const case = try Case.init(false, enabled);
            defer case.finish();
            pmm.budget = budget;
            try std.testing.expectError(error.OutOfMemory, case.construct(1));
            try std.testing.expectEqual(@as(?usize, sched.Thread.stack_pages), pmm.failed_pages);
            try std.testing.expectEqual(budget + 1, pmm.calls);
            try case.checkRollback();
            try case.probeReservation();
        }
    }
}

test "user PMM budgets cover both kernel stacks user backing and every VMM table" {
    for ([_]bool{ true, false }) |enabled| {
        var budget: usize = 0;
        while (budget < 32) : (budget += 1) {
            const case = try Case.init(true, enabled);
            defer case.finish();
            pmm.budget = budget;
            if (case.construct(1)) |thread| {
                try std.testing.expectEqual(@as(?usize, null), pmm.failed_pages);
                try std.testing.expectEqual(budget, pmm.calls);
                // Two kernel stacks, user backing, shadow PML4, and three
                // destination plus three shadow translation tables.
                try std.testing.expectEqual(@as(usize, 10), budget);
                pmm.budget = null;
                try case.checkSuccess(thread);
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                const expected = if (budget < 2) sched.Thread.stack_pages else if (budget == 2) UserStack.size / pmm.page_size else 1;
                try std.testing.expectEqual(@as(?usize, expected), pmm.failed_pages);
                try std.testing.expectEqual(budget + 1, pmm.calls);
                try case.checkRollback();
                try case.probeReservation();
            }
        } else return error.NoSuccessfulConstruction;
    }
}

test "invalid argv after physical stack allocation rolls back unpublished thread" {
    for ([_]bool{ true, false }) |enabled| {
        const case = try Case.init(true, enabled);
        defer case.finish();
        try std.testing.expectError(error.EmbeddedNul, sched.Thread.initUser(case.process, aux, &.{ "valid", "bad\x00arg" }, &environ, 1));
        // Both 8 MiB stacks and user backing were allocated before build failed.
        try std.testing.expectEqual(@as(usize, 3), pmm.calls);
        try std.testing.expect(case.process.threads.capacity != 0);
        try case.checkRollback();
        try case.probeReservation();
    }
}

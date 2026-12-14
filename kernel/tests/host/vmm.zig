//! Host-only harness; no kernel initialization or privileged instructions.
//! Run from the repository root with Zig 0.17.0: zig build test
//! The runner re-exports this module so kernel @import("root") sees the mocks.
const std = @import("std");
const ubik = @import("ubik");
pub const vmm = @import("../../mm/vmm.zig");
pub const SpinLock = @import("lock").SpinLock;
pub const allocator = std.testing.allocator;
const page = pmm.page_size;
const PROT = ubik.PROT;
const base = 0x400000;
const rw = PROT.READ | PROT.WRITE;
const private: ubik.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
const shared: ubik.MAP = .{ .TYPE = .SHARED, .ANONYMOUS = true };

pub const arch = struct {
    var interrupts = true;
    var cr3: u64 = 0;
    var invalidations: usize = 0;
    pub const Context = struct {};
    pub const idt = struct {};
    pub const apic = struct {
        pub const lapic_base = 0;
        pub fn sendIPI(_: u32, _: struct { vector: u8 }) void {
            @panic("host test must not send IPIs");
        }
    };
    pub fn toggleInterrupts(enabled: bool) bool {
        const old = interrupts;
        interrupts = enabled;
        return old;
    }
    pub fn readRegister(comptime name: []const u8) u64 {
        std.debug.assert(std.mem.eql(u8, name, "cr3"));
        return cr3;
    }
    pub fn writeRegister(comptime name: []const u8, value: u64) void {
        std.debug.assert(std.mem.eql(u8, name, "cr3"));
        cr3 = value;
    }
    pub fn invlpg(_: u64) void {
        invalidations += 1;
    }
};

pub const smp = struct {
    pub var initialized = false;
    const Cpu = struct { tlb_shootdown_cr3: u64 = 0, lapic_id: u32 = 0 };
    var cpu_storage: [1]Cpu = .{.{}};
    pub var cpus: []Cpu = &cpu_storage;
    pub fn thisCpu() *Cpu {
        return &cpus[0];
    }
};

pub const sched = struct {
    const Process = struct { addr_space: *vmm.AddressSpace };
    const Thread = struct { process: *Process };
    var process: Process = undefined;
    var thread: Thread = .{ .process = &process };
    pub fn currentThread() *Thread {
        return &thread;
    }
};

pub const pmm = struct {
    pub const page_size = 4096;
    // Static aligned storage keeps physical addresses dereferenceable at HHDM 0.
    var storage: [256][page]u8 align(page) = undefined;
    var used: [256]bool = @splat(false);
    var live: usize = 0;
    var budget: ?usize = null;
    var required_invalidations: ?usize = null;

    pub fn alloc(pages: usize, comptime zero: bool) ?u64 {
        if (budget) |remaining| {
            if (remaining == 0) return null;
            budget = remaining - 1;
        }
        var run: usize = 0;
        for (used, 0..) |busy, i| {
            run = if (busy) 0 else run + 1;
            if (run != pages) continue;
            const start = i + 1 - pages;
            @memset(used[start .. i + 1], true);
            live += pages;
            const address = @intFromPtr(&storage[start]);
            if (zero) @memset(@as([*]u8, @ptrFromInt(address))[0 .. pages * page], 0);
            return address;
        }
        return null;
    }
    pub fn free(address: u64, pages: usize) void {
        if (required_invalidations) |minimum| std.debug.assert(arch.invalidations >= minimum);
        const start = (address - @intFromPtr(&storage)) / page;
        std.debug.assert(address % page == 0);
        for (used[start .. start + pages]) |*busy| {
            std.debug.assert(busy.*);
            busy.* = false;
        }
        live -= pages;
    }
    fn owns(address: u64) bool {
        return used[(address - @intFromPtr(&storage)) / page];
    }
};

var kernel: vmm.AddressSpace = undefined;
fn setup() void {
    std.debug.assert(pmm.live == 0);

    pmm.budget = null;
    pmm.required_invalidations = null;
    arch.interrupts = true;
    arch.cr3 = 0;
    arch.invalidations = 0;
    smp.initialized = false;
    smp.cpu_storage = .{.{}};
    smp.cpus = &smp.cpu_storage;
    vmm.hhdm_offset = 0;
    kernel = .{ .pml4 = @ptrFromInt(pmm.alloc(1, true).?) };
    vmm.kaddr_space = &kernel;
}
fn teardown() void {
    pmm.budget = null;
    pmm.free(@intFromPtr(kernel.pml4), 1);
    std.testing.expectEqual(@as(usize, 0), pmm.live) catch @panic("physical page leak");
    std.testing.expect(arch.interrupts) catch @panic("IRQ state leaked");
}
fn mapping(space: *vmm.AddressSpace, address: u64, count: usize, prot: i32, flags: ubik.MAP) !u64 {
    const physical = pmm.alloc(count, true) orelse return error.OutOfMemory;
    errdefer pmm.free(physical, count);
    try space.mmapRange(address, physical, count * page, prot, flags);
    return physical;
}
fn fault(space: *vmm.AddressSpace, address: u64, reason: u32) !void {
    sched.process = .{ .addr_space = space };
    try vmm.handlePageFault(address, @bitCast(reason));
}
fn bytes(physical: u64) *[page]u8 {
    return @ptrFromInt(physical);
}
fn unlocked(space: *vmm.AddressSpace) !void {
    try std.testing.expect(space.lock.tryLock());
    space.lock.unlock();
    try std.testing.expect(arch.interrupts);
}

test "page allocator honors alignment and reclaims trimmed and resized pages" {
    setup();
    defer teardown();
    const baseline = pmm.live;
    const page_allocator: std.mem.Allocator = .{
        .ptr = undefined,
        .vtable = &@import("../../mm/PageAllocator.zig").vtable,
    };
    inline for (.{ 1, page, 4 * page }) |alignment| {
        const memory = try page_allocator.alignedAlloc(u8, .fromByteUnits(alignment), 2 * page + 17);
        try std.testing.expectEqual(@as(usize, 0), @intFromPtr(memory.ptr) % alignment);
        try std.testing.expectEqual(baseline + 3, pmm.live);
        @memset(memory, 0xa5);
        try std.testing.expect(page_allocator.resize(memory, 3 * page));
        const expanded: []align(alignment) u8 = memory.ptr[0 .. 3 * page];
        try std.testing.expect(!page_allocator.resize(expanded, 4 * page));
        try std.testing.expect(page_allocator.remap(expanded, 4 * page) == null);
        try std.testing.expectEqual(@as(u8, 0xa5), memory[page]);
        const shrunk = page_allocator.remap(expanded, page + 1).?;
        try std.testing.expectEqual(memory.ptr, shrunk.ptr);
        try std.testing.expectEqual(baseline + 2, pmm.live);
        try std.testing.expect(page_allocator.resize(shrunk, 1));
        const final: []align(alignment) u8 = shrunk.ptr[0..1];
        page_allocator.free(final);
        try std.testing.expectEqual(baseline, pmm.live);
    }
    pmm.budget = 0;
    try std.testing.expectError(error.OutOfMemory, page_allocator.alloc(u8, 1));
    pmm.budget = null;
    try std.testing.expectError(error.OutOfMemory, page_allocator.alloc(u8, std.math.maxInt(usize)));
    try std.testing.expectEqual(baseline, pmm.live);
}

test "heap allocator restores IRQs and reclaims small and large backing allocations" {
    for ([_]bool{ true, false }) |enabled| {
        setup();
        defer teardown();
        defer arch.interrupts = true;
        const baseline = pmm.live;
        defer std.testing.expectEqual(baseline, pmm.live) catch @panic("heap backing page leak");
        var heap: @import("../../mm/HeapAllocator.zig") = .{};
        defer {
            std.testing.expectEqual(.ok, heap.deinit()) catch @panic("heap allocator leak");
            std.testing.expectEqual(enabled, arch.interrupts) catch @panic("heap deinit changed IRQ state");
            std.testing.expect(heap.lock.tryLock()) catch @panic("heap deinit leaked lock");
            heap.lock.unlock();
            std.testing.expectEqual(enabled, arch.interrupts) catch @panic("heap lock changed IRQ state");
        }
        const heap_allocator = heap.allocator();
        arch.interrupts = enabled;
        {
            var small = try heap_allocator.alignedAlloc(u8, .fromByteUnits(64), 33);
            defer heap_allocator.free(small);
            try std.testing.expectEqual(enabled, arch.interrupts);
            try std.testing.expectEqual(@as(usize, 0), @intFromPtr(small.ptr) % 64);
            try std.testing.expect(pmm.live > baseline);
            @memset(small, 0xa5);
            const small_ptr = small.ptr;
            try std.testing.expect(heap_allocator.resize(small, 48));
            small = small.ptr[0..48];
            try std.testing.expectEqual(enabled, arch.interrupts);
            small = heap_allocator.remap(small, 40) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(enabled, arch.interrupts);
            try std.testing.expectEqual(small_ptr, small.ptr);
            try std.testing.expect(std.mem.allEqual(u8, small[0..33], 0xa5));

            var large = try heap_allocator.alignedAlloc(u8, .fromByteUnits(4 * page), 3 * page + 17);
            defer heap_allocator.free(large);
            try std.testing.expectEqual(enabled, arch.interrupts);
            try std.testing.expectEqual(@as(usize, 0), @intFromPtr(large.ptr) % (4 * page));
            @memset(large, 0x5a);
            const large_ptr = large.ptr;
            try std.testing.expect(heap_allocator.resize(large, 4 * page));
            large = large.ptr[0 .. 4 * page];
            try std.testing.expectEqual(enabled, arch.interrupts);
            const before_shrink = pmm.live;
            large = heap_allocator.remap(large, 2 * page + 7) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(enabled, arch.interrupts);
            try std.testing.expectEqual(large_ptr, large.ptr);
            try std.testing.expectEqual(before_shrink - 1, pmm.live);
            try std.testing.expect(std.mem.allEqual(u8, large, 0x5a));
            try std.testing.expect(!heap_allocator.resize(large, 8 * page));
            try std.testing.expectEqual(enabled, arch.interrupts);
            try std.testing.expect(heap_allocator.remap(large, 8 * page) == null);
            try std.testing.expectEqual(enabled, arch.interrupts);
            try std.testing.expect(std.mem.allEqual(u8, large, 0x5a));

            pmm.budget = 0;
            defer pmm.budget = null;
            try std.testing.expectError(error.OutOfMemory, heap_allocator.alloc(u8, 8 * page));
            try std.testing.expectEqual(enabled, arch.interrupts);
        }
        try std.testing.expectEqual(enabled, arch.interrupts);
        try std.testing.expect(heap.lock.tryLock());
        heap.lock.unlock();
        try std.testing.expectEqual(enabled, arch.interrupts);
    }
}

test "heap allocator first allocation OOM preserves IRQs and releases its lock" {
    for ([_]bool{ true, false }) |enabled| {
        setup();
        defer teardown();
        defer arch.interrupts = true;
        const baseline = pmm.live;
        var heap: @import("../../mm/HeapAllocator.zig") = .{};
        defer {
            std.testing.expectEqual(.ok, heap.deinit()) catch @panic("heap allocator leak");
            std.testing.expectEqual(baseline, pmm.live) catch @panic("heap backing page leak");
            std.testing.expectEqual(enabled, arch.interrupts) catch @panic("heap deinit changed IRQ state");
        }
        arch.interrupts = enabled;
        pmm.budget = 0;
        inline for (.{ 33, 8 * page }) |size| {
            try std.testing.expectError(error.OutOfMemory, heap.allocator().alloc(u8, size));
            try std.testing.expectEqual(baseline, pmm.live);
            try std.testing.expectEqual(enabled, arch.interrupts);
            try std.testing.expect(heap.lock.tryLock());
            heap.lock.unlock();
            try std.testing.expectEqual(enabled, arch.interrupts);
        }
    }
}

test "sparse page tables deinit and fork skip absent branches and leaves" {
    setup();
    defer teardown();
    const parent = try vmm.AddressSpace.init();
    defer parent.deinit();
    const addresses = [_]u64{ base, base + (1 << 21), base + (1 << 30), base + (1 << 39) };
    for (addresses) |address| {
        const physical = try mapping(parent, address, 3, rw, private);
        const local = parent.mmap_ranges.items[parent.mmap_ranges.items.len - 1];
        try parent.unmapPage(address + page, true);
        try local.global.shadow_addr_space.unmapPage(address + page, true);
        pmm.free(physical + page, 1);
        try parent.unmapPage(address + 2 * page, true);
    }
    const child = try parent.fork();
    defer child.deinit();
    for (addresses) |address| {
        const original = try parent.virt2phys(address);
        const copy = try child.virt2phys(address);
        try std.testing.expect(original != copy);
        try std.testing.expectEqualSlices(u8, bytes(original), bytes(copy));
        try std.testing.expectError(error.NotMapped, child.virt2phys(address + page));
        try fault(child, address + page + 17, 0);
        try std.testing.expectEqual(@as(u8, 0), bytes(try child.virt2phys(address + page))[17]);
        // Private ownership resides in the shadow even for a missing local PTE.
        try std.testing.expect(pmm.owns(try child.virt2phys(address + 2 * page)));
    }
}

test "fork allocation failures preserve source ownership and reclaim child storage" {
    for ([_]ubik.MAP{ private, shared }) |flags| {
        for ([_]i32{ rw, PROT.NONE }) |prot| {
            for (0..20) |budget| {
                setup();
                defer teardown();
                const parent = try vmm.AddressSpace.init();
                defer parent.deinit();
                const address = (1 << 21) - page;
                const physical = try mapping(parent, address, 2, prot, flags);
                bytes(physical)[17] = 0xa5;
                bytes(physical + page)[23] = 0x5a;
                const baseline = pmm.live;
                pmm.budget = budget;
                const result = parent.fork();
                pmm.budget = null;
                if (result) |child| {
                    const shadow = child.mmap_ranges.items[0].global.shadow_addr_space;
                    const copy = try shadow.virt2phys(address);
                    try std.testing.expectEqual(flags.TYPE == .SHARED, copy == physical);
                    try std.testing.expectEqual(@as(u8, 0xa5), bytes(copy)[17]);
                    if (prot == PROT.NONE) {
                        try std.testing.expectError(error.NotMapped, child.virt2phys(address));
                    } else {
                        try std.testing.expectEqual(copy, try child.virt2phys(address));
                    }
                    child.deinit();
                } else |err| {
                    try std.testing.expectEqual(error.OutOfMemory, err);
                }
                try std.testing.expectEqual(baseline, pmm.live);
                try std.testing.expectEqual(@as(usize, 1), parent.mmap_ranges.items.len);
                try std.testing.expect(pmm.owns(physical) and pmm.owns(physical + page));
                try std.testing.expectEqual(physical, (try parent.virt2pte(address, false)).getAddress());
                try std.testing.expectEqual(physical + page, (try parent.virt2pte(address + page, false)).getAddress());
                try std.testing.expectEqual(@as(u8, 0xa5), bytes(physical)[17]);
                try std.testing.expectEqual(@as(u8, 0x5a), bytes(physical + page)[23]);
                try unlocked(parent);
            }
        }
    }
}

test "private fork isolates ownership through unmap and offset refault" {
    setup();
    defer teardown();
    const parent = try vmm.AddressSpace.init();
    defer parent.deinit();
    const original = try mapping(parent, base, 1, rw, private);
    bytes(original)[37] = 0xa5;
    const child = try parent.fork();
    defer child.deinit();
    const copy = try child.virt2phys(base);
    try std.testing.expect(copy != original);
    try std.testing.expectEqual(@as(u8, 0xa5), bytes(copy)[37]);
    bytes(copy)[37] = 0x5a;
    try parent.munmap(base, page);
    try std.testing.expect(!pmm.owns(original));
    try std.testing.expect(pmm.owns(copy));
    try child.unmapPage(base, true);
    try fault(child, base + 37, 0);
    try std.testing.expectEqual(copy, try child.virt2phys(base));
    try std.testing.expectEqual(@as(u8, 0x5a), bytes(copy)[37]);
    try unlocked(child);
    try fault(child, base + 123, 0); // Already-resolved fault must also unlock.
    try unlocked(child);
    try child.munmap(base, page);
    try std.testing.expect(!pmm.owns(copy));
}

test "unmap reclaims empty tables without disturbing neighboring mappings" {
    setup();
    defer teardown();
    const space = try vmm.AddressSpace.init();
    defer space.deinit();
    const baseline = pmm.live;
    for ([_]u64{ base, 1 << 30, 1 << 39 }) |address| {
        _ = try mapping(space, address, 1, rw, private);
        try space.munmap(address, page);
        try std.testing.expectEqual(baseline, pmm.live);
    }

    const neighbor = try mapping(space, base + page, 1, rw, private);
    const with_neighbor = pmm.live;
    for ([_]u64{ base, base + (1 << 21), base + (1 << 30), base + (1 << 39) }) |address| {
        _ = try mapping(space, address, 1, rw, private);
        try space.munmap(address, page);
        try std.testing.expectEqual(with_neighbor, pmm.live);
        try std.testing.expectEqual(neighbor, try space.virt2phys(base + page));
    }
    try space.munmap(base + page, page);
    try std.testing.expectEqual(baseline, pmm.live);
}

test "unmap preserves non-present PROT_NONE neighbors until ownership ends" {
    setup();
    defer teardown();
    const space = try vmm.AddressSpace.init();
    defer space.deinit();
    const baseline = pmm.live;
    const hidden = try mapping(space, base, 1, PROT.NONE, private);
    _ = try mapping(space, base + page, 1, rw, private);
    try space.munmap(base + page, page);
    try std.testing.expectEqual(hidden, (try space.virt2pte(base, false)).getAddress());
    try std.testing.expect(pmm.owns(hidden));
    try space.munmap(base, page);
    try std.testing.expectEqual(baseline, pmm.live);
}

test "munmap crosses adjacent ranges and holes" {
    setup();
    defer teardown();
    const space = try vmm.AddressSpace.init();
    defer space.deinit();
    _ = try mapping(space, base, 1, rw, private);
    _ = try mapping(space, base + page, 1, rw, private);
    _ = try mapping(space, base + 3 * page, 1, rw, private);
    try space.munmap(base, 4 * page);
    try std.testing.expectEqual(@as(usize, 0), space.mmap_ranges.items.len);
    for (0..4) |i| try std.testing.expectError(error.NotMapped, space.virt2phys(base + i * page));
}

test "interior split retains shared aliases then reclaims final owners" {
    setup();
    defer teardown();
    const parent = try vmm.AddressSpace.init();
    defer parent.deinit();
    const physical = try mapping(parent, base, 3, rw, shared);
    const child = try parent.fork();
    defer child.deinit();
    try parent.munmap(base + page, page);
    try std.testing.expectEqual(@as(usize, 2), parent.mmap_ranges.items.len);
    try std.testing.expect(pmm.owns(physical + page));
    try std.testing.expectEqual(physical + 2 * page, try parent.virt2phys(base + 2 * page));
    try child.munmap(base + page, page);
    try std.testing.expect(!pmm.owns(physical + page));
    try parent.munmap(base, 3 * page);
    try std.testing.expect(pmm.owns(physical));
    try std.testing.expect(pmm.owns(physical + 2 * page));
    try child.munmap(base, 3 * page);
    try std.testing.expect(!pmm.owns(physical));
    try std.testing.expect(!pmm.owns(physical + 2 * page));
}

test "partial unmap fork copies retained tails with correct offsets" {
    setup();
    defer teardown();
    const parent = try vmm.AddressSpace.init();
    defer parent.deinit();
    const physical = try mapping(parent, base, 4, rw, private);
    bytes(physical + 3 * page)[19] = 0x73;
    try parent.munmap(base, page);
    try parent.munmap(base + 2 * page, page);
    const child = try parent.fork();
    defer child.deinit();
    try std.testing.expectError(error.NotMapped, child.virt2phys(base));
    try std.testing.expectError(error.NotMapped, child.virt2phys(base + 2 * page));
    const tail = try child.virt2phys(base + 3 * page);
    try std.testing.expect(tail != physical + 3 * page);
    try std.testing.expectEqual(@as(u8, 0x73), bytes(tail)[19]);
    try child.unmapPage(base + 3 * page, true);
    try fault(child, base + 3 * page + 19, 0);
    try std.testing.expectEqual(tail, try child.virt2phys(base + 3 * page));
}

test "mmap rejects range and raw PTE overlaps without taking ownership" {
    setup();
    defer teardown();
    const space = try vmm.AddressSpace.init();
    defer space.deinit();
    const existing = try mapping(space, base + page, 1, rw, private);
    const incoming = pmm.alloc(2, true).?;
    defer pmm.free(incoming, 2);
    const before = pmm.live;
    try std.testing.expectError(error.AlreadyMapped, space.mmapRange(base, incoming, 2 * page, rw, private));
    try std.testing.expectEqual(before, pmm.live);
    try std.testing.expectEqual(existing, try space.virt2phys(base + page));
    try std.testing.expectError(error.NotMapped, space.virt2phys(base));
    try space.mapPage(base + 4 * page, incoming, 1);
    defer space.unmapPage(base + 4 * page, true) catch unreachable;
    try std.testing.expectError(error.AlreadyMapped, space.mmapRange(base + 3 * page, incoming, 2 * page, rw, private));
    try std.testing.expectError(error.NotMapped, space.virt2phys(base + 3 * page));
    try std.testing.expectEqual(@as(usize, 1), space.mmap_ranges.items.len);
}

test "PROT_NONE retains backing ownership across fork and unmap" {
    setup();
    defer teardown();
    const parent = try vmm.AddressSpace.init();
    defer parent.deinit();
    const physical = try mapping(parent, base, 1, PROT.NONE, private);
    try std.testing.expectError(error.NotMapped, parent.virt2phys(base));
    try std.testing.expectError(error.PageProtectionViolation, fault(parent, base + 7, 0));
    const child = try parent.fork();
    defer child.deinit();
    const copy = (try child.virt2pte(base, false)).getAddress();
    try std.testing.expect(copy != physical);
    try std.testing.expect(pmm.owns(copy));
    try std.testing.expectError(error.NotMapped, child.virt2phys(base));
    try parent.munmap(base, page);
    try std.testing.expect(!pmm.owns(physical));
    try std.testing.expect(pmm.owns(copy));
    try child.munmap(base, page);
    try std.testing.expect(!pmm.owns(copy));
}

test "permissions reject disallowed faults and preserve IRQ and lock state" {
    setup();
    defer teardown();
    const space = try vmm.AddressSpace.init();
    defer space.deinit();
    const protections = [_]i32{ PROT.READ, rw, PROT.EXEC, PROT.NONE };
    for (protections, 0..) |prot, i| {
        const address = base + i * page;
        _ = try mapping(space, address, 1, prot, private);
        const pte = try space.virt2pte(address, false);
        try std.testing.expect(pte.user);
        try std.testing.expectEqual(prot != PROT.NONE, pte.present);
        try std.testing.expectEqual((prot & PROT.WRITE) != 0, pte.writable);
        try std.testing.expectEqual((prot & PROT.EXEC) == 0, pte.execute_disable);
        for ([_]u32{ 0, 2, 16 }) |reason| {
            const permitted = if (reason == 2) (prot & PROT.WRITE) != 0 else if (reason == 16) (prot & PROT.EXEC) != 0 else (prot & rw) != 0;
            if (permitted) try fault(space, address + 11, reason) else try std.testing.expectError(error.PageProtectionViolation, fault(space, address + 11, reason));
            try unlocked(space);
        }
    }
    for ([_]u32{ 1, 8, 32, 64, 1 << 15 }) |reason| {
        try std.testing.expectError(error.PageProtectionViolation, fault(space, base, reason));
    }
    try std.testing.expectError(error.RangeNotFound, fault(space, base + 8 * page, 0));
    arch.interrupts = false;
    try fault(space, base + 9, 0);
    try std.testing.expect(!arch.interrupts);
    arch.interrupts = true;
    // Another range operation detects a leaked global range lock as well.
    try space.munmap(base, protections.len * page);
}

test "fault OOM releases locks and rolls back local and shadow tables" {
    for (0..8) |budget| {
        setup();
        defer teardown();
        const space = try vmm.AddressSpace.init();
        defer space.deinit();
        const physical = try mapping(space, base, 1, rw, private);
        const shadow = space.mmap_ranges.items[0].global.shadow_addr_space;
        try space.unmapPage(base, true);
        try shadow.unmapPage(base, true);
        pmm.free(physical, 1);
        const baseline = pmm.live;
        pmm.budget = budget;
        const result = fault(space, base + 23, 0);
        pmm.budget = null;
        if (result) |_| {} else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(baseline, pmm.live);
            try std.testing.expectError(error.NotMapped, space.virt2phys(base));
            try std.testing.expectError(error.NotMapped, shadow.virt2phys(base));
            try fault(space, base + 23, 0);
        }
        try unlocked(space);
        const resolved = try space.virt2phys(base);
        try std.testing.expect(pmm.owns(resolved));
        try std.testing.expectEqual(@as(u8, 0), bytes(resolved)[23]);
        try space.munmap(base, page);
    }
}

test "raw mapping OOM immediately rolls back every new table" {
    for (0..4) |budget| {
        setup();
        defer teardown();
        const space = try vmm.AddressSpace.init();
        defer space.deinit();
        const physical = pmm.alloc(1, true).?;
        defer pmm.free(physical, 1);
        const baseline = pmm.live;
        arch.cr3 = space.cr3();
        defer arch.cr3 = 0;
        // Partial table allocations must be invalidated before PMM can reuse them.
        pmm.required_invalidations = if (budget == 1 or budget == 2) arch.invalidations + 1 else null;
        pmm.budget = budget;
        const result = space.mapPage(base, physical, 1);
        pmm.budget = null;
        if (result) |_| {
            try space.unmapPage(base, true);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectError(error.NotMapped, space.virt2phys(base));
        }
        try std.testing.expectEqual(baseline, pmm.live);
        try std.testing.expect(pmm.owns(physical));
        try unlocked(space);
    }
}

test "mapping OOM rolls back translations and leaves pages caller owned" {
    // Cross each table boundary to exercise rollback after a completed leaf.
    for ([_]u64{ (1 << 21) - page, (1 << 30) - page, (1 << 39) - page }) |address| {
        for (0..16) |budget| {
            setup();
            defer teardown();
            const space = try vmm.AddressSpace.init();
            defer space.deinit();
            const physical = pmm.alloc(2, true).?;
            const baseline = pmm.live;
            pmm.budget = budget;
            const result = space.mmapRange(address, physical, 2 * page, rw, private);
            pmm.budget = null;
            if (result) |_| {
                try space.munmap(address, 2 * page);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expectEqual(@as(usize, 0), space.mmap_ranges.items.len);
                try std.testing.expectError(error.NotMapped, space.virt2phys(address));
                try std.testing.expectError(error.NotMapped, space.virt2phys(address + page));
                try std.testing.expect(pmm.owns(physical));
                try std.testing.expect(pmm.owns(physical + page));
                try std.testing.expectEqual(baseline, pmm.live);
                pmm.free(physical, 2);
            }
            try unlocked(space);
        }
    }
}

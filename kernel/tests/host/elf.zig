//! Host-only ELF harness: real VMM/SpinLock, private fake PMM, no privileged IO.
//! The shared runner exports these mocks independently of the VMM harness.
const std = @import("std");
const ubik = @import("ubik");
const elf = @import("../../elf.zig");
pub const vmm = @import("../../mm/vmm.zig");
pub const SpinLock = @import("lock").SpinLock;
pub const allocator = std.testing.allocator;
const page = pmm.page_size;
const address = 0x3ff123; // Deliberately crosses a page-table boundary.

pub const arch = struct {
    var interrupts = true;
    var cr3: u64 = 0;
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
    pub fn invlpg(_: u64) void {}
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
    var storage: [256][page]u8 align(page) = undefined;
    var used: [256]bool = @splat(false);
    var live: usize = 0;
    var budget: ?usize = null;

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
            const physical = @intFromPtr(&storage[start]) - vmm.hhdm_offset;
            if (zero) @memset(storage[start .. i + 1][0..pages], @splat(0));
            return physical;
        }
        return null;
    }
    pub fn free(physical: u64, pages: usize) void {
        const start = (physical + vmm.hhdm_offset - @intFromPtr(&storage)) / page;
        std.debug.assert(physical % page == 0);
        for (used[start .. start + pages]) |*busy| {
            std.debug.assert(busy.*);
            busy.* = false;
        }
        live -= pages;
    }
};

var kernel: vmm.AddressSpace = undefined;
fn setup() void {
    std.debug.assert(pmm.live == 0);
    pmm.budget = null;
    arch.interrupts = true;
    arch.cr3 = 0;
    smp.initialized = false;
    // A nonzero direct-map offset catches accidental physical-pointer copies.
    vmm.hhdm_offset = 16 * page;
    const physical = pmm.alloc(1, true).?;
    kernel = .{ .pml4 = @ptrFromInt(physical + vmm.hhdm_offset) };
    vmm.kaddr_space = &kernel;
}
fn teardown() void {
    pmm.budget = null;
    pmm.free(@intFromPtr(kernel.pml4) - vmm.hhdm_offset, 1);
    std.testing.expectEqual(@as(usize, 0), pmm.live) catch @panic("physical page leak");
    std.testing.expect(arch.interrupts) catch @panic("IRQ state leaked");
}

fn put(comptime T: type, image: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, image[offset..][0..@sizeOf(T)], value, .little);
}
fn segment(image: []u8, index: usize, kind: u32, flags: u32, offset: u64, virtual: u64, filesz: u64, memsz: u64) void {
    const start = 64 + index * 56;
    put(u32, image, start, kind);
    put(u32, image, start + 4, flags);
    put(u64, image, start + 8, offset);
    put(u64, image, start + 16, virtual);
    put(u64, image, start + 32, filesz);
    put(u64, image, start + 40, memsz);
    put(u64, image, start + 48, page);
}
fn tiny() [1024]u8 {
    var image: [1024]u8 = @splat(0);
    @memcpy(image[0..7], "\x7fELF\x02\x01\x01");
    put(u16, &image, 16, 2);
    put(u16, &image, 18, 62);
    put(u32, &image, 20, 1);
    put(u64, &image, 24, address);
    put(u64, &image, 32, 64);
    put(u16, &image, 52, 64);
    put(u16, &image, 54, 56);
    put(u16, &image, 56, 2);
    segment(&image, 0, 1, 5, 0x123, address, 4, page + 17);
    segment(&image, 1, 1, 6, 0x200, 0x800200, 3, 17);
    @memcpy(image[0x123..0x127], "CODE");
    @memcpy(image[0x200..0x203], "RW!");
    return image;
}
fn virtualBytes(space: *vmm.AddressSpace, virtual: u64, len: usize) ![]const u8 {
    const physical = try space.virt2phys(virtual);
    return @as([*]const u8, @ptrFromInt(physical + vmm.hhdm_offset + virtual % page))[0..len];
}
fn expectRejected(image: []const u8, expected: anyerror) !void {
    const space = try vmm.AddressSpace.init();
    defer space.deinit();
    const before = pmm.live;
    try std.testing.expectError(expected, elf.load(image, space));
    try std.testing.expectEqual(before, pmm.live);
    try std.testing.expectEqual(@as(usize, 0), space.mmap_ranges.items.len);
}

test "ELF accepts unaligned image and segments, HHDM copy, zero fill and permissions" {
    setup();
    defer teardown();
    const space = try vmm.AddressSpace.init();
    defer space.deinit();
    var buffer: [1025]u8 = undefined;
    @memcpy(buffer[1..], &tiny());
    const aux = try elf.load(buffer[1..], space);
    try std.testing.expectEqual(elf.AuxVal{ .entry = address, .phdr = 0, .phent = 56, .phnum = 2 }, aux);
    try std.testing.expectEqual(@as(u64, 0), arch.cr3); // Never activated.
    try std.testing.expectEqualSlices(u8, "CODE", try virtualBytes(space, address, 4));
    try std.testing.expectEqualSlices(u8, "RW!", try virtualBytes(space, 0x800200, 3));
    const first = space.mmap_ranges.items[0];
    try std.testing.expectEqual(@as(u64, address & ~@as(u64, page - 1)), first.base);
    try std.testing.expectEqual(@as(usize, 2 * page), first.length);
    try std.testing.expectEqual(ubik.PROT.READ | ubik.PROT.EXEC, first.prot);
    try std.testing.expect(first.flags.ANONYMOUS and first.flags.TYPE == .PRIVATE);
    const second = space.mmap_ranges.items[1];
    try std.testing.expectEqual(ubik.PROT.READ | ubik.PROT.WRITE, second.prot);
    const code = try space.virt2pte(address, false);
    try std.testing.expect(code.user and !code.writable and !code.execute_disable);
    const data = try space.virt2pte(0x800200, false);
    try std.testing.expect(data.user and data.writable and data.execute_disable);
    // Prefix, BSS and page-rounded suffix must all be zero, even across pages.
    for (0..2 * page) |offset| {
        const virtual = first.base + offset;
        if (virtual >= address and virtual < address + 4) continue;
        try std.testing.expectEqual(@as(u8, 0), (try virtualBytes(space, virtual, 1))[0]);
    }
    for (3..17) |offset| try std.testing.expectEqual(@as(u8, 0), (try virtualBytes(space, 0x800200 + offset, 1))[0]);
}

test "ELF PHDR aux is derived only from loaded file bytes and validates PT_PHDR" {
    setup();
    defer teardown();
    var image = tiny();
    segment(&image, 0, 1, 5, 0, 0x400000, 0x180, 2 * page);
    put(u64, &image, 24, 0x400123);
    {
        const space = try vmm.AddressSpace.init();
        defer space.deinit();
        const aux = try elf.load(&image, space);
        try std.testing.expectEqual(@as(u64, 0x400040), aux.phdr);
        try std.testing.expectEqualSlices(u8, image[64..176], try virtualBytes(space, aux.phdr, 112));
    }
    segment(&image, 1, 6, 4, 64, 0x400040, 112, 112);
    {
        const space = try vmm.AddressSpace.init();
        defer space.deinit();
        try std.testing.expectEqual(@as(u64, 0x400040), (try elf.load(&image, space)).phdr);
    }
    put(u64, &image, 64 + 56 + 16, 0x500040);
    try expectRejected(&image, error.InvalidElf);
    image = tiny();
    segment(&image, 1, 6, 4, 64, 0x400040, 112, 112);
    try expectRejected(&image, error.InvalidElf); // Table is not loaded at all.
}

test "ELF rejects truncated headers and file data before allocating" {
    setup();
    defer teardown();
    const image = tiny();
    for (0..176) |len| try expectRejected(image[0..len], error.InvalidElf);
    try expectRejected(image[0..0x202], error.InvalidElf);
}

test "ELF rejects malformed headers and unsupported format assumptions" {
    setup();
    defer teardown();
    const Case = struct { offset: usize, value: u8, err: anyerror };
    for ([_]Case{
        .{ .offset = 0, .value = 0, .err = error.InvalidElf },
        .{ .offset = 4, .value = 1, .err = error.UnsupportedElf },
        .{ .offset = 5, .value = 2, .err = error.UnsupportedElf },
        .{ .offset = 6, .value = 0, .err = error.UnsupportedElf },
        .{ .offset = 16, .value = 3, .err = error.UnsupportedElf },
        .{ .offset = 18, .value = 3, .err = error.UnsupportedElf },
        .{ .offset = 20, .value = 0, .err = error.InvalidElf },
        .{ .offset = 48, .value = 1, .err = error.InvalidElf },
        .{ .offset = 52, .value = 63, .err = error.InvalidElf },
        .{ .offset = 54, .value = 55, .err = error.InvalidElf },
        .{ .offset = 56, .value = 0, .err = error.UnsupportedElf },
    }) |case| {
        var image = tiny();
        image[case.offset] = case.value;
        try expectRejected(&image, case.err);
    }
    for ([_]u32{ 2, 3, 7, 0x6474e552, 0xdeadbeef }) |kind| {
        var image = tiny();
        put(u32, &image, 64 + 56, kind);
        try expectRejected(&image, error.UnsupportedElf);
    }
    for ([_]u32{ 7, 1, 2, 0x105 }) |flags| {
        var image = tiny();
        put(u32, &image, 64 + 4, flags);
        try expectRejected(&image, error.UnsupportedElf);
    }
    var image = tiny();
    put(u16, &image, 56, 0xffff);
    try expectRejected(&image, error.UnsupportedElf);
    image = tiny();
    segment(&image, 1, 0x6474e551, 7, 0, 0, 0, 0);
    try expectRejected(&image, error.UnsupportedElf);
}

test "ELF rejects overflow, segment bounds, bad alignment, page overlap and invalid entry" {
    setup();
    defer teardown();
    const Case = struct { offset: usize, value: u64, err: anyerror = error.InvalidElf };
    for ([_]Case{
        .{ .offset = 32, .value = std.math.maxInt(u64) },
        .{ .offset = 32, .value = 0 },
        .{ .offset = 64 + 8, .value = std.math.maxInt(u64) },
        .{ .offset = 64 + 32, .value = std.math.maxInt(u64) },
        .{ .offset = 64 + 40, .value = 3 },
        .{ .offset = 64 + 40, .value = std.math.maxInt(u64) },
        .{ .offset = 64 + 16, .value = 0xffff800000000123 },
        .{ .offset = 64 + 16, .value = 0x7ffffffff123 },
        .{ .offset = 64 + 48, .value = 3 },
        .{ .offset = 64 + 48, .value = 0x2000 },
        .{ .offset = 64 + 16, .value = address + 1 },
        .{ .offset = 64 + 56 + 16, .value = 0x400200, .err = error.OverlappingSegments },
        .{ .offset = 24, .value = 0x800200, .err = error.InvalidEntry },
        .{ .offset = 24, .value = address - 1, .err = error.InvalidEntry },
        .{ .offset = 24, .value = address + page + 17, .err = error.InvalidEntry },
    }) |case| {
        var image = tiny();
        put(u64, &image, case.offset, case.value);
        try expectRejected(&image, case.err);
    }
    var image = tiny();
    put(u64, &image, 64 + 48, 1); // Page congruence is still mandatory.
    put(u64, &image, 64 + 16, address + 1);
    try expectRejected(&image, error.InvalidElf);
    image = tiny();
    // Byte ranges do not overlap, but share a hardware page.
    segment(&image, 1, 1, 6, 0x300, 0x400300, 3, 17);
    try expectRejected(&image, error.OverlappingSegments);
}

test "ELF OOM at each backing and partial VMM mapping stage rolls back ownership" {
    var failures: usize = 0;
    var successes: usize = 0;
    var prior_mapping_failures: usize = 0;
    for (0..32) |budget| {
        setup();
        defer teardown();
        const space = try vmm.AddressSpace.init();
        defer space.deinit();
        const image = tiny();
        pmm.budget = budget;
        const result = elf.load(&image, space);
        pmm.budget = null;
        if (result) |_| {
            successes += 1;
            try std.testing.expectEqual(@as(usize, 2), space.mmap_ranges.items.len);
        } else |err| {
            failures += 1;
            // First PT_LOAD costs 10 PMM calls here; higher budgets reach the
            // second segment and exercise rollback of an earlier owned range.
            if (budget >= 10) prior_mapping_failures += 1;
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(@as(usize, 0), space.mmap_ranges.items.len);
            try std.testing.expectError(error.NotMapped, space.virt2phys(address));
            try std.testing.expectError(error.NotMapped, space.virt2phys(0x400000));
            try std.testing.expectError(error.NotMapped, space.virt2phys(0x800200));
        }
        try std.testing.expect(space.lock.tryLock());
        space.lock.unlock();
        try std.testing.expect(arch.interrupts);
        // defer destroys caller-owned page tables; teardown checks *all* pages.
    }
    try std.testing.expect(failures > 0 and successes > 0 and prior_mapping_failures > 0);
}

test "ELF mapping collision rolls back earlier segments without touching caller mappings" {
    setup();
    defer teardown();
    const space = try vmm.AddressSpace.init();
    defer space.deinit();
    const physical = pmm.alloc(1, true).?;
    try space.mmapRange(0x800000, physical, page, ubik.PROT.READ, .{ .TYPE = .PRIVATE, .ANONYMOUS = true });
    const image = tiny();
    try std.testing.expectError(error.AlreadyMapped, elf.load(&image, space));
    try std.testing.expectEqual(@as(usize, 1), space.mmap_ranges.items.len);
    try std.testing.expectEqual(physical, try space.virt2phys(0x800000));
    try std.testing.expectError(error.NotMapped, space.virt2phys(address));
    try std.testing.expectError(error.NotMapped, space.virt2phys(0x400000));
}

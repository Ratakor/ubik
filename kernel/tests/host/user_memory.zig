//! Standalone mocks: the shared runner re-exports arch, vmm, and sched.
const std = @import("std");
const memory = @import("../../user_memory.zig");
const page = 4096;
const address: u64 = 0x400000;
const user_end: u64 = 0x800000000000;

pub const arch = struct {
    var interrupts = true;
    pub fn toggleInterrupts(enabled: bool) bool {
        std.debug.assert(!space.lock.held);
        const old = interrupts;
        interrupts = enabled;
        return old;
    }
};

pub const vmm = struct {
    pub const PTE = packed struct(u64) {
        present: bool = false,
        writable: bool = false,
        user: bool = false,
        rest_low: u9 = 0,
        address: u40 = 0,
        rest_high: u12 = 0,

        pub fn getAddress(self: PTE) u64 {
            std.debug.assert(space.lock.held and !arch.interrupts);
            translations += 1;
            return @as(u64, self.address) << 12;
        }
    };
    pub const Lock = struct {
        held: bool = false,
        pub fn lock(self: *@This()) void {
            std.debug.assert(self == &space.lock and !self.held and !arch.interrupts);
            self.held = true;
            locks += 1;
        }
        pub fn unlock(self: *@This()) void {
            std.debug.assert(self.held and !arch.interrupts);
            // Expectations are checked before releasing backing, not just on return.
            if (copy_check) |check| std.debug.assert(std.mem.eql(u8, check.actual, check.expected));
            self.held = false;
        }
    };
    pub const AddressSpace = struct { pml4: *[512]PTE, lock: Lock = .{} };
    pub const hhdm_offset: u64 = 16 * page;
};

pub const sched = struct {
    const Process = struct { addr_space: *vmm.AddressSpace };
    const Thread = struct { process: *Process };
    var process: Process = .{ .addr_space = &space };
    var thread: Thread = .{ .process = &process };
    pub fn currentThread() *Thread {
        std.debug.assert(!arch.interrupts and !space.lock.held);
        current_calls += 1;
        return &thread;
    }
};

var tables: [4][512]vmm.PTE align(page) = undefined;
var backing: [4][page]u8 align(page) = undefined;
var space: vmm.AddressSpace = .{ .pml4 = &tables[0] };
var locks: usize = 0;
var translations: usize = 0;
var current_calls: usize = 0;
const CopyCheck = struct { actual: []const u8, expected: []const u8 };
var copy_check: ?CopyCheck = null;

fn entry(pointer: anytype) vmm.PTE {
    return .{
        .present = true,
        .writable = true,
        .user = true,
        .address = @intCast((@intFromPtr(pointer) - vmm.hhdm_offset) >> 12),
    };
}

fn setup() void {
    for (&tables) |*table| @memset(table, .{});
    tables[0][0] = entry(&tables[1]);
    tables[1][0] = entry(&tables[2]);
    tables[2][2] = entry(&tables[3]);
    // Deliberately noncontiguous frames expose copies that skip page walks.
    for ([_]usize{ 0, 2, 1, 3 }, 0..) |frame, i| tables[3][i] = entry(&backing[frame]);
    for (&backing, 0..) |*bytes, i| @memset(bytes, @as(u8, 'A') + @as(u8, @intCast(i)));
    space.lock = .{};
    arch.interrupts = true;
    locks = 0;
    translations = 0;
    current_calls = 0;
    copy_check = null;
}

fn pte(level: usize) *vmm.PTE {
    return &tables[level][if (level == 2) 2 else 0];
}

fn bit7(value: *vmm.PTE) void {
    value.* = @bitCast(@as(u64, @bitCast(value.*)) | (1 << 7));
}

fn released(interrupts: bool) !void {
    try std.testing.expect(!space.lock.held);
    try std.testing.expectEqual(interrupts, arch.interrupts);
}

fn fault(pointer: u64, length: u64) !void {
    var buffer: [8]u8 = @splat(0xee);
    try std.testing.expectError(error.Fault, memory.validate(pointer, length, false));
    try std.testing.expectError(error.Fault, memory.validate(pointer, length, true));
    try std.testing.expectError(error.Fault, memory.read(pointer, buffer[0..@intCast(length)]));
    try std.testing.expectEqualSlices(u8, &@as([8]u8, @splat(0xee)), &buffer);
    try std.testing.expectError(error.Fault, memory.write(pointer, buffer[0..@intCast(length)]));
    try released(true);
}

test "user memory bounds reject unmapped, noncanonical and overflowing ranges" {
    setup();
    try fault(0, 1);
    try fault(address - page, 1);
    try fault(address + 4 * page, 1);
    try fault(user_end, 1);
    try fault(user_end - 1, 2);
    try fault(0xffff800000000000, 1);
    try fault(std.math.maxInt(u64), 2);
    try std.testing.expectError(error.Fault, memory.validate(address, std.math.maxInt(u64), false));
    var buffer: [8]u8 = undefined;
    for ([_]u64{ 0, user_end, std.math.maxInt(u64) }) |pointer| {
        try std.testing.expectError(error.Fault, memory.string(pointer, &buffer));
    }
    try released(true);
}

test "user memory checks present and USER at all four levels" {
    for (0..4) |level| {
        for ([_]bool{ false, true }) |remove_user| {
            setup();
            if (remove_user) pte(level).user = false else pte(level).present = false;
            try fault(address, 1);
            var buffer: [8]u8 = undefined;
            try std.testing.expectError(error.Fault, memory.string(address, &buffer));
            try released(true);
        }
    }
}

test "user memory requires RW at every level only for destinations" {
    for (0..4) |level| {
        setup();
        pte(level).writable = false;
        backing[0][1] = 0;
        var buffer: [2]u8 = @splat(0xee);
        copy_check = .{ .actual = &buffer, .expected = "A\x00" };
        try memory.read(address, &buffer);
        copy_check = null;
        try std.testing.expectEqualStrings("A", try memory.string(address, &buffer));
        try memory.validate(address, 2, false);
        try std.testing.expectError(error.Fault, memory.validate(address, 2, true));
        try std.testing.expectError(error.Fault, memory.write(address, "ZZ"));
        try std.testing.expectEqualStrings("A\x00", backing[0][0..2]);
        try released(true);
    }
}

test "user memory rejects huge ancestors but accepts leaf PAT" {
    for (0..3) |level| {
        setup();
        bit7(pte(level));
        try fault(address, 1);
        var buffer: [8]u8 = undefined;
        try std.testing.expectError(error.Fault, memory.string(address, &buffer));
        try released(true);
    }
    setup();
    bit7(pte(3));
    try memory.validate(address, 1, true);
    try memory.write(address, "Z\x00");
    var buffer: [2]u8 = undefined;
    try memory.read(address, &buffer);
    try std.testing.expectEqualStrings("Z\x00", &buffer);
    try std.testing.expectEqualStrings("Z", try memory.string(address, &buffer));
    try released(true);
}

test "user memory preflights cross-page reads and writes atomically" {
    for (0..3) |restriction| {
        setup();
        switch (restriction) {
            0 => tables[3][1].present = false,
            1 => tables[3][1].user = false,
            2 => tables[3][1].writable = false,
            else => unreachable,
        }
        var buffer: [4]u8 = @splat(0xee);
        if (restriction != 2) {
            copy_check = .{ .actual = &buffer, .expected = &@as([4]u8, @splat(0xee)) };
            try std.testing.expectError(error.Fault, memory.read(address + page - 2, &buffer));
        }
        copy_check = .{ .actual = backing[0][page - 2 ..], .expected = "AA" };
        try std.testing.expectError(error.Fault, memory.write(address + page - 2, "wxyz"));
        try std.testing.expectEqualStrings("AA", backing[0][page - 2 ..]);
        try std.testing.expectEqualStrings("CC", backing[2][0..2]);
        try released(true);
    }
}

test "user memory copies through HHDM with lock held across distinct frames" {
    setup();
    var buffer: [4]u8 = undefined;
    copy_check = .{ .actual = &buffer, .expected = "AACC" };
    try memory.read(address + page - 2, &buffer);
    copy_check = .{ .actual = backing[2][0..2], .expected = "yz" };
    try memory.write(address + page - 2, "wxyz");
    try std.testing.expectEqualStrings("wx", backing[0][page - 2 ..]);
    copy_check = null;
    var whole: [4 * page]u8 = undefined;
    try memory.read(address, &whole);
    try std.testing.expectEqual(@as(u8, 'B'), whole[2 * page]);
    try std.testing.expectEqual(@as(u8, 'D'), whole[3 * page]);
    try memory.validate(address, 4 * page, true);
    tables[3][1].present = false;
    try memory.validate(address, page, false);
    try memory.read(address, whole[0..page]);
    try memory.write(address, whole[0..page]);
    try std.testing.expect(locks > 0 and translations > 0 and current_calls == locks);
    try released(true);
}

test "user memory string spans pages and copies only through NUL" {
    setup();
    backing[2][2] = 0;
    var buffer: [8]u8 = @splat(0xee);
    copy_check = .{ .actual = buffer[0..5], .expected = "AACC\x00" };
    try std.testing.expectEqualStrings("AACC", try memory.string(address + page - 2, &buffer));
    try std.testing.expectEqual(@as(u8, 0xee), buffer[5]);
    copy_check = null;
    backing[0][0] = 0;
    try std.testing.expectEqualStrings("", try memory.string(address, &buffer));
    try released(true);
}

test "user memory string bounded NUL and absent following page" {
    setup();
    var buffer: [8]u8 = undefined;
    try std.testing.expectError(error.NameTooLong, memory.string(address, &buffer));
    try std.testing.expectEqualStrings("AAAAAAAA", &buffer);
    backing[0][7] = 0;
    try std.testing.expectEqualStrings("AAAAAAA", try memory.string(address, &buffer));
    tables[3][1].present = false;
    backing[0][page - 1] = 0;
    try std.testing.expectEqualStrings("A", try memory.string(address + page - 2, &buffer));
    backing[0][page - 1] = 'A';
    try std.testing.expectError(error.NameTooLong, memory.string(address + page - 2, buffer[0..2]));
    try std.testing.expectError(error.Fault, memory.string(address + page - 2, &buffer));
    try released(true);
}

test "user memory accepts last canonical byte without probing beyond NUL" {
    setup();
    tables[0][255] = entry(&tables[1]);
    tables[1][511] = entry(&tables[2]);
    tables[2][511] = entry(&tables[3]);
    tables[3][511] = entry(&backing[3]);
    backing[3][page - 1] = 0;
    var buffer: [8]u8 = undefined;
    try memory.validate(user_end - 1, 1, true);
    try memory.read(user_end - 1, buffer[0..1]);
    try std.testing.expectEqualStrings("", try memory.string(user_end - 1, &buffer));
    try memory.write(user_end - 1, "Z");
    try std.testing.expectError(error.Fault, memory.string(user_end - 1, &buffer));
    try std.testing.expectError(error.NameTooLong, memory.string(user_end - 1, buffer[0..1]));
    try released(true);
}

test "user memory zero-length operations do not inspect pointers or scheduler" {
    for ([_]bool{ false, true }) |enabled| {
        setup();
        arch.interrupts = enabled;
        var empty: [0]u8 = .{};
        for ([_]u64{ 0, user_end, std.math.maxInt(u64) }) |pointer| {
            try memory.read(pointer, &empty);
            try memory.write(pointer, &empty);
            try memory.validate(pointer, 0, false);
            try memory.validate(pointer, 0, true);
            try std.testing.expectError(error.NameTooLong, memory.string(pointer, &empty));
        }
        try std.testing.expectEqual(@as(usize, 0), current_calls);
        try std.testing.expectEqual(@as(usize, 0), locks);
        try released(enabled);
    }
}

test "user memory preserves already masked IRQs on success and all errors" {
    setup();
    arch.interrupts = false;
    var buffer: [4]u8 = undefined;
    try memory.read(address, &buffer);
    try released(false);
    try memory.write(address, "X\x00");
    try released(false);
    try memory.validate(address, 2, true);
    try released(false);
    try std.testing.expectEqualStrings("X", try memory.string(address, &buffer));
    try released(false);
    try std.testing.expectError(error.NameTooLong, memory.string(address + page, &buffer));
    try released(false);
    try std.testing.expectError(error.Fault, memory.read(0, &buffer));
    try std.testing.expectError(error.Fault, memory.write(0, &buffer));
    try std.testing.expectError(error.Fault, memory.validate(0, 1, false));
    try std.testing.expectError(error.Fault, memory.string(0, &buffer));
    try released(false);
}

//! Standalone host harness: no privileged instructions or host IO in the syscall.
const std = @import("std");
const syscall = @import("../../syscall.zig");

const page = 4096;
const address = 0x400000;

pub const arch = struct {
    pub const Context = struct {
        cs: u64 = 3,
        rax: u64 = 0,
        rdi: u64 = 0,
        rsi: u64 = 0,
        rdx: u64 = 0,
    };
    var interrupts = true;
    pub const idt = struct {
        var registered: u8 = 0;
        var ist: u3 = 0;
        var dpl: u2 = 0;
        pub fn registerHandler(v: u8, _: *const fn (*Context) callconv(.{ .x86_64_sysv = .{} }) void) void {
            registered = v;
        }
        pub fn setIST(v: u8, value: u3) void {
            std.debug.assert(v == registered);
            ist = value;
        }
        pub fn configureDPL(v: u8, value: u2) void {
            std.debug.assert(v == registered);
            dpl = value;
        }
    };
    pub fn toggleInterrupts(enabled: bool) bool {
        const old = interrupts;
        interrupts = enabled;
        return old;
    }
};
pub const vmm = struct {
    pub const PTE = packed struct(u64) {
        present: bool,
        writable: bool,
        user: bool,
        rest_low: u9 = 0,
        address: u40,
        rest_high: u12 = 0,
        pub fn getAddress(self: PTE) u64 {
            return @as(u64, self.address) << 12;
        }
    };
    const Lock = struct {
        held: bool = false,
        pub fn lock(self: *@This()) void {
            std.debug.assert(!self.held and !arch.interrupts);
            self.held = true;
        }
        pub fn unlock(self: *@This()) void {
            std.debug.assert(self.held);
            self.held = false;
        }
    };
    pub const AddressSpace = struct { pml4: *[512]PTE, lock: Lock = .{} };
    pub var hhdm_offset: u64 = 16 * page;
};
pub const sched = struct {
    const Process = struct { addr_space: *vmm.AddressSpace };
    const Thread = struct { process: *Process };
    var process: Process = .{ .addr_space = &space };
    var thread: Thread = .{ .process = &process };
    var yields: usize = 0;
    pub fn currentThread() *Thread {
        return &thread;
    }
    pub fn yield() void {
        yields += 1;
    }
    pub fn exit(_: i32) noreturn {
        @panic("exit must not return");
    }
};
pub const serial = struct {
    var output: [65536]u8 = undefined;
    var count: usize = 0;
    pub var writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} };
    fn drain(_: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        std.debug.assert(space.lock.held and !arch.interrupts);
        var written: usize = 0;
        for (data, 0..) |bytes, i| {
            const repetitions = if (i == data.len - 1) splat else 1;
            for (0..repetitions) |_| {
                @memcpy(output[count..][0..bytes.len], bytes);
                count += bytes.len;
                written += bytes.len;
            }
        }
        return written;
    }
};

var tables: [4][512]vmm.PTE align(page) = undefined;
var backing: [2][page]u8 align(page) = undefined;
var space: vmm.AddressSpace = .{ .pml4 = &tables[0] };
fn entry(pointer: anytype) vmm.PTE {
    return .{ .present = true, .writable = false, .user = true, .address = @intCast((@intFromPtr(pointer) - vmm.hhdm_offset) >> 12) };
}
fn setup() void {
    for (&tables) |*table| @memset(table, @bitCast(@as(u64, 0)));
    tables[0][0] = entry(&tables[1]);
    tables[1][0] = entry(&tables[2]);
    tables[2][2] = entry(&tables[3]);
    tables[3][0] = entry(&backing[0]);
    tables[3][1] = entry(&backing[1]);
    @memset(&backing[0], 'A');
    @memset(&backing[1], 'B');
    serial.count = 0;
    arch.interrupts = true;
    sched.yields = 0;
}
fn fault(pointer: u64, length: u64) !void {
    try std.testing.expectEqual(-syscall.Errno.fault, syscall.write(1, pointer, length));
    try std.testing.expectEqual(@as(usize, 0), serial.count);
    try std.testing.expect(!space.lock.held and arch.interrupts);
}

test "write bounds, zero length, fd and cap" {
    setup();
    try fault(std.math.maxInt(u64), 2);
    try fault(syscall.user_end, 1);
    try fault(syscall.user_end - 1, 2);
    try fault(0xffff800000000000, 1);
    try std.testing.expectEqual(@as(i64, 0), syscall.write(1, std.math.maxInt(u64), 0));
    try std.testing.expectEqual(-syscall.Errno.badf, syscall.write(3, address, 1));
    try std.testing.expectEqual(-syscall.Errno.inval, syscall.write(1, address, syscall.max_write + 1));
    // Last canonical user byte is in range, but its page is absent here.
    try fault(syscall.user_end - 1, 1);
}

test "write requires present and user at every page-table level" {
    for (0..4) |level| {
        setup();
        const index: usize = if (level == 2) 2 else 0;
        tables[level][index].present = false;
        try fault(address, 1);
        setup();
        tables[level][index].user = false;
        try fault(address, 1);
    }
    for (0..3) |level| {
        setup();
        const index: usize = if (level == 2) 2 else 0;
        tables[level][index].rest_low |= 1 << 4; // Huge/reserved bit 7.
        try fault(address, 1);
    }
}

test "cross-page validation has no partial output; HHDM reads accept read-only pages" {
    setup();
    tables[3][1].present = false;
    try fault(address + page - 2, 4);
    tables[3][1].present = true;
    tables[3][1].user = false;
    try fault(address + page - 2, 4);
    tables[3][1].user = true;
    try std.testing.expectEqual(@as(i64, 4), syscall.write(2, address + page - 2, 4));
    try std.testing.expectEqualStrings("AABB", serial.output[0..serial.count]);
    try std.testing.expect(!space.lock.held and arch.interrupts);
}

test "write accepts exact page boundaries and the 64 KiB cap" {
    setup();
    tables[3][1].present = false;
    try std.testing.expectEqual(@as(i64, page), syscall.write(1, address, page));
    try std.testing.expectEqual(@as(usize, page), serial.count);
    setup();
    for (0..16) |i| tables[3][i] = entry(&backing[i % 2]);
    try std.testing.expectEqual(@as(i64, syscall.max_write), syscall.write(1, address, syscall.max_write));
    try std.testing.expectEqual(@as(usize, syscall.max_write), serial.count);
    try std.testing.expect(!space.lock.held and arch.interrupts);
}

test "int80 gate setup and 64-bit dispatch reject kernel origins and unknown calls" {
    setup();
    syscall.init();
    try std.testing.expectEqual(@as(u8, 0x80), arch.idt.registered);
    try std.testing.expectEqual(@as(u3, 3), arch.idt.ist);
    try std.testing.expectEqual(@as(u2, 3), arch.idt.dpl);
    var ctx: arch.Context = .{ .rax = syscall.Number.write, .rdi = 1, .rsi = address, .rdx = 2 };
    syscall.handle(&ctx);
    try std.testing.expectEqual(@as(u64, 2), ctx.rax);
    try std.testing.expectEqualStrings("AA", serial.output[0..serial.count]);
    ctx.rax = 0x100000001;
    syscall.handle(&ctx);
    try std.testing.expectEqual(@as(u64, @bitCast(-syscall.Errno.nosys)), ctx.rax);
    ctx.cs = 0;
    ctx.rax = syscall.Number.exit;
    syscall.handle(&ctx);
    try std.testing.expectEqual(@as(u64, @bitCast(-syscall.Errno.nosys)), ctx.rax);
    ctx.cs = 3;
    ctx.rax = syscall.Number.yield;
    syscall.handle(&ctx);
    try std.testing.expectEqual(@as(u64, 0), ctx.rax);
    try std.testing.expectEqual(@as(usize, 1), sched.yields);
    ctx.rax = syscall.Number.write;
    ctx.rdi = 9;
    syscall.handle(&ctx);
    try std.testing.expectEqual(@as(u64, @bitCast(-syscall.Errno.badf)), ctx.rax);
}

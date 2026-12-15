//! Standalone host harness: no privileged instructions or host IO in the syscall.
const std = @import("std");
const syscall = @import("../../syscall.zig");
const ubik = @import("ubik");
const fd = @import("../../fd.zig");
pub const vfs = @import("../../vfs.zig");
pub const SpinLock = vmm.Lock;
pub const time = struct {
    pub const realtime: ubik.timespec = .{};
};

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
    pub const Lock = struct {
        held: bool = false,
        pub fn lock(self: *@This()) void {
            std.debug.assert(!self.held and !arch.interrupts);
            if (self == &sched.process.fds_lock) std.debug.assert(!space.lock.held);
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
    const Process = struct {
        addr_space: *vmm.AddressSpace,
        fds: fd.Table = .{},
        fds_lock: SpinLock = .{},
    };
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
var backing: [16][page]u8 align(page) = undefined;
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
    for (&backing, 0..) |*bytes, i| @memset(bytes, if (i % 2 == 0) 'A' else 'B');
    serial.count = 0;
    arch.interrupts = true;
    sched.yields = 0;
    space.lock = .{};
    sched.process.fds = .{};
    sched.process.fds_lock = .{};
    setupVfs();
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

const contents = "hello world";
var root_node: vfs.Node = undefined;
var file_node: vfs.Node = undefined;
var dir_node: vfs.Node = undefined;
var read_calls: usize = 0;
var lookup_calls: usize = 0;
var last_offset: ubik.off_t = -1;
var last_read_length: usize = 0;
var read_behavior: enum { normal, short, failure, invalid, large } = .normal;
const fake_vtable: vfs.Node.VTable = .{ .lookup = lookup, .read = readNode };

fn makeNode(name: []const u8, kind: vfs.Node.Kind) vfs.Node {
    return .{
        .name = @constCast(name),
        .context = &read_calls,
        .vtable = &fake_vtable,
        .kind = kind,
        .stat = std.mem.zeroes(ubik.Stat),
        .refcount = 7,
        .parent = &root_node,
    };
}

fn setupVfs() void {
    root_node = makeNode("/", .directory);
    file_node = makeNode("file", .file);
    file_node.stat.size = contents.len;
    dir_node = makeNode("dir", .directory);
    vfs.init(&root_node);
    read_calls = 0;
    lookup_calls = 0;
    last_offset = -1;
    last_read_length = 0;
    read_behavior = .normal;
}

fn lookup(directory: *vfs.Node, name: []const u8) vfs.LookupError!*vfs.Node {
    std.debug.assert(!arch.interrupts and !space.lock.held);
    std.debug.assert(directory.kind == .directory);
    lookup_calls += 1;
    if (std.mem.eql(u8, name, "file")) return &file_node;
    if (std.mem.eql(u8, name, "dir")) return &dir_node;
    // A maximal-length component exercises the terminating-NUL boundary.
    if (name.len == syscall.max_path - 2 and std.mem.allEqual(u8, name, 'x')) return &file_node;
    return error.FileNotFound;
}

fn readNode(node: *vfs.Node, buffer: []u8, offset: ubik.off_t) vfs.ReadError!usize {
    std.debug.assert(node == &file_node);
    std.debug.assert(sched.process.fds_lock.held and space.lock.held and !arch.interrupts);
    // The syscall must give VFS a kernel buffer, never the HHDM destination.
    const start = @intFromPtr(buffer.ptr);
    const backing_start = @intFromPtr(&backing);
    std.debug.assert(start + buffer.len <= backing_start or start >= backing_start + @sizeOf(@TypeOf(backing)));
    read_calls += 1;
    last_offset = offset;
    last_read_length = buffer.len;
    @memset(buffer, '!');
    switch (read_behavior) {
        .failure => return error.Unexpected,
        .invalid => return buffer.len + 1,
        .large => {
            if (offset < 0) return error.InvalidOffset;
            const position: usize = @intCast(offset);
            if (position >= syscall.max_read) return 0;
            const count = @min(buffer.len, syscall.max_read - position);
            for (buffer[0..count], position..) |*byte, i| byte.* = largeByte(i);
            return count;
        },
        .normal, .short => {},
    }
    if (offset < 0) return error.InvalidOffset;
    if (offset >= contents.len) return 0;
    const position: usize = @intCast(offset);
    const count = @min(buffer.len, @min(contents.len - position, if (read_behavior == .short) @as(usize, 2) else contents.len));
    @memcpy(buffer[0..count], contents[position..][0..count]);
    return count;
}

fn largeByte(position: usize) u8 {
    return @truncate((position / page) * 19 + position % 251);
}

test "read copies a full 64 KiB across distinct frames and preserves masked IRQs" {
    setup();
    const number = try openFile();
    writable();
    for (0..16) |i| {
        tables[3][i] = entry(&backing[i]);
        tables[3][i].writable = true;
    }
    file_node.stat.size = syscall.max_read;
    read_behavior = .large;
    arch.interrupts = false;
    try std.testing.expectEqual(@as(i64, syscall.max_read), syscall.read(number, address, syscall.max_read));
    try std.testing.expect(!arch.interrupts and !space.lock.held and !sched.process.fds_lock.held);
    try std.testing.expectEqual(@as(ubik.off_t, syscall.max_read), try offsetOf(number));
    try std.testing.expectEqual(@as(usize, 1), read_calls);
    for (backing, 0..) |bytes, i| {
        for (bytes, i * page..) |byte, position| try std.testing.expectEqual(largeByte(position), byte);
    }
    try std.testing.expectEqual(@as(i64, 0), syscall.close(number));
    try std.testing.expect(!arch.interrupts);
    arch.interrupts = true;
    try unlocked();
}

fn putPath(offset: usize, path: []const u8) void {
    for (path, 0..) |byte, i| backing[(offset + i) / page][(offset + i) % page] = byte;
    const end = offset + path.len;
    backing[end / page][end % page] = 0;
}

fn writable() void {
    tables[0][0].writable = true;
    tables[1][0].writable = true;
    tables[2][2].writable = true;
    for (&tables[3]) |*pte| pte.writable = true;
}

fn unlocked() !void {
    try std.testing.expect(!space.lock.held and !sched.process.fds_lock.held and arch.interrupts);
}

fn openFile() !u64 {
    putPath(0, "/file");
    const number = syscall.open(address, 0, 0);
    try std.testing.expect(number >= 3);
    @memset(&backing[0], 'A');
    @memset(&backing[1], 'B');
    try unlocked();
    return @intCast(number);
}

fn offsetOf(number: u64) !ubik.off_t {
    return (try sched.process.fds.get(number)).offset;
}

fn readFault(number: u64, pointer: u64, length: u64) !void {
    const before = backing;
    const offset = try offsetOf(number);
    const calls = read_calls;
    try std.testing.expectEqual(@as(i64, -14), syscall.read(number, pointer, length));
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(&backing));
    try std.testing.expectEqual(offset, try offsetOf(number));
    try std.testing.expectEqual(calls, read_calls);
    try unlocked();
}

test "open close ABI flags paths and borrowed pinned nodes" {
    setup();
    try std.testing.expectEqual(@as(u64, 0), syscall.Number.read);
    try std.testing.expectEqual(@as(u64, 2), syscall.Number.open);
    try std.testing.expectEqual(@as(u64, 3), syscall.Number.close);
    putPath(0, "/file");
    for ([_]u64{ 1, 2, 3, 0x101, 0x102 }) |flags|
        try std.testing.expectEqual(@as(i64, -30), syscall.open(address, flags, 0));
    for ([_]u64{ 4, 0x40, 0x200, std.math.maxInt(u64) - 3 }) |flags|
        try std.testing.expectEqual(@as(i64, -22), syscall.open(address, flags, 0));
    try std.testing.expectEqual(@as(usize, 0), lookup_calls);
    try std.testing.expect(sched.process.fds.isEmpty());
    try std.testing.expectEqual(@as(i64, 3), syscall.open(address, 0, std.math.maxInt(u64)));
    try std.testing.expect((try sched.process.fds.get(3)).node == &file_node);
    try std.testing.expectEqual(@as(usize, 7), file_node.refcount);
    try std.testing.expectEqual(@as(i64, 0), syscall.close(3));
    try std.testing.expectEqual(@as(usize, 7), file_node.refcount);
    for ([_]u64{ 0, 1, 2, 3, 35, std.math.maxInt(u64) }) |number|
        try std.testing.expectEqual(@as(i64, -9), syscall.close(number));
    const cases = .{
        .{ "", @as(i64, -22) },
        .{ "file", @as(i64, -22) },
        .{ "/missing", @as(i64, -2) },
        .{ "/dir/missing", @as(i64, -2) },
        .{ "/", @as(i64, -21) },
        .{ "/dir", @as(i64, -21) },
        .{ "/file/child", @as(i64, -20) },
        .{ "/file/", @as(i64, -20) },
    };
    inline for (cases) |case| {
        putPath(0, case[0]);
        try std.testing.expectEqual(case[1], syscall.open(address, 0, 0));
        try std.testing.expect(sched.process.fds.isEmpty());
        try unlocked();
    }
}

test "open copies cross-page paths and stops at bounded NUL" {
    setup();
    putPath(page - 2, "/file");
    try std.testing.expectEqual(@as(i64, 3), syscall.open(address + page - 2, 0, 0));
    try std.testing.expectEqual(@as(i64, 0), syscall.close(3));
    tables[3][1].present = false;
    try std.testing.expectEqual(@as(i64, -14), syscall.open(address + page - 2, 0, 0));
    putPath(page - 6, "/file");
    try std.testing.expectEqual(@as(i64, 3), syscall.open(address + page - 6, 0, 0));
    try std.testing.expectEqual(@as(i64, 0), syscall.close(3));
    @memset(&backing[0], 'x');
    backing[0][0] = '/';
    try std.testing.expectEqual(@as(i64, -36), syscall.open(address, 0, 0));
    backing[0][page - 1] = 0;
    try std.testing.expectEqual(@as(i64, 3), syscall.open(address, 0, 0));
    try std.testing.expectEqual(@as(i64, 0), syscall.close(3));
    // A NUL just outside the cap must not be consumed.
    tables[3][1].present = true;
    backing[0][page - 1] = 'x';
    backing[1][0] = 0;
    try std.testing.expectEqual(@as(i64, -36), syscall.open(address, 0, 0));
    for ([_]u64{ std.math.maxInt(u64), syscall.user_end, 0xffff800000000000, syscall.user_end - 1 }) |pointer|
        try std.testing.expectEqual(@as(i64, -14), syscall.open(pointer, 0, 0));
    try unlocked();
}

test "open requires present user source pages at every level but not writable" {
    for (0..4) |level| {
        const index: usize = if (level == 2) 2 else 0;
        setup();
        putPath(0, "/file");
        tables[level][index].present = false;
        try std.testing.expectEqual(@as(i64, -14), syscall.open(address, 0, 0));
        setup();
        putPath(0, "/file");
        tables[level][index].user = false;
        try std.testing.expectEqual(@as(i64, -14), syscall.open(address, 0, 0));
        try std.testing.expect(sched.process.fds.isEmpty());
        try std.testing.expectEqual(@as(usize, 0), lookup_calls);
        try unlocked();
    }
    for (0..3) |level| {
        setup();
        putPath(0, "/file");
        tables[level][if (level == 2) @as(usize, 2) else 0].rest_low |= 1 << 4;
        try std.testing.expectEqual(@as(i64, -14), syscall.open(address, 0, 0));
        try unlocked();
    }
}

test "descriptor table has 32 slots starting at three and reuses closed slots" {
    setup();
    putPath(0, "/file");
    for (0..32) |i|
        try std.testing.expectEqual(@as(i64, @intCast(i + 3)), syscall.open(address, 0, 0));
    try std.testing.expectEqual(@as(i64, -24), syscall.open(address, 0, 0));
    writable();
    try std.testing.expectEqual(@as(i64, 2), syscall.read(10, address + page, 2));
    try std.testing.expectEqual(@as(i64, 0), syscall.close(10));
    try std.testing.expectEqual(@as(i64, 10), syscall.open(address, 0, 0));
    try std.testing.expectEqual(@as(ubik.off_t, 0), try offsetOf(10));
    try std.testing.expectEqual(@as(i64, -24), syscall.open(address, 0, 0));
    for (3..35) |i| try std.testing.expectEqual(@as(i64, 0), syscall.close(i));
    try std.testing.expect(sched.process.fds.isEmpty());
    try unlocked();
}

test "read cross-page HHDM copy offsets EOF and independent opens" {
    setup();
    const first = try openFile();
    const second = try openFile();
    writable();
    try std.testing.expectEqual(@as(i64, 5), syscall.read(first, address + page - 2, 5));
    try std.testing.expectEqualStrings("he", backing[0][page - 2 ..]);
    try std.testing.expectEqualStrings("llo", backing[1][0..3]);
    try std.testing.expectEqual(@as(u8, 'A'), backing[0][page - 3]);
    try std.testing.expectEqual(@as(u8, 'B'), backing[1][3]);
    try std.testing.expectEqual(@as(usize, 1), read_calls);
    try std.testing.expectEqual(@as(ubik.off_t, 0), last_offset);
    try std.testing.expectEqual(@as(ubik.off_t, 5), try offsetOf(first));
    try std.testing.expectEqual(@as(ubik.off_t, 0), try offsetOf(second));
    try std.testing.expectEqual(@as(i64, 6), syscall.read(first, address, 20));
    try std.testing.expectEqualStrings(" world", backing[0][0..6]);
    try std.testing.expectEqual(@as(u8, 'A'), backing[0][6]);
    try std.testing.expectEqual(@as(ubik.off_t, 5), last_offset);
    const before = backing;
    try std.testing.expectEqual(@as(i64, 0), syscall.read(first, address, 20));
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(&backing));
    try std.testing.expectEqual(@as(ubik.off_t, 11), try offsetOf(first));
    try std.testing.expectEqual(@as(i64, 11), syscall.read(second, address, 20));
    try std.testing.expectEqualStrings(contents, backing[0][0..11]);
    try std.testing.expectEqual(@as(ubik.off_t, 0), last_offset);
    try std.testing.expectEqual(@as(usize, 4), read_calls);
    try unlocked();
}

test "read requires present user writable at every level and rejects huge pages" {
    for (0..4) |level| {
        for (0..3) |permission| {
            setup();
            const number = try openFile();
            writable();
            const pte = &tables[level][if (level == 2) @as(usize, 2) else 0];
            switch (permission) {
                0 => pte.present = false,
                1 => pte.user = false,
                2 => pte.writable = false,
                else => unreachable,
            }
            try readFault(number, address, 1);
        }
    }
    for (0..3) |level| {
        setup();
        const number = try openFile();
        writable();
        tables[level][if (level == 2) @as(usize, 2) else 0].rest_low |= 1 << 4;
        try readFault(number, address, 1);
    }
}

test "read validates the whole requested destination before even a short read or EOF" {
    for (0..3) |permission| {
        setup();
        const number = try openFile();
        writable();
        // Start from a nonzero offset to detect accidental advancement/reset.
        try std.testing.expectEqual(@as(i64, 1), syscall.read(number, address, 1));
        switch (permission) {
            0 => tables[3][1].present = false,
            1 => tables[3][1].user = false,
            2 => tables[3][1].writable = false,
            else => unreachable,
        }
        read_behavior = .short;
        try readFault(number, address + page - 2, 4);
        try readFault(number, address, page + 1);
        (try sched.process.fds.get(number)).offset = contents.len;
        try readFault(number, address + page - 2, 4);
    }
}

test "read bounds zero length bad descriptors and exact 64 KiB cap" {
    setup();
    const number = try openFile();
    writable();
    for ([_]u64{ std.math.maxInt(u64), syscall.user_end, 0xffff800000000000, syscall.user_end - 1 }) |pointer|
        try readFault(number, pointer, 2);
    try readFault(number, syscall.user_end - 1, 1);
    try std.testing.expectEqual(@as(i64, 0), syscall.read(number, std.math.maxInt(u64), 0));
    for ([_]u64{ 0, 1, 2, 4, 35, std.math.maxInt(u64) }) |bad| {
        try std.testing.expectEqual(@as(i64, -9), syscall.read(bad, address, 1));
        try std.testing.expectEqual(@as(i64, -9), syscall.read(bad, std.math.maxInt(u64), 0));
    }
    try std.testing.expectEqual(@as(i64, -22), syscall.read(number, address, syscall.max_read + 1));
    try std.testing.expectEqual(@as(usize, 0), read_calls);
    try std.testing.expectEqual(@as(ubik.off_t, 0), try offsetOf(number));
    // An exact page endpoint must not validate the following absent page.
    tables[3][1].present = false;
    try std.testing.expectEqual(@as(i64, 11), syscall.read(number, address, page));
    try std.testing.expectEqual(@as(usize, 1), read_calls);
    try std.testing.expectEqual(@as(usize, page), last_read_length);
    for (0..16) |i| {
        tables[3][i] = entry(&backing[i % 2]);
        tables[3][i].writable = true;
    }
    (try sched.process.fds.get(number)).offset = 0;
    try std.testing.expectEqual(@as(i64, 11), syscall.read(number, address, syscall.max_read));
    try std.testing.expectEqual(@as(usize, 2), read_calls);
    try std.testing.expectEqual(@as(usize, 65536), last_read_length);
    try std.testing.expectEqual(@as(i64, 0), syscall.close(number));
    try std.testing.expectEqual(@as(i64, -9), syscall.read(number, address, 1));
    try unlocked();
}

test "read copies only a short result and never copies errors or invalid results" {
    setup();
    const number = try openFile();
    writable();
    read_behavior = .short;
    try std.testing.expectEqual(@as(i64, 2), syscall.read(number, address + page - 1, 8));
    try std.testing.expectEqual(@as(u8, 'h'), backing[0][page - 1]);
    try std.testing.expectEqual(@as(u8, 'e'), backing[1][0]);
    try std.testing.expectEqual(@as(u8, 'B'), backing[1][1]);
    try std.testing.expectEqual(@as(ubik.off_t, 2), try offsetOf(number));
    const before = backing;
    inline for (.{ .failure, .invalid }) |behavior| {
        read_behavior = behavior;
        try std.testing.expectEqual(@as(i64, -5), syscall.read(number, address, 8));
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(&backing));
        try std.testing.expectEqual(@as(ubik.off_t, 2), try offsetOf(number));
        try std.testing.expectEqual(@as(ubik.off_t, 2), last_offset);
        try unlocked();
    }
    try std.testing.expectEqual(@as(usize, 3), read_calls);
}

test "int80 dispatch opens reads closes and encodes negative errno in 64 bits" {
    setup();
    putPath(0, "/file");
    var ctx: arch.Context = .{ .rax = 2, .rdi = address, .rsi = 0, .rdx = 0o777 };
    syscall.handle(&ctx);
    try std.testing.expectEqual(@as(u64, 3), ctx.rax);
    writable();
    ctx = .{ .rax = 0, .rdi = 3, .rsi = address + page, .rdx = 5 };
    syscall.handle(&ctx);
    try std.testing.expectEqual(@as(u64, 5), ctx.rax);
    try std.testing.expectEqualStrings("hello", backing[1][0..5]);
    ctx = .{ .rax = 3, .rdi = 3 };
    syscall.handle(&ctx);
    try std.testing.expectEqual(@as(u64, 0), ctx.rax);
    ctx = .{ .rax = 0, .rdi = 3, .rsi = address, .rdx = 1 };
    syscall.handle(&ctx);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -9))), ctx.rax);
    ctx = .{ .rax = 2, .rdi = address, .rsi = 2 };
    syscall.handle(&ctx);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -30))), ctx.rax);
    ctx = .{ .rax = 2, .rdi = std.math.maxInt(u64) };
    syscall.handle(&ctx);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -14))), ctx.rax);
    try unlocked();
}

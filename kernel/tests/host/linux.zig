//! Direct Linux syscall tests: no dispatch import or privileged instructions.
const std = @import("std");
const ubik = @import("ubik");
const testing = std.testing;
const memory = @import("../../linux/memory.zig");
const environment = @import("../../linux/environment.zig");
const user_memory = @import("../../user_memory.zig");
const State = @import("../../linux/state.zig").State;
const SignalAction = @import("../../linux/state.zig").SignalAction;
const fd = @import("../../fd.zig");
const io = @import("../../linux/io.zig");
const ramfs = @import("../../linux/ramfs.zig");
const signals = @import("../../linux/signals.zig");
const terminal = @import("../../linux/terminal.zig");
pub const vmm = @import("../../mm/vmm.zig");
pub const vfs = @import("../../vfs.zig");
pub const SpinLock = @import("lock").SpinLock;
var failing_allocator = testing.FailingAllocator.init(testing.allocator, .{});
pub const allocator = failing_allocator.allocator();
pub const time = struct {
    pub const realtime: ubik.timespec = .{};
    pub fn snapshot(_: enum { monotonic, realtime }) ubik.timespec {
        return .{};
    }
};
const page = pmm.page_size;
const base: u64 = 0x400000;
const heap: u64 = 0x800000;
const user_end: u64 = 0x800000000000;
const rw = ubik.PROT.READ | ubik.PROT.WRITE;
const private: ubik.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
const unmaskable: u64 = (1 << 8) | (1 << 18);

pub const arch = struct {
    var interrupts = true;
    var cr3: u64 = 0;
    // Match the x86-64 frame without importing IDT's exported assembly stub.
    // Guest regressions exercise the hardware frame and actual return path.
    pub const Context = extern struct {
        ds: u64,
        es: u64,
        rax: u64,
        rbx: u64,
        rcx: u64,
        rdx: u64,
        rsi: u64,
        rdi: u64,
        rbp: u64,
        r8: u64,
        r9: u64,
        r10: u64,
        r11: u64,
        r12: u64,
        r13: u64,
        r14: u64,
        r15: u64,
        vector: u64,
        error_code: u64,
        rip: u64,
        cs: u64,
        rflags: u64,
        rsp: u64,
        ss: u64,
    };
    pub const idt = struct {};
    pub const gdt = struct {
        pub const user_code = 0x18;
        pub const user_data = 0x20;
    };
    pub const cpu = struct {
        pub const fpu_storage_alignment = 64;
        pub const fpu_storage_size = 512;
        var image: [512]u8 = @splat(0);
        pub fn fpuSave(address: u64) void {
            @memcpy(@as([*]u8, @ptrFromInt(address))[0..512], &image);
        }
        pub fn fpuRestore(address: u64) void {
            @memcpy(&image, @as([*]const u8, @ptrFromInt(address))[0..512]);
        }
    };
    pub fn interruptState() bool {
        return interrupts;
    }
    var console_enabled = false;
    var receive: []const u8 = &.{};
    var transmitted: [8192]u8 = undefined;
    var transmitted_len: usize = 0;
    pub fn in(comptime T: type, port: u16) T {
        std.debug.assert(console_enabled and T == u8);
        if (port == 0x3fd) return 0x60 | @as(u8, if (receive.len != 0) 1 else 0);
        std.debug.assert(port == 0x3f8 and receive.len != 0);
        const byte = receive[0];
        receive = receive[1..];
        return byte;
    }
    pub fn out(comptime T: type, port: u16, byte: T) void {
        std.debug.assert(console_enabled and T == u8 and port == 0x3f8);
        transmitted[transmitted_len] = byte;
        transmitted_len += 1;
    }
    pub const apic = struct {
        pub const lapic_base = 0;
        pub fn timerStop() void {
            @panic("host tests must not enter the scheduler");
        }
        pub fn sendIPI(_: u32, _: struct { vector: u8, destination_shorthand: enum { self, all_including_self } = .all_including_self }) void {
            @panic("unexpected IPI");
        }
    };
    pub fn toggleInterrupts(enabled: bool) bool {
        const previous = interrupts;
        interrupts = enabled;
        return previous;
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
        // event.zig imports the production scheduler directly. No host thread
        // is installed: any accidental blocking wait fails instead of sleeping.
        current_thread: ?*@import("../../sched.zig").Thread = null,
        tlb_shootdown_cr3: u64 = 0,
        lapic_id: u32 = 0,
    };
    var storage: [1]Cpu = .{.{}};
    pub var cpus: []Cpu = &storage;
    pub fn thisCpu() *Cpu {
        return &cpus[0];
    }
};
pub const sched = struct {
    const Process = struct {
        addr_space: *vmm.AddressSpace,
        linux_state: ?*State,
        id: u32 = 42,
        user: u32 = 1001,
        group: u32 = 1002,
        fds_lock: SpinLock = .{},
        fds: fd.Table = .{},
        event: @import("../../event.zig").Event = .{},
    };
    const Thread = struct { process: *Process };
    var process: Process = undefined;
    var thread: Thread = .{ .process = &process };
    pub fn currentProcess() *Process {
        return &process;
    }
    pub fn linuxSignalPending() bool {
        const subject = process.linux_state.?;
        subject.signal_lock.lock();
        defer subject.signal_lock.unlock();
        return subject.pending & ~(subject.signal_mask & ~signals.unmaskable) != 0;
    }
    pub fn currentJobIdentity() struct { pgid: i32, sid: i32 } {
        return .{ .pgid = 42, .sid = 42 };
    }
    pub fn groupInSession(_: i64, _: i64) bool {
        return false;
    }
    pub fn signalGroup(_: i64, _: i64, _: u64) i64 {
        @panic("unexpected terminal signal");
    }
    pub fn yield() void {
        @panic("unexpected blocking console read");
    }
    pub fn currentThread() *Thread {
        return &thread;
    }
};
pub const pmm = struct {
    pub const page_size = 4096;
    var storage: [1024][page]u8 align(page) = undefined;
    var used: [1024]bool = @splat(false);
    var live: usize = 0;
    var fail = false;
    pub fn alloc(count: usize, comptime clear: bool) ?u64 {
        if (fail or count == 0) return null;
        var run: usize = 0;
        for (used, 0..) |busy, i| {
            run = if (busy) 0 else run + 1;
            if (run != count) continue;
            const first = i + 1 - count;
            @memset(used[first .. i + 1], true);
            live += count;
            const address = @intFromPtr(&storage[first]);
            if (clear) @memset(@as([*]u8, @ptrFromInt(address))[0 .. count * page], 0);
            return address;
        }
        return null;
    }
    pub fn free(address: u64, count: usize) void {
        std.debug.assert(address >= @intFromPtr(&storage) and address % page == 0);
        const first = (address - @intFromPtr(&storage)) / page;
        for (used[first .. first + count]) |*busy| {
            std.debug.assert(busy.*);
            busy.* = false;
        }
        live -= count;
    }
};

var kernel: vmm.AddressSpace = undefined;
var state: State = undefined;
var directory: vfs.Node = undefined;
var file: vfs.Node = undefined;
const nodes: vfs.Node.VTable = .{ .lookup = lookup };
fn lookup(node: *vfs.Node, name: []const u8) vfs.LookupError!*vfs.Node {
    if (node.kind != .directory) return error.NotDirectory;
    if (std.mem.eql(u8, name, "file")) return &file;
    return error.FileNotFound;
}
fn map(address: u64, count: usize, prot: i32) !u64 {
    const physical = pmm.alloc(count, true) orelse return error.OutOfMemory;
    errdefer pmm.free(physical, count);
    try sched.process.addr_space.mmapRange(address, physical, count * page, prot, private);
    return physical;
}
fn setup() !void {
    std.debug.assert(pmm.live == 0);
    failing_allocator = .init(testing.allocator, .{});
    pmm.fail = false;
    // Dirty free storage makes zero-fill assertions meaningful on every test.
    @memset(std.mem.asBytes(&pmm.storage), 0xa5);
    arch.interrupts = true;
    arch.cr3 = 0;
    smp.initialized = false;
    smp.storage = .{.{}};
    vmm.hhdm_offset = 0;
    kernel = .{ .pml4 = @ptrFromInt(pmm.alloc(1, true).?) };
    vmm.kaddr_space = &kernel;
    errdefer pmm.free(@intFromPtr(kernel.pml4), 1);
    state = .{ .brk_base = heap, .brk_current = heap, .brk_mapped = heap };
    sched.process = .{ .addr_space = try vmm.AddressSpace.init(), .linux_state = &state };
    errdefer sched.process.addr_space.deinit();
    _ = try map(base, 1, rw);
    try state.fds.initConsole();
    directory = .{ .name = &.{}, .context = &directory, .vtable = &nodes, .kind = .directory, .stat = std.mem.zeroes(ubik.Stat), .refcount = 0, .parent = &directory };
    file = .{ .name = &.{}, .context = &file, .vtable = &nodes, .kind = .file, .stat = std.mem.zeroes(ubik.Stat), .refcount = 0, .parent = &directory };
    file.stat = .{ .dev = 11, .ino = 22, .nlink = 3, .mode = ubik.S.IFREG | 0o640, .uid = 123, .gid = 456, .rdev = 77, .size = 513, .blksize = 512, .blocks = 2, .atim = .{ .sec = 101, .nsec = 102 }, .mtim = .{ .sec = 201, .nsec = 202 }, .ctim = .{ .sec = 301, .nsec = 302 }, .birthtim = .{} };
    vfs.init(&directory);
}
fn unlocked(lock: *SpinLock) !void {
    try testing.expect(lock.tryLock());
    lock.unlock();
}
fn released(enabled: bool) !void {
    try testing.expectEqual(enabled, arch.interrupts);
    try unlocked(&state.memory_lock);
    try unlocked(&state.signal_lock);
    try unlocked(&sched.process.fds_lock);
    try unlocked(&sched.process.addr_space.lock);
    try unlocked(&directory.lock);
    try unlocked(&file.lock);
}
fn teardown() void {
    released(true) catch @panic("IRQ or lock leak");
    pmm.fail = false;
    sched.process.fds.clear();
    state.deinit(allocator);
    ramfs.resetForTesting() catch @panic("live RAM file at fixture teardown");
    vfs.root_node = undefined;
    sched.process.addr_space.deinit();
    pmm.free(@intFromPtr(kernel.pml4), 1);
    testing.expectEqual(@as(usize, 0), pmm.live) catch @panic("physical page leak");
    for (pmm.used) |busy| std.debug.assert(!busy);
    testing.expect(arch.interrupts) catch @panic("teardown IRQ leak");
    // The shared runner checks std.testing.allocator after this teardown.
}
fn result(expected: i64, actual: i64) !void {
    try testing.expectEqual(expected, actual);
}
fn put(address: u64, value: anytype) !void {
    try user_memory.write(address, std.mem.asBytes(&value));
}
fn get(comptime T: type, address: u64) !T {
    var value: T = undefined;
    try user_memory.read(address, std.mem.asBytes(&value));
    return value;
}
fn string(value: []const u8) !void {
    try user_memory.write(base, value);
    try user_memory.write(base + value.len, "\x00");
}
fn zero(address: u64, count: usize) !void {
    var bytes: [page]u8 = undefined;
    var offset: usize = 0;
    while (offset < count) {
        const size = @min(page, count - offset);
        try user_memory.read(address + offset, bytes[0..size]);
        for (bytes[0..size]) |byte| try testing.expectEqual(@as(u8, 0), byte);
        offset += size;
    }
}

test "brk queries, zero-fills rounded growth, and shrinks without changing retained bytes" {
    try setup();
    defer teardown();
    try result(heap, memory.brk(0));
    try result(heap + page + 1, memory.brk(heap + page + 1));
    try testing.expectEqual(heap + 2 * page, state.brk_mapped);
    try zero(heap, 2 * page);
    try user_memory.write(heap, "keep");
    try result(heap + 1, memory.brk(heap + 1));
    try testing.expectEqual(heap + page, state.brk_mapped);
    try testing.expectEqualStrings("keep", &(try get([4]u8, heap)));
    try testing.expectError(error.Fault, user_memory.validate(heap + page, 1, false));
    try result(heap, memory.brk(heap));
}

test "brk invalid requests and physical OOM leave bookkeeping and mappings unchanged" {
    try setup();
    defer teardown();
    const live = pmm.live;
    for ([_]u64{ heap - 1, user_end, std.math.maxInt(u64), heap + 64 * 1024 * 1024 + 1 }) |address|
        try result(heap, memory.brk(address));
    pmm.fail = true;
    try result(heap, memory.brk(heap + page));
    pmm.fail = false;
    try testing.expectEqual(heap, state.brk_current);
    try testing.expectEqual(heap, state.brk_mapped);
    try testing.expectEqual(live, pmm.live);
    try testing.expectEqual(@as(usize, 1), sched.process.addr_space.mmap_ranges.items.len);
}

test "anonymous mmap rounds length, zeroes backing, and ignores fd" {
    try setup();
    defer teardown();
    const address = state.mmap_next;
    try result(@intCast(address), memory.mmap(0, page + 1, rw, 0x22, std.math.maxInt(u64), 0));
    try zero(address, 2 * page);
    try testing.expectEqual(address + 2 * page, state.mmap_next);
    try result(0, memory.munmap(address, page + 1));
}

test "mmap honors rounded free hints and falls back on occupied hints" {
    try setup();
    defer teardown();
    try result(0x600000, memory.mmap(0x600123, page, rw, 0x22, 0, 0));
    const next = state.mmap_next;
    try result(@intCast(next), memory.mmap(0x600000, page, rw, 0x22 | 0x4000 | 0x20000, 0, 0));
    try testing.expectEqualStrings(&@as([4]u8, @splat(0)), &(try get([4]u8, 0x600000)));
}

test "MAP_FIXED replaces backing and PROT_NONE retains ownership until unmap" {
    try setup();
    defer teardown();
    const before = pmm.live;
    try result(heap, memory.mmap(heap, page, rw, 0x32, 0, 0));
    try user_memory.write(heap, "old");
    const mapped = pmm.live;
    try result(heap, memory.mmap(heap, page, 0, 0x32, 0, 0));
    try testing.expectEqual(mapped, pmm.live);
    try testing.expectError(error.Fault, user_memory.validate(heap, 1, false));
    try result(heap, memory.mmap(heap, page, rw, 0x32, 0, 0));
    try zero(heap, page);
    try result(0, memory.munmap(heap, page));
    try testing.expectEqual(before, pmm.live);
}

test "fixed mmap OOM preserves old mapping and mmap cursor" {
    try setup();
    defer teardown();
    try user_memory.write(base, "old");
    const live = pmm.live;
    const next = state.mmap_next;
    pmm.fail = true;
    try result(-12, memory.mmap(base, page, rw, 0x32, 0, 0));
    pmm.fail = false;
    try testing.expectEqualStrings("old", &(try get([3]u8, base)));
    try testing.expectEqual(live, pmm.live);
    try testing.expectEqual(next, state.mmap_next);
}

test "mmap rejects unsupported flags protections offsets and invalid bounds" {
    try setup();
    defer teardown();
    const Case = struct { address: u64 = 0, length: u64 = page, prot: u64 = rw, flags: u64 = 0x22, offset: u64 = 0, err: i64 = -22 };
    const cases = [_]Case{
        .{ .length = 0 },                                .{ .length = std.math.maxInt(u64) }, .{ .prot = 8 },              .{ .prot = 6 },
        .{ .offset = 1 },                                .{ .flags = 0x21, .err = -95 },      .{ .flags = 2, .err = -95 }, .{ .flags = 0x100022, .err = -95 },
        .{ .flags = 0x32, .address = 1 },                .{ .flags = 0x32 },                  .{ .address = user_end },    .{ .address = user_end - page, .length = page + 1 },
        .{ .length = 64 * 1024 * 1024 + 1, .err = -12 },
    };
    const live = pmm.live;
    for (cases) |c| try result(c.err, memory.mmap(c.address, c.length, c.prot, c.flags, 0, c.offset));
    try testing.expectEqual(live, pmm.live);
}

test "munmap tolerates holes and rounds length without altering logical brk" {
    try setup();
    defer teardown();
    try result(heap + page, memory.brk(heap + page));
    try result(heap + 2 * page, memory.mmap(heap + 2 * page, page, rw, 0x32, 0, 0));
    try result(0, memory.munmap(heap, 2 * page + 1));
    try result(0, memory.munmap(heap, 3 * page));
    try testing.expectEqual(heap + page, state.brk_current);
    try testing.expectEqual(heap + page, state.brk_mapped);
    for ([_]u64{ heap, heap + page, heap + 2 * page }) |address|
        try testing.expectError(error.Fault, user_memory.validate(address, 1, false));
    try result(-22, memory.munmap(base + 1, page));
    try result(-22, memory.munmap(base, 0));
    try result(-22, memory.munmap(0, page));
    try result(-22, memory.munmap(user_end - page, page + 1));
    try result(-22, memory.munmap(base, std.math.maxInt(u64)));
}

test "stat emits the 144-byte Linux layout with exact offsets and zero padding" {
    try setup();
    defer teardown();
    try string("file");
    const out = base + 512;
    try user_memory.write(out, &@as([145]u8, @splat(0xcc)));
    try result(0, environment.stat(base, out));
    const bytes = try get([145]u8, out);
    const fields = [_]struct { offset: usize, value: u64 }{
        .{ .offset = 0, .value = 11 },    .{ .offset = 8, .value = 22 },   .{ .offset = 16, .value = 3 },
        .{ .offset = 40, .value = 77 },   .{ .offset = 48, .value = 513 }, .{ .offset = 56, .value = 512 },
        .{ .offset = 64, .value = 2 },    .{ .offset = 72, .value = 101 }, .{ .offset = 80, .value = 102 },
        .{ .offset = 88, .value = 201 },  .{ .offset = 96, .value = 202 }, .{ .offset = 104, .value = 301 },
        .{ .offset = 112, .value = 302 },
    };
    for (fields) |field| try testing.expectEqual(field.value, std.mem.readInt(u64, bytes[field.offset..][0..8], .little));
    try testing.expectEqual(@as(u32, ubik.S.IFREG | 0o640), std.mem.readInt(u32, bytes[24..28], .little));
    try testing.expectEqual(@as(u32, 123), std.mem.readInt(u32, bytes[28..32], .little));
    try testing.expectEqual(@as(u32, 456), std.mem.readInt(u32, bytes[32..36], .little));
    for (bytes[36..40]) |byte| try testing.expectEqual(@as(u8, 0), byte);
    for (bytes[120..144]) |byte| try testing.expectEqual(@as(u8, 0), byte);
    try testing.expectEqual(@as(u8, 0xcc), bytes[144]);
}

test "path normalizes relative dot dotdot repeated slashes and root traversal" {
    try setup();
    defer teardown();
    var buffer: [4096]u8 = undefined;
    for ([_][]const u8{ "file", "./file", "dir/../file", "/../../file", "//./file//" }) |name| {
        try string(name);
        try testing.expectEqualStrings("/file", try environment.path(base, &buffer));
        try result(0, environment.stat(base, base + 512));
    }
    try string(".././");
    try testing.expectEqualStrings("/", try environment.path(base, &buffer));
    try string("");
    try result(-2, environment.stat(base, base + 512));
    try string("missing");
    try result(-2, environment.stat(base, base + 512));
    try string("file/child");
    try result(-20, environment.stat(base, base + 512));
}

test "path bounds distinguish long strings small output buffers and bad pointers" {
    try setup();
    defer teardown();
    var buffer: [4096]u8 = undefined;
    try user_memory.write(base, &@as([page]u8, @splat('x')));
    try result(-36, environment.stat(base, base + 512));
    try user_memory.write(base + page - 1, "\x00");
    try testing.expectError(error.NameTooLong, environment.path(base, &buffer));
    try string("file");
    try testing.expectError(error.NameTooLong, environment.path(base, buffer[0..5]));
    try testing.expectEqualStrings("/file", try environment.path(base, buffer[0..6]));
    try testing.expectError(error.Fault, environment.path(0, &buffer));
}

test "stat and fstat reject bad copy pointers without partial output" {
    try setup();
    defer teardown();
    try string("file");
    const number = try state.fds.open("/file", 0, 0);
    try result(0, environment.fstat(number, base + 512));
    try result(0, environment.stat(base, base + 768));
    try testing.expectEqualSlices(u8, &(try get([144]u8, base + 512)), &(try get([144]u8, base + 768)));
    try result(-9, environment.fstat(35, base));
    try result(-14, environment.stat(0, base + 512));
    try result(-14, environment.stat(user_end, base + 512));
    for ([_]u64{ 0, user_end, base + page - 100 }) |out| {
        try result(-14, environment.stat(base, out));
        try result(-14, environment.fstat(number, out));
        try result(-14, environment.fstat(0, out));
    }
    try zero(base + page - 100, 100);
    for (0..3) |number_stdio| {
        try result(0, environment.fstat(number_stdio, base + 512));
        try testing.expectEqual(@as(u32, ubik.S.IFCHR | 0o666), try get(u32, base + 512 + 24));
    }
}

test "uname and getcwd copy exact terminated data and reject invalid destinations" {
    try setup();
    defer teardown();
    try result(0, environment.uname(base));
    const fields = try get([6][65]u8, base);
    for ([_][]const u8{ "Linux", "ubik", "0.1.0-ubik", "Ubik Linux ABI subset", "x86_64", "(none)" }, 0..) |name, i| {
        try testing.expectEqualStrings(name, fields[i][0..name.len]);
        for (fields[i][name.len..]) |byte| try testing.expectEqual(@as(u8, 0), byte);
    }
    try result(2, environment.getcwd(base, 2));
    try testing.expectEqualStrings("/\x00", &(try get([2]u8, base)));
    try result(-34, environment.getcwd(base, 1));
    for ([_]u64{ 0, user_end, base + page - 1 }) |out| {
        try result(-14, environment.uname(out));
        try result(-14, environment.getcwd(out, 2));
    }
    try zero(base + page - 1, 1);
}

test "credentials return process IDs and preflight all three outputs" {
    try setup();
    defer teardown();
    try result(0, environment.getresuid(base, base + 4, base + 8));
    try testing.expectEqual([3]u32{ 1001, 1001, 1001 }, try get([3]u32, base));
    try result(0, environment.getresgid(base, base + 4, base + 8));
    try testing.expectEqual([3]u32{ 1002, 1002, 1002 }, try get([3]u32, base));
    for (0..3) |bad| {
        var pointers = [_]u64{ base, base + 4, base + 8 };
        pointers[bad] = base + page - 2;
        const sentinel: [3]u32 = @splat(0xcccccccc);
        try put(base, sentinel);
        try result(-14, environment.getresuid(pointers[0], pointers[1], pointers[2]));
        try testing.expectEqual(sentinel, try get([3]u32, base));
        try result(-14, environment.getresgid(pointers[0], pointers[1], pointers[2]));
        try testing.expectEqual(sentinel, try get([3]u32, base));
    }
}

test "signal action queries updates aliases and strips KILL STOP from masks" {
    try setup();
    defer teardown();
    try result(0, environment.sigaction(10, 0, base, 8));
    try testing.expectEqual(SignalAction{}, try get(SignalAction, base));
    const action: SignalAction = .{ .handler = 0x1234, .flags = 0x04000000, .restorer = 0x5678, .mask = std.math.maxInt(u64) };
    try put(base, action);
    try result(0, environment.sigaction(10, base, base, 8));
    try testing.expectEqual(SignalAction{}, try get(SignalAction, base));
    var expected = action;
    expected.mask &= ~unmaskable;
    try testing.expectEqual(expected, state.actions[9]);
    try result(0, environment.sigaction(10, 0, base, 8));
    try testing.expectEqual(expected, try get(SignalAction, base));
    for ([_]u64{ 9, 19 }) |signal| try result(0, environment.sigaction(signal, 0, base, 8));
}

test "signal action rejects invalid flags sizes signals and faults without mutation" {
    try setup();
    defer teardown();
    const original: SignalAction = .{ .handler = 123, .mask = 4 };
    state.actions[9] = original;
    try put(base, SignalAction{ .handler = 456, .flags = 8 });
    try result(-22, environment.sigaction(10, base, base + 128, 8));
    try zero(base + 128, 32);
    try put(base, SignalAction{ .handler = 456 });
    for ([_]u64{ 0, 65, 9, 19 }) |signal| try result(-22, environment.sigaction(signal, base, 0, 8));
    try result(-22, environment.sigaction(10, base, 0, 16));
    try result(-14, environment.sigaction(10, user_end, base + 128, 8));
    try result(-14, environment.sigaction(10, base + page - 16, 0, 8));
    try result(-14, environment.sigaction(10, base, base + page - 16, 8));
    try testing.expectEqual(original, state.actions[9]);
    try zero(base + page - 16, 16);
}

test "signal mask block unblock set query alias and unmaskable filtering" {
    try setup();
    defer teardown();
    try put(base, @as(u64, 5) | unmaskable);
    try result(0, environment.sigprocmask(0, base, base, 8));
    try testing.expectEqual(@as(u64, 0), try get(u64, base));
    try testing.expectEqual(@as(u64, 5), state.signal_mask);
    try put(base, @as(u64, 1));
    try result(0, environment.sigprocmask(1, base, base + 16, 8));
    try testing.expectEqual(@as(u64, 5), try get(u64, base + 16));
    try testing.expectEqual(@as(u64, 4), state.signal_mask);
    try put(base, @as(u64, 2) | unmaskable);
    try result(0, environment.sigprocmask(2, base, 0, 8));
    try result(0, environment.sigprocmask(999, 0, base, 8));
    try testing.expectEqual(@as(u64, 2), try get(u64, base));
}

test "signal mask invalid operation size and copy faults do not commit" {
    try setup();
    defer teardown();
    state.signal_mask = 4;
    try put(base, @as(u64, 2));
    try result(-22, environment.sigprocmask(3, base, 0, 8));
    try result(-22, environment.sigprocmask(0, base, 0, 16));
    try result(-14, environment.sigprocmask(0, user_end, base + 16, 8));
    try zero(base + 16, 8);
    try result(-14, environment.sigprocmask(0, base, base + page - 4, 8));
    try result(-14, environment.sigprocmask(0, base + page - 4, 0, 8));
    try testing.expectEqual(@as(u64, 4), state.signal_mask);
    try zero(base + page - 4, 4);
}

test "prlimit queries supported fixed bounds and rejects updates pid resource and copy faults" {
    try setup();
    defer teardown();
    const cases = [_]struct { resource: u64, bound: u64 }{
        .{ .resource = 2, .bound = 64 * 1024 * 1024 },
        .{ .resource = 3, .bound = @import("../../user_stack.zig").size },
        .{ .resource = 4, .bound = 0 },
        .{ .resource = 6, .bound = 1024 },
        .{ .resource = 7, .bound = 64 },
        .{ .resource = 9, .bound = 256 * 1024 * 1024 },
    };
    for (cases) |c| {
        try result(0, environment.prlimit(0, c.resource, 0, base));
        try testing.expectEqual([2]u64{ c.bound, c.bound }, try get([2]u64, base));
        try result(0, environment.prlimit(sched.process.id, c.resource, 0, 0));
    }
    const previous = try get([2]u64, base);
    try result(-1, environment.prlimit(0, 7, base, base));
    try result(-1, environment.prlimit(0, 7, user_end, base));
    try result(-3, environment.prlimit(43, 7, 0, base));
    try result(-22, environment.prlimit(0, 99, 0, base));
    try testing.expectEqual(previous, try get([2]u64, base));
    try result(-14, environment.prlimit(0, 7, 0, base + page - 8));
    try zero(base + page - 8, 8);
}

test "syscalls preserve disabled IRQ state and release every exposed lock" {
    try setup();
    defer teardown();
    arch.interrupts = false;
    defer arch.interrupts = true;
    try result(heap, memory.brk(0));
    try result(heap, memory.mmap(heap, page, rw, 0x32, 0, 0));
    try result(0, memory.munmap(heap, page));
    try result(-14, environment.fstat(0, user_end));
    try result(-9, environment.fstat(35, base));
    try result(0, environment.sigaction(10, 0, base, 8));
    try result(-14, environment.sigaction(10, user_end, 0, 8));
    try result(0, environment.sigprocmask(0, 0, base, 8));
    try result(-14, environment.sigprocmask(0, user_end, 0, 8));
    try released(false);
}

fn expectRead(open_file: *io.OpenFile, expected: []const u8) !void {
    var buffer: [io.max_chunk]u8 = undefined;
    const count = try open_file.read(buffer[0..expected.len]);
    try testing.expectEqual(expected.len, count);
    try testing.expectEqualSlices(u8, expected, buffer[0..count]);
}

test "Linux dup shares offsets and status flags but not descriptor cloexec" {
    try setup();
    defer teardown();
    const table = &state.fds;
    const original = try table.open("/tmp/shared", io.O.CREAT | io.O.RDWR | io.O.CLOEXEC, 0o640);
    const pin = try table.acquire(original);
    defer pin.release();
    try testing.expectEqual(@as(usize, 6), try pin.write("abcdef"));
    _ = try pin.seek(0, 0);
    const duplicate = try table.dup(original, 10, false);
    try testing.expectEqual(@as(u64, 10), duplicate);
    const other = try table.acquire(duplicate);
    defer other.release();
    try testing.expect(pin == other);
    try expectRead(pin, "ab");
    try expectRead(other, "cd");
    try result(1, try table.fcntl(original, 1, 0));
    try result(0, try table.fcntl(duplicate, 1, 0));
    try result(0, try table.fcntl(duplicate, 4, io.O.APPEND | io.O.NONBLOCK | io.O.WRONLY));
    try result(io.O.RDWR | io.O.APPEND | io.O.NONBLOCK, try table.fcntl(original, 3, 0));
    try testing.expectEqual(original, try table.dup2(original, original, false));
    try result(1, try table.fcntl(original, 1, 0));
    const exec_dup: u64 = @intCast(try table.fcntl(original, 1030, 20));
    try result(1, try table.fcntl(exec_dup, 1, 0));
    const replacement = try table.open("/tmp/replaced", io.O.CREAT | io.O.RDWR, 0o600);
    try testing.expectEqual(replacement, try table.dup2(original, replacement, false));
    try result(0, try table.fcntl(replacement, 1, 0));
    try testing.expectEqual(@as(usize, 6), pin.refs.load(.acquire));
    table.closeExec();
    try testing.expectError(error.BadFileDescriptor, table.acquire(original));
    try testing.expectError(error.BadFileDescriptor, table.acquire(exec_dup));
    try testing.expectEqual(@as(usize, 4), pin.refs.load(.acquire));
    table.closeAll();
    try testing.expectEqual(@as(usize, 2), pin.refs.load(.acquire));
    try expectRead(other, "ef");
    try unlocked(&table.lock);
    try unlocked(&pin.lock);
}

test "Linux clone replaces destination refs and preserves shared descriptions" {
    try setup();
    defer teardown();
    var child: io.Table = .{};
    defer child.closeAll();
    const original = try state.fds.open("/tmp/clone", io.O.CREAT | io.O.RDWR | io.O.CLOEXEC, 0o600);
    const pin = try state.fds.acquire(original);
    defer pin.release();
    _ = try pin.write("clone");
    _ = try pin.seek(0, 0);
    const replaced = try child.open("/tmp/old-child", io.O.CREAT | io.O.RDWR, 0o600);
    const old_pin = try child.acquire(replaced);
    defer old_pin.release();
    state.fds.cloneInto(&child);
    try testing.expectEqual(@as(usize, 1), old_pin.refs.load(.acquire));
    try testing.expectEqual(@as(usize, 3), pin.refs.load(.acquire));
    state.fds.cloneInto(&state.fds);
    try testing.expectEqual(@as(usize, 3), pin.refs.load(.acquire));
    try result(1, try child.fcntl(original, 1, 0));
    const child_pin = try child.acquire(original);
    defer child_pin.release();
    try testing.expect(child_pin == pin);
    try expectRead(child_pin, "cl");
    try expectRead(pin, "on");
    state.fds.closeAll();
    try testing.expectEqual(@as(usize, 3), pin.refs.load(.acquire));
    child.closeExec();
    try testing.expectError(error.BadFileDescriptor, child.acquire(original));
    try testing.expectEqual(@as(usize, 2), pin.refs.load(.acquire));
    try expectRead(child_pin, "e");
    try unlocked(&child.lock);
}

test "Linux nonblocking pipe full atomic writes partial writes and ring wrap" {
    try setup();
    defer teardown();
    var descriptors: [2]u64 = undefined;
    try state.fds.pipe(&descriptors, io.O.NONBLOCK | io.O.CLOEXEC);
    const reader = try state.fds.acquire(descriptors[0]);
    defer reader.release();
    const writer = try state.fds.acquire(descriptors[1]);
    defer writer.release();
    try result(1, try state.fds.fcntl(descriptors[0], 1, 0));
    try result(1, try state.fds.fcntl(descriptors[1], 1, 0));
    var buffer: [io.PIPE_BUF + 1]u8 = @splat(0xa5);
    try testing.expectError(error.WouldBlock, reader.read(buffer[0..1]));
    try testing.expectEqual(@as(usize, 0), try reader.read(buffer[0..0]));
    try testing.expectError(error.BadFileDescriptor, writer.read(buffer[0..1]));
    try testing.expectError(error.BadFileDescriptor, reader.write("x"));
    try testing.expectError(error.IllegalSeek, reader.seek(0, 0));
    try testing.expectEqual(@as(usize, io.PIPE_BUF), try writer.write(buffer[0..io.PIPE_BUF]));
    try testing.expectError(error.WouldBlock, writer.write("x"));
    try testing.expectEqual(@as(usize, 1), try reader.read(buffer[0..1]));
    try testing.expectEqual(@as(u8, 0xa5), buffer[0]);
    // An atomic write must not consume the one free byte on failure.
    try testing.expectError(error.WouldBlock, writer.write("xy"));
    @memset(&buffer, 0x5a);
    try testing.expectEqual(@as(usize, 1), try writer.write(&buffer));
    try testing.expectEqual(@as(usize, io.PIPE_BUF), try reader.read(&buffer));
    for (buffer[0 .. io.PIPE_BUF - 1]) |byte| try testing.expectEqual(@as(u8, 0xa5), byte);
    try testing.expectEqual(@as(u8, 0x5a), buffer[io.PIPE_BUF - 1]);
    try testing.expectError(error.WouldBlock, reader.read(buffer[0..1]));
    try testing.expectEqual(@as(usize, 4), try writer.write("wrap"));
    try expectRead(reader, "wrap");
    try unlocked(&reader.lock);
    try unlocked(&writer.lock);
    try unlocked(&reader.backing.pipe_read.lock);
    try testing.expect(arch.interrupts);
}

test "Linux pipe operation pins delay EOF and EPIPE after descriptor close" {
    try setup();
    defer teardown();
    var descriptors: [2]u64 = undefined;
    try state.fds.pipe(&descriptors, io.O.NONBLOCK);
    const reader = try state.fds.acquire(descriptors[0]);
    defer reader.release();
    const writer = try state.fds.acquire(descriptors[1]);
    var writer_owned = true;
    defer if (writer_owned) writer.release();
    const duplicate = try state.fds.dup(descriptors[1], 0, false);
    try state.fds.close(descriptors[1]);
    try state.fds.close(duplicate);
    try testing.expectEqual(@as(usize, 1), writer.refs.load(.acquire));
    var byte: [1]u8 = undefined;
    try testing.expectError(error.WouldBlock, reader.read(&byte));
    try testing.expectEqual(@as(usize, 1), try writer.write("x"));
    writer.release();
    writer_owned = false;
    try expectRead(reader, "x");
    try testing.expectEqual(@as(usize, 0), try reader.read(&byte));

    var second: [2]u64 = undefined;
    try state.fds.pipe(&second, io.O.NONBLOCK);
    const read_pin = try state.fds.acquire(second[0]);
    var read_owned = true;
    defer if (read_owned) read_pin.release();
    const write_pin = try state.fds.acquire(second[1]);
    defer write_pin.release();
    try state.fds.close(second[0]);
    try state.fds.close(second[1]);
    try testing.expectEqual(@as(usize, 1), try write_pin.write("y"));
    try expectRead(read_pin, "y");
    read_pin.release();
    read_owned = false;
    try testing.expectError(error.BrokenPipe, write_pin.write("z"));
    try testing.expectEqual(@as(usize, 0), try write_pin.write(""));
    try unlocked(&write_pin.backing.pipe_write.lock);
}

test "RAM files zero gaps including retained storage after truncate and append at EOF" {
    try setup();
    defer teardown();
    const original = try state.fds.open("/tmp/data", io.O.CREAT | io.O.EXCL | io.O.RDWR, 0o1640);
    const pin = try state.fds.acquire(original);
    defer pin.release();
    _ = try pin.write("secret");
    _ = try pin.seek(10, 0);
    _ = try pin.write("Z");
    _ = try pin.seek(0, 0);
    try expectRead(pin, "secret\x00\x00\x00\x00Z");
    const before = try pin.stat();
    try testing.expectEqual(@as(i64, 11), before.size);
    try testing.expectEqual(@as(ubik.mode_t, ubik.S.IFREG | 0o640), before.mode);
    try testing.expectError(error.FileExists, state.fds.open("/tmp/data", io.O.CREAT | io.O.EXCL | io.O.RDWR, 0));
    const truncated = try state.fds.open("/tmp/data", io.O.RDWR | io.O.TRUNC, 0);
    const trunc_pin = try state.fds.acquire(truncated);
    defer trunc_pin.release();
    try testing.expectEqual(@as(i64, 11), try pin.seek(0, 1));
    try testing.expectEqual(@as(i64, 0), (try pin.stat()).size);
    _ = try trunc_pin.seek(4, 0);
    _ = try trunc_pin.write("T");
    _ = try pin.seek(0, 0);
    try expectRead(pin, "\x00\x00\x00\x00T");
    const append_fd = try state.fds.open("/tmp/data", io.O.RDWR | io.O.APPEND, 0);
    const append_pin = try state.fds.acquire(append_fd);
    defer append_pin.release();
    _ = try append_pin.seek(0, 0);
    _ = try append_pin.write("A");
    try testing.expectEqual(@as(i64, 6), try append_pin.seek(0, 1));
    _ = try trunc_pin.write("B");
    _ = try append_pin.seek(0, 0);
    _ = try append_pin.write("C");
    _ = try pin.seek(0, 0);
    try expectRead(pin, "\x00\x00\x00\x00TBC");
    try testing.expectEqual(before.ino, (try ramfs.statPath("/tmp/data")).ino);
    _ = try pin.seek(ramfs.max_size, 0);
    try testing.expectError(error.FileTooBig, pin.write("x"));
    try testing.expectEqual(@as(i64, ramfs.max_size), try pin.seek(0, 1));
    try testing.expectEqual(@as(i64, 7), (try pin.stat()).size);
}

test "RAM fixture reset refuses descriptors and operation pins without partial cleanup" {
    try setup();
    defer teardown();
    const live = try state.fds.open("/tmp/live", io.O.CREAT | io.O.RDWR, 0o600);
    const pin = try state.fds.acquire(live);
    var owned = true;
    defer if (owned) pin.release();
    _ = try pin.write("kept");
    const idle = try ramfs.open("/tmp/idle", true, false, 0o600);
    const idle_ino = idle.ino;
    idle.release();
    try testing.expectError(error.Busy, ramfs.resetForTesting());
    try testing.expectEqual(idle_ino, (try ramfs.statPath("/tmp/idle")).ino);
    try state.fds.close(live);
    try testing.expectError(error.Busy, ramfs.resetForTesting());
    _ = try pin.seek(0, 0);
    try expectRead(pin, "kept");
    pin.release();
    owned = false;
    // Also close the fixture's console descriptors before resetting.
    state.fds.closeAll();
    try ramfs.resetForTesting();
    try ramfs.resetForTesting();
    try testing.expectError(error.FileNotFound, ramfs.open("/tmp/live", false, false, 0));
    try testing.expectError(error.FileNotFound, ramfs.open("/tmp/idle", false, false, 0));
}

fn heapLive() usize {
    return failing_allocator.allocated_bytes - failing_allocator.freed_bytes;
}

fn failAfter(successes: usize) void {
    failing_allocator.fail_index = failing_allocator.alloc_index + successes;
    failing_allocator.has_induced_failure = false;
}

fn allowAllocations() void {
    failing_allocator.fail_index = std.math.maxInt(usize);
}

test "Linux open pipe and console allocation failures reclaim unpublished ownership" {
    try setup();
    defer teardown();
    const slots = state.fds.slots;
    const live = heapLive();
    // OpenFile, RAM File, and owned basename must all precede publication.
    for (0..3) |budget| {
        {
            failAfter(budget);
            defer allowAllocations();
            try testing.expectError(error.OutOfMemory, state.fds.open("/tmp/oom", io.O.CREAT | io.O.RDWR, 0o600));
            try testing.expect(failing_allocator.has_induced_failure);
        }
        try testing.expectEqualDeep(slots, state.fds.slots);
        try testing.expectEqual(live, heapLive());
        try testing.expectError(error.FileNotFound, ramfs.open("/tmp/oom", false, false, 0));
        try unlocked(&state.fds.lock);
    }
    for (0..3) |budget| {
        var descriptors: [2]u64 = .{ 123, 456 };
        {
            failAfter(budget);
            defer allowAllocations();
            try testing.expectError(error.OutOfMemory, state.fds.pipe(&descriptors, io.O.NONBLOCK));
            try testing.expect(failing_allocator.has_induced_failure);
        }
        try testing.expectEqual([2]u64{ 123, 456 }, descriptors);
        try testing.expectEqualDeep(slots, state.fds.slots);
        try testing.expectEqual(live, heapLive());
        var console: io.Table = .{};
        defer console.closeAll();
        {
            failAfter(budget);
            defer allowAllocations();
            try testing.expectError(error.OutOfMemory, console.initConsole());
            try testing.expect(failing_allocator.has_induced_failure);
        }
        for (console.slots) |slot| try testing.expect(slot == null);
        try testing.expectEqual(live, heapLive());
        try unlocked(&console.lock);
    }
    const descriptor = try state.fds.open("/tmp/oom", io.O.CREAT | io.O.RDWR, 0o600);
    const pin = try state.fds.acquire(descriptor);
    defer pin.release();
    try testing.expectEqual(@as(u64, 0x100000), pin.backing.ram.ino);
}

test "RAM growth OOM preserves data capacity size offset and locks" {
    try setup();
    defer teardown();
    const descriptor = try state.fds.open("/tmp/growth", io.O.CREAT | io.O.RDWR, 0o600);
    const pin = try state.fds.acquire(descriptor);
    defer pin.release();
    const bytes: [io.max_chunk]u8 = @splat(0xa5);
    _ = try pin.write(&bytes);
    const ram = pin.backing.ram;
    const old_data = ram.data;
    const live = heapLive();
    {
        failAfter(0);
        defer allowAllocations();
        try testing.expectError(error.OutOfMemory, pin.write("x"));
        try testing.expect(failing_allocator.has_induced_failure);
    }
    try testing.expectEqual(live, heapLive());
    try testing.expect(ram.data.ptr == old_data.ptr);
    try testing.expectEqual(old_data.len, ram.data.len);
    try testing.expectEqual(@as(i64, io.max_chunk), (try pin.stat()).size);
    try testing.expectEqual(@as(i64, io.max_chunk), try pin.seek(0, 1));
    _ = try pin.seek(0, 0);
    try expectRead(pin, &bytes);
    // Even an existing-file TRUNC open must allocate its description first.
    {
        failAfter(0);
        defer allowAllocations();
        try testing.expectError(error.OutOfMemory, state.fds.open("/tmp/growth", io.O.RDWR | io.O.TRUNC, 0));
    }
    try testing.expectEqual(@as(i64, io.max_chunk), (try pin.stat()).size);
    try testing.expectEqual(@as(usize, 1), try pin.write("x"));
    try testing.expectEqual(@as(i64, io.max_chunk + 1), (try pin.stat()).size);
    try unlocked(&ram.lock);
    try unlocked(&pin.lock);
    try unlocked(&state.fds.lock);
}

test "Linux full descriptor table leaves pipe output and truncate target unchanged" {
    try setup();
    defer teardown();
    const descriptor = try state.fds.open("/tmp/full", io.O.CREAT | io.O.RDWR, 0o600);
    const pin = try state.fds.acquire(descriptor);
    defer pin.release();
    _ = try pin.write("keep");
    // Leave only one slot: pipe must not publish just its read endpoint.
    while (true) {
        const duplicate = try state.fds.dup(descriptor, 0, false);
        if (duplicate == io.max_open - 2) break;
    }
    var descriptors: [2]u64 = .{ 123, 456 };
    const slots = state.fds.slots;
    const live = heapLive();
    try testing.expectError(error.NoDescriptors, state.fds.pipe(&descriptors, io.O.NONBLOCK));
    try testing.expectEqual([2]u64{ 123, 456 }, descriptors);
    try testing.expectEqualDeep(slots, state.fds.slots);
    try testing.expectEqual(live, heapLive());
    _ = try state.fds.dup(descriptor, 0, false);
    try testing.expectError(error.NoDescriptors, state.fds.open("/tmp/full", io.O.RDWR | io.O.TRUNC, 0));
    try testing.expectEqual(live, heapLive());
    try testing.expectError(error.NoDescriptors, state.fds.dup(descriptor, 0, false));
    _ = try pin.seek(0, 0);
    try expectRead(pin, "keep");
    try unlocked(&state.fds.lock);
}

fn signalBit(signal: u7) u64 {
    return @as(u64, 1) << @intCast(signal - 1);
}

test "standard signals coalesce and ignored CHLD is discarded" {
    var subject: State = .{};
    try testing.expectEqual(@as(i64, 0), signals.post(&subject, 10, .{ .pid = 42 }));
    try testing.expectEqual(@as(i64, 0), signals.post(&subject, 10, .{ .pid = 43 }));
    try testing.expectEqual(signalBit(10), subject.pending);
    try testing.expectEqual(@as(i32, 42), subject.pending_info[9].pid);
    signals.postChildExit(&subject, 12, 0, 7);
    try testing.expectEqual(signalBit(10), subject.pending);
    subject.actions[16].handler = 0x400000;
    signals.postChildExit(&subject, 12, 123, 7);
    try testing.expectEqual(signalBit(10) | signalBit(17), subject.pending);
    try testing.expectEqual(@as(i32, 1), subject.pending_info[16].code);
    try testing.expectEqual(@as(i32, 7), subject.pending_info[16].status);
    try testing.expectEqual(@as(i64, -95), signals.post(&subject, 32, .{}));
    try testing.expectEqual(@as(i64, -22), signals.post(&subject, 65, .{}));
    try testing.expectEqual(@as(i64, 0), signals.post(&subject, 0, .{}));
    _ = signals.post(&subject, 19, .{});
    try testing.expect(subject.pending & signalBit(19) != 0);
    _ = signals.post(&subject, 18, .{});
    try testing.expectEqual(@as(u64, 0), subject.pending & signalBit(19));
    _ = signals.post(&subject, 20, .{});
    try testing.expectEqual(@as(u64, 0), subject.pending & signalBit(18));
}

test "fork copies active FP snapshots but not pending signals; exec keeps pending" {
    var subject: State = .{};
    defer subject.deinit(testing.allocator);
    const fpu = try testing.allocator.alignedAlloc(u8, .fromByteUnits(64), 512);
    @memset(fpu, 0x5a);
    subject.signal_frames[0] = .{ .address = 0x100000, .fpu = fpu };
    subject.signal_depth = 1;
    subject.signal_mask = signalBit(10);
    subject.pending = signalBit(12);
    subject.pending_info[11] = .{ .signo = 12, .pid = 42 };
    subject.actions[9] = .{ .handler = 0x400000 };
    subject.actions[11] = .{ .handler = 1 };
    const child = try subject.forkCopy(testing.allocator);
    defer {
        child.deinit(testing.allocator);
        testing.allocator.destroy(child);
    }
    try testing.expectEqual(@as(u64, 0), child.pending);
    try testing.expectEqual(subject.signal_mask, child.signal_mask);
    try testing.expectEqual(@as(usize, 1), child.signal_depth);
    try testing.expect(child.signal_frames[0].fpu.?.ptr != fpu.ptr);
    try testing.expectEqualSlices(u8, fpu, child.signal_frames[0].fpu.?);
    var next: State = .{};
    signals.execTransferLocked(&subject, &next);
    try testing.expectEqual(subject.pending, next.pending);
    try testing.expectEqual(@as(i32, 42), next.pending_info[11].pid);
    try testing.expectEqual(@as(u64, 0), next.actions[9].handler);
    try testing.expectEqual(@as(u64, 1), next.actions[11].handler);
    try testing.expectEqual(@as(usize, 0), next.signal_depth);
}

fn signalContext() arch.Context {
    var ctx = std.mem.zeroes(arch.Context);
    ctx.cs = arch.gdt.user_code | 3;
    ctx.ss = arch.gdt.user_data | 3;
    ctx.rsp = base + page;
    ctx.rip = base;
    ctx.rflags = 0x202;
    ctx.rax = 123;
    return ctx;
}

fn armSignal() void {
    state.actions[9] = .{ .handler = base + 64, .restorer = base + 128, .flags = signals.SA_RESTORER | signals.SA_SIGINFO };
    _ = signals.post(&state, 10, .{ .pid = 42 });
}

test "Linux signal delivery preserves red zone registers FP state and return masks" {
    try setup();
    defer teardown();
    var ctx = signalContext();
    const original = ctx;
    @memset(&arch.cpu.image, 0x5a);
    state.signal_mask = signalBit(12);
    state.return_mask = signalBit(14);
    armSignal();
    try testing.expectEqual(signals.Delivery.handler, signals.deliver(&ctx));
    try testing.expectEqual(@as(u64, 8), ctx.rsp % 16);
    try testing.expect(ctx.rsp + @sizeOf(signals.RtFrame) <= original.rsp - 128);
    try testing.expectEqual(base + 64, ctx.rip);
    try testing.expectEqual(@as(u64, 10), ctx.rdi);
    const frame = try get(signals.RtFrame, ctx.rsp);
    try testing.expectEqual(@as(i32, 42), frame.info.pid);
    try testing.expectEqual(signalBit(14), frame.uc.mask);
    try testing.expectEqual(original.rax, frame.uc.mcontext.rax);
    try testing.expect(state.return_mask == null);
    @memset(&arch.cpu.image, 0xff);
    ctx.rsp += 8;
    try testing.expect(signals.rt_sigreturn(&ctx));
    try testing.expectEqual(original.rip, ctx.rip);
    try testing.expectEqual(original.rsp, ctx.rsp);
    try testing.expectEqual(original.rax, ctx.rax);
    try testing.expectEqual(signalBit(14), state.signal_mask);
    for (arch.cpu.image) |byte| try testing.expectEqual(@as(u8, 0x5a), byte);
    try testing.expectEqual(@as(usize, 0), state.signal_depth);
}

test "Linux sigreturn rejects bad frame identity selectors canonical addresses and FP pointers" {
    try setup();
    defer teardown();
    var ctx = signalContext();
    armSignal();
    try testing.expectEqual(signals.Delivery.handler, signals.deliver(&ctx));
    const address = ctx.rsp;
    const frame = try get(signals.RtFrame, address);
    ctx.rsp += 16;
    try testing.expect(!signals.rt_sigreturn(&ctx));
    ctx.rsp = address + 8;
    inline for (.{ "cs", "ss", "fs", "gs", "rip", "rsp", "fpstate" }) |field| {
        var corrupt = frame;
        @field(corrupt.uc.mcontext, field) = switch (field[0]) {
            'r' => user_end,
            'f' => 1,
            'g' => 1,
            else => 8,
        };
        try put(address, corrupt);
        try testing.expect(!signals.rt_sigreturn(&ctx));
        try testing.expectEqual(@as(usize, 1), state.signal_depth);
    }
    var privileged = frame;
    privileged.uc.mcontext.rflags = std.math.maxInt(u64);
    try put(address, privileged);
    try testing.expect(signals.rt_sigreturn(&ctx));
    try testing.expectEqual(@as(u64, 0), ctx.rflags & ((3 << 12) | (1 << 14) | (1 << 17) | (1 << 19) | (1 << 20)));
    try testing.expectEqual(@as(u64, 0x202), ctx.rflags & 0x202);
}

fn consoleSetup() !void {
    arch.console_enabled = true;
    arch.receive = &.{};
    arch.transmitted_len = 0;
    try put(base, terminal.Termios{});
    try result(0, terminal.ioctl(terminal.TCSETSF, base));
}

fn consoleTeardown() void {
    arch.receive = &.{};
    put(base, terminal.Termios{}) catch unreachable;
    std.debug.assert(terminal.ioctl(terminal.TCSETSF, base) == 0);
    arch.console_enabled = false;
}

test "Linux signal delivery OOM and unmapped stack leave no private snapshot" {
    try setup();
    defer teardown();
    var ctx = signalContext();
    armSignal();
    failAfter(0);
    try testing.expectEqual(signals.Delivery{ .fatal = 11 }, signals.deliver(&ctx));
    allowAllocations();
    try testing.expectEqual(@as(usize, 0), state.signal_depth);
    try testing.expectEqual(base, ctx.rip);
    armSignal();
    ctx.rsp = base + 2 * page;
    try testing.expectEqual(signals.Delivery{ .fatal = 11 }, signals.deliver(&ctx));
    try testing.expectEqual(@as(usize, 0), state.signal_depth);
}

test "Linux pselect checks descriptor sets faults zero timeout and temporary masks" {
    try setup();
    defer teardown();
    const wait = @import("../../linux/wait.zig");
    var numbers: [2]u64 = undefined;
    try state.fds.pipe(&numbers, io.O.NONBLOCK);
    const reader = try state.fds.acquire(numbers[0]);
    defer reader.release();
    const writer = try state.fds.acquire(numbers[1]);
    defer writer.release();
    const interest = @as(u64, 1) << @intCast(numbers[0]);
    try put(base, interest);
    try put(base + 64, ubik.timespec{});
    try result(0, wait.pselect(numbers[1] + 1, base, 0, 0, base + 64, 0));
    try testing.expectEqual(@as(u64, 0), try get(u64, base));
    _ = try writer.write("x");
    try put(base, interest);
    try result(1, wait.pselect(numbers[1] + 1, base, 0, 0, 0, 0));
    try testing.expectEqual(interest, try get(u64, base));
    try result(-22, wait.pselect(65, 0, 0, 0, 0, 0));
    try result(-14, wait.pselect(1, user_end, 0, 0, 0, 0));
    try put(base, @as(u64, 1) << 63);
    try result(-9, wait.pselect(64, base, 0, 0, 0, 0));
    try put(base + 64, ubik.timespec{ .nsec = 1000000000 });
    try result(-22, wait.pselect(0, 0, 0, 0, base + 64, 0));
    try put(base + 128, [2]u64{ base + 160, 8 });
    try put(base + 160, @as(u64, 0));
    state.signal_mask = signalBit(10);
    armSignal();
    try result(-4, wait.pselect(0, 0, 0, 0, 0, base + 128));
    try testing.expectEqual(@as(u64, 0), state.signal_mask);
    try testing.expectEqual(@as(?u64, signalBit(10)), state.return_mask);
    var ctx = signalContext();
    ctx.rax = @bitCast(@as(i64, -4));
    try testing.expectEqual(signals.Delivery.handler, signals.deliver(&ctx));
    ctx.rsp += 8;
    try testing.expect(signals.rt_sigreturn(&ctx));
    try testing.expectEqual(signalBit(10), state.signal_mask);
    try testing.expectEqual(@as(u64, @bitCast(@as(i64, -4))), ctx.rax);
}

test "Linux serial canonical editing partial records CRLF and one-shot EOF" {
    try setup();
    defer teardown();
    try consoleSetup();
    defer consoleTeardown();
    arch.receive = "ab\x7fc\r";
    var bytes: [8]u8 = undefined;
    try testing.expectEqual(@as(usize, 2), try terminal.read(bytes[0..2], true));
    try testing.expectEqualSlices(u8, "ac", bytes[0..2]);
    try testing.expectEqual(@as(usize, 1), try terminal.read(&bytes, true));
    try testing.expectEqual(@as(u8, '\n'), bytes[0]);
    try testing.expectEqualSlices(u8, "ab\x08 \x08c\r\n", arch.transmitted[0..arch.transmitted_len]);
    arch.receive = "\x04";
    try testing.expectEqual(@as(usize, 0), try terminal.read(&bytes, true));
    try testing.expectError(error.WouldBlock, terminal.read(&bytes, true));
    arch.receive = "old\x15new\n";
    try testing.expectEqual(@as(usize, 4), try terminal.read(&bytes, true));
    try testing.expectEqualSlices(u8, "new\n", bytes[0..4]);
}

test "Linux serial raw input output translation and termios validation" {
    try setup();
    defer teardown();
    try consoleSetup();
    defer consoleTeardown();
    var settings: terminal.Termios = .{};
    settings.lflag = 0;
    try put(base, settings);
    try result(0, terminal.ioctl(terminal.TCSETS, base));
    arch.receive = "x";
    var bytes: [8]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), try terminal.read(&bytes, true));
    try testing.expectEqual(@as(u8, 'x'), bytes[0]);
    try testing.expectEqual(@as(usize, 0), arch.transmitted_len);
    try testing.expectEqual(@as(usize, 2), try terminal.write("a\n"));
    try testing.expectEqualSlices(u8, "a\r\n", arch.transmitted[0..arch.transmitted_len]);
    settings.cc[terminal.VMIN] = 0;
    try put(base, settings);
    try result(0, terminal.ioctl(terminal.TCSETS, base));
    try testing.expectEqual(@as(usize, 0), try terminal.read(&bytes, false));
    settings.cc[terminal.VTIME] = 1;
    try put(base, settings);
    try result(-95, terminal.ioctl(terminal.TCSETS, base));
    try result(-14, terminal.ioctl(terminal.TCGETS, user_end));
    try result(-14, terminal.ioctl(terminal.TCSETS, user_end));
    try result(-25, terminal.ioctl(0xffff, base));
    try result(0, terminal.ioctl(terminal.TCGETS, base));
    try testing.expectEqual(@as(u8, 0), (try get(terminal.Termios, base)).cc[terminal.VTIME]);
}

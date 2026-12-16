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
pub const vmm = @import("../../mm/vmm.zig");
pub const vfs = @import("../../vfs.zig");
pub const SpinLock = @import("lock").SpinLock;
pub const allocator = testing.allocator;
pub const time = struct {
    pub const realtime: ubik.timespec = .{};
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
    pub const Context = struct {};
    pub const idt = struct {};
    pub const apic = struct {
        pub const lapic_base = 0;
        pub fn sendIPI(_: u32, _: struct { vector: u8 }) void {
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
    const Cpu = struct { tlb_shootdown_cr3: u64 = 0, lapic_id: u32 = 0 };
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
    };
    const Thread = struct { process: *Process };
    var process: Process = undefined;
    var thread: Thread = .{ .process = &process };
    pub fn currentProcess() *Process {
        return &process;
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
    const number = try sched.process.fds.open(&file);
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
        .{ .resource = 7, .bound = 35 },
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

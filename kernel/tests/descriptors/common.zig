//! Guest-only fixtures. Scoped roots stay pinned until every worker is reclaimed.
const std = @import("std");
const root = @import("root");
const initramfs = @import("../../fs/initramfs.zig");
const archive = @import("../archive.zig");
const syscall = @import("../../syscall.zig");
const ubik = @import("ubik");
pub const fail = @import("../guest.zig").fail;
pub const Atomic = std.atomic.Value;
pub const records = 64;
pub const record_size = @sizeOf(u64);
pub const file_size = records * record_size;

pub fn check(ok: bool, reason: []const u8) void {
    if (!ok) fail(reason);
}

pub fn value(file: usize, record: usize) u64 {
    return (@as(u64, @intCast(file)) << 32) | @as(u64, @intCast(record));
}

pub fn mode() []const u8 {
    return if (root.smp.cpus.len > 1) "cross-CPU" else "local";
}

pub fn cpu(id: usize) usize {
    return if (root.smp.cpus.len > 1) (id + 1) % root.smp.cpus.len else 0;
}

pub fn checkWorker(owner: *root.sched.Process, id: usize) void {
    const old = root.arch.toggleInterrupts(false);
    defer _ = root.arch.toggleInterrupts(old);
    check(root.smp.thisCpu().id == cpu(id), "descriptor worker CPU pinning");
    check(root.sched.currentProcess() == owner and
        root.arch.readRegister("cr3") == owner.addr_space.cr3(), "descriptor worker process/CR3");
}

pub const Fixture = struct {
    bytes: []u8,
    fs: initramfs.FileSystem,
    saved_root: *root.vfs.Node,
    process_count: usize,

    pub fn init() Fixture {
        // No other application may resolve paths while this scoped root is used.
        check(root.sched.kernel_process.threads.items.len == 1 and
            root.sched.processes.items.len == 1, "descriptor fixture requires sole controller");
        const bytes = root.allocator.alloc(u8, 3072) catch fail("descriptor archive allocation");
        @memset(bytes, 0);
        @memcpy(bytes[0..512], &archive.makeHeader(.{ .name = "records-a", .size = file_size, .mode = 0o444 }));
        @memcpy(bytes[1024..1536], &archive.makeHeader(.{ .name = "records-b", .size = file_size, .mode = 0o444 }));
        for (0..records) |record| {
            std.mem.writeInt(u64, bytes[512 + record * record_size ..][0..8], value(0, record), .little);
            std.mem.writeInt(u64, bytes[1536 + record * record_size ..][0..8], value(1, record), .little);
        }
        const fs = initramfs.FileSystem.init(root.allocator, bytes) catch fail("descriptor fixture mount");
        const result: Fixture = .{
            .bytes = bytes,
            .fs = fs,
            .saved_root = root.vfs.root_node,
            .process_count = root.sched.processes.items.len,
        };
        root.vfs.init(fs.root);
        return result;
    }

    pub fn deinit(self: *Fixture) void {
        check(root.sched.processes.items.len == self.process_count and
            root.sched.kernel_process.threads.items.len == 1, "descriptor fixture live process/thread");
        root.vfs.init(self.saved_root);
        self.fs.deinit();
        root.allocator.free(self.bytes);
    }
};

pub fn process() *root.sched.Process {
    return root.sched.Process.init(null, null) catch fail("descriptor process allocation");
}

pub const Buffer = struct {
    address: u64,
    bytes: [*]u8,

    pub fn open(self: Buffer, file: usize) i64 {
        check(file < 2, "descriptor fixture file index");
        return syscall.open(self.address + file * 32, 0, 0);
    }

    pub fn read(self: Buffer, number: u64) i64 {
        return syscall.read(number, self.address + 128, record_size);
    }

    pub fn value(self: Buffer) u64 {
        return std.mem.readInt(u64, self.bytes[128..136], .little);
    }

    pub fn sentinel(self: Buffer, input: u64) void {
        std.mem.writeInt(u64, self.bytes[128..136], input, .little);
    }
};

pub fn buffer(owner: *root.sched.Process, id: usize) Buffer {
    const physical = root.pmm.alloc(1, true) orelse fail("descriptor buffer allocation");
    const address: u64 = 0x400000 + @as(u64, @intCast(id)) * 0x2000;
    owner.addr_space.mmapRange(address, physical, root.pmm.page_size, ubik.PROT.READ | ubik.PROT.WRITE, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }) catch fail("descriptor buffer mapping");
    const bytes: [*]u8 = @ptrFromInt(physical + root.vmm.hhdm_offset);
    @memcpy(bytes[0..11], "/records-a\x00");
    @memcpy(bytes[32..43], "/records-b\x00");
    return .{ .address = address, .bytes = bytes };
}

pub fn spawn(owner: *root.sched.Process, entry: root.sched.Thread.KernelEntry, arg: ?*anyopaque, id: usize, done: *root.sched.TestCompletion) void {
    const thread = root.sched.Thread.initKernelForProcess(owner, entry, arg, 1) catch fail("descriptor thread allocation");
    thread.self_test_cpu = cpu(id);
    thread.self_test_completion = done;
    root.sched.enqueue(thread) catch fail("descriptor enqueue");
}

pub fn join(done: *root.sched.TestCompletion) void {
    while (!done.reclaimed.load(.acquire)) root.sched.yield();
    check(done.stack_pages == 2 * root.sched.Thread.stack_pages, "descriptor stack reclamation");
}

pub fn reap(owner: *root.sched.Process, status: i32) void {
    check(owner.waitExited() == status and owner.threads.items.len == 0, "descriptor process retirement/status");
    check(owner.fds.isEmpty(), "descriptor final retirement did not clear slots");
    owner.deinit() catch fail("descriptor process reap");
}

pub const Barrier = struct {
    participants: usize,
    arrivals: Atomic(usize) = .init(0),
    generation: Atomic(usize) = .init(0),

    pub fn wait(self: *Barrier) void {
        const previous = self.generation.load(.acquire);
        if (self.arrivals.fetchAdd(1, .acq_rel) + 1 == self.participants) {
            self.arrivals.store(0, .monotonic);
            _ = self.generation.fetchAdd(1, .release);
        } else {
            while (self.generation.load(.acquire) == previous) root.sched.yield();
        }
    }
};

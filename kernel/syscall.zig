//! Minimal x86-64 int 0x80 ABI over the pinned read-only boot VFS, not Linux.
//! RAX holds a 64-bit number/result; arguments are RDI, RSI, RDX. Errors are -errno.
//! open accepts an absolute NUL-terminated path and flags == 0. File descriptors
//! start at 3; 0 is unsupported and 1/2 remain non-closeable serial write endpoints.
//! read/write are capped at 64 KiB; nonresident user buffers return EFAULT.
const std = @import("std");
const root = @import("root");
const arch = root.arch;
const vmm = root.vmm;
const sched = root.sched;
const serial = root.serial;
const vfs = root.vfs;

pub const vector: u8 = 0x80;
pub const Number = struct {
    pub const read: u64 = 0;
    pub const open: u64 = 2;
    pub const close: u64 = 3;
    pub const write: u64 = 1;
    pub const yield: u64 = 24;
    pub const exit: u64 = 60;
};
pub const Errno = struct {
    pub const noent: i64 = 2;
    pub const io: i64 = 5;
    pub const nomem: i64 = 12;
    pub const notdir: i64 = 20;
    pub const isdir: i64 = 21;
    pub const mfile: i64 = 24;
    pub const rofs: i64 = 30;
    pub const nametoolong: i64 = 36;
    pub const badf: i64 = 9;
    pub const fault: i64 = 14;
    pub const inval: i64 = 22;
    pub const nosys: i64 = 38;
};
pub const max_write: u64 = 64 * 1024;
pub const max_read: u64 = 64 * 1024;
/// Includes the terminating NUL. Only absolute paths and flags == 0 are accepted.
pub const max_path = 4096;
pub const user_end: u64 = 0x800000000000;
const page_size: u64 = 4096;

/// Call after scheduler initialization, before starting application processors.
pub fn init() void {
    arch.idt.registerHandler(vector, handle);
    arch.idt.setIST(vector, 3);
    arch.idt.configureDPL(vector, 3);
}

/// Software interrupts do not require a local APIC EOI.
pub fn handle(ctx: *arch.Context) callconv(.{ .x86_64_sysv = .{} }) void {
    if (ctx.cs & 3 != 3) {
        ctx.rax = result(-Errno.nosys);
        return;
    }
    switch (ctx.rax) {
        Number.read => ctx.rax = result(read(ctx.rdi, ctx.rsi, ctx.rdx)),
        Number.open => ctx.rax = result(open(ctx.rdi, ctx.rsi, ctx.rdx)),
        Number.close => ctx.rax = result(close(ctx.rdi)),
        Number.write => ctx.rax = result(write(ctx.rdi, ctx.rsi, ctx.rdx)),
        Number.exit => sched.exit(@bitCast(@as(u32, @truncate(ctx.rdi)))),
        Number.yield => {
            sched.yield();
            ctx.rax = 0;
        },
        else => ctx.rax = result(-Errno.nosys),
    }
}

fn result(value: i64) u64 {
    return @bitCast(value);
}

fn errno(err: anyerror) i64 {
    return -@as(i64, switch (err) {
        error.FileNotFound => Errno.noent,
        error.BadFileDescriptor => Errno.badf,
        error.NoDescriptors => Errno.mfile,
        error.NotDirectory => Errno.notdir,
        error.IsDir => Errno.isdir,
        error.InvalidPath, error.InvalidOffset => Errno.inval,
        error.ReadOnlyFileSystem => Errno.rofs,
        error.OperationNotSupported => Errno.nosys,
        error.OutOfMemory => Errno.nomem,
        else => Errno.io,
    });
}

// space.lock held: copy only through the terminating NUL, including when a
// pathname crosses a page boundary. Nonresident paths are never faulted in.
fn copyPath(space: *vmm.AddressSpace, address: u64, buffer: *[max_path]u8) error{ Fault, NameTooLong }![]const u8 {
    if (address >= user_end) return error.Fault;
    var copied: usize = 0;
    while (copied < buffer.len) {
        const cursor = address + copied;
        if (cursor >= user_end) return error.Fault;
        const physical = try userPhysical(space, cursor, false);
        const count: usize = @intCast(@min(buffer.len - copied, @min(user_end - cursor, page_size - cursor % page_size)));
        const pointer: [*]const u8 = @ptrFromInt(physical + vmm.hhdm_offset);
        const bytes = pointer[0..count];
        if (std.mem.indexOfScalar(u8, bytes, 0)) |length| {
            @memcpy(buffer[copied..][0..length], bytes[0..length]);
            return buffer[0 .. copied + length];
        }
        @memcpy(buffer[copied..][0..count], bytes);
        copied += count;
    }
    return error.NameTooLong;
}

/// open(path, flags, mode): only read-only flags == 0; mode is ignored.
/// Descriptors borrow immutable VFS nodes, pinned for the system lifetime.
pub fn open(address: u64, flags: u64, mode: u64) i64 {
    _ = mode;
    if (flags & 3 != 0) return -Errno.rofs;
    if (flags != 0) return -Errno.inval;
    const old = arch.toggleInterrupts(false);
    defer _ = arch.toggleInterrupts(old);
    const process = sched.currentThread().process;
    var buffer: [max_path]u8 = undefined;
    const path = blk: {
        process.addr_space.lock.lock();
        defer process.addr_space.lock.unlock();
        break :blk copyPath(process.addr_space, address, &buffer) catch |err| return switch (err) {
            error.Fault => -Errno.fault,
            error.NameTooLong => -Errno.nametoolong,
        };
    };
    const node = vfs.lookup(path) catch |err| return errno(err);
    process.fds_lock.lock();
    defer process.fds_lock.unlock();
    return @intCast(process.fds.open(node) catch |err| return errno(err));
}

pub fn close(fd: u64) i64 {
    const old = arch.toggleInterrupts(false);
    defer _ = arch.toggleInterrupts(old);
    const process = sched.currentThread().process;
    process.fds_lock.lock();
    defer process.fds_lock.unlock();
    process.fds.close(fd) catch |err| return errno(err);
    return 0;
}

/// Serialize offset updates with close/read, then pin writable user pages. No
/// file read, user copy, or offset change precedes full destination validation.
/// The boot filesystem's positional reader cannot allocate, fault, or block.
pub fn read(fd: u64, address: u64, length: u64) i64 {
    if (length > max_read) return -Errno.inval;
    const old = arch.toggleInterrupts(false);
    defer _ = arch.toggleInterrupts(old);
    const process = sched.currentThread().process;
    process.fds_lock.lock();
    defer process.fds_lock.unlock();
    _ = process.fds.get(fd) catch |err| return errno(err);
    if (length == 0) return 0;
    if (address >= user_end or length > user_end - address) return -Errno.fault;
    const space = process.addr_space;
    space.lock.lock();
    defer space.lock.unlock();
    const end = address + length;
    var cursor = address;
    while (cursor < end) {
        _ = userPhysical(space, cursor, true) catch return -Errno.fault;
        cursor += @min(end - cursor, page_size - cursor % page_size);
    }
    var buffer: [max_read]u8 = undefined;
    const count = process.fds.read(fd, buffer[0..@intCast(length)]) catch |err| return errno(err);
    var copied: usize = 0;
    cursor = address;
    while (copied < count) {
        const physical = userPhysical(space, cursor, true) catch unreachable;
        const chunk: usize = @intCast(@min(count - copied, page_size - cursor % page_size));
        const destination: [*]u8 = @ptrFromInt(physical + vmm.hhdm_offset);
        @memcpy(destination[0..chunk], buffer[copied..][0..chunk]);
        cursor += chunk;
        copied += chunk;
    }
    return @intCast(count);
}

/// Caller holds space.lock. Reject huge pages rather than interpreting their
/// frame as another page table; the current VMM only installs 4 KiB mappings.
fn userPhysical(space: *vmm.AddressSpace, address: u64, writable: bool) error{Fault}!u64 {
    var table: [*]const vmm.PTE = space.pml4;
    const shifts = [_]u6{ 39, 30, 21, 12 };
    for (shifts, 0..) |shift, level| {
        const entry = table[@intCast((address >> shift) & 511)];
        if (!entry.present or !entry.user or (writable and !entry.writable)) return error.Fault;
        if (level == 3) return entry.getAddress() + address % page_size;
        if (@as(u64, @bitCast(entry)) & (1 << 7) != 0) return error.Fault;
        table = @ptrFromInt(entry.getAddress() + vmm.hhdm_offset);
    }
    unreachable;
}

/// No user virtual dereferences, allocation, or output before full validation.
/// Holding the page-table lock through output keeps the HHDM backing pinned.
/// Nonresident (including lazy) pages return EFAULT; this path does not fault in.
pub fn write(fd: u64, address: u64, length: u64) i64 {
    if (fd != 1 and fd != 2) return -Errno.badf;
    if (length > max_write) return -Errno.inval;
    if (length == 0) return 0;
    // Subtraction avoids overflow, including noncanonical/higher-half pointers.
    if (address >= user_end or length > user_end - address) return -Errno.fault;
    const interrupt_state = arch.toggleInterrupts(false);
    defer _ = arch.toggleInterrupts(interrupt_state);
    const space = sched.currentThread().process.addr_space;
    space.lock.lock();
    defer space.lock.unlock();

    const end = address + length;
    var cursor = address;
    while (cursor < end) {
        _ = userPhysical(space, cursor, false) catch return -Errno.fault;
        cursor += @min(end - cursor, page_size - cursor % page_size);
    }
    cursor = address;
    while (cursor < end) {
        const physical = userPhysical(space, cursor, false) catch unreachable;
        const count: usize = @intCast(@min(end - cursor, page_size - cursor % page_size));
        const bytes: [*]const u8 = @ptrFromInt(physical + vmm.hhdm_offset);
        // The unbuffered kernel serial writer cannot fail or allocate.
        serial.writer.writeAll(bytes[0..count]) catch unreachable;
        cursor += count;
    }
    return @intCast(length);
}

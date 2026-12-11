//! Minimal x86-64 int 0x80 ABI, not a Linux compatibility layer or VFS interface.
//! RAX holds a 64-bit number/result; arguments are RDI, RSI, RDX. Errors are -errno.
const root = @import("root");
const arch = root.arch;
const vmm = root.vmm;
const sched = root.sched;
const serial = root.serial;

pub const vector: u8 = 0x80;
pub const Number = struct {
    pub const write: u64 = 1;
    pub const yield: u64 = 24;
    pub const exit: u64 = 60;
};
pub const Errno = struct {
    pub const badf: i64 = 9;
    pub const fault: i64 = 14;
    pub const inval: i64 = 22;
    pub const nosys: i64 = 38;
};
pub const max_write: u64 = 64 * 1024;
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

/// Caller holds space.lock. Reject huge pages rather than interpreting their
/// frame as another page table; the current VMM only installs 4 KiB mappings.
fn userPhysical(space: *vmm.AddressSpace, address: u64) error{Fault}!u64 {
    var table: [*]const vmm.PTE = space.pml4;
    const shifts = [_]u6{ 39, 30, 21, 12 };
    for (shifts, 0..) |shift, level| {
        const entry = table[@intCast((address >> shift) & 511)];
        if (!entry.present or !entry.user) return error.Fault;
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
    const space = sched.currentThread().process.addr_space;
    const interrupt_state = arch.toggleInterrupts(false);
    defer _ = arch.toggleInterrupts(interrupt_state);
    space.lock.lock();
    defer space.lock.unlock();

    const end = address + length;
    var cursor = address;
    while (cursor < end) {
        _ = userPhysical(space, cursor) catch return -Errno.fault;
        cursor += @min(end - cursor, page_size - cursor % page_size);
    }
    cursor = address;
    while (cursor < end) {
        const physical = userPhysical(space, cursor) catch unreachable;
        const count: usize = @intCast(@min(end - cursor, page_size - cursor % page_size));
        const bytes: [*]const u8 = @ptrFromInt(physical + vmm.hhdm_offset);
        // The unbuffered kernel serial writer cannot fail or allocate.
        serial.writer.writeAll(bytes[0..count]) catch unreachable;
        cursor += count;
    }
    return @intCast(length);
}

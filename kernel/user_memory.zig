//! Resident user-memory access through the HHDM; never faults in or allocates.
const root = @import("root");
const arch = root.arch;
const vmm = root.vmm;
const sched = root.sched;

pub const Error = error{ Fault, NameTooLong };
const user_end: u64 = 0x800000000000;
const page_size: u64 = 4096;

/// Copy from user memory, validating the entire source before changing destination.
pub fn read(address: u64, destination: []u8) Error!void {
    if (destination.len == 0) return;
    const old = arch.toggleInterrupts(false);
    defer _ = arch.toggleInterrupts(old);
    const space = sched.currentThread().process.addr_space;
    space.lock.lock();
    defer space.lock.unlock();
    try validateLocked(space, address, destination.len, false);

    var copied: usize = 0;
    while (copied < destination.len) {
        const cursor = address + copied;
        const physical = physicalLocked(space, cursor, false) catch unreachable;
        const count: usize = @intCast(@min(destination.len - copied, page_size - cursor % page_size));
        const source: [*]const u8 = @ptrFromInt(physical + vmm.hhdm_offset);
        @memcpy(destination[copied..][0..count], source[0..count]);
        copied += count;
    }
}

/// Copy to user memory, validating the entire destination before changing it.
pub fn write(address: u64, source: []const u8) Error!void {
    if (source.len == 0) return;
    const old = arch.toggleInterrupts(false);
    defer _ = arch.toggleInterrupts(old);
    const space = sched.currentThread().process.addr_space;
    space.lock.lock();
    defer space.lock.unlock();
    try validateLocked(space, address, source.len, true);

    var copied: usize = 0;
    while (copied < source.len) {
        const cursor = address + copied;
        const physical = physicalLocked(space, cursor, true) catch unreachable;
        const count: usize = @intCast(@min(source.len - copied, page_size - cursor % page_size));
        const destination: [*]u8 = @ptrFromInt(physical + vmm.hhdm_offset);
        @memcpy(destination[0..count], source[copied..][0..count]);
        copied += count;
    }
}

/// Copy a bounded NUL-terminated string, returning buffer without the NUL.
/// Only pages through the NUL are required; errors may leave a copied prefix.
pub fn string(address: u64, buffer: []u8) Error![]const u8 {
    if (buffer.len == 0) return error.NameTooLong;
    const old = arch.toggleInterrupts(false);
    defer _ = arch.toggleInterrupts(old);
    const space = sched.currentThread().process.addr_space;
    space.lock.lock();
    defer space.lock.unlock();
    if (address >= user_end) return error.Fault;

    var copied: usize = 0;
    while (copied < buffer.len) {
        // Bound each increment by the remaining canonical range, not buffer.len.
        const cursor = address + copied;
        if (cursor >= user_end) return error.Fault;
        const physical = try physicalLocked(space, cursor, false);
        const count: usize = @intCast(@min(buffer.len - copied, page_size - cursor % page_size));
        const source: [*]const u8 = @ptrFromInt(physical + vmm.hhdm_offset);
        for (source[0..count]) |byte| {
            buffer[copied] = byte;
            if (byte == 0) return buffer[0..copied];
            copied += 1;
        }
    }
    return error.NameTooLong;
}

/// Preflight only: backing is NOT pinned after return. Use read/write/string
/// for copies whose validation and access must share the address-space lock.
pub fn validate(address: u64, length: u64, writable: bool) Error!void {
    if (length == 0) return;
    const old = arch.toggleInterrupts(false);
    defer _ = arch.toggleInterrupts(old);
    const space = sched.currentThread().process.addr_space;
    space.lock.lock();
    defer space.lock.unlock();
    try validateLocked(space, address, length, writable);
}

fn validateLocked(space: *vmm.AddressSpace, address: u64, length: u64, writable: bool) Error!void {
    // Subtraction rejects wraparound and the noncanonical/higher-half ranges.
    if (address >= user_end or length > user_end - address) return error.Fault;
    const end = address + length;
    var cursor = address;
    while (cursor < end) {
        _ = try physicalLocked(space, cursor, writable);
        cursor += @min(end - cursor, page_size - cursor % page_size);
    }
}

// Caller holds space.lock with IRQs masked, pinning page tables and frames.
fn physicalLocked(space: *vmm.AddressSpace, address: u64, writable: bool) Error!u64 {
    var table: [*]const vmm.PTE = space.pml4;
    for ([_]u6{ 39, 30, 21, 12 }, 0..) |shift, level| {
        const entry = table[@intCast((address >> shift) & 511)];
        if (!entry.present or !entry.user or (writable and !entry.writable)) return error.Fault;
        if (level == 3) return entry.getAddress() + address % page_size;
        // Bit 7 is huge/reserved in ancestors, but valid PAT in a 4 KiB leaf.
        if (@as(u64, @bitCast(entry)) & (1 << 7) != 0) return error.Fault;
        table = @ptrFromInt(entry.getAddress() + vmm.hhdm_offset);
    }
    unreachable;
}

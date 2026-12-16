//! Linux anonymous memory syscalls. All Linux address-space mutations must use
//! State.memory_lock; placement consults VMM range metadata, never unlocked PTEs.
const std = @import("std");
const root = @import("root");
const ubik = @import("ubik");
const pmm = root.pmm;
const vmm = root.vmm;

const page_size: u64 = pmm.page_size;
const user_end: u64 = 0x800000000000;
const allocation_limit: u64 = 64 * 1024 * 1024;
const map_private: u64 = 2;
const map_fixed: u64 = 0x10;
const map_anonymous: u64 = 0x20;
const map_noreserve: u64 = 0x4000;
const map_stack: u64 = 0x20000;
const anonymous_private: ubik.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };

// Keep the incoming IRQ state outside the lock, including for non-SYSCALL callers.
fn lockMemory(lock: *root.SpinLock) bool {
    const interrupts = root.arch.toggleInterrupts(false);
    lock.lock();
    return interrupts;
}

fn unlockMemory(lock: *root.SpinLock, interrupts: bool) void {
    lock.unlock();
    _ = root.arch.toggleInterrupts(interrupts);
}

fn roundUp(value: u64) ?u64 {
    const padded = std.math.add(u64, value, page_size - 1) catch return null;
    return padded & ~(page_size - 1);
}

fn validRange(address: u64, length: u64) bool {
    if (address < page_size or address >= user_end or length == 0) return false;
    const end = std.math.add(u64, address, length) catch return false;
    return end <= user_end;
}

fn errnoFromVmm(err: anyerror) i64 {
    return switch (err) {
        error.OutOfMemory, error.ENOMEM => -12,
        error.AlreadyMapped, error.EEXIST => -17,
        error.EINVAL => -22,
        error.NotMapped => -12,
        error.Unsupported, error.EOPNOTSUPP => -95,
        else => -38,
    };
}

// The caller holds memory_lock. The address-space lock also protects metadata
// readers against VMM mutations; release it before calling mmapRange/munmap.
fn rangeFree(space: *vmm.AddressSpace, address: u64, length: u64) bool {
    space.lock.lock();
    defer space.lock.unlock();
    const end = address + length;
    for (space.mmap_ranges.items) |range| {
        if (address < range.base + range.length and range.base < end) return false;
    }
    return true;
}

fn findAvailable(space: *vmm.AddressSpace, start: u64, length: u64) ?u64 {
    var address = roundUp(@max(start, page_size)) orelse return null;
    space.lock.lock();
    defer space.lock.unlock();
    while (validRange(address, length)) {
        const end = address + length;
        var next = address;
        for (space.mmap_ranges.items) |range| {
            if (address < range.base + range.length and range.base < end) {
                next = @max(next, range.base + range.length);
            }
        }
        if (next == address) return address;
        address = roundUp(next) orelse return null;
    }
    return null;
}

/// Linux brk returns the unchanged break on failure, not a negative errno.
pub fn brk(address: u64) i64 {
    const process = root.sched.currentProcess();
    const state = process.linux_state.?;
    const interrupts = lockMemory(&state.memory_lock);
    defer unlockMemory(&state.memory_lock, interrupts);

    const old = state.brk_current;
    if (address == 0) return @intCast(old);
    if (state.brk_base < page_size or address < state.brk_base or
        address >= user_end or address - state.brk_base > allocation_limit)
        return @intCast(old);

    const mapped_end = roundUp(address) orelse return @intCast(old);
    if (mapped_end > user_end) return @intCast(old);
    const space = process.addr_space;
    if (mapped_end > state.brk_mapped) {
        const length = mapped_end - state.brk_mapped;
        if (length > allocation_limit or !validRange(state.brk_mapped, length)) return @intCast(old);
        const pages: usize = @intCast(length / page_size);
        const physical = pmm.alloc(pages, true) orelse return @intCast(old);
        space.mmapRange(state.brk_mapped, physical, @intCast(length), ubik.PROT.READ | ubik.PROT.WRITE, anonymous_private) catch {
            pmm.free(physical, pages);
            return @intCast(old);
        };
    } else if (mapped_end < state.brk_mapped) {
        space.munmap(mapped_end, @intCast(state.brk_mapped - mapped_end)) catch return @intCast(old);
    }
    state.brk_mapped = mapped_end;
    state.brk_current = address;
    return @intCast(address);
}

/// MAP_FIXED allocates backing before removing old ranges. Replacement is not
/// transactional: unmap can partially succeed before metadata OOM, and a final
/// mmapRange failure leaves the removed mappings absent. New backing is freed
/// on either failure; there is no claim of rollback of the old mappings.
pub fn mmap(address: u64, length: u64, prot: u64, flags: u64, fd: u64, offset: u64) i64 {
    const process = root.sched.currentProcess();
    const state = process.linux_state.?;
    const interrupts = lockMemory(&state.memory_lock);
    defer unlockMemory(&state.memory_lock, interrupts);
    _ = fd; // Linux ignores the descriptor for anonymous mappings.

    if (prot & ~@as(u64, 7) != 0 or prot & 6 == 6) return -22;
    if (offset % page_size != 0 or length == 0) return -22;
    if (flags & 0xf != map_private or flags & map_anonymous == 0) return -95;
    const supported = map_private | map_fixed | map_anonymous | map_noreserve | map_stack;
    if (flags & ~supported != 0) return -95;

    const size = roundUp(length) orelse return -22;
    if (size > allocation_limit) return -12;
    const fixed = flags & map_fixed != 0;
    if (fixed and address % page_size != 0) return -22;
    const hint = address & ~(page_size - 1);
    if ((address != 0 or fixed) and !validRange(hint, size)) return -22;

    const space = process.addr_space;
    const base = if (fixed)
        address
    else if (address != 0 and rangeFree(space, hint, size))
        hint
    else
        findAvailable(space, state.mmap_next, size) orelse return -12;

    const pages: usize = @intCast(size / page_size);
    // Even PROT_NONE owns zeroed backing, tracked by the VMM shadow mapping.
    const physical = pmm.alloc(pages, true) orelse return -12;
    if (fixed) {
        space.munmap(base, @intCast(size)) catch |err| {
            pmm.free(physical, pages);
            return errnoFromVmm(err);
        };
    }
    space.mmapRange(base, physical, @intCast(size), @intCast(prot), anonymous_private) catch |err| {
        pmm.free(physical, pages);
        return errnoFromVmm(err);
    };
    if (!fixed) state.mmap_next = @max(state.mmap_next, base + size);
    return @intCast(base);
}

pub fn munmap(address: u64, length: u64) i64 {
    const process = root.sched.currentProcess();
    const state = process.linux_state.?;
    const interrupts = lockMemory(&state.memory_lock);
    defer unlockMemory(&state.memory_lock, interrupts);

    if (address % page_size != 0 or length == 0) return -22;
    const size = roundUp(length) orelse return -22;
    if (!validRange(address, size)) return -22;
    // The VMM tolerates holes and releases only owned pages. Explicit munmap
    // does not change the process's logical break or its brk bookkeeping.
    process.addr_space.munmap(address, @intCast(size)) catch |err| return errnoFromVmm(err);
    return 0;
}

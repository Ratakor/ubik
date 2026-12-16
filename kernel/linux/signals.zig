//! Single-threaded Linux x86_64 signals. Call deliver AFTER committing the
//! syscall result, with no scheduler/lifecycle locks held. Posting never wakes
//! a sleeper: interruptible waits and scheduler wakeups are separate work.
//!
//! Supported FP policy: preserve the entire live XSAVE/FXSAVE image privately,
//! including SSE/AVX, across at most eight nested handlers. uc_mcontext.fpregs
//! is NULL; editing FP state through ucontext is NOT supported. Never XRSTOR
//! untrusted bytes. Kernel code must remain soft-float, as in build.zig.
//! Private snapshots require LIFO rt_sigreturn: siglongjmp/setcontext escapes
//! are unsupported and retain slots until exec/exit (depth exhaustion is fatal).
//! No altstack, realtime queues, syscall restart, or fabricated EINTR support.
const std = @import("std");
const root = @import("root");
const memory = @import("../user_memory.zig");
const state_mod = @import("state.zig");
const State = state_mod.State;
pub const SignalInfo = state_mod.SignalInfo;

pub const unmaskable: u64 = bit(9) | bit(19);
pub const SA_SIGINFO: u64 = 4;
pub const SA_RESTORER: u64 = 0x04000000;
pub const SA_NODEFER: u64 = 0x40000000;
pub const SA_RESETHAND: u64 = 0x80000000;
// SA_RESTART is accepted as a request but no blocking syscall is restarted.
// NOCLDSTOP is meaningful to the scheduler's child-stop posting hook only.
// NOCLDWAIT and ONSTACK are rejected rather than promising unsupported behavior.
pub const supported_action_flags: u64 = SA_SIGINFO | SA_RESTORER | SA_NODEFER | SA_RESETHAND | 0x10000000 | 1;
const user_end: u64 = 0x800000000000;

fn bit(signal: u7) u64 {
    return @as(u64, 1) << @intCast(signal - 1);
}

/// Linux UAPI asm/sigcontext.h (64-bit), NOT arch.Context's register order.
pub const SigContext = extern struct {
    r8: u64,
    r9: u64,
    r10: u64,
    r11: u64,
    r12: u64,
    r13: u64,
    r14: u64,
    r15: u64,
    rdi: u64,
    rsi: u64,
    rbp: u64,
    rbx: u64,
    rdx: u64,
    rax: u64,
    rcx: u64,
    rsp: u64,
    rip: u64,
    rflags: u64,
    cs: u16,
    gs: u16,
    fs: u16,
    ss: u16,
    err: u64,
    trapno: u64,
    oldmask: u64,
    cr2: u64,
    fpstate: u64,
    reserved: [8]u64,
};
pub const Stack = extern struct { sp: u64, flags: i32, pad: u32, size: u64 };
/// Kernel sigset_t is eight bytes. musl's larger userspace ucontext_t must
/// NOT be used to place siginfo: Linux's rt_sigframe uses this kernel layout.
pub const UContext = extern struct {
    flags: u64,
    link: u64,
    stack: Stack,
    mcontext: SigContext,
    mask: u64,
};
pub const RtFrame = extern struct {
    restorer: u64,
    uc: UContext,
    info: SignalInfo,
};
comptime {
    std.debug.assert(@sizeOf(SignalInfo) == 128);
    std.debug.assert(@sizeOf(SigContext) == 256);
    std.debug.assert(@offsetOf(SigContext, "rip") == 128);
    std.debug.assert(@offsetOf(SigContext, "cs") == 144);
    std.debug.assert(@offsetOf(SigContext, "fpstate") == 184);
    std.debug.assert(@offsetOf(UContext, "mcontext") == 40);
    std.debug.assert(@offsetOf(UContext, "mask") == 296);
    std.debug.assert(@sizeOf(UContext) == 304);
    std.debug.assert(@offsetOf(RtFrame, "info") == 312);
    std.debug.assert(@sizeOf(RtFrame) == 440);
}

pub fn defaultIgnored(signal: u7) bool {
    return signal == 17 or signal == 23 or signal == 28;
}

/// Caller pins the target State's lifetime (e.g. under lifecycle protection).
/// Zero is a permission/existence probe; caller, NOT this helper, checks UID.
/// Standard signals 1..31 coalesce, preserving the first sender's siginfo.
/// Integration MUST resume a stopped target on SIGCONT immediately, even when
/// ignored/blocked, independently of deliver(). This helper only updates state.
/// Realtime generation is explicitly unsupported rather than losing a queue.
pub fn post(state: *State, signal: u64, supplied: SignalInfo) i64 {
    if (signal > 64) return -22;
    if (signal == 0) return 0;
    if (signal > 31) return -95;
    const sig: u7 = @intCast(signal);
    const interrupts = root.arch.toggleInterrupts(false);
    defer _ = root.arch.toggleInterrupts(interrupts);
    state.signal_lock.lock();
    defer state.signal_lock.unlock();
    if (sig == 18) {
        state.pending &= ~(bit(19) | bit(20) | bit(21) | bit(22));
    } else if (sig >= 19 and sig <= 22) {
        state.pending &= ~bit(18);
    }
    const action = state.actions[sig - 1];
    if (action.handler == 1 or (action.handler == 0 and defaultIgnored(sig))) return 0;
    if (state.pending & bit(sig) == 0) {
        var info = supplied;
        info.signo = @intCast(sig);
        state.pending_info[sig - 1] = info;
        state.pending |= bit(sig);
    }
    return 0;
}

/// Scheduler hook AFTER publishing exit status and BEFORE waking waiters.
/// parent must remain pinned. status is the child's exit code, not wait bits.
/// This does not reap, synthesize wait status, or implement SA_NOCLDWAIT.
pub fn postChildExit(parent: *State, pid: i32, uid: u32, status: i32) void {
    _ = post(parent, 17, .{ .code = 1, .pid = pid, .uid = uid, .status = status }); // CLD_EXITED
}

/// Self-only kill. PID lookup, groups, permissions and external-target wakeups
/// belong to the integration layer; use post() after pinning/checking a target.
pub fn kill(pid_bits: u64, signal: u64) i64 {
    if (signal > 64) return -22;
    const process = root.sched.currentProcess();
    const pid: i64 = @bitCast(pid_bits);
    if (pid != process.id) return -95;
    return post(process.linux_state.?, signal, .{ .pid = @intCast(process.id), .uid = process.user });
}

/// Exec integration: caller holds old.signal_lock and exclusively owns next.
/// Pending signals survive exec; caught handlers and active frames do not.
/// Old State deinit frees the abandoned private FP snapshots.
pub fn execTransferLocked(old: *const State, next: *State) void {
    next.signal_mask = old.signal_mask;
    next.pending = old.pending;
    next.pending_info = old.pending_info;
    for (&next.actions, old.actions) |*action, previous| {
        action.* = if (previous.handler == 1) previous else .{};
    }
}

pub fn sigpending(out: u64, size: u64) i64 {
    if (size != 8) return -22;
    const state = root.sched.currentProcess().linux_state.?;
    const interrupts = root.arch.toggleInterrupts(false);
    defer _ = root.arch.toggleInterrupts(interrupts);
    state.signal_lock.lock();
    defer state.signal_lock.unlock();
    const pending = state.pending & state.signal_mask;
    memory.write(out, std.mem.asBytes(&pending)) catch return -14;
    return 0;
}

pub const Delivery = union(enum) {
    none,
    handler,
    fatal: u7,
    stop: u7,
    continued,
};

fn saveContext(ctx: *const root.arch.Context, mask: u64) SigContext {
    return .{
        .r8 = ctx.r8,
        .r9 = ctx.r9,
        .r10 = ctx.r10,
        .r11 = ctx.r11,
        .r12 = ctx.r12,
        .r13 = ctx.r13,
        .r14 = ctx.r14,
        .r15 = ctx.r15,
        .rdi = ctx.rdi,
        .rsi = ctx.rsi,
        .rbp = ctx.rbp,
        .rbx = ctx.rbx,
        .rdx = ctx.rdx,
        .rax = ctx.rax,
        .rcx = ctx.rcx,
        .rsp = ctx.rsp,
        .rip = ctx.rip,
        .rflags = ctx.rflags,
        .cs = @intCast(ctx.cs),
        .ss = @intCast(ctx.ss),
        .gs = 0,
        .fs = 0,
        .err = 0,
        .trapno = 0,
        .oldmask = mask,
        .cr2 = 0,
        .fpstate = 0,
        .reserved = @splat(0),
    };
}

/// At most one handler per boundary; ignored pending signals are drained.
/// Fatal/stop/continued are scheduler obligations, never ignored success codes.
/// Current State is owned by a single user thread. All copies are bounded.
pub fn deliver(ctx: *root.arch.Context) Delivery {
    const state = root.sched.currentProcess().linux_state orelse return .none;
    if (ctx.cs & 3 != 3) return .none;
    const interrupts = root.arch.toggleInterrupts(false);
    defer _ = root.arch.toggleInterrupts(interrupts);
    state.signal_lock.lock();
    defer state.signal_lock.unlock();
    // A handler may leave through siglongjmp rather than its restorer. Once
    // execution is above that downward-growing frame, its private FP snapshot
    // no longer has a possible matching return and must not consume a slot.
    while (state.signal_depth != 0) {
        const saved = state.signal_frames[state.signal_depth - 1];
        if (ctx.rsp <= saved.address + @sizeOf(RtFrame)) break;
        root.allocator.free(saved.fpu.?);
        state.signal_depth -= 1;
        state.signal_frames[state.signal_depth] = .{};
    }
    while (true) {
        const ready = state.pending & ~(state.signal_mask & ~unmaskable);
        if (ready == 0) {
            if (state.return_mask) |mask| state.signal_mask = mask;
            state.return_mask = null;
            return .none;
        }
        const sig: u7 = @as(u7, @intCast(@ctz(ready))) + 1;
        state.pending &= ~bit(sig);
        const action = state.actions[sig - 1];
        if (action.handler == 1 or (action.handler == 0 and defaultIgnored(sig))) continue;
        if (action.handler == 0) {
            if (sig == 18) return .continued;
            if (sig >= 19 and sig <= 22) return .{ .stop = sig };
            return .{ .fatal = sig };
        }
        if (state.signal_depth == state_mod.max_signal_depth or
            action.flags & SA_RESTORER == 0 or !userAddress(action.handler) or
            !userAddress(action.restorer)) return .{ .fatal = 11 };
        // Preserve the ABI's 128-byte red zone and SysV entry RSP % 16 == 8.
        const address = frameAddress(ctx.rsp) orelse return .{ .fatal = 11 };
        var frame: RtFrame = std.mem.zeroes(RtFrame);
        frame.restorer = action.restorer;
        frame.uc.stack.flags = 2; // SS_DISABLE; no alternate stack support.
        const restore_mask = state.return_mask orelse state.signal_mask;
        frame.uc.mcontext = saveContext(ctx, restore_mask);
        frame.uc.mask = restore_mask;
        frame.info = state.pending_info[sig - 1];
        // Bound kernel allocation even if future CPUs report a larger image.
        const size = root.arch.cpu.fpu_storage_size;
        if (size < 512 or size > 65536) return .{ .fatal = 11 };
        const fpu = root.allocator.alignedAlloc(u8, .fromByteUnits(64), size) catch return .{ .fatal = 11 };
        @memset(fpu, 0);
        root.arch.cpu.fpuSave(@intFromPtr(fpu.ptr));
        memory.write(address, std.mem.asBytes(&frame)) catch {
            root.allocator.free(fpu);
            return .{ .fatal = 11 };
        };
        state.return_mask = null;
        state.signal_frames[state.signal_depth] = .{ .address = address, .fpu = fpu };
        state.signal_depth += 1;
        if (action.flags & SA_RESETHAND != 0) state.actions[sig - 1] = .{};
        state.signal_mask |= action.mask;
        if (action.flags & SA_NODEFER == 0) state.signal_mask |= bit(sig);
        state.signal_mask &= ~unmaskable;
        ctx.rip = action.handler;
        ctx.rsp = address;
        ctx.rdi = sig;
        ctx.rsi = address + @offsetOf(RtFrame, "info");
        ctx.rdx = address + @offsetOf(RtFrame, "uc");
        ctx.rax = 0;
        // Handlers run without interrupted DF/TF/RF, with interrupts enabled.
        ctx.rflags = safeFlags(ctx.rflags) & ~@as(u64, (1 << 8) | (1 << 10) | (1 << 16));
        return .handler;
    }
}

fn userAddress(address: u64) bool {
    return address != 0 and address < user_end;
}
fn frameAddress(rsp: u64) ?u64 {
    if (!userAddress(rsp) or rsp < 128 + @sizeOf(RtFrame) + 16) return null;
    return ((rsp - 128 - @sizeOf(RtFrame)) & ~@as(u64, 15)) - 8;
}
fn safeFlags(flags: u64) u64 {
    // Arithmetic flags, TF, DF, RF, AC, ID only. Force reserved bit 1 and IF;
    // never accept IOPL, NT, VM, VIF, VIP, or reserved upper bits.
    return (flags & 0x250dd5) | 0x202;
}
fn validContext(sc: *const SigContext, cs: u64, ss: u64) bool {
    return sc.cs == cs and sc.ss == ss and sc.fs == 0 and sc.gs == 0 and
        userAddress(sc.rip) and userAddress(sc.rsp) and sc.fpstate == 0;
}

/// Syscall 15. On success ctx is the complete restored return context: dispatch
/// MUST NOT overwrite RAX with this function's result. On any failure terminate
/// with SIGSEGV; do not return an errno to a malformed restorer frame.
/// The musl restorer is entered by RET, so RSP points eight bytes past frame.
pub fn rt_sigreturn(ctx: *root.arch.Context) bool {
    const state = root.sched.currentProcess().linux_state orelse return false;
    const interrupts = root.arch.toggleInterrupts(false);
    defer _ = root.arch.toggleInterrupts(interrupts);
    state.signal_lock.lock();
    defer state.signal_lock.unlock();
    if (state.signal_depth == 0 or ctx.rsp < 8) return false;
    const saved = state.signal_frames[state.signal_depth - 1];
    if (ctx.rsp - 8 != saved.address) return false;
    var frame: RtFrame = undefined;
    memory.read(saved.address, std.mem.asBytes(&frame)) catch return false;
    const sc = &frame.uc.mcontext;
    const gdt = root.arch.gdt;
    if (!validContext(sc, gdt.user_code | 3, gdt.user_data | 3)) return false;
    var next = ctx.*;
    inline for (.{ "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15", "rdi", "rsi", "rbp", "rbx", "rdx", "rax", "rcx", "rsp", "rip" }) |name| {
        @field(next, name) = @field(sc.*, name);
    }
    next.cs = gdt.user_code | 3;
    next.ss = gdt.user_data | 3;
    next.ds = gdt.user_data | 3;
    next.es = gdt.user_data | 3;
    next.rflags = safeFlags(sc.rflags);
    const fpu = saved.fpu.?;
    root.arch.cpu.fpuRestore(@intFromPtr(fpu.ptr));
    root.allocator.free(fpu);
    state.signal_depth -= 1;
    state.signal_frames[state.signal_depth] = .{};
    state.signal_mask = frame.uc.mask & ~unmaskable;
    ctx.* = next;
    return true;
}

test "standard signals coalesce and ignored CHLD is discarded" {
    var state: State = .{};
    const testing = std.testing;
    try testing.expectEqual(@as(i64, 0), post(&state, 10, .{ .pid = 42 }));
    try testing.expectEqual(@as(i64, 0), post(&state, 10, .{ .pid = 43 }));
    try testing.expectEqual(bit(10), state.pending);
    try testing.expectEqual(@as(i32, 42), state.pending_info[9].pid);
    postChildExit(&state, 12, 0, 7);
    try testing.expectEqual(bit(10), state.pending);
    state.actions[16].handler = 0x400000;
    postChildExit(&state, 12, 123, 7);
    try testing.expectEqual(bit(10) | bit(17), state.pending);
    try testing.expectEqual(@as(i32, 1), state.pending_info[16].code);
    try testing.expectEqual(@as(i32, 7), state.pending_info[16].status);
    try testing.expectEqual(@as(i64, -95), post(&state, 32, .{}));
    try testing.expectEqual(@as(i64, -22), post(&state, 65, .{}));
    try testing.expectEqual(@as(i64, 0), post(&state, 0, .{}));
    _ = post(&state, 19, .{});
    try testing.expect(state.pending & bit(19) != 0);
    _ = post(&state, 18, .{});
    try testing.expectEqual(@as(u64, 0), state.pending & bit(19));
    _ = post(&state, 20, .{});
    try testing.expectEqual(@as(u64, 0), state.pending & bit(18));
}

test "fork copies active FP snapshots but not pending signals; exec keeps pending" {
    const testing = std.testing;
    var state: State = .{};
    defer state.deinit(testing.allocator);
    const fpu = try testing.allocator.alignedAlloc(u8, .fromByteUnits(64), 512);
    @memset(fpu, 0x5a);
    state.signal_frames[0] = .{ .address = 0x100000, .fpu = fpu };
    state.signal_depth = 1;
    state.signal_mask = bit(10);
    state.pending = bit(12);
    state.pending_info[11] = .{ .signo = 12, .pid = 42 };
    state.actions[9] = .{ .handler = 0x400000 };
    state.actions[11] = .{ .handler = 1 };
    const child = try state.forkCopy(testing.allocator);
    defer {
        child.deinit(testing.allocator);
        testing.allocator.destroy(child);
    }
    try testing.expectEqual(@as(u64, 0), child.pending);
    try testing.expectEqual(state.signal_mask, child.signal_mask);
    try testing.expectEqual(@as(usize, 1), child.signal_depth);
    try testing.expect(child.signal_frames[0].fpu.?.ptr != fpu.ptr);
    try testing.expectEqualSlices(u8, fpu, child.signal_frames[0].fpu.?);
    var next: State = .{};
    execTransferLocked(&state, &next);
    try testing.expectEqual(state.pending, next.pending);
    try testing.expectEqual(@as(i32, 42), next.pending_info[11].pid);
    try testing.expectEqual(@as(u64, 0), next.actions[9].handler);
    try testing.expectEqual(@as(u64, 1), next.actions[11].handler);
    try testing.expectEqual(@as(usize, 0), next.signal_depth);
}

test "Linux rt frame offsets, red zone, alignment and privilege flags" {
    const testing = std.testing;
    const address = frameAddress(0x100000).?;
    try testing.expectEqual(@as(u64, 8), address % 16);
    try testing.expect(address + @sizeOf(RtFrame) <= 0x100000 - 128);
    try testing.expectEqual(@as(?u64, null), frameAddress(32));
    try testing.expectEqual(@as(?u64, null), frameAddress(user_end));
    const flags = safeFlags(std.math.maxInt(u64));
    try testing.expectEqual(@as(u64, 0), flags & ((3 << 12) | (1 << 14) | (1 << 17) | (1 << 19) | (1 << 20)));
    try testing.expectEqual(@as(u64, 0x202), flags & 0x202);
    var sc: SigContext = std.mem.zeroes(SigContext);
    sc.cs = 0x1b;
    sc.ss = 0x23;
    sc.rip = 0x400000;
    sc.rsp = 0x100000;
    try testing.expect(validContext(&sc, 0x1b, 0x23));
    sc.cs = 8;
    try testing.expect(!validContext(&sc, 0x1b, 0x23));
    sc.cs = 0x1b;
    sc.rip = user_end;
    try testing.expect(!validContext(&sc, 0x1b, 0x23));
}

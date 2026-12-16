const std = @import("std");
const x86 = @import("../x86_64.zig");
const cpu = @import("cpu.zig");
const gdt = @import("gdt.zig");
const Context = @import("idt.zig").Context;

extern fn linuxSyscallDispatch(ctx: *Context) callconv(.{ .x86_64_sysv = .{} }) void;

const MSR = enum(u32) {
    efer = 0xc0000080,
    star = 0xc0000081,
    lstar = 0xc0000082,
    fmask = 0xc0000084,
};

inline fn readMSR(msr: MSR) u64 {
    var low: u32 = undefined;
    var high: u32 = undefined;
    asm volatile ("rdmsr"
        : [_] "={eax}" (low),
          [_] "={edx}" (high),
        : [_] "{ecx}" (@backingInt(msr)),
        : .{ .memory = true });
    return @as(u64, low) | (@as(u64, high) << 32);
}

inline fn writeMSR(msr: MSR, value: u64) void {
    asm volatile ("wrmsr"
        :
        : [_] "{eax}" (@as(u32, @truncate(value))),
          [_] "{edx}" (@as(u32, @truncate(value >> 32))),
          [_] "{ecx}" (@backingInt(msr)),
        : .{ .memory = true });
}

/// Run on every CPU after feature setup, with GS and entry stacks initialized.
pub fn init() void {
    if (x86.cpuid(0x80000000, 0).eax < 0x80000001 or
        x86.cpuid(0x80000001, 0).edx & (1 << 11) == 0)
        @panic("SYSCALL is required");

    // Only STAR's kernel half is used: this GDT is not ordered for SYSRET.
    writeMSR(.star, @as(u64, gdt.kernel_code) << 32);
    writeMSR(.lstar, @intFromPtr(&entry));
    // IF, DF, TF, AC, NT: no interrupts or unsafe live flags before the frame.
    writeMSR(.fmask, (1 << 9) | (1 << 10) | (1 << 8) | (1 << 18) | (1 << 14));
    writeMSR(.efer, readMSR(.efer) | 1);
}

comptime {
    std.debug.assert(gdt.kernel_code == 0x08);
    std.debug.assert(gdt.kernel_data == gdt.kernel_code + 8);
    std.debug.assert(@offsetOf(cpu.CpuLocal, "syscall_kernel_rsp") == 8);
    std.debug.assert(@offsetOf(cpu.CpuLocal, "syscall_user_rsp") == 16);
    const fields = .{
        "ds",         "es",  "rax", "rbx",    "rcx", "rdx", "rsi", "rdi", "rbp",
        "r8",         "r9",  "r10", "r11",    "r12", "r13", "r14", "r15", "vector",
        "error_code", "rip", "cs",  "rflags", "rsp", "ss",
    };
    for (fields, 0..) |field, i| std.debug.assert(@offsetOf(Context, field) == i * 8);
    std.debug.assert(@sizeOf(Context) == 24 * 8);
}

// Vector 2 uses IST4 and live-GS detection, including before this first SWAPGS
// and after the return-side SWAPGS. Maskable IRQs stay off in both windows.
fn entry() callconv(.naked) void {
    asm volatile (
        \\swapgs
        \\mov %rsp, %gs:16
        \\mov %gs:8, %rsp
        // Capture user RSP in the frame before any dispatch/yield can overwrite GS scratch.
        \\pushq %[udata]
        \\pushq %gs:16
        \\push %r11
        \\pushq %[ucode]
        \\push %rcx
        \\pushq $0
        \\pushq $0x81
        \\push %r15
        \\push %r14
        \\push %r13
        \\push %r12
        \\push %r11
        \\push %r10
        \\push %r9
        \\push %r8
        \\push %rbp
        \\push %rdi
        \\push %rsi
        \\push %rdx
        \\push %rcx
        \\push %rbx
        \\push %rax
        \\xor %eax, %eax
        \\mov %es, %ax
        \\push %rax
        \\mov %ds, %ax
        \\push %rax
        \\cld
        \\mov %[kdata], %ax
        \\mov %ax, %ds
        \\mov %ax, %es
        // RBX survives the SysV call, even if the handler yields and migrates.
        \\mov %rsp, %rbx
        \\mov %rsp, %rdi
        \\and $-16, %rsp
        \\call linuxSyscallDispatch
        \\cli
        \\mov %rbx, %rsp
        \\pop %rax
        \\mov %ax, %ds
        \\pop %rax
        \\mov %ax, %es
        \\pop %rax
        \\pop %rbx
        \\pop %rcx
        \\pop %rdx
        \\pop %rsi
        \\pop %rdi
        \\pop %rbp
        \\pop %r8
        \\pop %r9
        \\pop %r10
        \\pop %r11
        \\pop %r12
        \\pop %r13
        \\pop %r14
        \\pop %r15
        \\add $16, %rsp
        \\swapgs
        \\iretq
        :
        : [udata] "i" (gdt.user_data | 3),
          [ucode] "i" (gdt.user_code | 3),
          [kdata] "i" (gdt.kernel_data),
    );
}

const std = @import("std");
const x86 = @import("../x86_64.zig");
const gdt = @import("gdt.zig");
const vmm = @import("root").vmm;
const sched = @import("root").sched;
const log = std.log.scoped(.idt);

pub const InterruptHandler = *const fn (ctx: *Context) callconv(.{ .x86_64_sysv = .{} }) void;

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

/// Interrupt Descriptor Table
const IDT = struct {
    entries: [256]Entry = undefined,
    descriptor: Descriptor = .{},

    const Entry = packed struct(u128) {
        offset_low: u16,
        selector: u16,
        ist: u3,
        reserved0: u5 = 0,
        gate_type: u4,
        zero: u1 = 0,
        dpl: u2, // Descriptor Privilege Level
        p: u1, // present flag
        offset_mid: u16,
        offset_high: u32,
        reserved1: u32 = 0,

        const interrupt_gate = 0b1110;
        const trap_gate = 0b1111;

        fn init(handler: u64, ist: u3) Entry {
            return .{
                .offset_low = @truncate(handler),
                .selector = gdt.kernel_code,
                .ist = ist,
                .gate_type = interrupt_gate,
                .dpl = 0b00,
                .p = 1,
                .offset_mid = @truncate(handler >> 16),
                .offset_high = @truncate(handler >> 32),
            };
        }
    };

    const Descriptor = packed struct(u80) {
        limit: u16 = @sizeOf([256]Entry) - 1,
        base: u64 = undefined,
    };
};

const exceptions = [_][]const u8{
    "Division by zero",
    "Debug",
    "Non-maskable Interrupt",
    "Breakpoint",
    "Overflow",
    "Bound Range Exceeded",
    "Invalid Opcode",
    "Device Not Available",
    "Double Fault",
    "Coprocessor Segment Overrun",
    "Invalid TSS",
    "Segment Not Present",
    "Stack-Segment Fault",
    "General Protection Fault",
    "Page Fault",
    "Reserved",
    "x87 Floating-Point Exception",
    "Alignment Check",
    "Machine Check",
    "SIMD Floating-Point Exception",
    "Virtualization Exception",
    "Control Protection Exception",
    "Reserved",
    "Reserved",
    "Reserved",
    "Reserved",
    "Reserved",
    "Reserved",
    "Hypervisor Injection Exception",
    "VMM Communication Exception",
    "Security Exception",
    "Reserved",
};

const page_fault_vector = 0x0e;
pub const syscall_vector: u8 = 0x80;
pub var panic_ipi_vector: u8 = undefined;
var next_vector: u8 = exceptions.len;

var isr: [256]InterruptHandler = @splat(defaultHandler);
var idt: IDT = .{};

pub fn init() void {
    idt.descriptor.base = @intFromPtr(&idt.entries);

    inline for (0..256) |vector| {
        const handler = makeHandler(vector);
        idt.entries[vector] = IDT.Entry.init(@intFromPtr(handler), 0);
    }

    setIST(2, 4); // NMI must not touch the interrupted (possibly user) RSP.
    setIST(page_fault_vector, 2); // page fault uses IST 2
    panic_ipi_vector = allocVector();
    idt.entries[panic_ipi_vector] = IDT.Entry.init(@intFromPtr(&panicHandler), 0);

    reload();
}

pub fn reload() void {
    asm volatile (
        \\lidt (%[idtr])
        :
        : [idtr] "r" (&idt.descriptor),
        : .{ .memory = true });
}

pub fn allocVector() u8 {
    while (true) {
        const vector = @atomicLoad(u8, &next_vector, .acquire);
        // 0xf0 is reserved for the APIC NMI; never wrap the allocator.
        if (vector >= 0xf0) @panic("IDT exhausted");
        if (@cmpxchgWeak(u8, &next_vector, vector, vector + 1, .acq_rel, .acquire) != null) continue;
        if (vector != syscall_vector) return vector;
    }
}

/// Configure before SMP starts; leaves the entry as an interrupt gate (IF cleared).
pub fn configureDPL(vector: u8, dpl: u2) void {
    idt.entries[vector].dpl = dpl;
}

pub inline fn setIST(vector: u8, ist: u3) void {
    idt.entries[vector].ist = ist;
}

pub inline fn registerHandler(vector: u8, handler: InterruptHandler) void {
    isr[vector] = handler;
}

fn panicHandler() callconv(.naked) noreturn {
    x86.disableInterrupts();
    x86.halt();
}

fn defaultHandler(ctx: *Context) callconv(.{ .x86_64_sysv = .{} }) void {
    const cr2 = x86.readRegister("cr2");

    if (ctx.cs & 3 == 3 and ctx.vector < exceptions.len) {
        switch (ctx.vector) {
            0x0e => {
                if (vmm.handlePageFault(cr2, @bitCast(@as(u32, @intCast(ctx.error_code))))) {
                    return;
                } else |err| {
                    log.err("failed to handle page fault: {}", .{err});
                }
            },
            else => {},
        }
        sched.exit(@intCast(128 + ctx.vector));
    }

    const cr3 = x86.readRegister("cr3");
    std.debug.panic(
        \\Unhandled interruption "{s}" triggered, dumping context
        \\vector: 0x{x:0>2}               error code: 0x{x}
        \\ds:  0x{x:0>16}    es:     0x{x:0>16}
        \\rax: 0x{x:0>16}    rbx:    0x{x:0>16}
        \\rcx: 0x{x:0>16}    rdx:    0x{x:0>16}
        \\rsi: 0x{x:0>16}    rdi:    0x{x:0>16}
        \\rbp: 0x{x:0>16}    r8:     0x{x:0>16}
        \\r9:  0x{x:0>16}    r10:    0x{x:0>16}
        \\r11: 0x{x:0>16}    r12:    0x{x:0>16}
        \\r13: 0x{x:0>16}    r14:    0x{x:0>16}
        \\r15: 0x{x:0>16}    rip:    0x{x:0>16}
        \\cs:  0x{x:0>16}    rflags: 0x{x:0>16}
        \\rsp: 0x{x:0>16}    ss:     0x{x:0>16}
        \\cr2: 0x{x:0>16}    cr3:    0x{x:0>16}
    , .{
        if (ctx.vector < exceptions.len) exceptions[ctx.vector] else "Unknown",
        ctx.vector,
        ctx.error_code,
        ctx.ds,
        ctx.es,
        ctx.rax,
        ctx.rbx,
        ctx.rcx,
        ctx.rdx,
        ctx.rsi,
        ctx.rdi,
        ctx.rbp,
        ctx.r8,
        ctx.r9,
        ctx.r10,
        ctx.r11,
        ctx.r12,
        ctx.r13,
        ctx.r14,
        ctx.r15,
        ctx.rip,
        ctx.cs,
        ctx.rflags,
        ctx.rsp,
        ctx.ss,
        cr2,
        cr3,
    });
}

fn makeHandler(comptime vector: u8) *const fn () callconv(.naked) void {
    return struct {
        fn handler() callconv(.naked) void {
            const has_error_code = switch (vector) {
                0x8 => true,
                0xa...0xe => true,
                0x11 => true,
                0x15 => true,
                0x1d...0x1e => true,
                else => false,
            };
            if (!has_error_code) asm volatile ("pushq $0");

            // An i8 immediate sign-extends vectors >= 0x80 during PUSHQ.
            asm volatile (
                \\pushq %[vector]
                \\jmp commonStub
                :
                : [vector] "i" (@as(u64, vector)),
            );
        }
    }.handler;
}

comptime {
    std.debug.assert(@sizeOf(Context) == 192);
    std.debug.assert(@offsetOf(Context, "vector") == 0x88);
    std.debug.assert(@offsetOf(Context, "error_code") == 0x90);
    std.debug.assert(@offsetOf(Context, "cs") == 0xa0);
}

export fn commonStub() callconv(.naked) void {
    asm volatile (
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
    );

    // All GPRs are saved before RDMSR. NMI may see kernel CS with user GS on
    // either side of SYSCALL/IRET's SWAPGS; ordinary IRQs still use saved CS.
    // IST4 has a fixed top: NMI handlers must not schedule, enable IRQs, or fault
    // through an exception IRET that could unblock a recursively delivered NMI.
    asm volatile (
        \\xor %eax, %eax
        \\cmpq $2, 0x88(%rsp)
        \\jne 1f
        \\mov $0xc0000101, %ecx
        \\rdmsr
        \\test %edx, %edx
        \\js 2f
        \\jmp 3f
        \\1:
        \\cmpq %[kcode], 0xa0(%rsp)
        \\je 2f
        \\3:
        \\swapgs
        \\mov $1, %eax
        \\jmp 4f
        \\2:
        \\xor %eax, %eax
        \\4:
        // The private decision lives below Context, never in per-CPU scratch.
        \\mov %rsp, %rbx
        \\push %rax
        \\and $-16, %rsp
        \\cld
        :
        : [kcode] "i" (gdt.kernel_code),
    );

    asm volatile (
        \\mov 0x88(%rbx), %rcx
        \\mov %rbx, %rdi
        \\call *(%rax,%rcx,8)
        :
        : [_] "{rax}" (&isr),
    );

    // Once the handler has consumed vector/error, reuse error for the return
    // decision so it survives restoring every GPR. Normal returns honor CS edits.
    asm volatile (
        \\cli
        \\mov %rbx, %rsp
        \\xor %eax, %eax
        \\cmpq $2, 0x88(%rsp)
        \\jne 1f
        \\mov -8(%rsp), %rax
        \\jmp 2f
        \\1:
        \\cmpq %[kcode], 0xa0(%rsp)
        \\setne %al
        \\2:
        \\mov %rax, 0x90(%rsp)
        :
        : [kcode] "i" (gdt.kernel_code),
    );

    asm volatile (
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
    );

    asm volatile (
        \\cmpq $0, 8(%rsp)
        \\je 1f
        \\swapgs
        \\1:
        \\add $16, %rsp
        \\iretq
    );
}

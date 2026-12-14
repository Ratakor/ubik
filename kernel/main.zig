const std = @import("std");
const builtin = @import("builtin");
const limine = @import("limine");
const ubik = @import("ubik");
pub const arch = @import("arch.zig").native;
const debug = @import("debug.zig");
pub const serial = @import("serial.zig");
const syscall = @import("syscall.zig");
const userspace = @import("userspace.zig");
const event = @import("event.zig");
pub const pmm = @import("mm/pmm.zig");
pub const vmm = @import("mm/vmm.zig");
const acpi = @import("acpi.zig");
pub const sched = @import("sched.zig");
pub const smp = @import("smp.zig");
pub const time = @import("time.zig");
pub const vfs = @import("vfs.zig");
const tmpfs = @import("fs/tmpfs.zig");
const ps2 = @import("ps2.zig");
const TTY = @import("TTY.zig");
const HeapAllocator = @import("mm/HeapAllocator.zig");
const lib = @import("lib.zig");

pub const SpinLock = lib.SpinLock;
pub const term = lib.term;

pub const kernel_self_test = @import("build_options").self_test;
pub const panic = std.debug.FullPanic(debug.panic);
pub const std_options: std.Options = .{
    .page_size_min = pmm.page_size,
    .page_size_max = pmm.page_size,
    .log_level = if (builtin.mode == .debug) .debug else .info,
    .logFn = debug.log,
};

// Standard-library diagnostics must not create hosted threads or perform OS I/O.
pub const std_options_debug_io: std.Io = .failing;
pub const std_options_debug_threaded_io: ?*std.Io.Threaded = null;
pub const os = struct {
    pub const heap = struct {
        pub const page_allocator: std.mem.Allocator = .{
            .ptr = undefined,
            .vtable = &@import("mm/PageAllocator.zig").vtable,
        };
    };
};

var heap: HeapAllocator = .{};
pub const allocator = heap.allocator();
pub var tty0: ?*TTY = null;

pub export var boot_info_request: limine.BootloaderInfoRequest = .{};
pub export var hhdm_request: limine.HhdmRequest = .{};
pub export var framebuffer_request: limine.FramebufferRequest = .{};
pub export var memory_map_request: limine.MemoryMapRequest = .{};
pub export var kernel_file_request: limine.KernelFileRequest = .{};
pub export var kernel_address_request: limine.KernelAddressRequest = .{};
pub export var rsdp_request: limine.RsdpRequest = .{};
pub export var smp_request: limine.SmpRequest = .{};
pub export var boot_time_request: limine.BootTimeRequest = .{};
pub export var module_request: limine.ModuleRequest = .{};
pub export var base_revision: limine.BaseRevision = .{ .revision = 2 };

fn callback(tty: *TTY, cb: TTY.Callback, arg1: u64, arg2: u64, arg3: u64) void {
    _ = tty;
    // TODO: https://github.com/limine-bootloader/limine/blob/v5.x-branch/PROTOCOL.md#terminal-callback
    switch (cb) {
        else => std.log.warn("unhandled callback: `{}` with args: {}, {}, {}", .{
            cb,
            arg1,
            arg2,
            arg3,
        }),
    }
}

export fn _start() noreturn {
    arch.disableInterrupts();

    std.debug.assert(base_revision.is_supported());
    debug.init();
    serial.init();
    arch.init();
    // Install fallback IRQ handlers before VMM and scheduler vector handlers.
    event.init();
    pmm.init();
    vmm.init();
    acpi.init();

    sched.init();
    syscall.init();
    smp.init();
    time.init();

    const entry = if (kernel_self_test) &@import("tests/guest.zig").run else &main;
    const kernel_thread = sched.Thread.initKernel(entry, null, 1) catch unreachable;
    if (comptime kernel_self_test) kernel_thread.self_test_cpu = 0;
    sched.enqueue(kernel_thread) catch unreachable;

    arch.enableInterrupts();
    arch.halt();
}

fn main(_: ?*anyopaque) callconv(.c) void {
    arch.disableInterrupts();
    std.log.debug("in main with cpu {}", .{smp.thisCpu().id});
    arch.enableInterrupts();

    // TODO: filesystem
    // vfs.init();
    // tmpfs.init();
    // vfs.mount(vfs.root_node, null, "/", "tmpfs") catch unreachable;

    // TODO: pci
    // TODO: expand the minimal serial write/yield/exit syscall interface
    // TODO: basic IPC

    // TODO: load /bin/init from VFS instead of embedding the static image

    // move these to userspace
    // TODO: server with posix syscalls
    // TODO: filesystem
    // TODO: IPC: pipe, socket (TCP, UDP, Unix)

    ps2.init();

    const fb = framebuffer_request.response.?.framebuffers()[0];
    tty0 = TTY.init(allocator, fb.address, fb.width, fb.height, callback) catch unreachable;

    const boot_info = boot_info_request.response.?;
    tty0.?.writer().print("Welcome to Ubik, brought to you by {s} {s} :)\n", .{
        boot_info.name,
        boot_info.version,
    }) catch unreachable;

    // Exercise kernel-thread startup and automatic exit before userspace init.
    inline for (0..10) |i| {
        const thread = sched.Thread.initKernel(&dummy, null, 1) catch unreachable;
        thread.tid = i;
        std.log.debug("enqueuing thread {}", .{i});
        sched.enqueue(thread) catch unreachable;
    }
    // time.nanosleep(std.time.ns_per_s);
    // try tty0.?.writer().print("Hello, World!\n", .{});

    arch.disableInterrupts();
    std.log.debug("cpu model: {}", .{smp.thisCpu().cpu_model});
    std.log.debug("cpu family: {}", .{smp.thisCpu().cpu_family});
    std.log.debug("cpu manufacturer: {s}", .{smp.thisCpu().cpu_manufacturer});
    const cpu_name = smp.thisCpu().cpu_name;
    const cpu_name_slice = cpu_name[0 .. std.mem.indexOfScalar(u8, cpu_name[0..], 0) orelse cpu_name.len];
    std.log.debug("cpu name: {s}", .{cpu_name_slice});
    arch.enableInterrupts();

    const init = userspace.spawn(@embedFile("init_elf"), &.{"init"}, &.{"UBIK=1"}) catch |err|
        std.debug.panic("Cannot start userspace init: {}", .{err});
    const status = init.waitExited();
    init.deinit() catch |err| std.debug.panic("Cannot reap init: {}", .{err});
    std.log.info("init exited with status {d}", .{status});
    if (status != 0) @panic("userspace init failed");
    sched.die();
}

fn dummy(_: ?*anyopaque) callconv(.c) void {
    arch.disableInterrupts();
    const cpu = smp.thisCpu();
    std.log.debug("in dummy with cpu {} and thread {*}", .{ cpu.id, cpu.current_thread });
    arch.enableInterrupts();
    // for (0..10_000) |_| {}
}

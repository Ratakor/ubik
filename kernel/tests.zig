//! Host test entry point: keep the module root at kernel/ for production imports.
pub const harness = switch (@import("test_options").suite) {
    .lock => @import("tests/host/lock.zig"),
    .vmm => @import("tests/host/vmm.zig"),
    .io => @import("tests/host/io.zig"),
    .elf => @import("tests/host/elf.zig"),
    .syscall => @import("tests/host/syscall.zig"),
    .tar => @import("tests/host/tar.zig"),
    .initramfs => @import("tests/host/initramfs.zig"),
    .thread => @import("tests/host/thread.zig"),
    .fd => @import("tests/host/fd.zig"),
    .user_memory => @import("tests/host/user_memory.zig"),
    .linux_stack => @import("tests/host/linux_stack.zig"),
    .linux => @import("tests/host/linux.zig"),
};

comptime {
    _ = harness;
}

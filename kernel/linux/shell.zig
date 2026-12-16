//! Explicit standalone Linux login owner; the default native boot is unchanged.
const std = @import("std");
const root = @import("root");
const userspace = @import("../userspace.zig");
const terminal = @import("terminal.zig");

pub fn run(_: ?*anyopaque) callconv(.c) void {
    @import("../boot.zig").init() catch |err| std.debug.panic("Cannot mount Bash archive: {}", .{err});
    const process = userspace.createLinuxFromFile(root.vfs.root_node, "/bin/bash", &.{ "bash", "--noprofile", "--norc", "-i" }, &.{
        "PATH=/bin", "HOME=/", "PWD=/", "TERM=dumb", "LC_ALL=C", "PS1=UBIK_PROMPT> ", "PS2=UBIK_MORE> ",
    }) catch |err| std.debug.panic("Cannot load Bash: {}", .{err});
    terminal.attach(process.sid, process.pgid) catch |err| std.debug.panic("Cannot attach serial terminal: {}", .{err});
    root.serial.print("Ubik serial Bash: /bin is read-only, /tmp is in-memory.\n", .{});
    root.sched.enqueue(process.threads.items[0]) catch |err| std.debug.panic("Cannot schedule Bash: {}", .{err});
    const status = process.waitExited();
    process.deinit() catch |err| std.debug.panic("Cannot reap Bash: {}", .{err});
    root.serial.print("UBIK BASH shell exited status={d}\n", .{status});
}

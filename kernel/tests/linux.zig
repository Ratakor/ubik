//! Linux ABI milestones run separately from the native regression matrix.
const std = @import("std");
const root = @import("root");
const userspace = @import("../userspace.zig");
const fail = @import("guest.zig").fail;

var nmi_target: usize = 0;
var nmi_count: std.atomic.Value(u32) = .init(0);
var nmi_wrong_cpu: std.atomic.Value(bool) = .init(false);
var nmi_user: std.atomic.Value(u32) = .init(0);
var nmi_kernel: std.atomic.Value(u32) = .init(0);

fn nmiHandler(ctx: *root.arch.Context) callconv(.{ .x86_64_sysv = .{} }) void {
    if (root.smp.thisCpu().id != nmi_target) nmi_wrong_cpu.store(true, .monotonic);
    if (ctx.cs & 3 == 3) {
        _ = nmi_user.fetchAdd(1, .monotonic);
    } else {
        _ = nmi_kernel.fetchAdd(1, .monotonic);
    }
    _ = nmi_count.fetchAdd(1, .release);
}

fn waitForIpiDelivery() void {
    const icr_low: *volatile u32 = @ptrFromInt(root.arch.apic.lapic_base + 0x300);
    while (icr_low.* & (1 << 12) != 0) std.atomic.spinLoopHint();
}

fn stressNmi(process: *root.sched.Process) void {
    var active_sends: u32 = 0;
    for (1..65) |expected| {
        // Serialize against this CPU's timer/scheduler use of the shared ICR.
        const old = root.arch.toggleInterrupts(false);
        waitForIpiDelivery();
        root.arch.apic.sendIPI(root.smp.cpus[nmi_target].lapic_id, .{
            .vector = 2,
            .delivery_mode = 0b100,
        });
        waitForIpiDelivery();
        if (!process.exited.load(.acquire)) active_sends += 1;
        _ = root.arch.toggleInterrupts(old);

        // Also yield when a self-NMI has already acknowledged: the probe must
        // get CPU time in the single-CPU guest, not just after all 64 sends.
        root.sched.yield();
        while (nmi_count.load(.acquire) < expected) root.sched.yield();
    }
    if (nmi_count.load(.acquire) != 64 or nmi_wrong_cpu.load(.monotonic))
        fail("Linux NMI acknowledgement/target");
    if (active_sends == 0) fail("Linux NMI probe already exited");
    root.serial.print("UBIK LINUX NMI telemetry target={d} ack={d} user_cs={d} kernel_cs={d} active_sends={d}\n", .{
        nmi_target, nmi_count.load(.acquire), nmi_user.load(.monotonic), nmi_kernel.load(.monotonic), active_sends,
    });
    root.serial.print("UBIK LINUX NMI PASS\n", .{});
}

fn execute(path: []const u8, argv: []const []const u8) void {
    executeWithTerminal(path, argv, false);
}

fn executeWithTerminal(path: []const u8, argv: []const []const u8, interactive: bool) void {
    root.serial.print("UBIK LINUX loading {s}\n", .{path});
    const process = userspace.createLinuxFromFile(root.vfs.root_node, path, argv, &.{ "PATH=/bin", "HOME=/", "PWD=/", "TERM=dumb", "LC_ALL=C", "PS1=UBIK_PROMPT> ", "PS2=UBIK_MORE> " }) catch |err|
        std.debug.panic("Cannot load Linux program {s}: {}", .{ path, err });
    if (interactive) @import("../linux/terminal.zig").attach(process.sid, process.pgid) catch fail("Linux terminal attach");
    const thread = process.threads.items[0];
    thread.self_test_cpu = nmi_target;
    var done: root.sched.TestCompletion = .{};
    thread.self_test_completion = &done;
    root.sched.enqueue(thread) catch fail("Linux enqueue");
    if (std.mem.eql(u8, path, "/bin/linux-probe")) stressNmi(process);
    const status = process.waitExited();
    while (!done.reclaimed.load(.acquire)) root.sched.yield();
    if (status != 0) std.debug.panic("Linux program {s} exited with status {d}", .{ path, status });
    if (!process.fds.isEmpty() or done.stack_pages != 2 * root.sched.Thread.stack_pages)
        fail("Linux process resource retirement");
    process.deinit() catch fail("Linux process reap");
    root.serial.print("UBIK LINUX reaped {s}\n", .{if (interactive) "interactive bash" else path});
}

pub fn run(_: ?*anyopaque) callconv(.c) void {
    @import("../boot.zig").init() catch fail("Linux boot archive");
    root.serial.print("UBIK LINUX START cpus={d}\n", .{root.smp.cpus.len});
    nmi_target = if (root.smp.cpus.len == 4) 1 else 0;
    root.arch.idt.registerHandler(2, nmiHandler);
    execute("/bin/linux-probe", &.{"linux-probe"});
    execute("/bin/linux-hello", &.{"linux-hello"});
    execute("/bin/linux-regress", &.{"linux-regress"});
    execute("/bin/bash", &.{
        "bash", "--noprofile", "--norc", "-c",
        \\echo UBIK BASH hello || exit 10
        \\printf 'external command\n' > /tmp/linux-cat-input || exit 11
        \\/bin/cat /tmp/linux-cat-input > /tmp/linux-cat-output || exit 12
        \\actual=$(cat /tmp/linux-cat-output && printf '.') || exit 13
        \\[[ "$actual" == $'external command\n.' ]] || exit 14
        \\echo UBIK BASH external PASS || exit 15
        \\printf 'UBIK BASH pipeline\n' | cat | /bin/cat
        \\statuses=("${PIPESTATUS[@]}")
        \\[[ "${#statuses[@]}" == 3 && "${statuses[0]}" == 0 && "${statuses[1]}" == 0 && "${statuses[2]}" == 0 ]] || exit 20
        \\set -o pipefail || exit 21
        \\if cat /tmp/linux-cat-missing 2> /tmp/linux-cat-pipeline-error | cat > /tmp/linux-cat-pipeline-output; then
        \\    exit 22
        \\else
        \\    statuses=("${PIPESTATUS[@]}" "$?")
        \\    [[ "${#statuses[@]}" == 3 && "${statuses[0]}" == 1 && "${statuses[1]}" == 0 && "${statuses[2]}" == 1 ]] || exit 23
        \\fi
        \\printf -v data '%16384s' x || exit 25
        \\actual=$(printf %s "$data" | cat) || exit 26
        \\[[ "$actual" == "$data" ]] || exit 27
        \\echo UBIK BASH pipeline PASS || exit 24
        \\printf 'stale trailing data\n' > /tmp/linux-cat-output || exit 30
        \\printf 'first\n' | cat > /tmp/linux-cat-output
        \\statuses=("${PIPESTATUS[@]}")
        \\[[ "${#statuses[@]}" == 2 && "${statuses[0]}" == 0 && "${statuses[1]}" == 0 ]] || exit 31
        \\printf 'second\n' >> /tmp/linux-cat-output || exit 32
        \\actual=$(cat - < /tmp/linux-cat-output && printf '.') || exit 33
        \\[[ "$actual" == $'first\nsecond\n.' ]] || exit 34
        \\if cat /tmp/linux-cat-missing > /tmp/linux-cat-error-output 2> /tmp/linux-cat-error; then
        \\    exit 35
        \\else
        \\    [[ "$?" == 1 ]] || exit 36
        \\fi
        \\echo UBIK BASH redirection PASS || exit 37
    });
    executeWithTerminal("/bin/bash", &.{ "bash", "--noprofile", "--norc", "-i" }, true);
    root.arch.disableInterrupts();
    root.serial.print("UBIK LINUX PASS\n", .{});
    root.arch.out(u32, 0xf4, 0x10);
    root.arch.halt();
}

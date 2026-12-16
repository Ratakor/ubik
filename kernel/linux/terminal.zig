//! Single shared COM1 terminal backend with an explicitly attached login session.
//! read/write take kernel slices. ioctl takes a Linux user virtual address and
//! returns a Linux result/negative errno. Never hold a descriptor lock over read.
//! Foreground reads and control-character signals use the attached session.
//! No hangup propagation, background-write TOSTOP, or UART interrupts.
//! Editing is byte-oriented (no UTF-8/tab display-width tracking). One 4096-byte
//! record is buffered; slow readers can overflow the hardware receive FIFO.
const std = @import("std");
const root = @import("root");
const serial = @import("../serial.zig");
const user = @import("../user_memory.zig");

pub const Error = error{ WouldBlock, OperationNotSupported, Interrupted };
pub const TCGETS = 0x5401;
pub const TCSETS = 0x5402;
pub const TCSETSW = 0x5403;
pub const TCSETSF = 0x5404;
pub const TIOCGPGRP = 0x540f;
pub const TIOCSPGRP = 0x5410;
pub const TIOCGWINSZ = 0x5413;
pub const TIOCSWINSZ = 0x5414;
pub const POLLIN: u16 = 0x001;
pub const POLLOUT: u16 = 0x004;

// Linux x86_64 kernel ABI, NOT libc's larger struct termios with speed fields.
pub const Termios = extern struct {
    iflag: u32 = ICRNL,
    oflag: u32 = OPOST | ONLCR,
    cflag: u32 = 0xbf, // B38400 | CS8 | CREAD; stored, UART stays at 115200 8N1.
    lflag: u32 = ISIG | ICANON | ECHO | ECHOE | ECHOK | ECHOCTL | IEXTEN,
    line: u8 = 0,
    cc: [19]u8 = .{ 3, 28, 127, 21, 4, 0, 1, 0, 17, 19, 26, 0, 18, 15, 23, 22, 0, 0, 0 },
};
pub const Winsize = extern struct { rows: u16 = 24, cols: u16 = 80, xpixel: u16 = 0, ypixel: u16 = 0 };

pub const IGNCR: u32 = 0x80;
pub const ICRNL: u32 = 0x100;
pub const INLCR: u32 = 0x40;
pub const ISTRIP: u32 = 0x20;
pub const OPOST: u32 = 1;
pub const ONLCR: u32 = 4;
pub const ISIG: u32 = 1;
pub const ICANON: u32 = 2;
pub const ECHO: u32 = 8;
pub const ECHOE: u32 = 0x10;
pub const ECHOK: u32 = 0x20;
pub const ECHONL: u32 = 0x40;
pub const ECHOCTL: u32 = 0x200;
pub const IEXTEN: u32 = 0x8000;
pub const VERASE = 2;
pub const VKILL = 3;
pub const VEOF = 4;
pub const VTIME = 5;
pub const VMIN = 6;
pub const VEOL = 11;

comptime {
    if (@sizeOf(Termios) != 36 or @offsetOf(Termios, "cc") != 17 or @sizeOf(Winsize) != 8)
        @compileError("incorrect Linux terminal ABI");
}

const capacity = 4096;
var lock: root.SpinLock = .{};
var settings: Termios = .{};
var window: Winsize = .{};
var input: [capacity]u8 = undefined;
var length: usize = 0;
var offset: usize = 0;
// One completed record at a time; stop fetching UART bytes until consumed.
// A ready record with length zero is a one-shot canonical EOF, not a hangup.
var ready = false;
var session: i32 = -1;
var foreground: i32 = -1;
var worker_started = false;

/// The kernel login owner attaches the serial console to a new session.
/// Exec construction must not call this: it preserves terminal ownership.
pub fn attach(sid: i32, pgid: i32) !void {
    if (!worker_started) {
        const thread = try root.sched.Thread.initKernel(inputWorker, null, 1);
        errdefer thread.deinit() catch unreachable;
        try root.sched.enqueue(thread);
        worker_started = true;
    }
    lock.lock();
    session = sid;
    foreground = pgid;
    settings = .{};
    clearLocked();
    lock.unlock();
}

fn inputWorker(_: ?*anyopaque) callconv(.c) void {
    while (true) {
        pump();
        root.sched.yield();
    }
}

fn clearLocked() void {
    length = 0;
    offset = 0;
    ready = false;
}

fn matches(byte: u8, index: usize) bool {
    return settings.cc[index] != 0 and byte == settings.cc[index];
}

const Echo = struct {
    bytes: [4]u8 = undefined,
    len: usize = 0,
    signal: u7 = 0,
    fn add(self: *Echo, bytes: []const u8) void {
        @memcpy(self.bytes[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }
};

fn echoByte(echo: *Echo, byte: u8) void {
    if (byte == '\n' and settings.oflag & (OPOST | ONLCR) == OPOST | ONLCR) {
        echo.add("\r\n");
    } else if (settings.lflag & ECHOCTL != 0 and (byte < 32 or byte == 127) and byte != '\n' and byte != '\t') {
        echo.add(&.{ '^', if (byte == 127) '?' else byte + 64 });
    } else {
        echo.add(&.{byte});
    }
}

// At most one byte and a small echo description under the state lock. Actual
// echo transmission happens after unlock, so a stalled UART cannot lock input.
fn ingestLocked(original: u8) Echo {
    var echo: Echo = .{};
    var byte = original;
    if (settings.iflag & ISTRIP != 0) byte &= 0x7f;
    if (byte == '\r') {
        if (settings.iflag & IGNCR != 0) return echo;
        if (settings.iflag & ICRNL != 0) byte = '\n';
    } else if (byte == '\n' and settings.iflag & INLCR != 0) byte = '\r';
    if (settings.lflag & ISIG != 0) {
        const signal: u7 = if (matches(byte, 0)) 2 else if (matches(byte, 1)) 3 else if (matches(byte, 10)) 20 else 0;
        if (signal != 0) {
            clearLocked();
            if (settings.lflag & ECHO != 0) echoByte(&echo, byte);
            echo.signal = signal;
            return echo;
        }
    }
    const canonical = settings.lflag & ICANON != 0;
    const echoes = settings.lflag & ECHO != 0;
    if (canonical and matches(byte, VEOF)) {
        ready = true;
        return echo;
    }
    if (canonical and matches(byte, VERASE)) {
        if (length != 0) {
            length -= 1;
            if (echoes) {
                if (settings.lflag & ECHOE != 0) {
                    echo.add("\x08 \x08");
                } else echoByte(&echo, byte);
            }
        }
        return echo;
    }
    if (canonical and matches(byte, VKILL)) {
        length = 0;
        if (echoes) {
            echoByte(&echo, byte);
            if (settings.lflag & ECHOK != 0) echoByte(&echo, '\n');
        }
        return echo;
    }
    const delimiter = canonical and (byte == '\n' or matches(byte, VEOL));
    // Reserve room for a delimiter; overlong canonical lines discard new bytes.
    if (length < capacity - @as(usize, if (canonical and !delimiter) 1 else 0)) {
        input[length] = byte;
        length += 1;
        ready = !canonical or delimiter;
        if (echoes or (canonical and byte == '\n' and settings.lflag & ECHONL != 0)) echoByte(&echo, byte);
    }
    return echo;
}

/// Bounded input service. No background input or privileged host I/O at import.
fn pump() void {
    for (0..capacity) |_| {
        lock.lock();
        if (ready) {
            lock.unlock();
            return;
        }
        const byte = serial.tryRead() orelse {
            lock.unlock();
            return;
        };
        const echo = ingestLocked(byte);
        const sid = session;
        const pgid = foreground;
        lock.unlock();
        _ = serial.write(echo.bytes[0..echo.len]);
        if (echo.signal != 0 and pgid > 0) _ = root.sched.signalGroup(pgid, sid, echo.signal);
    }
}

/// Canonical reads return at most one record, with partial reads retained.
/// Raw mode supports VMIN=0/1, VTIME=0 only. No lock survives sched.yield().
pub fn read(buffer: []u8, nonblock: bool) Error!usize {
    if (buffer.len == 0) return 0;
    while (true) {
        if (root.sched.linuxSignalPending()) return error.Interrupted;
        const identity = root.sched.currentJobIdentity();
        lock.lock();
        const background = session == identity.sid and foreground > 0 and foreground != identity.pgid;
        lock.unlock();
        if (background) {
            _ = root.sched.signalGroup(identity.pgid, identity.sid, 21);
            return error.Interrupted;
        }
        pump();
        lock.lock();
        if (ready) {
            const count = @min(buffer.len, length - offset);
            @memcpy(buffer[0..count], input[offset..][0..count]);
            offset += count;
            if (offset == length) clearLocked();
            lock.unlock();
            return count;
        }
        const immediate = settings.lflag & ICANON == 0 and settings.cc[VMIN] == 0;
        lock.unlock();
        if (nonblock) return error.WouldBlock;
        if (immediate) return 0;
        root.sched.yield();
    }
}

/// Synchronous output with OPOST/ONLCR. Count is source bytes, not wire bytes.
/// Uses serial's data path, not its shared formatter; logs remain untranslated.
pub fn write(buffer: []const u8) Error!usize {
    lock.lock();
    const crlf = settings.oflag & (OPOST | ONLCR) == OPOST | ONLCR;
    lock.unlock();
    if (!crlf) return serial.write(buffer);
    var start: usize = 0;
    for (buffer, 0..) |byte, i| {
        if (byte != '\n') continue;
        _ = serial.write(buffer[start..i]);
        _ = serial.write("\r\n");
        start = i + 1;
    }
    _ = serial.write(buffer[start..]);
    return buffer.len;
}

/// Snapshot readiness in Linux poll bits; EOF is readable. Output is synchronous
/// and always writable (not a promise that UART transmission cannot busy-wait).
/// Call repeatedly when waiting: no event subscriptions/IRQ wakeups yet.
pub fn poll() u16 {
    pump();
    lock.lock();
    defer lock.unlock();
    return POLLOUT | @as(u16, if (ready) POLLIN else 0);
}

/// Unsupported ioctls return ENOTTY. Foreground groups must belong to the
/// attached session; attachment itself is owned by the kernel login launcher.
/// TCSETSW/F drain the physical transmitter outside the state lock. Concurrent
/// writers can extend the drain; output is not transactionally ordered with a
/// settings change. F drops software input and up to one UART FIFO of input.
/// Flags not implemented by this minimal line discipline round-trip as metadata;
/// in particular IXON/IEXTEN do not implement flow control or extended editing.
pub fn ioctl(request: u64, arg: u64) i64 {
    switch (request) {
        TCGETS => {
            lock.lock();
            var value = settings;
            lock.unlock();
            user.write(arg, std.mem.asBytes(&value)) catch return -14;
        },
        TCSETS, TCSETSW, TCSETSF => {
            var value: Termios = undefined;
            user.read(arg, std.mem.asBytes(&value)) catch return -14;
            if (value.line != 0) return -95;
            if (value.lflag & ICANON == 0 and (value.cc[VTIME] != 0 or value.cc[VMIN] > 1)) return -95;
            if (request != TCSETS) serial.flushOutput();
            lock.lock();
            const was_canonical = settings.lflag & ICANON != 0;
            settings = value;
            if (request == TCSETSF) {
                clearLocked();
                for (0..16) |_| {
                    _ = serial.tryRead() orelse break;
                }
            } else if (was_canonical and value.lflag & ICANON == 0 and length != 0) {
                ready = true;
            }
            lock.unlock();
        },
        TIOCGWINSZ => {
            lock.lock();
            var value = window;
            lock.unlock();
            user.write(arg, std.mem.asBytes(&value)) catch return -14;
        },
        TIOCSWINSZ => {
            var value: Winsize = undefined;
            user.read(arg, std.mem.asBytes(&value)) catch return -14;
            lock.lock();
            window = value;
            lock.unlock();
            // Window-size storage only; SIGWINCH delivery is not implemented.
        },
        TIOCGPGRP, TIOCSPGRP => {
            const identity = root.sched.currentJobIdentity();
            lock.lock();
            const sid = session;
            const pgid = foreground;
            lock.unlock();
            if (sid != identity.sid or sid < 0) return -25;
            if (request == TIOCGPGRP) {
                user.write(arg, std.mem.asBytes(&pgid)) catch return -14;
            } else {
                var group: i32 = undefined;
                user.read(arg, std.mem.asBytes(&group)) catch return -14;
                if (group <= 0) return -22;
                if (!root.sched.groupInSession(group, sid)) return -1;
                lock.lock();
                defer lock.unlock();
                if (session != sid) return -25;
                foreground = group;
            }
        },
        else => return -25,
    }
    return 0;
}

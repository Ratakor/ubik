//! Allocation-free initial stack for a static x86-64 SysV process.
const std = @import("std");
const AuxVal = @import("elf.zig").AuxVal;

pub const size: usize = 64 * 1024;
/// Combined limit for argv and environ (excluding their null terminators).
pub const max_strings: usize = 64;
const user_end: u64 = 0x800000000000;
const table_fixed_words: usize = 3 + 6 * 2; // argc, two null pointers, six aux pairs.

pub const BuildError = error{
    InvalidRange,
    TooManyStrings,
    EmbeddedNul,
    StackOverflow,
};

/// `storage` is the writable physical alias of [base, base + storage.len).
/// Inputs must remain stable and must not overlap storage. No user pointer is
/// dereferenced. All validation precedes writes, so errors leave storage intact.
/// The mapped span must lie above the null page in the lower canonical half;
/// its exclusive end may equal user_end. Aux values are copied unchanged,
/// including a zero PHDR. Returns a 16-byte-aligned virtual entry RSP.
pub fn build(storage: []u8, base: u64, argv: []const []const u8, environ: []const []const u8, aux: AuxVal) BuildError!u64 {
    return buildValidated(false, storage, base, argv, environ, aux, @splat(0));
}

/// Linux entry stack with caller-supplied AT_RANDOM bytes and zero credentials.
/// The same range, input lifetime, and failure-atomicity contract as build applies.
/// AT_EXECFN aliases the copied argv[0], or is zero when argv is empty.
/// This builder does not generate randomness; the caller must supply it.
pub fn buildLinux(storage: []u8, base: u64, argv: []const []const u8, environ: []const []const u8, aux: AuxVal, random: [16]u8) BuildError!u64 {
    return buildValidated(true, storage, base, argv, environ, aux, random);
}

fn buildValidated(comptime linux: bool, storage: []u8, base: u64, argv: []const []const u8, environ: []const []const u8, aux: AuxVal, random: [16]u8) BuildError!u64 {
    if (base < 4096 or base >= user_end) return error.InvalidRange;
    const end = std.math.add(u64, base, storage.len) catch return error.InvalidRange;
    if (end > user_end) return error.InvalidRange;
    if (argv.len > max_strings or environ.len > max_strings - argv.len) return error.TooManyStrings;
    const count = argv.len + environ.len;
    const table_bytes = (table_fixed_words + (if (linux) @as(usize, 8 * 2) else 0) + count) * @sizeOf(u64);
    const random_bytes: usize = if (linux) 16 else 0;
    const reserved_bytes = table_bytes + random_bytes;
    if (reserved_bytes > storage.len) return error.StackOverflow;

    var string_bytes: usize = 0;
    for ([_][]const []const u8{ argv, environ }) |strings| {
        for (strings) |string| {
            const bytes = std.math.add(usize, string.len, 1) catch return error.StackOverflow;
            if (bytes > storage.len - reserved_bytes - string_bytes) return error.StackOverflow;
            if (std.mem.indexOfScalar(u8, string, 0) != null) return error.EmbeddedNul;
            string_bytes += bytes;
        }
    }
    const rsp = (end - string_bytes - reserved_bytes) & ~@as(u64, 15);
    if (rsp < base) return error.StackOverflow;

    var pointers: [max_strings]u64 = undefined;
    var index: usize = 0;
    var top = storage.len - random_bytes;
    if (linux) @memcpy(storage[top..][0..16], &random);
    for ([_][]const []const u8{ argv, environ }) |strings| {
        for (strings) |string| {
            top -= string.len + 1;
            @memcpy(storage[top..][0..string.len], string);
            storage[top + string.len] = 0;
            pointers[index] = base + top;
            index += 1;
        }
    }
    var cursor: usize = @intCast(rsp - base);
    put(storage, &cursor, @intCast(argv.len));
    for (pointers[0..argv.len]) |pointer| put(storage, &cursor, pointer);
    put(storage, &cursor, 0);
    for (pointers[argv.len..count]) |pointer| put(storage, &cursor, pointer);
    put(storage, &cursor, 0);
    for ([_][2]u64{
        .{ 3, aux.phdr },
        .{ 4, aux.phent },
        .{ 5, aux.phnum },
        .{ 6, 4096 },
        .{ 9, aux.entry },
    }) |pair| {
        put(storage, &cursor, pair[0]);
        put(storage, &cursor, pair[1]);
    }
    if (linux) {
        for ([_][2]u64{
            .{ 11, 0 }, // AT_UID
            .{ 12, 0 }, // AT_EUID
            .{ 13, 0 }, // AT_GID
            .{ 14, 0 }, // AT_EGID
            .{ 17, 100 }, // AT_CLKTCK
            .{ 23, 0 }, // AT_SECURE
            .{ 25, end - 16 }, // AT_RANDOM
            .{ 31, if (argv.len == 0) 0 else pointers[0] }, // AT_EXECFN
        }) |pair| {
            put(storage, &cursor, pair[0]);
            put(storage, &cursor, pair[1]);
        }
    }
    put(storage, &cursor, 0);
    put(storage, &cursor, 0);
    // Alignment padding is not part of any string or table entry.
    @memset(storage[cursor..top], 0);
    return rsp;
}

fn put(storage: []u8, cursor: *usize, value: u64) void {
    std.mem.writeInt(u64, storage[cursor.*..][0..8], value, .little);
    cursor.* += 8;
}

const test_aux: AuxVal = .{ .entry = 0x401000, .phdr = 0x400040, .phent = 56, .phnum = 3 };

fn word(storage: []const u8, offset: usize) u64 {
    return std.mem.readInt(u64, storage[offset..][0..8], .little);
}

fn checkLayout(storage: []const u8, base: u64, rsp: u64, argv: []const []const u8, environ: []const []const u8, aux: AuxVal) !void {
    const testing = std.testing;
    try testing.expectEqual(@as(u64, 0), rsp % 16);
    try testing.expect(rsp >= base);
    var cursor: usize = @intCast(rsp - base);
    try testing.expectEqual(@as(u64, @intCast(argv.len)), word(storage, cursor));
    cursor += 8;
    var top = storage.len;
    for ([_][]const []const u8{ argv, environ }) |strings| {
        for (strings) |string| {
            top -= string.len + 1;
            const pointer = word(storage, cursor);
            try testing.expectEqual(base + top, pointer);
            try testing.expectEqualStrings(string, storage[top..][0..string.len]);
            try testing.expectEqual(@as(u8, 0), storage[top + string.len]);
            cursor += 8;
        }
        try testing.expectEqual(@as(u64, 0), word(storage, cursor));
        cursor += 8;
    }
    for ([_]u64{ 3, aux.phdr, 4, aux.phent, 5, aux.phnum, 6, 4096, 9, aux.entry, 0, 0 }) |expected| {
        try testing.expectEqual(expected, word(storage, cursor));
        cursor += 8;
    }
    try testing.expect(cursor <= top);
    try testing.expect(top - cursor < 16);
    for (storage[cursor..top]) |byte| try testing.expectEqual(@as(u8, 0), byte);
}

test "complete entry layout, strings, aux vector and virtual alignment" {
    var storage: [size]u8 = @splat(0xa5);
    const argv = [_][]const u8{ "/bin/init", "", "argument" };
    const environ = [_][]const u8{ "PATH=/bin", "TERM=ubik" };
    // Neither the physical alias nor the virtual base needs alignment.
    const base: u64 = 0x700003;
    const rsp = try build(storage[1..], base, &argv, &environ, test_aux);
    try checkLayout(storage[1..], base, rsp, &argv, &environ, test_aux);
    try std.testing.expectEqual(@as(u8, 0xa5), storage[0]);
    for (storage[1..][0..@intCast(rsp - base)]) |byte| try std.testing.expectEqual(@as(u8, 0xa5), byte);
}

test "empty vectors and zero PHDR at canonical upper boundary" {
    var storage: [size]u8 = undefined;
    var aux = test_aux;
    aux.phdr = 0;
    const base = user_end - size;
    const rsp = try build(&storage, base, &.{}, &.{}, aux);
    try checkLayout(&storage, base, rsp, &.{}, &.{}, aux);
}

test "exact fit and full 64 KiB stack capacity" {
    var minimal: [128]u8 = undefined;
    const rsp = try build(&minimal, 4096, &.{}, &.{}, test_aux);
    try std.testing.expectEqual(@as(u64, 4096), rsp);
    try checkLayout(&minimal, 4096, rsp, &.{}, &.{}, test_aux);

    var storage: [size]u8 = undefined;
    // One pointer adds eight bytes to the fixed 120-byte table.
    const string: [size - 128 - 1]u8 = @splat('x');
    const full_rsp = try build(&storage, 4096, &.{&string}, &.{}, test_aux);
    try std.testing.expectEqual(@as(u64, 4096), full_rsp);
    try checkLayout(&storage, 4096, full_rsp, &.{&string}, &.{}, test_aux);
    const oversized: [size - 128]u8 = @splat('x');
    try expectRejected(error.StackOverflow, &storage, 4096, &.{&oversized}, &.{});
}

test "empty argv with environment and maximum combined string count" {
    var storage: [size]u8 = undefined;
    const strings: [max_strings][]const u8 = @splat("");
    var rsp = try build(&storage, 4096, &.{}, &strings, test_aux);
    try checkLayout(&storage, 4096, rsp, &.{}, &strings, test_aux);
    rsp = try build(&storage, 4096, strings[0..32], strings[32..], test_aux);
    try checkLayout(&storage, 4096, rsp, strings[0..32], strings[32..], test_aux);
    rsp = try build(&storage, 4096, &strings, &.{}, test_aux);
    try checkLayout(&storage, 4096, rsp, &strings, &.{}, test_aux);
}

fn expectRejected(expected: BuildError, storage: []u8, base: u64, argv: []const []const u8, environ: []const []const u8) !void {
    @memset(storage, 0xa5);
    try std.testing.expectError(expected, build(storage, base, argv, environ, test_aux));
    for (storage) |byte| try std.testing.expectEqual(@as(u8, 0xa5), byte);
}

test "invalid ranges leave storage unchanged" {
    var storage: [256]u8 = undefined;
    for ([_]u64{ 0, 4095, user_end, user_end - 255, 0xffff800000000000, std.math.maxInt(u64) - 127 }) |base| {
        try expectRejected(error.InvalidRange, &storage, base, &.{}, &.{});
    }
}

test "table, strings and alignment overflow leave storage unchanged" {
    var storage: [256]u8 = undefined;
    try expectRejected(error.StackOverflow, storage[0..0], 4096, &.{}, &.{});
    try expectRejected(error.StackOverflow, storage[0..119], 4096, &.{}, &.{});
    // The table fits exactly, but aligning the virtual RSP would precede base.
    try expectRejected(error.StackOverflow, storage[0..120], 4097, &.{}, &.{});
    const large: [size]u8 = @splat('x');
    try expectRejected(error.StackOverflow, &storage, 4096, &.{&large}, &.{});
    const string: [64]u8 = @splat('x');
    try expectRejected(error.StackOverflow, &storage, 4096, &.{ &string, &string }, &.{});
    // NUL terminators themselves must also fit.
    const exact: [128]u8 = @splat('x');
    try expectRejected(error.StackOverflow, &storage, 4096, &.{&exact}, &.{});
}

test "embedded NUL and combined count overflow leave storage unchanged" {
    var storage: [size]u8 = undefined;
    try expectRejected(error.EmbeddedNul, &storage, 4096, &.{ "valid", "bad\x00arg" }, &.{});
    try expectRejected(error.EmbeddedNul, &storage, 4096, &.{"valid"}, &.{"X=bad\x00value"});
    const strings: [max_strings + 1][]const u8 = @splat("");
    try expectRejected(error.TooManyStrings, &storage, 4096, &strings, &.{});
    try expectRejected(error.TooManyStrings, &storage, 4096, &.{}, &strings);
    try expectRejected(error.TooManyStrings, &storage, 4096, strings[0..32], strings[32..]);
}

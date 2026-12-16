//! Allocation-free Linux stack tests; the shared runner re-exports these mocks.
const std = @import("std");
const stack = @import("../../user_stack.zig");
pub const arch = struct {};
pub const vmm = struct {};

const testing = std.testing;
const aux = @import("../../elf.zig").AuxVal{ .entry = 0x401000, .phdr = 0x400040, .phent = 56, .phnum = 3 };
const random: [16]u8 = .{ 0, 0xff, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 0x80 };
const user_end: u64 = 0x800000000000;

fn next(storage: []const u8, cursor: *usize) u64 {
    const value = std.mem.readInt(u64, storage[cursor.*..][0..8], .little);
    cursor.* += 8;
    return value;
}

fn offset(storage: []const u8, base: u64, pointer: u64, length: usize) !usize {
    try testing.expect(pointer >= base);
    try testing.expect(pointer < base + storage.len);
    const start: usize = @intCast(pointer - base);
    try testing.expect(length <= storage.len - start);
    return start;
}

fn check(storage: []const u8, base: u64, rsp: u64, argv: []const []const u8, environ: []const []const u8, phdr: u64) !void {
    try testing.expectEqual(@as(u64, 0), rsp % 16);
    var cursor = try offset(storage, base, rsp, 8);
    const entry_offset = cursor;
    try testing.expectEqual(@as(u64, @intCast(argv.len)), next(storage, &cursor));
    var top = storage.len - random.len;
    var execfn: u64 = 0;
    for ([_][]const []const u8{ argv, environ }, 0..) |strings, vector| {
        for (strings, 0..) |string, i| {
            const pointer = next(storage, &cursor);
            const start = try offset(storage, base, pointer, string.len + 1);
            top -= string.len + 1;
            try testing.expectEqual(top, start);
            try testing.expectEqualStrings(string, storage[start..][0..string.len]);
            try testing.expectEqual(@as(u8, 0), storage[start + string.len]);
            if (vector == 0 and i == 0) execfn = pointer;
        }
        try testing.expectEqual(@as(u64, 0), next(storage, &cursor));
    }
    for ([_][2]u64{
        .{ 3, phdr }, .{ 4, aux.phent },                .{ 5, aux.phnum }, .{ 6, 4096 }, .{ 9, aux.entry },
        .{ 11, 0 },   .{ 12, 0 },                       .{ 13, 0 },        .{ 14, 0 },   .{ 17, 100 },
        .{ 23, 0 },   .{ 25, base + storage.len - 16 }, .{ 31, execfn },   .{ 0, 0 },
    }) |pair| {
        try testing.expectEqual(pair[0], next(storage, &cursor));
        const value = next(storage, &cursor);
        try testing.expectEqual(pair[1], value);
        if (pair[0] == 25) {
            const start = try offset(storage, base, value, 16);
            try testing.expectEqualSlices(u8, &random, storage[start..][0..16]);
        }
    }
    try testing.expect(cursor <= top);
    try testing.expect(top - cursor < 16);
    for (storage[cursor..top]) |byte| try testing.expectEqual(@as(u8, 0), byte);
    for (storage[0..entry_offset]) |byte| try testing.expectEqual(@as(u8, 0xa5), byte);
}

test "Linux stack copies vectors, aux values and random bytes without overlap" {
    var storage: [stack.size + 1]u8 = @splat(0xa5);
    const argv = [_][]const u8{ "/bin/init", "", "argument" };
    const environ = [_][]const u8{ "PATH=/bin", "TERM=ubik" };
    const base: u64 = 0x700003;
    const rsp = try stack.buildLinux(storage[1..], base, &argv, &environ, aux, random);
    try check(storage[1..], base, rsp, &argv, &environ, aux.phdr);
    try testing.expectEqual(@as(u8, 0xa5), storage[0]);
}

test "Linux stack empty argv, empty vectors and zero PHDR at canonical end" {
    var storage: [512]u8 = undefined;
    var zero_phdr = aux;
    zero_phdr.phdr = 0;
    for ([_][]const []const u8{ &.{}, &.{"X=value"} }) |environ| {
        @memset(&storage, 0xa5);
        const base = user_end - storage.len;
        const rsp = try stack.buildLinux(&storage, base, &.{}, environ, zero_phdr, random);
        try check(&storage, base, rsp, &.{}, environ, 0);
    }
    @memset(&storage, 0xa5);
    const rsp = try stack.buildLinux(&storage, 4096, &.{""}, &.{}, aux, random);
    try check(&storage, 4096, rsp, &.{""}, &.{}, aux.phdr);
}

test "Linux stack exact fit includes random reservation and maximum strings" {
    var minimal: [272]u8 = @splat(0xa5);
    const rsp = try stack.buildLinux(&minimal, 4096, &.{}, &.{}, aux, random);
    try testing.expectEqual(@as(u64, 4096), rsp);
    try check(&minimal, 4096, rsp, &.{}, &.{}, aux.phdr);

    var storage: [stack.size]u8 = @splat(0xa5);
    const string: [stack.size - 248 - 8 - 16 - 1]u8 = @splat('x');
    const full_rsp = try stack.buildLinux(&storage, 4096, &.{&string}, &.{}, aux, random);
    try testing.expectEqual(@as(u64, 4096), full_rsp);
    try check(&storage, 4096, full_rsp, &.{&string}, &.{}, aux.phdr);
    const strings: [stack.max_strings][]const u8 = @splat("");
    for ([_]usize{ 0, 32, stack.max_strings }) |split| {
        @memset(&storage, 0xa5);
        const args = strings[0..split];
        const env = strings[split..];
        const entry = try stack.buildLinux(&storage, 4096, args, env, aux, random);
        try check(&storage, 4096, entry, args, env, aux.phdr);
    }
}

fn rejected(expected: stack.BuildError, storage: []u8, base: u64, argv: []const []const u8, environ: []const []const u8) !void {
    @memset(storage, 0xa5);
    try testing.expectError(expected, stack.buildLinux(storage, base, argv, environ, aux, random));
    for (storage) |byte| try testing.expectEqual(@as(u8, 0xa5), byte);
}

test "Linux stack rejects invalid virtual ranges without writes" {
    var storage: [512]u8 = undefined;
    for ([_]u64{ 0, 4095, user_end, user_end - 511, 0xffff800000000000, std.math.maxInt(u64) - 127 }) |base| {
        try rejected(error.InvalidRange, &storage, base, &.{}, &.{});
    }
}

test "Linux stack preflights table, random, alignment, strings and terminators" {
    var storage: [512]u8 = undefined;
    for ([_]usize{ 0, 247, 248, 263 }) |len| {
        try rejected(error.StackOverflow, storage[0..len], 4096, &.{}, &.{});
    }
    // Table plus randomness fits, but virtual entry alignment does not.
    try rejected(error.StackOverflow, storage[0..264], 4097, &.{}, &.{});
    try rejected(error.StackOverflow, storage[0..271], 4096, &.{""}, &.{});
    const large: [stack.size]u8 = @splat('x');
    try rejected(error.StackOverflow, &storage, 4096, &.{&large}, &.{});
    const string: [120]u8 = @splat('x');
    try rejected(error.StackOverflow, &storage, 4096, &.{ &string, &string }, &.{});
    // Without its NUL this string would exactly fit table + random + data.
    const exact: [240]u8 = @splat('x');
    try rejected(error.StackOverflow, &storage, 4096, &.{&exact}, &.{});
}

test "Linux stack rejects embedded NUL and combined string overflow without writes" {
    var storage: [stack.size]u8 = undefined;
    try rejected(error.EmbeddedNul, &storage, 4096, &.{ "valid", "bad\x00arg" }, &.{});
    try rejected(error.EmbeddedNul, &storage, 4096, &.{"valid"}, &.{"X=bad\x00value"});
    const strings: [stack.max_strings + 1][]const u8 = @splat("");
    try rejected(error.TooManyStrings, &storage, 4096, &strings, &.{});
    try rejected(error.TooManyStrings, &storage, 4096, &.{}, &strings);
    try rejected(error.TooManyStrings, &storage, 4096, strings[0..32], strings[32..]);
}

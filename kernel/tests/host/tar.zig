//! Pure host USTAR tests; no root allocator or kernel facilities are needed.
const std = @import("std");
const tar = @import("../../fs/tar.zig");
const testing = std.testing;
pub const arch = struct {};
pub const vmm = struct {};

pub const HeaderOptions = struct {
    name: []const u8 = "file",
    prefix: []const u8 = "",
    size: usize = 0,
    mode: u32 = 0o644,
    kind: u8 = '0',
};

/// Reusable synthetic POSIX USTAR header (no allocation).
pub fn makeHeader(options: HeaderOptions) [512]u8 {
    var header: [512]u8 = @splat(0);
    std.debug.assert(options.name.len <= 100 and options.prefix.len <= 155);
    @memcpy(header[0..options.name.len], options.name);
    @memcpy(header[345..][0..options.prefix.len], options.prefix);
    putOctal(header[100..108], options.mode);
    putOctal(header[108..116], 0);
    putOctal(header[116..124], 0);
    putOctal(header[124..136], options.size);
    putOctal(header[136..148], 0);
    header[156] = options.kind;
    @memcpy(header[257..263], "ustar\x00");
    @memcpy(header[263..265], "00");
    updateChecksum(&header);
    return header;
}

fn putOctal(field: []u8, input: usize) void {
    @memset(field, '0');
    field[field.len - 1] = 0;
    var value = input;
    var i = field.len - 1;
    while (value != 0) {
        std.debug.assert(i != 0);
        i -= 1;
        field[i] = @as(u8, @intCast(value % 8)) + '0';
        value /= 8;
    }
}

pub fn updateChecksum(header: *[512]u8) void {
    @memset(header[148..156], ' ');
    var sum: usize = 0;
    for (header) |byte| sum += byte;
    putOctal(header[148..155], sum);
}

fn expectHeaderError(expected: tar.Error, header: [512]u8) !void {
    var bytes: [1536]u8 = @splat(0);
    @memcpy(bytes[0..512], &header);
    var iterator = tar.Iterator.init(&bytes);
    try testing.expectError(expected, iterator.next());
    // Failed validation is transactional, not a way to skip a bad entry.
    try testing.expectEqual(@as(usize, 0), iterator.offset);
    try testing.expectError(expected, iterator.next());
}

test "files borrow payloads, preserve modes, and return owned names by value" {
    var bytes: [3072]u8 = @splat(0);
    @memcpy(bytes[0..512], &makeHeader(.{ .name = "./hello", .size = 3, .mode = 0o751 }));
    @memcpy(bytes[512..515], "abc");
    @memcpy(bytes[1024..1536], &makeHeader(.{ .name = "empty", .kind = 0 }));
    var iterator = tar.Iterator.init(&bytes);
    const first = (try iterator.next()).?;
    const second = (try iterator.next()).?;
    try testing.expectEqualStrings("hello", first.path());
    try testing.expectEqualStrings("empty", second.path());
    try testing.expectEqualStrings("abc", first.data);
    try testing.expect(first.data.ptr == bytes[512..].ptr);
    try testing.expectEqual(.file, first.kind);
    try testing.expectEqual(@as(u32, 0o751), first.mode);
    try testing.expectEqual(@as(usize, 0), second.data.len);
    try testing.expectEqual(@as(?tar.Entry, null), try iterator.next());
    try testing.expectEqual(@as(?tar.Entry, null), try iterator.next());
}

test "directories strip a trailing slash and normalize leading dot slashes" {
    var bytes: [1536]u8 = @splat(0);
    @memcpy(bytes[0..512], &makeHeader(.{ .name = "././dir/sub/", .kind = '5', .mode = 0o755 }));
    var iterator = tar.Iterator.init(&bytes);
    const entry = (try iterator.next()).?;
    try testing.expectEqualStrings("dir/sub", entry.path());
    try testing.expectEqual(.directory, entry.kind);
    try testing.expectEqual(@as(u32, 0o755), entry.mode);
    try testing.expectEqual(@as(usize, 0), entry.data.len);
    try testing.expectEqual(@as(?tar.Entry, null), try iterator.next());
}

test "root directory spellings yield an empty path" {
    for ([_][]const u8{ ".", "./" }) |name| {
        var bytes: [1536]u8 = @splat(0);
        @memcpy(bytes[0..512], &makeHeader(.{ .name = name, .kind = '5' }));
        var iterator = tar.Iterator.init(&bytes);
        const entry = (try iterator.next()).?;
        try testing.expectEqualStrings("", entry.path());
    }
}

test "prefix joins name and supports the full 256 byte path" {
    const prefix: [155]u8 = @splat('p');
    const name: [100]u8 = @splat('n');
    var bytes: [1536]u8 = @splat(0);
    @memcpy(bytes[0..512], &makeHeader(.{ .prefix = &prefix, .name = &name }));
    var iterator = tar.Iterator.init(&bytes);
    const entry = (try iterator.next()).?;
    try testing.expectEqual(@as(usize, 256), entry.name_len);
    try testing.expectEqualSlices(u8, &prefix, entry.path()[0..155]);
    try testing.expectEqual(@as(u8, '/'), entry.path()[155]);
    try testing.expectEqualSlices(u8, &name, entry.path()[156..]);
}

test "prefix is normalized as part of the complete path" {
    var bytes: [1536]u8 = @splat(0);
    @memcpy(bytes[0..512], &makeHeader(.{ .prefix = "./usr", .name = "bin/tool" }));
    var iterator = tar.Iterator.init(&bytes);
    const entry = (try iterator.next()).?;
    try testing.expectEqualStrings("usr/bin/tool", entry.path());
}

test "reject unsafe and empty file paths" {
    for ([_][]const u8{
        "",       ".",     "./",  "/absolute", "//absolute", "..",     "../x", "x/..",
        "x/../y", "x/./y", "x/.", "x//y",      "x/",         "./../x", ".//x",
    }) |name| try expectHeaderError(error.InvalidPath, makeHeader(.{ .name = name }));
}

test "reject unsafe directory paths including repeated trailing slashes" {
    for ([_][]const u8{ "/", "../", "x/../", "x/./", "x//", "x//y/", ".//" }) |name|
        try expectHeaderError(error.InvalidPath, makeHeader(.{ .name = name, .kind = '5' }));
}

test "prefix cannot hide unsafe components" {
    for ([_][]const u8{ "/usr", "..", "usr/..", "usr/.", "usr/", "usr//bin" }) |prefix|
        try expectHeaderError(error.InvalidPath, makeHeader(.{ .prefix = prefix }));
}

test "reject embedded NUL garbage in name and prefix" {
    try expectHeaderError(error.InvalidString, makeHeader(.{ .name = "safe\x00evil" }));
    try expectHeaderError(error.InvalidString, makeHeader(.{ .prefix = "safe\x00evil" }));
}

test "reject links and every unsupported type flag" {
    for (0..256) |value| {
        const kind: u8 = @intCast(value);
        if (kind == 0 or kind == '0' or kind == '5') continue;
        try expectHeaderError(error.UnsupportedType, makeHeader(.{ .kind = kind }));
    }
}

test "directory size must be zero" {
    try expectHeaderError(error.DirectoryHasData, makeHeader(.{ .kind = '5', .size = 1 }));
}

test "checksum detects changed header bytes" {
    var header = makeHeader(.{});
    header[0] ^= 1;
    try expectHeaderError(error.InvalidChecksum, header);
}

test "checksum field must be valid octal" {
    for ([_][]const u8{ "000008\x00 ", "        ", "\x00       ", "000\x0010\x00 " }) |field| {
        var header = makeHeader(.{});
        @memcpy(header[148..156], field);
        try expectHeaderError(error.InvalidOctal, header);
    }
}

test "magic must be exactly POSIX ustar NUL" {
    for ([_][]const u8{ "ustar ", "ustarX", "other\x00", "\x00\x00\x00\x00\x00\x00" }) |magic| {
        var header = makeHeader(.{});
        @memcpy(header[257..263], magic);
        updateChecksum(&header);
        try expectHeaderError(error.InvalidMagic, header);
    }
}

test "version must be exactly 00" {
    for ([_][]const u8{ "01", "  ", "\x00\x00" }) |version| {
        var header = makeHeader(.{});
        @memcpy(header[263..265], version);
        updateChecksum(&header);
        try expectHeaderError(error.InvalidVersion, header);
    }
}

test "mode and size reject malformed octal and base 256" {
    const fields = [_][2]usize{ .{ 100, 108 }, .{ 124, 136 } };
    for (fields) |range| {
        for ([_]u8{ '8', '9', '-', '+', 0x80, 0xff }) |bad| {
            var header = makeHeader(.{});
            header[range[0]] = bad;
            updateChecksum(&header);
            try expectHeaderError(error.InvalidOctal, header);
        }
        var header = makeHeader(.{});
        @memset(header[range[0]..range[1]], ' ');
        updateChecksum(&header);
        try expectHeaderError(error.InvalidOctal, header);
        @memset(header[range[0]..range[1]], 0);
        updateChecksum(&header);
        try expectHeaderError(error.InvalidOctal, header);
        @memset(header[range[0]..range[1]], '0');
        header[range[0] + 1] = 0;
        updateChecksum(&header);
        try expectHeaderError(error.InvalidOctal, header);
    }
}

test "octal accepts leading spaces and trailing space NUL padding" {
    var bytes: [1536]u8 = @splat(0);
    var header = makeHeader(.{});
    @memcpy(header[100..108], "  755\x00  ");
    @memcpy(header[124..136], "   0\x00       ");
    updateChecksum(&header);
    @memcpy(bytes[0..512], &header);
    var iterator = tar.Iterator.init(&bytes);
    const entry = (try iterator.next()).?;
    try testing.expectEqual(@as(u32, 0o755), entry.mode);
}

test "maximum full width octal mode does not wrap" {
    var bytes: [1536]u8 = @splat(0);
    var header = makeHeader(.{});
    @memset(header[100..108], '7');
    updateChecksum(&header);
    @memcpy(bytes[0..512], &header);
    var iterator = tar.Iterator.init(&bytes);
    const entry = (try iterator.next()).?;
    try testing.expectEqual(@as(u32, 0o77777777), entry.mode);
}

test "maximum octal size is overflow checked before payload bounds" {
    var header = makeHeader(.{});
    @memset(header[124..136], '7');
    updateChecksum(&header);
    // Twelve octal digits fit in 64 bits, but not in a 32-bit usize.
    try expectHeaderError(if (@bitSizeOf(usize) < 36) error.NumericOverflow else error.TruncatedPayload, header);
}

test "empty input and a header without an end marker are rejected" {
    var empty = tar.Iterator.init("");
    try testing.expectError(error.MissingEndMarker, empty.next());
    const header = makeHeader(.{});
    var iterator = tar.Iterator.init(&header);
    _ = (try iterator.next()).?;
    try testing.expectError(error.MissingEndMarker, iterator.next());
}

test "every partial header is rejected cleanly" {
    const header = makeHeader(.{});
    for (1..512) |len| {
        var iterator = tar.Iterator.init(header[0..len]);
        try testing.expectError(error.TruncatedHeader, iterator.next());
    }
}

test "every truncated payload is rejected" {
    var bytes: [1025]u8 = @splat(0);
    @memcpy(bytes[0..512], &makeHeader(.{ .size = 513 }));
    for (512..1025) |len| {
        var iterator = tar.Iterator.init(bytes[0..len]);
        try testing.expectError(error.TruncatedPayload, iterator.next());
    }
}

test "every truncated padding length is rejected" {
    var bytes: [1024]u8 = @splat(0);
    @memcpy(bytes[0..512], &makeHeader(.{ .size = 1 }));
    for (513..1024) |len| {
        var iterator = tar.Iterator.init(bytes[0..len]);
        try testing.expectError(error.TruncatedPadding, iterator.next());
    }
}

test "block aligned payload needs no extra padding block" {
    var bytes: [2048]u8 = @splat(0);
    @memcpy(bytes[0..512], &makeHeader(.{ .size = 512 }));
    @memset(bytes[512..1024], 0xab);
    var iterator = tar.Iterator.init(&bytes);
    const entry = (try iterator.next()).?;
    try testing.expectEqual(@as(usize, 512), entry.data.len);
    try testing.expectEqual(@as(?tar.Entry, null), try iterator.next());
}

test "every truncated two block end marker is rejected" {
    const bytes: [1024]u8 = @splat(0);
    for (0..1024) |len| {
        var iterator = tar.Iterator.init(bytes[0..len]);
        const expected: tar.Error = if (len == 0 or len >= 512) error.MissingEndMarker else error.TruncatedHeader;
        try testing.expectError(expected, iterator.next());
    }
}

test "a nonzero second end block is not a valid terminator" {
    var bytes: [1024]u8 = @splat(0);
    bytes[1023] = 1;
    var iterator = tar.Iterator.init(&bytes);
    try testing.expectError(error.MissingEndMarker, iterator.next());
}

test "two zero blocks form a valid empty archive with optional zero padding" {
    const bytes: [4096]u8 = @splat(0);
    for ([_]usize{ 1024, 1536, 4096 }) |len| {
        var iterator = tar.Iterator.init(bytes[0..len]);
        try testing.expectEqual(@as(?tar.Entry, null), try iterator.next());
        try testing.expectEqual(@as(?tar.Entry, null), try iterator.next());
    }
}

test "nonzero trailing data is rejected including concatenated archives" {
    var bytes: [2560]u8 = @splat(0);
    for ([_]usize{ 1024, 2048, 2559 }) |offset| {
        bytes[offset] = 1;
        var iterator = tar.Iterator.init(&bytes);
        try testing.expectError(error.NonzeroTrailingData, iterator.next());
        bytes[offset] = 0;
    }
    @memcpy(bytes[1024..1536], &makeHeader(.{}));
    var iterator = tar.Iterator.init(&bytes);
    try testing.expectError(error.NonzeroTrailingData, iterator.next());
}

test "unaligned archive slices need no casts or aligned reads" {
    var storage: [1537]u8 = @splat(0);
    @memcpy(storage[1..513], &makeHeader(.{ .name = "unaligned" }));
    var iterator = tar.Iterator.init(storage[1..]);
    const entry = (try iterator.next()).?;
    try testing.expectEqualStrings("unaligned", entry.path());
    try testing.expectEqual(@as(?tar.Entry, null), try iterator.next());
}

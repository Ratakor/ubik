//! Allocation-free USTAR fixtures for host and guest tests.
//! No production imports, test declarations, or root allocator are required.
const std = @import("std");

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

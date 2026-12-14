//! Allocation-free POSIX USTAR reader. Entry names are owned by the returned
//! value; payloads borrow the archive, which must outlive the iterator/entries.

pub const Error = error{
    TruncatedHeader,
    TruncatedPayload,
    TruncatedPadding,
    MissingEndMarker,
    NonzeroTrailingData,
    InvalidMagic,
    InvalidVersion,
    InvalidChecksum,
    InvalidOctal,
    NumericOverflow,
    InvalidString,
    InvalidPath,
    PathTooLong,
    UnsupportedType,
    DirectoryHasData,
};

pub const Entry = struct {
    name: [256]u8 = @splat(0),
    name_len: usize = 0,
    data: []const u8,
    kind: enum { file, directory },
    mode: u32,

    /// The returned slice is valid only while this Entry remains alive/unmoved.
    pub fn path(self: *const Entry) []const u8 {
        return self.name[0..self.name_len];
    }
};

pub const Iterator = struct {
    bytes: []const u8,
    offset: usize = 0,
    finished: bool = false,

    pub fn init(bytes: []const u8) Iterator {
        return .{ .bytes = bytes };
    }

    /// Errors do not advance the iterator. null means a validated end marker,
    /// including an all-zero remainder (additional tar record padding).
    pub fn next(self: *Iterator) Error!?Entry {
        if (self.finished) return null;
        const remaining = self.bytes[self.offset..];
        if (remaining.len == 0) return error.MissingEndMarker;
        if (remaining.len < 512) return error.TruncatedHeader;
        const header = remaining[0..512];
        if (allZero(header)) {
            if (remaining.len < 1024) return error.MissingEndMarker;
            if (!allZero(remaining[512..1024])) return error.MissingEndMarker;
            if (!allZero(remaining[1024..])) return error.NonzeroTrailingData;
            self.finished = true;
            return null;
        }

        const checksum = try octal(usize, header[148..156]);
        var sum: usize = 0;
        for (header, 0..) |byte, i| sum += if (i >= 148 and i < 156) 32 else byte;
        if (sum != checksum) return error.InvalidChecksum;
        if (!equal(header[257..263], "ustar\x00")) return error.InvalidMagic;
        if (!equal(header[263..265], "00")) return error.InvalidVersion;

        const mode = try octal(u32, header[100..108]);
        const size = try octal(usize, header[124..136]);
        const kind: @FieldType(Entry, "kind") = switch (header[156]) {
            0, '0' => .file,
            '5' => .directory,
            else => return error.UnsupportedType,
        };
        if (kind == .directory and size != 0) return error.DirectoryHasData;
        var entry: Entry = .{ .data = undefined, .kind = kind, .mode = mode };
        const name = try string(header[0..100]);
        const prefix = try string(header[345..500]);
        if (prefix.len != 0) {
            try append(&entry, prefix);
            try append(&entry, "/");
        }
        try append(&entry, name);
        try normalize(&entry);

        const body = remaining[512..];
        if (size > body.len) return error.TruncatedPayload;
        const padding = (512 - size % 512) % 512;
        if (padding > body.len - size) return error.TruncatedPadding;
        entry.data = body[0..size];
        // Both additions are bounded by remaining.len, avoiding size rounding
        // overflow even when a malicious size approaches the integer limit.
        self.offset += 512 + size + padding;
        return entry;
    }
};

fn allZero(bytes: []const u8) bool {
    for (bytes) |byte| if (byte != 0) return false;
    return true;
}

fn equal(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

// Accept leading spaces and trailing NULs/spaces, but require octal digits
// and forbid digits (or any garbage) after the first terminator.
fn octal(comptime T: type, bytes: []const u8) Error!T {
    var value: T = 0;
    var digits = false;
    var ended = false;
    for (bytes) |byte| {
        if (byte >= '0' and byte <= '7') {
            if (ended) return error.InvalidOctal;
            const multiplied = @mulWithOverflow(value, 8);
            if (multiplied[1] != 0) return error.NumericOverflow;
            const added = @addWithOverflow(multiplied[0], @as(T, byte - '0'));
            if (added[1] != 0) return error.NumericOverflow;
            value = added[0];
            digits = true;
        } else if (byte == 0 or byte == ' ') {
            if (digits or byte == 0) ended = true;
        } else return error.InvalidOctal;
    }
    if (!digits) return error.InvalidOctal;
    return value;
}

fn string(bytes: []const u8) Error![]const u8 {
    for (bytes, 0..) |byte, i| {
        if (byte == 0) {
            if (!allZero(bytes[i..])) return error.InvalidString;
            return bytes[0..i];
        }
    }
    return bytes;
}

fn append(entry: *Entry, bytes: []const u8) Error!void {
    if (bytes.len > entry.name.len - entry.name_len) return error.PathTooLong;
    @memcpy(entry.name[entry.name_len..][0..bytes.len], bytes);
    entry.name_len += bytes.len;
}

fn normalize(entry: *Entry) Error!void {
    var path = entry.path();
    if (path.len != 0 and path[0] == '/') return error.InvalidPath;
    while (path.len >= 2 and equal(path[0..2], "./")) path = path[2..];
    // Do not let stripping a directory slash turn './/' into a root entry.
    if (path.len != 0 and path[0] == '/') return error.InvalidPath;
    if (entry.kind == .directory) {
        if (equal(path, ".")) path = path[0..0];
        if (path.len != 0 and path[path.len - 1] == '/') path = path[0 .. path.len - 1];
    }
    if (path.len == 0) {
        if (entry.kind != .directory) return error.InvalidPath;
    } else {
        var start: usize = 0;
        for (0..path.len + 1) |i| {
            if (i == path.len or path[i] == '/') {
                const component = path[start..i];
                if (component.len == 0 or equal(component, ".") or equal(component, "..")) return error.InvalidPath;
                start = i + 1;
            }
        }
    }
    // Forward copy is safe for the overlapping leading './' removal.
    for (path, 0..) |byte, i| entry.name[i] = byte;
    entry.name_len = path.len;
}

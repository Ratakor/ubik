//! Bounded static x86-64 ET_EXEC loader. The caller owns the address space and
//! must keep both it and the image unchanged/exclusive during this call.
const std = @import("std");
const ubik = @import("ubik");
const root = @import("root");
const pmm = root.pmm;
const vmm = root.vmm;
const page_size = pmm.page_size;
const user_end = 0x800000000000;

pub const AuxVal = struct {
    entry: u64,
    /// Zero if the complete program-header table is not in file-backed PT_LOAD
    /// bytes. PT_PHDR, when supplied, must describe that same loaded table.
    phdr: u64,
    phent: u64,
    phnum: u64,
};

pub const LoadError = error{
    InvalidElf,
    UnsupportedElf,
    OverlappingSegments,
    InvalidEntry,
};

const Program = struct {
    kind: u32,
    flags: u32,
    offset: u64,
    vaddr: u64,
    filesz: u64,
    memsz: u64,
    alignment: u64,

    fn base(self: Program) u64 {
        return self.vaddr & ~@as(u64, page_size - 1);
    }

    // Called only after validateProgram has checked both additions.
    fn end(self: Program) u64 {
        return (self.vaddr + self.memsz + page_size - 1) & ~@as(u64, page_size - 1);
    }
};

// Integer reads, rather than pointer casts, also accept unaligned image buffers.
fn integer(comptime T: type, image: []const u8, offset: usize) T {
    return std.mem.readInt(T, image[offset..][0..@sizeOf(T)], .little);
}

fn program(image: []const u8, phoff: usize, index: usize) Program {
    const offset = phoff + index * 56;
    return .{
        .kind = integer(u32, image, offset),
        .flags = integer(u32, image, offset + 4),
        .offset = integer(u64, image, offset + 8),
        .vaddr = integer(u64, image, offset + 16),
        .filesz = integer(u64, image, offset + 32),
        .memsz = integer(u64, image, offset + 40),
        .alignment = integer(u64, image, offset + 48),
    };
}

fn add(a: u64, b: u64) LoadError!u64 {
    return std.math.add(u64, a, b) catch error.InvalidElf;
}

fn validateProgram(ph: Program, image_len: usize, linux: bool) LoadError!void {
    if (ph.kind == 0) return; // PT_NULL fields have no meaning.
    if (try add(ph.offset, ph.filesz) > image_len) return error.InvalidElf;
    _ = try add(ph.vaddr, ph.memsz);
    switch (ph.kind) {
        1, 6 => { // PT_LOAD, PT_PHDR
            if (ph.filesz > ph.memsz) return error.InvalidElf;
            if (ph.alignment > 1 and
                (!std.math.isPowerOfTwo(ph.alignment) or
                    ph.vaddr % ph.alignment != ph.offset % ph.alignment)) return error.InvalidElf;
            const end = try add(ph.vaddr, ph.memsz);
            if (ph.vaddr >= user_end or end > user_end) return error.InvalidElf;
            _ = try add(end, page_size - 1);
            if (ph.kind == 1) {
                // mmapRange maps whole pages. Refuse shared boundary pages and
                // layouts not congruent at the hardware page granularity.
                if (ph.vaddr % page_size != ph.offset % page_size) return error.InvalidElf;
                if (ph.flags & ~@as(u32, 7) != 0 or ph.flags & 4 == 0 or
                    ph.flags & 3 == 3) return error.UnsupportedElf;
            }
        },
        4, 0x6474e550 => {}, // PT_NOTE, PT_GNU_EH_FRAME: metadata only.
        0x6474e551 => { // Stack policy belongs to the caller; executable stacks do not.
            if (ph.flags & 1 != 0) return error.UnsupportedElf;
        },
        0x6474e553 => { // GNU property metadata in the pinned baseline-x86 userland.
            if (!linux) return error.UnsupportedElf;
        },
        7, 0x6474e552 => { // Static libc reads PT_TLS; RELRO is metadata here.
            if (!linux or ph.filesz > ph.memsz or ph.vaddr >= user_end or
                try add(ph.vaddr, ph.memsz) > user_end) return error.UnsupportedElf;
        },
        // Dynamic relocation and interpreters are deliberately unsupported.
        else => return error.UnsupportedElf,
    }
}

/// Loads zeroed anonymous/private pages using HHDM aliases, never user pointers.
/// Validation errors are LoadError; allocation/mapping errors propagate from PMM
/// and VMM. On error all loader-owned backing and successful mappings are undone;
/// preexisting mappings remain untouched. VMM may retain empty page-table/cache
/// capacity in the caller's address space until its eventual destruction.
/// No address-space creation, activation or destruction is performed here.
pub fn load(image: []const u8, addr_space: *vmm.AddressSpace) !AuxVal {
    return loadImage(image, addr_space, false);
}

/// Static ET_EXEC only. Libc initializes TLS from its mapped program headers.
pub fn loadLinux(image: []const u8, addr_space: *vmm.AddressSpace) !AuxVal {
    return loadImage(image, addr_space, true);
}

fn loadImage(image: []const u8, addr_space: *vmm.AddressSpace, linux: bool) !AuxVal {
    if (image.len < 64 or !std.mem.eql(u8, image[0..4], "\x7fELF")) return error.InvalidElf;
    if (image[4] != 2 or image[5] != 1 or image[6] != 1 or
        integer(u16, image, 16) != 2 or integer(u16, image, 18) != 62) return error.UnsupportedElf;
    if (integer(u32, image, 20) != 1 or integer(u16, image, 52) != 64 or
        integer(u16, image, 54) != 56 or integer(u32, image, 48) != 0) return error.InvalidElf;
    const phoff = integer(u64, image, 32);
    const phnum = integer(u16, image, 56);
    if (phnum == 0 or phnum == 0xffff) return error.UnsupportedElf;
    const table_size = @as(u64, phnum) * 56;
    const table_end = try add(phoff, table_size);
    if (phoff < 64 or table_end > image.len) return error.InvalidElf;
    const entry = integer(u64, image, 24);
    var aux: AuxVal = .{ .entry = entry, .phdr = 0, .phent = 56, .phnum = phnum };
    var entry_valid = false;
    var explicit_phdr: ?Program = null;

    for (0..phnum) |i| {
        const ph = program(image, @intCast(phoff), i);
        try validateProgram(ph, image.len, linux);
        if (linux and (ph.kind == 7 or ph.kind == 0x6474e552)) {
            const contained = for (0..phnum) |j| {
                const loaded = program(image, @intCast(phoff), j);
                if (loaded.kind == 1 and ph.vaddr >= loaded.vaddr and
                    try add(ph.vaddr, ph.memsz) <= try add(loaded.vaddr, loaded.memsz)) break true;
            } else false;
            if (!contained) return error.InvalidElf;
        }
        if (ph.kind == 6) {
            if (explicit_phdr != null) return error.InvalidElf;
            explicit_phdr = ph;
        }
        if (ph.kind != 1 or ph.memsz == 0) continue;
        for (0..i) |j| {
            const other = program(image, @intCast(phoff), j);
            if (other.kind == 1 and other.memsz != 0 and
                ph.base() < other.end() and other.base() < ph.end()) return error.OverlappingSegments;
        }
        if (ph.flags & 1 != 0 and entry >= ph.vaddr and entry < ph.vaddr + ph.memsz) entry_valid = true;
        if (phoff >= ph.offset and table_end <= ph.offset + ph.filesz) {
            aux.phdr = ph.vaddr + (phoff - ph.offset);
        }
    }
    if (!entry_valid) return error.InvalidEntry;
    if (explicit_phdr) |ph| {
        if (aux.phdr == 0 or ph.vaddr != aux.phdr or ph.offset != phoff or
            ph.filesz != table_size or ph.memsz != table_size) return error.InvalidElf;
    }

    // Re-reading validated headers avoids a second allocation just for rollback.
    var completed: usize = 0;
    errdefer for (0..completed) |i| {
        const ph = program(image, @intCast(phoff), i);
        if (ph.kind == 1 and ph.memsz != 0) {
            // Whole ranges never need VMM's allocating interior-split path.
            addr_space.munmap(ph.base(), @intCast(ph.end() - ph.base())) catch unreachable;
        }
    };
    while (completed < phnum) : (completed += 1) {
        const ph = program(image, @intCast(phoff), completed);
        if (ph.kind != 1 or ph.memsz == 0) continue;
        const pages: usize = @intCast((ph.end() - ph.base()) / page_size);
        const physical = pmm.alloc(pages, true) orelse return error.OutOfMemory;
        errdefer pmm.free(physical, pages);
        const destination: [*]u8 = @ptrFromInt(physical + vmm.hhdm_offset + (ph.vaddr - ph.base()));
        @memcpy(destination[0..@intCast(ph.filesz)], image[@intCast(ph.offset)..][0..@intCast(ph.filesz)]);
        var prot: i32 = ubik.PROT.READ;
        if (ph.flags & 2 != 0) prot |= ubik.PROT.WRITE;
        if (ph.flags & 1 != 0) prot |= ubik.PROT.EXEC;
        try addr_space.mmapRange(ph.vaddr, physical, @intCast(ph.memsz), prot, .{ .TYPE = .PRIVATE, .ANONYMOUS = true });
    }
    return aux;
}

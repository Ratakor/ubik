const std = @import("std");

// Zig 0.17 exports these C long-double entry points even when the target's
// soft-float ABI cannot represent their signatures. Keep the implementations
// and all other exports; only suppress the unusable C ABI on soft-float x86.
const entry_points = [_][]const u8{
    "ceill",  "cosl",  "exp2l", "expl",   "fabsl",   "floorl", "fmal",  "fmaxl", "fminl",  "fmodl",
    "log10l", "log2l", "logl",  "roundl", "sincosl", "sinl",   "sqrtl", "tanl",  "truncl",
};

fn patch(allocator: std.mem.Allocator, source: []const u8) ![]const u8 {
    var result = source;
    var replaced = false;
    errdefer if (replaced) allocator.free(result);
    for (entry_points) |name| {
        const needle = try std.fmt.allocPrint(allocator, "symbol(&{s},", .{name});
        defer allocator.free(needle);
        if (std.mem.indexOf(u8, result, needle) == null) continue;
        const replacement = try std.fmt.allocPrint(allocator, "if (!@import(\"builtin\").cpu.has(.x86, .soft_float)) {s}", .{needle});
        defer allocator.free(replacement);
        const next = try std.mem.replaceOwned(u8, allocator, result, needle, replacement);
        if (replaced) allocator.free(result);
        result = next;
        replaced = true;
    }
    if (!replaced) return error.UnrecognizedCompilerRuntime;
    return result;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len != 3) return error.InvalidArguments;
    const source = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], allocator, .limited(1024 * 1024));
    const result = try patch(allocator, source);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[2], .data = result });
}

test "guard long-double C exports without changing other runtime symbols" {
    const source = "symbol(&cosl, \"cosl\");\nsymbol(&cosl, \"__cosl\");\nsymbol(&cos, \"cos\");\n";
    const result = try patch(std.testing.allocator, source);
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings(
        "if (!@import(\"builtin\").cpu.has(.x86, .soft_float)) symbol(&cosl, \"cosl\");\n" ++
            "if (!@import(\"builtin\").cpu.has(.x86, .soft_float)) symbol(&cosl, \"__cosl\");\n" ++
            "symbol(&cos, \"cos\");\n",
        result,
    );
}

test "reject changed compiler runtime inputs instead of silently omitting helpers" {
    try std.testing.expectError(error.UnrecognizedCompilerRuntime, patch(std.testing.allocator, "symbol(&cos, \"cos\");\n"));
}

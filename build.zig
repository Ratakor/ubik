const std = @import("std");
const builtin = @import("builtin");

fn concat(b: *std.Build, slices: []const []const u8) []u8 {
    return std.mem.concat(b.allocator, u8, slices) catch @panic("OOM");
}

fn buildKernel(b: *std.Build, self_test: bool, arch: std.Target.Cpu.Arch, optimize: std.builtin.OptimizeMode, strip: bool, serial_logging: bool, linux_test: bool, linux_shell: bool) *std.Build.Step.Compile {
    var target_query: std.Target.Query = .{
        .cpu_arch = arch,
        .os_tag = .freestanding,
        .abi = .none,
    };

    switch (arch) {
        .x86_64 => {
            // Disable CPU features that require additional initialization
            // like MMX, SSE/2 and AVX. That requires us to enable the soft-float feature.
            target_query.cpu_features_sub = std.Target.x86.featureSet(&.{ .mmx, .sse, .sse2, .avx, .avx2 });
            target_query.cpu_features_add = std.Target.x86.featureSet(&.{.soft_float});
        },
        .aarch64 => {
            target_query.cpu_features_sub = std.Target.aarch64.featureSet(&.{ .fp_armv8, .crypto, .neon });
        },
        .riscv64 => {
            target_query.cpu_features_sub = std.Target.riscv.featureSet(&.{.d});
        },
        else => std.debug.panic("Unsupported CPU architecture: {s}", .{@tagName(arch)}),
    }

    const target = b.resolveTargetQuery(target_query);

    const limine = b.createModule(.{
        .root_source_file = b.path("lib/limine/limine.zig"),
        .omit_frame_pointer = false,
    });
    const ubik = b.createModule(.{
        .root_source_file = b.path("lib/ubik.zig"),
        .omit_frame_pointer = false,
    });
    const root_module = b.createModule(.{
        .root_source_file = b.path("kernel/main.zig"),
        .target = target,
        .optimize = optimize,
        .code_model = if (arch == .x86_64) .kernel else .default,
        .strip = strip,
        .omit_frame_pointer = false,
        .red_zone = false,
        .stack_check = false,
    });
    const kernel = b.addExecutable(.{
        .name = if (linux_shell) "kernel-bash.elf" else if (linux_test) "kernel-linux.elf" else if (serial_logging) "kernel-boot.elf" else if (self_test) "kernel-self-test.elf" else "kernel.elf",
        .root_module = root_module,
        // The interrupt stubs use LLVM inline-assembly constraints.
        .use_llvm = true,
    });
    const options = b.addOptions();
    options.addOption(bool, "self_test", self_test);
    options.addOption(bool, "serial_logging", serial_logging);
    options.addOption(bool, "linux_test", linux_test);
    options.addOption(bool, "linux_shell", linux_shell);
    kernel.root_module.addOptions("build_options", options);
    kernel.root_module.addImport("limine", limine);
    kernel.root_module.addImport("ubik", ubik);

    kernel.pie = true;

    kernel.lto = .none;
    if (arch == .x86_64) {
        kernel.bundle_compiler_rt = false;
        kernel.root_module.linkLibrary(buildSoftFloatRuntime(b, target));
    }
    kernel.setLinkerScript(b.path(concat(b, &[_][]const u8{ "kernel/linker-", @tagName(arch), ".ld" })));

    return kernel;
}

fn buildUserProgram(b: *std.Build) *std.Build.Step.Compile {
    const program = b.addExecutable(.{
        .name = "init.elf",
        .use_llvm = true,
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .freestanding, .abi = .none }),
            .optimize = .small,
            .pic = false,
            .red_zone = false,
            .stack_check = false,
        }),
    });
    program.root_module.addAssemblyFile(b.path("user/init.S"));
    program.setLinkerScript(b.path("user/linker.ld"));
    program.bundle_compiler_rt = false;
    return program;
}

fn buildLinuxProbe(b: *std.Build) *std.Build.Step.Compile {
    const program = b.addExecutable(.{
        .name = "linux-probe",
        .use_llvm = true,
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .freestanding, .abi = .none }),
            .optimize = .small,
            .pic = false,
            .red_zone = false,
            .stack_check = false,
        }),
    });
    program.root_module.addAssemblyFile(b.path("user/linux/probe.S"));
    program.setLinkerScript(b.path("user/linker.ld"));
    program.bundle_compiler_rt = false;
    return program;
}

fn buildLinuxHello(b: *std.Build) *std.Build.Step.Compile {
    const program = b.addExecutable(.{
        .name = "linux-hello",
        .use_llvm = true,
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl }),
            .optimize = .small,
            .pic = false,
            .link_libc = true,
        }),
    });
    program.pie = false;
    program.root_module.addCSourceFile(.{ .file = b.path("user/linux/hello.c"), .flags = &.{"-std=c11"} });
    return program;
}

fn buildLinuxCat(b: *std.Build) *std.Build.Step.Compile {
    const program = b.addExecutable(.{
        .name = "linux-cat",
        .use_llvm = true,
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl }),
            .optimize = .small,
            .pic = false,
            .link_libc = true,
        }),
    });
    program.pie = false;
    program.root_module.addCSourceFile(.{ .file = b.path("user/linux/cat.c"), .flags = &.{"-std=c11"} });
    return program;
}

fn buildLinuxRegression(b: *std.Build) *std.Build.Step.Compile {
    const program = b.addExecutable(.{
        .name = "linux-regress",
        .use_llvm = true,
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl }),
            .optimize = .small,
            .pic = false,
            .link_libc = true,
        }),
    });
    program.pie = false;
    program.root_module.addCSourceFile(.{ .file = b.path("user/linux/regress.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    return program;
}

fn buildSoftFloatRuntime(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    const generator = b.addExecutable(.{
        .name = "soft_float_rt",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/soft_float_rt.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    const lib = std.Build.LazyPath.zig_lib;
    const patched_files: []const []const u8 = &.{
        "cos.zig",   "exp.zig",  "exp2.zig",   "fabs.zig", "floor_ceil.zig", "fma.zig",
        "fmax.zig",  "fmin.zig", "fmod.zig",   "log.zig",  "log10.zig",      "log2.zig",
        "round.zig", "sin.zig",  "sincos.zig", "sqrt.zig", "tan.zig",        "trunc.zig",
    };
    const files = b.addWriteFiles();
    const source = files.addCopyFile(lib.path(b, "compiler_rt.zig"), "compiler_rt.zig");
    _ = files.addCopyDirectory(lib.path(b, "compiler_rt"), "compiler_rt", .{
        .exclude_extensions = patched_files,
    });
    for (patched_files) |name| {
        const path = b.fmt("compiler_rt/{s}", .{name});
        const run = b.addRunArtifact(generator);
        run.addFileArg(lib.path(b, path));
        _ = files.addCopyFile(run.addOutputFileArg(name), path);
    }
    // Zig 0.17's default runtime exports invalid long-double C signatures for
    // soft-float x86. Generate a guarded copy from this compiler's own sources,
    // preserving the integer, floating-point, memory, and other runtime helpers.
    const runtime = b.addLibrary(.{
        .name = "kernel_compiler_rt",
        .linkage = .static,
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = source,
            .target = target,
            // Avoid Zig 0.17's LLVM verifier failure in optimized f80/f128 helpers.
            .optimize = .small,
            .code_model = .kernel,
            .pic = true,
            .red_zone = false,
            .stack_check = false,
            .stack_protector = false,
        }),
    });
    runtime.bundle_compiler_rt = false;
    runtime.lto = .none;
    return runtime;
}

fn findModules(b: *std.Build) []const u8 {
    var modules: std.ArrayList([]const u8) = .empty;
    const config = @embedFile("limine.conf");
    var iter = std.mem.splitAny(u8, config, &std.ascii.whitespace);

    while (iter.next()) |line| {
        if (std.mem.startsWith(u8, line, "module_path: boot():") and
            !std.mem.endsWith(u8, line, ".tar"))
        {
            const i = std.mem.lastIndexOfScalar(u8, line, '/') orelse unreachable;
            modules.append(b.allocator, line[i + 1 ..]) catch unreachable;
        }
    }

    return std.mem.join(b.allocator, " ", modules.items) catch @panic("OOM");
}

fn buildImage(b: *std.Build, image_name: []const u8, kernel: *std.Build.Step.Compile, linux_image: bool) *std.Build.Step.Run {
    const image_dir = b.fmt(".zig-cache/image_root-{s}/", .{kernel.name});

    // zig fmt: off
    const image_params = &[_][]const u8{
        "/bin/sh", "-c",
        concat(b, &[_][]const u8{
            "make -C limine && ",
            "rm -rf ", image_dir, " && ",
            "mkdir -p ", image_dir, " && ",
            "mkdir -p ", image_dir, "archive_root && ",
            "cp -R base/. ", image_dir, "archive_root/ && ",
            "mkdir -p ", image_dir, "archive_root/bin && ",
            "cp \"$2\" ", image_dir, "archive_root/bin/init && ",
            if (linux_image) concat(b, &.{
                "cp \"$3\" ", image_dir, "archive_root/bin/linux-probe && ",
                "cp \"$4\" ", image_dir, "archive_root/bin/linux-hello && ",
                "cp \"$5/bash\" ", image_dir, "archive_root/bin/bash && ",
                "cp \"$6\" ", image_dir, "archive_root/bin/cat && ",
                "cp \"$7\" ", image_dir, "archive_root/bin/linux-regress && ",
                "mkdir -p ", image_dir, "archive_root/share/bash && ",
                "cp \"$5/COPYING\" \"$5/provenance.json\" ", image_dir, "archive_root/share/bash/ && ",
                "cp \"$5/coreutils/bin/\"* ", image_dir, "archive_root/bin/ && ",
                "mkdir -p ", image_dir, "archive_root/share/coreutils && ",
                "cp \"$5/coreutils/COPYING\" \"$5/coreutils/provenance.json\" ", image_dir, "archive_root/share/coreutils/ && ",
            }) else "",
            "tar --format=ustar -cf ", image_dir, "base.tar -C ", image_dir, "archive_root . && ",
            "rm -rf ", image_dir, "archive_root && ",
            "cp \"$1\" ", image_dir, "kernel.elf && ",
            "cp limine.conf limine/limine-bios.sys ",
                "limine/limine-bios-cd.bin limine/limine-uefi-cd.bin ",
                findModules(b), image_dir, " && ",
            "mkdir -p ", image_dir, "EFI/BOOT && ",
            "cp limine/BOOTX64.EFI ", image_dir, "EFI/BOOT/ && ",
            "cp limine/BOOTIA32.EFI ", image_dir, "EFI/BOOT/ && ",
            "xorriso -as mkisofs -b limine-bios-cd.bin ",
                "-no-emul-boot -boot-load-size 4 -boot-info-table ",
                "--efi-boot limine-uefi-cd.bin ",
                "-efi-boot-part --efi-boot-image --protective-msdos-label ",
                image_dir, " -o ", image_name, " && ",
            "./limine/limine bios-install ", image_name, " && ",
            "rm -rf ", image_dir,
        }),
        "build-image",
    };
    // zig fmt: on

    const command = b.addSystemCommand(image_params);
    command.addFileArg(kernel.getEmittedBin());
    command.addFileArg(buildUserProgram(b).getEmittedBin());
    if (linux_image) {
        command.addFileArg(buildLinuxProbe(b).getEmittedBin());
        command.addFileArg(buildLinuxHello(b).getEmittedBin());
        const userland = b.addSystemCommand(&.{"python3"});
        userland.addFileArg(b.path("tools/linux_userland.py"));
        command.addDirectoryArg(userland.addOutputDirectoryArg("linux-userland"));
        command.addFileArg(buildLinuxCat(b).getEmittedBin());
        command.addFileArg(buildLinuxRegression(b).getEmittedBin());
    }
    return command;
}

fn buildHostTests(b: *std.Build) void {
    const test_step = b.step("test", "Run host kernel regression tests");
    const driver_tests = b.addSystemCommand(&.{ "python3", "tests/boot_driver.py" });
    test_step.dependOn(&driver_tests.step);
    const runtime_tests = b.addTest(.{
        .name = "soft-float-rt",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/soft_float_rt.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(runtime_tests).step);
    const stack_tests = b.addTest(.{
        .name = "user-stack",
        .root_module = b.createModule(.{
            .root_source_file = b.path("kernel/user_stack.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(stack_tests).step);
    const ubik = b.createModule(.{
        .root_source_file = b.path("lib/ubik.zig"),
        .target = b.graph.host,
        .optimize = .debug,
        .omit_frame_pointer = false,
    });
    const lock = b.createModule(.{
        .root_source_file = b.path("kernel/lib/lock.zig"),
        .target = b.graph.host,
        .optimize = .debug,
        .omit_frame_pointer = false,
    });
    const Suite = enum { lock, vmm, io, elf, syscall, tar, initramfs, thread, fd, user_memory, linux_stack, linux };
    for (std.enums.values(Suite)) |suite| {
        const harness = b.createModule(.{
            .root_source_file = b.path("kernel/tests.zig"),
            .target = b.graph.host,
            .optimize = .debug,
            .omit_frame_pointer = false,
        });
        const options = b.addOptions();
        options.addOption(Suite, "suite", suite);
        harness.addOptions("test_options", options);
        // The custom runner is the root; its imports use this module's table.
        harness.addImport("harness", harness);
        harness.addImport("ubik", ubik);
        harness.addImport("lock", lock);
        const tests = b.addTest(.{
            .name = @tagName(suite),
            .root_module = harness,
            .test_runner = .{ .path = b.path("kernel/tests/runner.zig"), .mode = .simple },
        });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
}

pub fn build(b: *std.Build) void {
    comptime {
        const current_zig = builtin.zig_version;
        const min_zig = std.SemanticVersion.parse("0.17.0") catch unreachable;
        if (current_zig.order(min_zig) == .lt) {
            @compileError(std.fmt.comptimePrint(
                \\Your zig version ({}) does not meet the minimum required version ({})
            , .{ current_zig, min_zig }));
        }
    }

    const cpu_arch = b.option(std.Target.Cpu.Arch, "arch", "The target CPU architecture") orelse .x86_64;
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip the kernel") orelse switch (optimize) {
        .debug, .safe => false,
        .fast, .small => true,
    };
    const kernel = buildKernel(b, false, cpu_arch, optimize, strip, false, false, false);
    b.installArtifact(kernel);
    buildHostTests(b);

    const test_kernel = buildKernel(b, true, .x86_64, optimize, strip, false, false, false);
    const test_image = "ubik-self-test-x86_64.iso";
    const test_image_cmd = buildImage(b, test_image, test_kernel, false);
    const test_run = b.addSystemCommand(&.{ "python3", "tests/kernel.py", test_image });
    test_run.step.dependOn(&test_image_cmd.step);
    b.step("test-kernel", "Run bounded QEMU kernel self-tests (1/4 CPUs, FXSAVE/XSAVE)").dependOn(&test_run.step);

    const arch = @tagName(kernel.root_module.resolved_target.?.result.cpu.arch);
    const image_name = concat(b, &[_][]const u8{ "ubik-", arch, ".iso" });
    const image_step = b.step("image", "Build the image");
    const image_cmd = buildImage(b, image_name, kernel, false);
    image_cmd.step.dependOn(b.getInstallStep());
    image_step.dependOn(&image_cmd.step);
    // Exercise the normal entry path with observable logs, including safe builds.
    const boot_kernel = buildKernel(b, false, cpu_arch, optimize, strip, true, false, false);
    const boot_image = b.fmt("ubik-boot-{s}.iso", .{arch});
    const boot_image_cmd = buildImage(b, boot_image, boot_kernel, false);
    const boot_run = b.addSystemCommand(&.{ "python3", "tests/boot.py", boot_image });
    boot_run.step.dependOn(&boot_image_cmd.step);
    b.step("test-boot", "Boot the production image and verify archive-backed init").dependOn(&boot_run.step);

    const linux_kernel = buildKernel(b, true, .x86_64, optimize, strip, false, true, false);
    const linux_image = "ubik-linux-x86_64.iso";
    const linux_image_cmd = buildImage(b, linux_image, linux_kernel, true);
    const linux_run = b.addSystemCommand(&.{ "python3", "tests/linux.py", linux_image });
    linux_run.step.dependOn(&linux_image_cmd.step);
    b.step("test-linux", "Run Linux syscall and static musl/Bash guest milestones").dependOn(&linux_run.step);

    const shell_kernel = buildKernel(b, false, .x86_64, optimize, strip, false, false, true);
    const shell_image = "ubik-bash-x86_64.iso";
    const shell_image_cmd = buildImage(b, shell_image, shell_kernel, true);
    b.step("bash-image", "Build a standalone serial Bash image").dependOn(&shell_image_cmd.step);
    const shell_test = b.addSystemCommand(&.{ "python3", "tests/linux.py", "--shell", shell_image });
    shell_test.step.dependOn(&shell_image_cmd.step);
    b.step("test-bash", "Exercise standalone serial Bash and job control (1/4 CPUs)").dependOn(&shell_test.step);
    const shell_run = b.addSystemCommand(&.{
        "qemu-system-x86_64", "-accel", "tcg",      "-M",   "q35",     "-m",    "1G",         "-smp",  "4", "-cpu",   "max",
        "-display",           "none",   "-monitor", "none", "-serial", "stdio", "-no-reboot", "-boot", "d", "-cdrom", shell_image,
    });
    shell_run.step.dependOn(&shell_image_cmd.step);
    b.step("run-bash", "Boot standalone interactive Bash on serial COM1").dependOn(&shell_run.step);

    const run_step = b.step("run", "Run the image with qemu");
    const nodisplay = b.option(bool, "nodisplay", "Disable display for qemu") orelse false;
    // zig fmt: off
    const run_cmd = b.addSystemCommand(&[_][]const u8{
        concat(b, &[_][]const u8{ "qemu-system-", arch }),
        "-no-reboot",
        "-serial", "stdio",
        "-M", "q35",
        "-m", "1G",
        "-smp", "4",
        // "-d", "int,guest_errors",
        // "-s", "-S",
        "-boot", "d",
        "-vga", "std",
        "-display", if (nodisplay) "none" else "gtk",
        "-cdrom", image_name
    });
    // zig fmt: on
    run_cmd.step.dependOn(image_step);
    run_step.dependOn(&run_cmd.step);

    const docs_step = b.step("docs", "Generate documentations");
    docs_step.dependOn(&b.addInstallDirectory(.{
        .source_dir = kernel.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    }).step);

    const fmt_step = b.step("fmt", "Format all source files");
    fmt_step.dependOn(&b.addFmt(.{ .paths = &.{
        b.path("kernel"),
        b.path("lib"),
        b.path("tools"),
        b.path("tests"),
        b.path("build.zig"),
    } }).step);

    const clean_step = b.step("clean", "Remove build artifacts");
    clean_step.dependOn(&b.addSystemCommand(&.{ "rm", "-rf", ".zig-cache", "zig-out", image_name }).step);
}

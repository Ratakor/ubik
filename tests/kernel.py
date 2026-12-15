#!/usr/bin/env python3
"""Bounded, stdlib-only QEMU regression matrix; timeout is always failure."""
import argparse
from pathlib import Path
import subprocess
import sys


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("iso", type=Path)
    parser.add_argument("--timeout", type=float, default=60,
                        help="wall-clock seconds per guest (default: 60)")
    args = parser.parse_args()
    if args.timeout <= 0:
        parser.error("--timeout must be positive")
    iso = args.iso.resolve(strict=True)
    logs = Path("zig-out/test-kernel")
    logs.mkdir(parents=True, exist_ok=True)
    failed = False
    for cpus in (1, 4):
        for model, fpu in ((None, "FXSAVE"), ("max", "XSAVE")):
            name = f"{cpus}cpu-{fpu.lower()}"
            command = [
                "qemu-system-x86_64", "-accel", "tcg", "-M", "q35",
                "-m", "1G", "-smp", str(cpus), "-display", "none",
                "-monitor", "none", "-serial", "stdio", "-no-reboot",
                "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
                "-boot", "d", "-cdrom", str(iso),
            ]
            if model:
                command += ["-cpu", model]
            print(f"test-kernel: {name}", flush=True)
            timed_out = False
            try:
                result = subprocess.run(command, stdout=subprocess.PIPE,
                                        stderr=subprocess.STDOUT, timeout=args.timeout,
                                        check=False)
                output = result.stdout
                status = result.returncode
            except subprocess.TimeoutExpired as error:
                output = error.stdout or b""
                status = None
                timed_out = True
            except OSError as error:
                print(f"Cannot launch QEMU: {error}", file=sys.stderr)
                return 1
            log = logs / f"{name}.log"
            log.write_bytes(output)
            text = output.decode("utf-8", errors="replace")
            lines = text.splitlines()
            mode = "cross-CPU" if cpus > 1 else "local"
            required = [

                "UBIK SELFTEST boot/archive/VFS/rollback PASS",
                f"UBIK SELFTEST START cpus={cpus} fpu={fpu}",
                "UBIK SELFTEST preemption PASS",
                "UBIK SELFTEST threads/yield/exit/reclaim PASS",
                "UBIK SELFTEST tickets/block/wake/reclaim PASS",
                "UBIK SELFTEST process/create/fork/exit/reap PASS",
                f"UBIK SELFTEST event PASS mode={mode} waiter={1 if cpus > 1 else 0} waker=0",
                f"UBIK SELFTEST mapping/remap/unmap/TLB/reclaim PASS mode={mode}",
                "UBIK USER files PASS",
                "UBIK USER hello",
                "UBIK SELFTEST userspace/ELF/stack/syscalls/protection/reap PASS",
                "UBIK SELFTEST stress/threads PASS",
                f"UBIK SELFTEST stress/events PASS mode={mode}",
                f"UBIK SELFTEST stress/VMM PASS mode={mode}",
                f"UBIK SELFTEST descriptors/shared PASS mode={mode}",
                f"UBIK SELFTEST descriptors/reuse PASS mode={mode}",
                f"UBIK SELFTEST descriptors/exit PASS mode={mode}",
                "UBIK SELFTEST PASS",
            ]
            valid = (not timed_out and status == 33
                     and all(lines.count(marker) == 1 for marker in required)
                     and not any("UBIK SELFTEST FAIL" in line or "Kernel panic:" in line
                                 for line in lines))
            if not valid:
                failed = True
                reason = "TIMEOUT" if timed_out else f"exit={status} (expected 33)"
                print(f"FAIL {name}: {reason}; serial: {log}", file=sys.stderr)
                print(text, file=sys.stderr)
            else:
                print(f"PASS {name}: exit=33; serial: {log}", flush=True)
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())

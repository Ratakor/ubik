#!/usr/bin/env python3
"""Bounded Linux ABI guest milestones using the pinned static musl userland."""
import argparse
from pathlib import Path
import subprocess
import sys


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("iso", type=Path)
    args = parser.parse_args()
    iso = args.iso.resolve(strict=True)
    logs = Path("zig-out/test-linux")
    logs.mkdir(parents=True, exist_ok=True)
    failed = False
    for cpus in (1, 4):
        command = ["qemu-system-x86_64", "-accel", "tcg", "-M", "q35",
                   "-m", "1G", "-smp", str(cpus), "-cpu", "max", "-display", "none",
                   "-monitor", "none", "-serial", "stdio", "-no-reboot",
                   "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
                   "-boot", "d", "-cdrom", str(iso)]
        print(f"test-linux: {cpus}cpu", flush=True)
        try:
            result = subprocess.run(command, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, timeout=60, check=False)
            output, status = result.stdout, result.returncode
        except subprocess.TimeoutExpired as error:
            output, status = error.stdout or b"", None
        log = logs / f"{cpus}cpu.log"
        log.write_bytes(output)
        text = output.decode("utf-8", errors="replace")
        lines = text.splitlines()
        required = [f"UBIK LINUX START cpus={cpus}", "UBIK LINUX entry PASS", "UBIK LINUX NMI PASS",
                    "UBIK LINUX reaped /bin/linux-probe", "UBIK LINUX musl hello",
                    "UBIK LINUX reaped /bin/linux-hello", "UBIK LINUX signals PASS",
                                        "UBIK LINUX jobs PASS", "UBIK LINUX reaped /bin/linux-regress", "UBIK BASH hello",
                    "UBIK BASH external PASS", "UBIK BASH pipeline",
                    "UBIK BASH pipeline PASS", "UBIK BASH redirection PASS",
                    "UBIK LINUX reaped /bin/bash", "UBIK LINUX PASS"]
        valid = (status == 33 and all(lines.count(marker) == 1 for marker in required)
                 and "Kernel panic:" not in text and "UBIK SELFTEST FAIL" not in text)
        if valid:
            print(f"PASS Linux {cpus}cpu; serial: {log}", flush=True)
        else:
            failed = True
            print(f"FAIL Linux {cpus}cpu: exit={status}; serial: {log}\n{text}", file=sys.stderr)
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())

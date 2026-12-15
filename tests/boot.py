#!/usr/bin/env python3
"""Boot the test-boot ISO; the final serial marker, not guest exit, is success."""
import argparse
import math
import os
from pathlib import Path
import queue
import re
import subprocess
import sys
import threading
import time


MARKERS = (
    b"boot archive mounted: base.tar",
    b"launching /bin/init",
    b"UBIK USER files PASS",
    b"UBIK USER hello",
    b"init exited with status 0",
)

ANSI_ESCAPE = re.compile(rb"\x1b\[[0-?]*[ -/]*[@-~]")
LOG_PREFIX = re.compile(rb"^\[ *[0-9]+\.[0-9]{6}\] (?:debug|info): ")


def normalize_line(line):
    line = ANSI_ESCAPE.sub(b"", line.removesuffix(b"\r"))
    return LOG_PREFIX.sub(b"", line, count=1)


def positive_timeout(value):
    try:
        seconds = float(value)
    except ValueError:
        raise argparse.ArgumentTypeError("timeout must be a finite positive number")
    if not math.isfinite(seconds) or seconds <= 0:
        raise argparse.ArgumentTypeError("timeout must be a finite positive number")
    return seconds


def boot(iso, timeout):
    command = [
        "qemu-system-x86_64", "-accel", "tcg", "-M", "q35",
        "-m", "1G", "-smp", "4", "-cpu", "max", "-display", "none",
        "-monitor", "none", "-serial", "stdio", "-no-reboot",
        "-boot", "d", "-cdrom", str(iso),
    ]
    events = queue.Queue()
    chunks = []
    process = None
    reader = None
    reason = None
    final_seen = False
    deadline = time.monotonic() + timeout

    def read_serial():
        try:
            while True:
                chunk = os.read(process.stdout.fileno(), 65536)
                if not chunk:
                    break
                chunks.append(chunk)
                events.put(chunk)
        except OSError as error:
            events.put(error)
        finally:
            events.put(None)

    try:
        process = subprocess.Popen(command, stdout=subprocess.PIPE,
                                   stderr=subprocess.STDOUT,
                                   stdin=subprocess.DEVNULL, bufsize=0)
        reader = threading.Thread(target=read_serial, daemon=True)
        reader.start()
        pending = b""
        while not final_seen:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                reason = f"timeout after {timeout:g}s before final marker"
                break
            try:
                event = events.get(timeout=min(remaining, threading.TIMEOUT_MAX))
            except queue.Empty:
                continue
            if time.monotonic() >= deadline:
                reason = f"timeout after {timeout:g}s before final marker"
                break
            if event is None:
                reason = "serial EOF before final marker"
                break
            if isinstance(event, OSError):
                reason = f"cannot read QEMU serial output: {event}"
                break
            pending += event
            if b"kernel panic" in pending.lower() or b"SELFTEST FAIL" in pending:
                reason = "kernel panic or SELFTEST FAIL in serial output"
                break
            lines = pending.split(b"\n")
            pending = lines.pop()
            final_seen = any(normalize_line(line) == MARKERS[-1]
                             for line in lines)
            # The kernel remains alive: this marker drives shutdown.
    except OSError as error:
        reason = (f"cannot launch/read QEMU: {error}; ensure qemu-system-x86_64 "
                  "is installed and available on PATH")
    finally:
        if process is not None:
            try:
                if process.poll() is None:
                    process.terminate()
                try:
                    process.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=2)
            except (OSError, subprocess.TimeoutExpired) as error:
                reason = f"cannot stop/reap QEMU: {error}"
            if reader is not None:
                reader.join(timeout=2)
            process.stdout.close()
            if reader is not None and reader.is_alive():
                reader.join(timeout=0.2)
                if reader.is_alive():
                    reason = "serial reader did not stop after QEMU shutdown"

    output = b"".join(chunks)
    if b"kernel panic" in output.lower() or b"SELFTEST FAIL" in output:
        reason = "kernel panic or SELFTEST FAIL in serial output"
    # Ignore an unterminated last line: only newline-terminated markers count.
    lines = [normalize_line(line) for line in output.split(b"\n")[:-1]]
    invalid = [f"{marker.decode()!r}: {lines.count(marker)} occurrences"
               for marker in MARKERS if lines.count(marker) != 1]
    if reason is None:
        if not final_seen:
            reason = "final marker was not observed before the deadline"
        elif invalid:
            reason = "; ".join(invalid)
    return output, reason


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("iso", type=Path)
    parser.add_argument("--timeout", type=positive_timeout, default=30.0,
                        help="wall-clock boot deadline in seconds (default: 30)")
    parser.add_argument("--log", type=Path,
                        default=Path("zig-out/test-boot/normal.log"),
                        help="serial log path (default: zig-out/test-boot/normal.log)")
    args = parser.parse_args()
    try:
        iso = args.iso.resolve(strict=True)
        if not iso.is_file():
            raise OSError(f"ISO is not a regular file: {iso}")
        if args.log.resolve() == iso:
            raise OSError("serial log must not overwrite the ISO")
        args.log.parent.mkdir(parents=True, exist_ok=True)
        with args.log.open("wb") as log:
            output, reason = boot(iso, args.timeout)
            log.write(output)
    except OSError as error:
        print(f"FAIL boot: {error}; check ISO and log paths/permissions", file=sys.stderr)
        return 1
    if reason is not None:
        print(f"FAIL boot: {reason}; serial: {args.log}", file=sys.stderr)
        if output:
            print(output.decode("utf-8", errors="replace"), file=sys.stderr)
        return 1
    print(f"PASS boot: init exited with status=0; serial: {args.log}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""Bounded Linux ABI guest milestones using the pinned static musl userland."""
import argparse
from pathlib import Path
import subprocess
import sys
import os
import selectors
import time


def run_guest(command, shell=False):
    # Wait for each prompt/readiness marker before sending input: boot and
    # TCSETSF may discard input, and the emulated UART has only a small FIFO.
    script = [
        (b"UBIK_PROMPT> ", b"echo UBIK BASH interactive PASS\n"),
        (b"UBIK_PROMPT> ", b"printf 'serial pipe\\n' | cat > /tmp/serial-pipe; actual=$(cat /tmp/serial-pipe); [[ $actual == 'serial pipe' ]] && echo UBIK BASH serial pipeline PASS\n"),
        (b"UBIK_PROMPT> ", b"[[ $(seq 3 | sort -r) == $'3\\n2\\n1' && $(coreutils --coreutils-prog=basename /bin/bash) == bash && $(ls /bin) == *coreutils* ]] && echo UBIK COREUTILS PASS\n"),
        (b"UBIK_PROMPT> ", b"linux-regress --spin interrupt\n"),
        (b"UBIK LINUX foreground interrupt READY\r\n", b"\x03"),
        (b"UBIK_PROMPT> ", b"[[ $? == 130 ]] && echo UBIK BASH interrupt PASS\n"),
        (b"UBIK_PROMPT> ", b"linux-regress --spin stop\n"),
        (b"UBIK LINUX foreground stop READY\r\n", b"\x1a"),
        (b"UBIK_PROMPT> ", b"[[ $(jobs -s) == *Stopped* ]] && echo UBIK BASH stop PASS\n"),
        (b"UBIK_PROMPT> ", b"bg %1; fg %1\n"),
        (b"UBIK LINUX foreground resumed READY\r\n", b"\x03"),
        (b"UBIK_PROMPT> ", b"[[ $? == 130 ]] && echo UBIK BASH resume PASS\n"),
        (b"UBIK_PROMPT> ", b"exit 0\n"),
    ]
    output = bytearray()
    position = step = 0
    deadline = time.monotonic() + 90
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as guest:
        with selectors.DefaultSelector() as selector:
            selector.register(guest.stdout, selectors.EVENT_READ)
            while time.monotonic() < deadline:
                for key, _ in selector.select(timeout=0.1):
                    chunk = os.read(key.fileobj.fileno(), 65536)
                    if not chunk:
                        selector.unregister(key.fileobj)
                        continue
                    output.extend(chunk)
                if step < len(script):
                    marker, payload = script[step]
                    found = output.find(marker, position)
                    if found >= 0:
                        position = found + len(marker)
                        # Pace bytes below UART FIFO capacity while the guest
                        # polls; one host write can otherwise overrun COM1.
                        try:
                            for byte in payload:
                                guest.stdin.write(bytes([byte]))
                                guest.stdin.flush()
                                time.sleep(0.002)
                        except BrokenPipeError:
                            try:
                                guest.stdin.close()
                            except BrokenPipeError:
                                pass
                            guest.stdin = None
                            step = len(script)
                        else:
                            step += 1
                if shell and step == len(script) and b"\nUBIK BASH shell exited status=0\n" in output:
                    guest.terminate()
                    guest.wait(timeout=5)
                    output.extend(guest.stdout.read())
                    return bytes(output), guest.returncode
                if guest.poll() is not None and not selector.get_map():
                    return bytes(output), guest.returncode
            guest.kill()
            guest.wait()
            output.extend(guest.stdout.read())
            return bytes(output), None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("iso", type=Path)
    parser.add_argument("--shell", action="store_true", help="Test the standalone non-self-test Bash image")
    args = parser.parse_args()
    iso = args.iso.resolve(strict=True)
    label = "test-bash" if args.shell else "test-linux"
    logs = Path("zig-out") / label
    logs.mkdir(parents=True, exist_ok=True)
    failed = False
    for cpus in (1, 4):
        command = ["qemu-system-x86_64", "-accel", "tcg", "-M", "q35",
                   "-m", "1G", "-smp", str(cpus), "-cpu", "max", "-display", "none",
                   "-monitor", "none", "-serial", "stdio", "-no-reboot",
                   "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
                   "-boot", "d", "-cdrom", str(iso)]
        print(f"{label}: {cpus}cpu", flush=True)
        output, status = run_guest(command, args.shell)
        log = logs / f"{cpus}cpu.log"
        log.write_bytes(output)
        text = output.decode("utf-8", errors="replace")
        lines = text.splitlines()
        required = [f"UBIK LINUX START cpus={cpus}", "UBIK LINUX entry PASS", "UBIK LINUX NMI PASS",
                    "UBIK LINUX reaped /bin/linux-probe", "UBIK LINUX musl hello",
                    "UBIK LINUX reaped /bin/linux-hello", "UBIK LINUX signals PASS",
                                        "UBIK LINUX jobs PASS", "UBIK LINUX pipe signals PASS", "UBIK LINUX reaped /bin/linux-regress", "UBIK BASH hello",
                    "UBIK BASH external PASS", "UBIK BASH pipeline",
                    "UBIK BASH pipeline PASS", "UBIK BASH redirection PASS",
                    "UBIK LINUX reaped /bin/bash", "UBIK BASH interactive PASS",
                                        "UBIK BASH serial pipeline PASS", "UBIK BASH interrupt PASS",
                                        "UBIK BASH stop PASS", "UBIK BASH resume PASS",
                                        "UBIK LINUX reaped interactive bash", "UBIK LINUX PASS"]
        if args.shell:
            required = ["UBIK BASH interactive PASS", "UBIK BASH serial pipeline PASS",
                        "UBIK BASH interrupt PASS", "UBIK BASH stop PASS",
                        "UBIK BASH resume PASS", "UBIK BASH shell exited status=0"]
        required.append("UBIK COREUTILS PASS")
        # The production image deliberately has no debug-exit success path.
        # Its verified exit marker lets this runner terminate the idle VM.
        status_ok = status in (0, -15) if args.shell else status == 33
        valid = (status_ok and all(lines.count(marker) == 1 for marker in required)
                 and "Kernel panic:" not in text and "UBIK SELFTEST FAIL" not in text)
        if valid:
            print(f"PASS Linux {cpus}cpu; serial: {log}", flush=True)
        else:
            failed = True
            print(f"FAIL Linux {cpus}cpu: exit={status}; serial: {log}\n{text}", file=sys.stderr)
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())

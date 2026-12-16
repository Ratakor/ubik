#!/usr/bin/env python3
"""Package the approved static musl Bash, its upstream license, and provenance.

Usage: python3 tools/linux_userland.py zig-out/linux-userland
Only Nix performs network access. No channels or registry aliases are used.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile


PIN = (
    "https://releases.nixos.org/nixpkgs/"
    "nixpkgs-27.05pre1142437.72a34294124e/nixexprs.tar.zst"
    "?narHash=sha256-g8j9RXxHh1L5Nvp7Q7V07oafn6sMLEWa6K3mtCr4xmE%3D"
)
NAR_HASH = "sha256-g8j9RXxHh1L5Nvp7Q7V07oafn6sMLEWa6K3mtCr4xmE="
BASH_REF = PIN + "#pkgsStatic.bash"
SOURCE_REF = PIN + "#pkgsStatic.bash.src"
BASH_VERSION = "5.3p20"
BASH_SHA256 = "deba98e4546bc0463f45f63216d16588dc9acb69f4733780b8dd4dcc663dee42"
MAX_BINARY = 64 * 1024 * 1024
MAX_LICENSE = 1024 * 1024
MAX_ARCHIVE = 128 * 1024 * 1024
MAX_UNPACKED = 256 * 1024 * 1024
MAX_LOG = 1024 * 1024


class PackagingError(Exception):
    pass


def read_bounded(path, limit):
    with path.open("rb") as stream:
        data = stream.read(limit + 1)
    if len(data) > limit:
        raise PackagingError(f"{path}: exceeds the {limit}-byte safety limit")
    return data


def nix_build(nix, reference, timeout):
    command = [nix, "build", "--no-link", "--json", reference]
    # Files avoid unbounded in-memory capture of Nix progress and build logs.
    with tempfile.TemporaryFile() as stdout, tempfile.TemporaryFile() as stderr:
        try:
            result = subprocess.run(
                command, stdout=stdout, stderr=stderr, timeout=timeout, check=False
            )
        except subprocess.TimeoutExpired as exc:
            raise PackagingError(
                f"Nix build timed out after {timeout}s for {reference}. "
                "Retry with a larger --timeout or prebuild this exact reference."
            ) from exc
        stderr.seek(0, os.SEEK_END)
        size = stderr.tell()
        stderr.seek(max(0, size - MAX_LOG))
        diagnostic = stderr.read(MAX_LOG).decode("utf-8", errors="replace")
        if result.returncode:
            raise PackagingError(
                f"Nix build failed (exit {result.returncode}) for {reference}. "
                "Check Nix daemon access, network/cache availability, and enable "
                "the nix-command and flakes experimental features if needed.\n"
                + diagnostic
            )
        stdout.seek(0)
        raw = stdout.read(MAX_LOG + 1)
    if len(raw) > MAX_LOG:
        raise PackagingError("Nix JSON output exceeded the safety limit")
    try:
        records = json.loads(raw)
        if not isinstance(records, list) or len(records) != 1:
            raise ValueError("expected exactly one build result")
        record = records[0]
        out = record["outputs"]["out"]
        drv = record["drvPath"]
        if not all(isinstance(p, str) and Path(p).is_absolute() for p in (out, drv)):
            raise ValueError("output and derivation paths must be absolute")
        return Path(out), drv
    except (ValueError, KeyError, TypeError) as exc:
        raise PackagingError(f"Unexpected Nix build JSON for {reference}: {exc}") from exc


def validate_bash(data):
    digest = hashlib.sha256(data).hexdigest()
    if digest != BASH_SHA256:
        raise PackagingError(
            f"Bash SHA256 mismatch: expected {BASH_SHA256}, got {digest}. "
            "Refusing to package it; verify the pinned Nix inputs and approved "
            "artifact rather than bypassing this check."
        )
    if len(data) < 64 or data[:7] != b"\x7fELF\x02\x01\x01":
        raise PackagingError("Bash must be an ELF64 little-endian version-1 executable")
    header = struct.unpack_from("<16sHHIQQQIHHHHHH", data)
    _, kind, machine, version, _, phoff, _, _, ehsize, phsize, phnum, _, _, _ = header
    if (kind, machine, version, ehsize) != (2, 62, 1, 64):
        raise PackagingError("Bash must be x86-64 ET_EXEC (not PIE), with a valid ELF header")
    if phsize != 56 or not 0 < phnum < 0xFFFF or phoff < ehsize:
        raise PackagingError("Bash has an invalid or unsupported ELF program-header table")
    if phoff > len(data) or phnum * phsize > len(data) - phoff:
        raise PackagingError("Bash ELF program-header table is out of bounds")
    for index in range(phnum):
        kind, _, offset, _, _, filesz, _, _ = struct.unpack_from(
            "<IIQQQQQQ", data, phoff + index * phsize
        )
        if kind in (2, 3):
            raise PackagingError("Bash must not contain PT_DYNAMIC or PT_INTERP")
        if offset > len(data) or filesz > len(data) - offset:
            raise PackagingError(f"Bash ELF segment {index} is out of bounds")
    return digest


def source_license(source):
    if source.is_dir():
        license_data = read_bounded(source / "COPYING", MAX_LICENSE)
    else:
        if source.stat().st_size > MAX_ARCHIVE:
            raise PackagingError("Bash source archive exceeds the safety limit")
        total = 0
        license_data = None
        # Stream members; never extract paths or links into the filesystem.
        with tarfile.open(source, mode="r|*") as archive:
            for index, member in enumerate(archive):
                total += member.size
                if index >= 100000 or total > MAX_UNPACKED:
                    raise PackagingError("Bash source archive exceeds unpacking safety limits")
                parts = PurePosixPath(member.name).parts
                if (
                    len(parts) in (1, 2)
                    and parts[-1] == "COPYING"
                    and ".." not in parts
                    and not member.name.startswith("/")
                    and member.isfile()
                ):
                    if member.size > MAX_LICENSE:
                        raise PackagingError("Source COPYING exceeds the safety limit")
                    with archive.extractfile(member) as stream:
                        license_data = stream.read(MAX_LICENSE + 1)
                    break
    if not license_data or len(license_data) > MAX_LICENSE:
        raise PackagingError("Pinned Bash source has no usable top-level COPYING license")
    return license_data


def positive_seconds(value):
    try:
        seconds = int(value)
    except ValueError as exc:
        raise argparse.ArgumentTypeError("timeout must be a positive integer in seconds") from exc
    if seconds <= 0:
        raise argparse.ArgumentTypeError("timeout must be positive")
    return seconds


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output_dir", type=Path, help="directory for bash, COPYING, provenance.json")
    parser.add_argument(
        "--timeout", type=positive_seconds, default=300,
        help="timeout in seconds for each Nix build (default: 300)",
    )
    args = parser.parse_args(argv)
    try:
        nix = shutil.which("nix")
        if nix is None:
            raise PackagingError(
                "Nix was not found on PATH. Install Nix with nix-command and flakes "
                "enabled, then rerun this script; no host Bash fallback is permitted."
            )
        output, derivation = nix_build(nix, BASH_REF, args.timeout)
        binary = read_bounded(output / "bin" / "bash", MAX_BINARY)
        digest = validate_bash(binary)
        source, source_derivation = nix_build(nix, SOURCE_REF, args.timeout)
        license_data = source_license(source)
        provenance = {
            "schema_version": 1,
            "pin": PIN,
            "nar_hash": NAR_HASH,
            "bash": {
                "version": BASH_VERSION,
                "installable": BASH_REF,
                "output": str(output),
                "derivation": derivation,
                "artifact": "bash",
                "sha256": digest,
                "elf": "ELF64 little-endian x86-64 ET_EXEC; no PT_INTERP or PT_DYNAMIC",
            },
            "source": {
                "installable": SOURCE_REF,
                "artifact": str(source),
                "derivation": source_derivation,
                "recipe": "nix build --no-link --json " + "'" + SOURCE_REF + "'",
            },
            "license": {
                "file": "COPYING",
                "sha256": hashlib.sha256(license_data).hexdigest(),
                "note": (
                    "COPYING is copied verbatim from the pinned Bash source. "
                    "Bash is GPL software; the pinned nixpkgs recipe and source "
                    "reference document its provenance, not a claim that this "
                    "bundle alone satisfies all GPL redistribution obligations. "
                    "Redistributors must provide the required corresponding source "
                    "and build materials under the applicable license terms."
                ),
            },
        }
        args.output_dir.mkdir(parents=True, exist_ok=True)
        # Stage complete files and replace directory entries, never write through
        # pre-existing destination symlinks. No timestamps enter the manifest.
        with tempfile.TemporaryDirectory(prefix=".linux-userland-", dir=args.output_dir) as temporary:
            stage = Path(temporary)
            (stage / "bash").write_bytes(binary)
            (stage / "bash").chmod(0o755)
            (stage / "COPYING").write_bytes(license_data)
            (stage / "provenance.json").write_text(
                json.dumps(provenance, indent=2, sort_keys=True) + "\n", encoding="utf-8"
            )
            for name in ("COPYING", "provenance.json"):
                (stage / name).chmod(0o644)
            for name in ("bash", "COPYING", "provenance.json"):
                os.replace(stage / name, args.output_dir / name)
        print(f"Packaged verified Bash {BASH_VERSION} in {args.output_dir}")
        return 0
    except (PackagingError, OSError, tarfile.TarError, EOFError) as exc:
        print(f"linux_userland: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())

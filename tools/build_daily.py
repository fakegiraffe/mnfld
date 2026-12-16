#!/usr/bin/env python3
"""Build and package safety-checked mnfld binaries for Arch Linux and M1 Macs."""

import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import platform
import re
import subprocess
import sys
import tarfile


ROOT = Path(__file__).resolve().parents[1]
TARGETS = {
    "linux": ("linux-x86_64", "x86_64-linux-gnu.2.36", "baseline"),
    "macos": ("macos-arm64", "aarch64-macos.11.0", "apple_m1"),
}


def run(*arguments):
    print("+", " ".join(map(str, arguments)), flush=True)
    subprocess.run(list(map(str, arguments)), cwd=ROOT, check=True)


def source_hash():
    files = [ROOT / "build.zig", ROOT / "build.zig.zon"]
    for directory in ("src", "config", "tools"):
        files.extend(path for path in (ROOT / directory).rglob("*")
                     if path.is_file() and path.suffix in (".zig", ".conf", ".py"))
    digest = hashlib.sha256()
    for path in sorted(files):
        digest.update(path.relative_to(ROOT).as_posix().encode() + b"\0")
        digest.update(path.read_bytes() + b"\0")
    return digest.hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--platform", choices=("native", "linux", "macos", "all"), default="native")
    parser.add_argument("--verify", action="store_true", help="Run unit and PTY tests for the native target before packaging")
    arguments = parser.parse_args()
    native = {"Linux": "linux", "Darwin": "macos"}.get(platform.system())
    machine = platform.machine().lower()
    supported_native = ((native == "linux" and machine == "x86_64") or
                        (native == "macos" and machine in ("arm64", "aarch64")))
    selected = list(TARGETS) if arguments.platform == "all" else [
        native if arguments.platform == "native" else arguments.platform]
    if None in selected or (arguments.platform == "native" and not supported_native):
        parser.error("native builds support Linux x86_64 and Apple Silicon macOS")
    zig_version = subprocess.check_output(["zig", "version"], text=True).strip()
    if zig_version != "0.17.1":
        parser.error(f"daily builds are pinned to Zig 0.17.1; found {zig_version}")
    version = re.search(r'pub const version = "([^"]+)"', (ROOT / "src/root.zig").read_text()).group(1)
    source = source_hash()
    build_id = source[:16]
    output = ROOT / "zig-out/daily"
    output.mkdir(parents=True, exist_ok=True)

    for name in selected:
        label, target, cpu = TARGETS[name]
        prefix = output / label
        options = [f"-Dtarget={target}", f"-Dcpu={cpu}", "-Doptimize=safe", "-Dstrip=false", f"-Dbuild-id={build_id}"]
        run("zig", "build", *options, "--prefix", prefix)
        validation = "not run by this build command"
        if arguments.verify and name == native and supported_native:
            run("zig", "build", "test", *options)
            run(sys.executable, ROOT / "tools/smoke_test.py", prefix / "bin/mnfld")
            validation = f"unit tests and PTY lifecycle passed on {platform.system()} {machine}"
        elif arguments.verify:
            validation = "cross-built; native runtime validation required"
            print(f"{label}: run --verify on the target machine to validate runtime behavior.", flush=True)
        binary = prefix / "bin/mnfld"
        metadata = {
            "version": version,
            "build_id": build_id,
            "source_sha256": source,
            "binary_sha256": hashlib.sha256(binary.read_bytes()).hexdigest(),
            "built_at_utc": datetime.now(timezone.utc).isoformat(),
            "zig_version": zig_version,
            "target": target,
            "cpu": cpu,
            "optimize": "safe",
            "debug_symbols": True,
            "runtime_validation": validation,
        }
        (prefix / "BUILD.json").write_text(json.dumps(metadata, indent=2) + "\n")
        archive = output / f"mnfld-{label}.tar.gz"
        with tarfile.open(archive, "w:gz") as package:
            package.add(binary, arcname="bin/mnfld")
            package.add(prefix / "BUILD.json", arcname="BUILD.json")
        print(f"Packaged {archive.relative_to(ROOT)} (build {build_id})", flush=True)

    # Preserve checksums for a platform packaged in an earlier invocation.
    available = sorted(output.glob("mnfld-*.tar.gz"))
    checksums = "".join(f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}\n" for path in available)
    (output / "SHA256SUMS").write_text(checksums)


if __name__ == "__main__":
    main()

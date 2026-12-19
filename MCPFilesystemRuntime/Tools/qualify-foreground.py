#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Explicit native operator smoke, no build, install, privilege or guessed cleanup."""
import argparse
import hashlib
import os
import pathlib
import re
import signal
import stat
import subprocess
import tempfile
import time

ENV = {"PATH": "/usr/bin:/bin", "LC_ALL": "C"}


def require(condition, reason):
    if not condition:
        raise RuntimeError(reason)


def verified_binary(path, expected):
    require(path.is_absolute() and path.resolve() == path, "binary must be an absolute real path")
    s = path.stat()
    require(stat.S_ISREG(s.st_mode) and s.st_uid in (0, os.geteuid()) and not s.st_mode & 0o022
            and os.access(path, os.X_OK), "binary not admitted")
    with path.open("rb") as f:
        require(hashlib.file_digest(f, "sha256").hexdigest() == expected, "binary hash mismatch")
    return str(path)


def snapshot():
    with open("/proc/self/mountinfo", "rb") as f:
        data = f.read(4_194_305)
    require(len(data) <= 4_194_304, "mountinfo limit")
    return data.decode("utf-8").splitlines()


def related(lines, path):
    return [line for line in lines if line.split()[4] == str(path) or line.split()[4].startswith(str(path) + "/")]


def until(check, process, timeout):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        value = check()
        if value:
            return value
        require(process.poll() is None, "owned process exited before witness")
        time.sleep(0.05)
    raise RuntimeError("witness deadline")


def run_case(args, evidence, mode, sig):
    case = evidence / f"{mode}-{sig.name}"
    case.mkdir(mode=0o700)
    parent = pathlib.Path(tempfile.mkdtemp(prefix="mcpfs-native-", dir="/tmp"))
    mountpoint = parent / "mnt"
    mountpoint.mkdir(mode=0o700)
    original = mountpoint.stat()
    (case / "mountpoint.txt").write_text(str(mountpoint) + "\n")
    before = snapshot()
    require(not related(before, mountpoint), "mountpoint occupied")
    (case / "before.mountinfo").write_text("\n".join(before) + "\n")
    fixture = runtime = reader = None
    success = False
    try:
        with (case / "fixture.log").open("wb") as fo, (case / "runtime.log").open("wb") as ro, (case / "read.bin").open("wb") as content:
            fixture = subprocess.Popen([verified_binary(args.fixture, args.fixture_sha256), mode],
                env=ENV, stdin=subprocess.PIPE, stdout=fo, stderr=subprocess.STDOUT)
            ready = until(lambda: re.search(r"^FIXTURE_READY port=(\d+)$", (case / "fixture.log").read_text(), re.M), fixture, 15)
            port = int(ready.group(1)); require(1 <= port <= 65535, "bad port")
            runtime = subprocess.Popen([verified_binary(args.runtime, args.runtime_sha256), "mount", "--experimental-native",
                f"http://127.0.0.1:{port}/mcp", str(mountpoint), "--resources", "--tools"],
                env=ENV, stdin=subprocess.DEVNULL, stdout=ro, stderr=subprocess.STDOUT)
            rows = until(lambda: related(snapshot(), mountpoint), runtime, 30)
            require(len(rows) == 1, "unexpected mount stack")
            f = rows[0].split(); sep = f.index("-")
            require(f[4] == str(mountpoint) and f[sep+1] == "fuse" and f[sep+2].startswith("mcpfs-"), "unexpected mount identity")
            require(set(f[5].split(",")) >= {"ro", "nosuid", "nodev", "noexec"}, "unsafe mount options")
            require(set(f[sep+3].split(",")) >= {"default_permissions", f"user_id={os.geteuid()}", f"group_id={os.getegid()}"}, "unsafe super options")
            mount_id, source = f[0], f[sep+2]
            (case / "mounted.mountinfo").write_text(rows[0] + "\n")
            reader = subprocess.Popen(["/usr/bin/cat", "--", str(mountpoint / "resources/resource/demo/text")],
                env=ENV, stdin=subprocess.DEVNULL, stdout=content, stderr=ro)
            require(reader.wait(timeout=15) == 0 and (case / "read.bin").read_bytes() == b"Hello MCPFS", "resource witness failed")
            runtime.send_signal(sig)
            require(runtime.wait(timeout=30) == 130, "foreground signal/exit mismatch")
            after = snapshot()
            (case / "after.mountinfo").write_text("\n".join(after) + "\n")
            require(not related(after, mountpoint) and all(line.split()[0] != mount_id and source not in line.split() for line in after), "residual/replaced mount")
            actual = mountpoint.stat()
            require((actual.st_dev, actual.st_ino) == (original.st_dev, original.st_ino), "original mountpoint changed")
            log = (case / "runtime.log").read_text()
            require("MCPFS_RUNTIME_RECEIPT stop=cancelled acquired=1 discovered=1 prepared=true retired=true closed=1 finalized=true cleanupFailures=0" in log and "HOLD" not in log, "missing clean retirement receipt")
            fixture.stdin.close()
            require(fixture.wait(timeout=15) == 0 and "FIXTURE_JOIN reads=1 calls=0 connections=0 requests=0" in (case / "fixture.log").read_text(), "fixture did not join")
            verified_binary(args.runtime, args.runtime_sha256); verified_binary(args.fixture, args.fixture_sha256)
            success = True
    finally:
        # Only known, owned processes. Never invoke a guessed unmount or remove
        # a directory that might still contain a mount. Preserve failure paths.
        if reader is not None and reader.poll() is None:
            reader.kill()
            try: reader.wait(timeout=5)
            except subprocess.TimeoutExpired: print(f"HOLD owned reader PID {reader.pid} did not join", flush=True)
        if runtime is not None and runtime.poll() is None:
            runtime.send_signal(signal.SIGTERM)
            try: runtime.wait(timeout=30)
            except subprocess.TimeoutExpired: print(f"HOLD owned runtime PID {runtime.pid} did not join", flush=True)
        if fixture is not None and fixture.poll() is None:
            if not fixture.stdin.closed: fixture.stdin.close()
            try: fixture.wait(timeout=15)
            except subprocess.TimeoutExpired:
                fixture.kill()
                try: fixture.wait(timeout=5)
                except subprocess.TimeoutExpired: print(f"HOLD owned fixture PID {fixture.pid} did not join", flush=True)
        if success:
            mountpoint.rmdir(); parent.rmdir()
        else:
            print(f"HOLD retained {parent}", flush=True)
    print(f"FOREGROUND_CASE_PASS {mode} {sig.name}", flush=True)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--execute", action="store_true")
    p.add_argument("--host-window-confirmed", action="store_true")
    p.add_argument("--runtime", type=pathlib.Path, required=True)
    p.add_argument("--runtime-sha256", required=True)
    p.add_argument("--fixture", type=pathlib.Path, required=True)
    p.add_argument("--fixture-sha256", required=True)
    p.add_argument("--evidence-dir", type=pathlib.Path, required=True)
    args = p.parse_args()
    require(args.execute and args.host_window_confirmed, "explicit native host admission required")
    require(os.getuid() == os.geteuid() != 0 and os.getgid() == os.getegid(), "unprivileged identity required")
    require(stat.S_ISCHR(os.stat("/dev/fuse").st_mode) and os.access("/dev/fuse", os.R_OK | os.W_OK), "FUSE device unavailable")
    verified_binary(args.runtime, args.runtime_sha256); verified_binary(args.fixture, args.fixture_sha256)
    args.evidence_dir.mkdir(mode=0o700, parents=False, exist_ok=False)
    for mode in ("json", "sse"):
        for sig in (signal.SIGINT, signal.SIGTERM):
            run_case(args, args.evidence_dir, mode, sig)
    print("FOREGROUND_NATIVE_MATRIX_PASS cases=4", flush=True)


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, subprocess.SubprocessError) as e:
        print(f"FOREGROUND_NATIVE_HOLD: {e}", flush=True)
        raise SystemExit(2)

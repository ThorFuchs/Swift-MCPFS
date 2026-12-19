#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Compiled native CLI rejection controls. No mount, network or tool grant.

Pass the actual swift-mcpfs-native binary. All paths refer to this process's
private ordinary temporary files; no remote endpoint is accepted or contacted.
Every command's raw bounded output and exit is included in its JSON receipt.
"""
import argparse
import base64
import hashlib
import json
import os
import pathlib
import re
import stat
import subprocess
import sys
import tempfile
import time

P = pathlib.Path
ENV = {"PATH": "/usr/bin:/bin", "LC_ALL": "C"}
CANARY = "mcpfs-input-secret-canary"
MAX_OUTPUT = 4096


def need(ok, reason):
    if not ok:
        raise RuntimeError(reason)


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def record(path, value):
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")


def run(binary, digest, evidence, name, args, expected, message, input_bytes=None):
    case = evidence / name
    case.mkdir(mode=0o700)
    output, errors = case / "stdout.bin", case / "stderr.bin"
    proc = None
    reason = "completed"
    started = time.monotonic()
    with output.open("xb") as stdout, errors.open("xb") as stderr:
        try:
            proc = subprocess.Popen([str(binary), *args], env=ENV,
                stdin=subprocess.PIPE if input_bytes is not None else subprocess.DEVNULL,
                stdout=stdout, stderr=stderr)
            if input_bytes is not None:
                try:
                    proc.stdin.write(input_bytes)
                    proc.stdin.close()
                except BrokenPipeError:
                    pass
            while proc.poll() is None:
                if output.stat().st_size > MAX_OUTPUT or errors.stat().st_size > MAX_OUTPUT:
                    reason = "output-limit"
                    break
                if time.monotonic() - started > 10:
                    reason = "deadline"
                    break
                time.sleep(0.01)
        finally:
            if proc is not None and proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=2)
            if proc is not None and proc.stdin is not None and not proc.stdin.closed:
                proc.stdin.close()
    need(proc is not None, "native process did not launch")
    sizes = {"stdout": output.stat().st_size, "stderr": errors.stat().st_size}
    with output.open("rb") as stream:
        raw_out = stream.read(MAX_OUTPUT + 1)
    with errors.open("rb") as stream:
        raw_error = stream.read(MAX_OUTPUT + 1)
    accepted = (reason == "completed" and max(sizes.values()) <= MAX_OUTPUT and
        proc.returncode == expected and raw_out == b"" and
        re.fullmatch(message, raw_error) is not None and
        CANARY.encode() not in raw_out + raw_error)
    receipt = {"name": name, "status": "PASS" if accepted else "FAIL", "binarySHA256": digest,
        "argv": [str(binary), *args], "exit": proc.returncode, "expectedExit": expected,
        "reason": reason, "joined": proc.returncode is not None, "seconds": time.monotonic() - started,
        "stdinSHA256": hashlib.sha256(input_bytes).hexdigest() if input_bytes is not None else None,
        "bytes": sizes, "stdoutSHA256": sha(output), "stderrSHA256": sha(errors),
        "stdoutBase64": base64.b64encode(raw_out).decode(), "stderrBase64": base64.b64encode(raw_error).decode()}
    record(case / "receipt.json", receipt)
    print("NATIVE_COMMAND_RECEIPT " + json.dumps(receipt, sort_keys=True), flush=True)
    need(accepted, "native command control failed: " + name)


def controls(binary, digest, evidence):
    metadata = rb"MOUNTED_COMMAND_FAILED: local metadata or I/O rejected\n"
    invocation = rb"INVOCATION_FAILED: open\([0-9]+\)\. No automatic retry; a submitted RUN may have executed\.\n"
    with tempfile.TemporaryDirectory(prefix="mcpfs-native-command-controls-") as temporary:
        root = P(temporary)
        file = root / (CANARY + ".txt")
        file.write_bytes(b"ordinary local file; never a mounted tool")
        file.chmod(0o400)
        before = sha(file)
        catalog = root / "catalog"
        catalog.mkdir(mode=0o500)
        leaf_link = root / "leaf-link"
        leaf_link.symlink_to(file)
        directory_link = root / "directory-link"
        directory_link.symlink_to(root, target_is_directory=True)
        absent = str(root / (CANARY + "-missing"))
        cases = [
            ("inspect-ordinary-file", ["inspect", str(file)], 74, metadata, None),
            ("search-ordinary-directory", ["search", str(catalog), ""], 74, metadata, None),
            ("help-ordinary-file", ["invoke", str(file), "--help"], 74, metadata, None),
            ("inspect-leaf-symlink", ["inspect", str(leaf_link)], 74, metadata, None),
            ("inspect-ancestor-symlink", ["inspect", str(directory_link / file.name)], 74, metadata, None),
            ("invoke-inline-nonfuse", ["invoke", str(file), "--json", '{"value":"' + CANARY + '"}'], 2, invocation, None),
            ("invoke-named-nonfuse", ["invoke", str(file), "--arg", CANARY, "9007199254740993"], 2, invocation, None),
            ("invoke-stdin-nonfuse", ["invoke", str(file), "--stdin"], 2, invocation, b"{}"),
            ("stdin-nonobject-before-path", ["invoke", absent, "--stdin"], 64,
                rb"INVOCATION_INPUT_REJECTED: invalidJSON\n", b"[]"),
            ("stdin-invalid-utf8-before-path", ["invoke", absent, "--stdin"], 64,
                rb"INVOCATION_INPUT_REJECTED: invalidJSON\n", b'{"value":"\xff"}'),
            ("inline-nonobject-before-path", ["invoke", absent, "--json", "[]"], 64,
                rb"INPUT_REJECTED: invalidJSON\n", None),
            ("mixed-input-forms-before-path", ["invoke", absent, "--stdin", "--json", CANARY], 64,
                rb"INPUT_REJECTED: invalidSyntax\n", None),
        ]
        for name, args, code, message, input_bytes in cases:
            run(binary, digest, evidence, name, args, code, message, input_bytes)
        need(sha(file) == before and not P(absent).exists(), "ordinary fixture changed")
        need(leaf_link.is_symlink() and directory_link.is_symlink(), "fixture symlink changed")
    need(sha(binary) == digest, "native binary changed during controls")
    record(evidence / "summary.json", {"status": "PASS_SCOPED", "cases": len(cases),
        "binary": str(binary), "binarySHA256": digest, "uid": os.geteuid(), "gid": os.getegid(),
        "scope": "compiled CLI rejection paths; no FUSE mount, network or tool execution grant"})
    print("P02_NATIVE_COMMAND_CONTROLS_PASS cases=12; NO_FUSE_MOUNT_OR_NETWORK", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=P)
    parser.add_argument("--evidence-dir", type=P)
    args = parser.parse_args()
    binary = args.binary.resolve(strict=True)
    info = binary.lstat()
    need(sys.platform == "linux" and os.getuid() == os.geteuid() != 0 and os.getgid() == os.getegid(),
        "unprivileged Linux process required")
    need(binary.name == "swift-mcpfs-native" and stat.S_ISREG(info.st_mode) and
        info.st_uid in (0, os.geteuid()) and not info.st_mode & 0o022 and os.access(binary, os.X_OK),
        "reviewed native executable required")
    digest = sha(binary)
    if args.evidence_dir is not None:
        evidence = args.evidence_dir.absolute()
        evidence.mkdir(mode=0o700, parents=False, exist_ok=False)
        controls(binary, digest, evidence)
    else:
        # All raw bounded results are still printed in JSON for the outer
        # supervisor's immutable stdout log when no separate directory is used.
        with tempfile.TemporaryDirectory(prefix="mcpfs-native-command-evidence-") as temporary:
            controls(binary, digest, P(temporary))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        print("P02_NATIVE_COMMAND_CONTROLS_HOLD: " + str(error), file=sys.stderr, flush=True)
        sys.exit(2)

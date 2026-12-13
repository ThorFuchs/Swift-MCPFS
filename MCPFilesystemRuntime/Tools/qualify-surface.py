#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""P02-B native mounted-command witnesses, under the exact outer admission.

No build, install, helper replacement, arbitrary unmount or tool execution grant.
Uses only an owned anonymous loopback fixture and its owner-private FUSE mount.
"""
import argparse
import importlib.util
import json
import os
import pathlib
import re
import signal
import stat
import subprocess
import sys

P = pathlib.Path
spec = importlib.util.spec_from_file_location("mcpfs_negative", P(__file__).with_name("qualify-negative.py"))
q = importlib.util.module_from_spec(spec)
spec.loader.exec_module(q)


def command(a, case, env, name, arguments, expected=0, input_bytes=None):
    out, err = case.dir / (name + ".stdout"), case.dir / (name + ".stderr")
    with out.open("wb") as stdout, err.open("wb") as stderr:
        proc = subprocess.Popen([str(a.runtime), *arguments], env=env,
            stdin=subprocess.PIPE if input_bytes is not None else subprocess.DEVNULL,
            stdout=stdout, stderr=stderr)
        try:
            proc.communicate(input=input_bytes, timeout=15)
            q.record(case.dir / (name + ".json"), {
                "argv": [str(a.runtime), *arguments], "exit": proc.returncode,
                "stdoutSHA256": q.sha(out), "stderrSHA256": q.sha(err),
                "stdinBytes": len(input_bytes) if input_bytes is not None else 0,
            })
            q.need(proc.returncode == expected, "mounted command exit: " + name)
        finally:
            cleanup = q.stop_owned(proc)
            q.record(case.dir / (name + "-cleanup.json"), cleanup)
    q.need(out.stat().st_size <= 4_194_304 and err.stat().st_size <= 65_536, "command output bound")
    return out.read_bytes()


def decode(raw):
    def unique(rows):
        result = {}
        for key, value in rows:
            q.need(key not in result, "duplicate output key")
            result[key] = value
        return result
    return json.loads(raw, object_pairs_hook=unique)


def run_case(a, evidence, env, mode):
    case = q.Case(evidence, mode + "-mounted-commands")
    fixture = runtime = reader = None
    success = False
    try:
        fixture = q.fixture(a, case, mode, env)
        port = q.port_of(case, fixture)
        with (case.dir / "runtime.log").open("wb") as log:
            runtime = subprocess.Popen(q.argv(a, port, case), env=env,
                stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
        case.observe(lambda: fixture.poll() is None and runtime.poll() is None)
        tool = str(case.path / "tools/run")
        resource = str(case.path / "resources/resource/demo/text")

        ti = decode(command(a, case, env, "inspect-tool", ["inspect", tool]))
        ri = decode(command(a, case, env, "inspect-resource", ["inspect", resource]))
        q.need(ti["kind"] == "tool" and ti["remoteKey"] == "run" and ti["toolHelpAvailable"] is True,
            "tool identity metadata")
        q.need(ri["kind"] == "resource" and ri["remoteKey"] == "resource://demo/text" and
            ri["toolHelpAvailable"] is False, "resource identity metadata")
        q.need(ti["path"] == tool and ri["path"] == resource and
            ti["origin"] == ri["origin"] == "default", "catalog path/origin")
        help_data = decode(command(a, case, env, "tool-help", ["invoke", tool, "--help"]))
        q.need(help_data["name"] == "run" and help_data["inputSchema"] == {"type": "object"},
            "raw tool help metadata")
        tools = decode(command(a, case, env, "search-tools", ["search", str(case.path), "RUN", "--kind", "tool"]))
        resources = decode(command(a, case, env, "search-resources", ["search", str(case.path), "text", "--kind", "resource"]))
        for result, key, kind, expected_path in ((tools, "run", "tool", tool),
                (resources, "resource://demo/text", "resource", resource)):
            q.need(result["truncated"] is False and len(result["entries"]) == 1 and
                result["entries"][0]["remoteKey"] == key and result["entries"][0]["kind"] == kind and
                result["entries"][0]["path"] == expected_path and result["entries"][0]["origin"] == "default",
                "metadata search match/alias semantics")
        bounded = decode(command(a, case, env, "search-limit", ["search", str(case.path), "", "--limit", "1"]))
        q.need(bounded["truncated"] is True and len(bounded["entries"]) == 1, "search truncation")
        absent = decode(command(a, case, env, "search-absent", ["search", str(case.path), "no-matching-catalog-entry"]))
        q.need(absent["entries"] == [] and absent["truncated"] is False, "empty search distinction")

        # This runtime's mount has no execute allowlist. Parsing all input forms
        # may succeed; the existing mount/handle policy must still deny dispatch.
        command(a, case, env, "invoke-denied-json", ["invoke", tool, "--json", "{}"], expected=2)
        command(a, case, env, "invoke-denied-stdin", ["invoke", tool, "--stdin"], expected=2, input_bytes=b"{}")
        command(a, case, env, "invoke-denied-named",
            ["invoke", tool, "--arg", "integer", "9007199254740993"], expected=2)
        command(a, case, env, "invoke-input-rejected", ["invoke", tool, "--json", "[]"], expected=64)
        q.need(fixture.poll() is None and runtime.poll() is None, "command unexpectedly retired runtime")
        case.event("metadata-and-denial-commands-complete", commands=11)

        # Exactly one explicit read follows all metadata operations. The fixture
        # requires one total provider read and zero tool calls at graceful join.
        with (case.dir / "read.bin").open("wb") as content, (case.dir / "read.stderr").open("wb") as error:
            reader = subprocess.Popen(["/usr/bin/cat", "--", resource], env=q.ENV,
                stdin=subprocess.DEVNULL, stdout=content, stderr=error)
            rr = reader.wait(timeout=15)
        q.need(rr == 0 and (case.dir / "read.bin").read_bytes() == b"Hello MCPFS", "one explicit resource read")
        runtime.send_signal(signal.SIGTERM)
        rc = runtime.wait(timeout=30)
        q.need(rc == 130, "runtime exit")
        q.receipt(case, "cancelled", True, 1)
        fixture.stdin.close()
        fc = fixture.wait(timeout=15)
        q.need(fc == 0 and (case.dir / "fixture.log").read_text().splitlines().count(
            "FIXTURE_JOIN reads=1 calls=0 connections=0 requests=0") == 1, "no metadata fetch/dispatch witness")
        q.record(case.dir / "process-exits.json", {"reader": rr, "runtime": rc, "fixture": fc,
            "metadataCommands": 7, "deniedOrRejectedInvocations": 4, "resourceReads": 1, "toolCalls": 0})
        case.finish()
        success = True
    finally:
        q.record(case.dir / "owned-processes.json", {
            "reader": q.stop_owned(reader), "runtime": q.stop_owned(runtime), "fixture": q.stop_owned(fixture, True)})
        if not success:
            case.hold()


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--execute", action="store_true")
    p.add_argument("--host-window-confirmed", action="store_true")
    p.add_argument("--source-review-confirmed", action="store_true")
    for key in ("runtime", "fixture", "stage", "evidence-dir"):
        p.add_argument("--" + key, type=P, required=True)
    for key in ("runtime-sha256", "fixture-sha256", "helper-sha256", "stage-manifest-sha256"):
        p.add_argument("--" + key, required=True)
    a = p.parse_args()
    q.need(a.execute and a.host_window_confirmed and a.source_review_confirmed, "explicit scope and host approval required")
    q.need(os.getuid() == os.geteuid() != 0 and os.getgid() == os.getegid(), "non-root identity required")
    q.need(subprocess.check_output(["/usr/bin/findmnt", "-n", "-o", "PROPAGATION", "-T", "/tmp"], env=q.ENV).strip() == b"private",
        "private propagation required")
    q.need(stat.S_ISCHR(P("/dev/fuse").lstat().st_mode) and os.access("/dev/fuse", os.R_OK | os.W_OK), "FUSE unavailable")
    q.need(all(re.fullmatch("[0-9a-f]{64}", value) for value in (
        a.runtime_sha256, a.fixture_sha256, a.helper_sha256, a.stage_manifest_sha256)), "invalid artifact hash")
    q.verified(a.runtime, a.runtime_sha256, True)
    q.verified(a.fixture, a.fixture_sha256, True)
    q.verified(P("/usr/bin/fusermount3"), a.helper_sha256, True)
    names = q.stage_inventory(a.stage, a.stage_manifest_sha256)
    env = {**q.ENV, "LD_LIBRARY_PATH": str(a.stage / "lib")}
    a.evidence_dir.mkdir(mode=0o700, parents=False, exist_ok=False)
    q.record(a.evidence_dir / "artifact-arguments.json", {
        "runtime": str(a.runtime), "runtimeSHA256": a.runtime_sha256, "fixture": str(a.fixture),
        "fixtureSHA256": a.fixture_sha256, "stageManifestSHA256": a.stage_manifest_sha256,
        "helperSHA256": a.helper_sha256, "mountNamespace": os.readlink("/proc/self/ns/mnt")})
    before = q.loader(a, names, env)
    q.record(a.evidence_dir / "loader-before.json", before)
    for mode in ("json", "sse"):
        run_case(a, a.evidence_dir, env, mode)
        print("P02_SURFACE_CASE_PASS " + mode, flush=True)
    after = q.loader(a, names, env)
    q.record(a.evidence_dir / "loader-after.json", after)
    q.need(before["dependencies"] == after["dependencies"], "loader drift")
    q.verified(a.runtime, a.runtime_sha256, True)
    q.verified(a.fixture, a.fixture_sha256, True)
    q.verified(P("/usr/bin/fusermount3"), a.helper_sha256, True)
    q.need(q.stage_inventory(a.stage, a.stage_manifest_sha256) == names, "stage drift")
    print("P02_SURFACE_NATIVE_MATRIX_PASS cases=2; EXECUTION_GRANT_NOT_ADMITTED")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ValueError, KeyError, subprocess.SubprocessError, KeyboardInterrupt) as error:
        print("P02_SURFACE_HOLD: " + str(error), file=sys.stderr, flush=True)
        sys.exit(2)

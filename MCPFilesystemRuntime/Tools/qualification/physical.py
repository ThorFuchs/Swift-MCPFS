#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Exact successor build -> private runtime stage -> physical qualification.

No rebuild, dependency resolution, privilege change or automatic host setup.
The operator supplies the independently reviewed helper and manifest hashes.
"""
import argparse
import difflib
import hashlib
import importlib.util
import json
import os
import pathlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile

import build as b

P = pathlib.Path
ENV = {"PATH": "/usr/bin:/bin", "LC_ALL": "C"}
IMAGE = "sha256:8de5836a932c720614d413ea552bbfcb640dd263a11f1dd44ac1110964d5e443"
BASE_IMAGE = "sha256:23d9b28ad97fb1cf1999edc3a0cb265ee915ed42299a9344e7173d5a6d2b05f4"
PRODUCTS = ("swift-mcpfs-native", "mcpfs-runtime-http-fixture")
R = P("Experimental/MCPFilesystemRuntime")


def tree_hash(rows):
    root = {}
    for path, row in rows.items():
        parts = path.split("/")
        b.req(all(part not in ("", ".", "..") for part in parts), "inventory path")
        cursor = root
        for part in parts[:-1]:
            cursor = cursor.setdefault(part, {})
            b.req(isinstance(cursor, dict), "inventory file/directory collision")
        b.req(parts[-1] not in cursor, "duplicate inventory path")
        b.req(set(row) == {"mode", "blob"} and row["mode"] in ("100644", "100755", "120000")
              and re.fullmatch("[0-9a-f]{40}", row["blob"]), "inventory record")
        cursor[parts[-1]] = (row["mode"], row["blob"])

    def digest(node):
        items = []
        for name, value in node.items():
            directory = isinstance(value, dict)
            mode, oid = ("40000", digest(value)) if directory else value
            items.append(((name + ("/" if directory else "")).encode(),
                mode.encode() + b" " + name.encode() + b"\0" + bytes.fromhex(oid)))
        raw = b"".join(record for _, record in sorted(items))
        return hashlib.sha1(b"tree " + str(len(raw)).encode() + b"\0" + raw).hexdigest()
    return digest(root)


def regular(path):
    info = path.lstat()
    b.req(stat.S_ISREG(info.st_mode) and not path.is_symlink() and
          info.st_uid in (0, os.geteuid()) and not info.st_mode & 0o022, "untrusted regular file")
    return path


def private(path):
    info = path.lstat()
    b.req(path.resolve(strict=True) == path and stat.S_ISDIR(info.st_mode) and
          info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700, "private directory required")


def verify_build(path, candidate):
    prior = path.resolve(strict=True)
    evidence = prior / "evidence"
    b.verify_manifest(evidence)
    receipt = b.load(evidence / "q1-receipt.json")
    disposition = b.load(evidence / "disposition.json")
    b.req(receipt["status"] == "Q1_PASS_SCOPED" and receipt["head"] == candidate["head"] and
          receipt["tree"] == candidate["tree"] and receipt["pinCount"] == 27 and
          receipt["physical"] == "NOT_RUN", "build receipt does not admit this source")
    b.req(disposition["head"] == candidate["head"] and disposition["tree"] == candidate["tree"] and
          disposition["status"] == "PASS_SCOPED", "build disposition")
    rows = b.load(evidence / "source-inventory.json")
    b.req(len(rows) == candidate["sourceCount"] and tree_hash(rows) == candidate["tree"], "source inventory tree")
    src = prior / "Swift-MCP-SDK"
    b.verify_source(src, rows, seeded=True)
    for executing, name in ((P(__file__), "physical.py"), (P(b.__file__), "build.py")):
        expected = rows.get(str(R / "Tools/qualification" / name))
        b.req(expected is not None and b.blob(executing.read_bytes()) == expected["blob"],
            "delivery runner differs from candidate source: " + name)
    b.req(b.blob((src / "Package.resolved").read_bytes()) == candidate["rootLockBlob"], "root lock drift")
    b.req(b.load(src / R / "Package.resolved") == b.load(evidence / "after-lock.json"), "consumer lock drift")
    b.req(set(receipt["artifacts"]) == set(PRODUCTS), "binary inventory")
    for name in PRODUCTS:
        item = receipt["artifacts"][name]
        binary = P(item["path"])
        regular(binary)
        b.req(binary.resolve(strict=True) == binary and binary.is_relative_to(prior / "sdk-scratch") and
              binary.name == name and binary.stat().st_size == item["bytes"] and
              b.sha(binary) == item["sha256"] and os.access(binary, os.X_OK), "build artifact drift")
    return prior, src, receipt


def ldd_map(text):
    result = {}
    for raw in text.splitlines():
        line = raw.strip()
        if re.fullmatch(r"linux-vdso\.so\.1\s+\(0x[0-9a-fA-F]+\)", line):
            continue
        match = re.fullmatch(r"(\S+)\s+=>\s+(/\S+)\s+\(0x[0-9a-fA-F]+\)", line)
        if match:
            name, path = match.groups()
        else:
            match = re.fullmatch(r"(/\S+)\s+\(0x[0-9a-fA-F]+\)", line)
            b.req(match is not None, "unresolved or malformed loader entry")
            path = match[1]
            name = "@interpreter:" + P(path).name
        b.req(name not in result, "duplicate loader entry")
        result[name] = path
    b.req(any(key.startswith("@interpreter:") for key in result), "missing interpreter")
    return result


def q3_module(src):
    spec = importlib.util.spec_from_file_location("mcpfs_q3", src / R / "Tools/qualify-negative.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def manifest(directory):
    files = sorted(path for path in directory.rglob("*") if path.is_file() and path.name != "SHA256SUMS")
    (directory / "SHA256SUMS").write_text("".join(f"{b.sha(path)}  {path.relative_to(directory)}\n" for path in files))


def stage(a, candidate):
    prior, src, receipt = verify_build(a.build_run, candidate)
    target = a.stage.resolve(strict=True)
    b.req(not target.is_relative_to(prior) and not prior.is_relative_to(target), "stage/build overlap")
    private(target)
    b.req(not list(target.iterdir()) and not target.is_relative_to(prior) and not prior.is_relative_to(target), "fresh separate stage required")
    b.req(a.image_id == IMAGE and a.base_image_id == BASE_IMAGE, "pinned image required")
    version = b.capture(["swift", "--version"]).decode()
    b.req(version == receipt["host"]["swift"], "staging compiler differs from build")
    original = {}
    paths = {}
    for name in PRODUCTS:
        binary = receipt["artifacts"][name]["path"]
        actual = ldd_map(b.capture(["/usr/bin/ldd", binary], env=ENV).decode())
        previous = ldd_map((prior / "evidence/logs" / ("ldd-" + name + ".stdout")).read_text())
        b.req(actual == previous, "image loader differs from build")
        original[name] = actual
        for identity, path in actual.items():
            if path.startswith("/usr/lib/swift/linux/"):
                b.req(identity not in paths or paths[identity] == path, "library identity conflict")
                paths[identity] = path
    b.req(len(paths) == 15, "expected reviewed 15-library closure")
    lib = target / "lib"
    lib.mkdir(mode=0o700)
    libraries = {}
    for name, raw in sorted(paths.items()):
        b.req(re.fullmatch(r"[A-Za-z0-9_.-]+", name), "library filename")
        source = P(raw).resolve(strict=True)
        regular(source)
        b.req(source.is_relative_to(P("/usr/lib/swift/linux")) and source.stat().st_uid == 0, "untrusted image library")
        destination = lib / name
        shutil.copyfile(source, destination)
        destination.chmod(0o400)
        b.req(b.sha(source) == b.sha(destination), "library copy drift")
        libraries[name] = {"source": str(source), "sha256": b.sha(destination), "bytes": destination.stat().st_size}
    b.write(target / "stage-receipt.json", {"status": "STAGED_EXACT_IMAGE_RUNTIME", "head": candidate["head"],
        "tree": candidate["tree"], "image": IMAGE, "baseImage": BASE_IMAGE, "swift": version,
        "buildManifestSHA256": b.sha(prior / "evidence/SHA256SUMS"), "libraries": libraries})
    b.write(target / "image-loader.json", original)
    manifest(target)
    verify_build(prior, candidate)
    verify_stage(target, prior, receipt, candidate)
    print("P03D_RUNTIME_STAGE_PASS libraries=15; PHYSICAL_NOT_RUN")
    print("STAGE=" + str(target))
    print("STAGE_MANIFEST_SHA256=" + b.sha(target / "SHA256SUMS"))


def verify_stage(target, prior, receipt, candidate):
    private(target)
    q = q3_module(prior / "Swift-MCP-SDK")
    names = q.stage_inventory(target, b.sha(target / "SHA256SUMS"))
    staged = b.load(target / "stage-receipt.json")
    b.req(staged["status"] == "STAGED_EXACT_IMAGE_RUNTIME" and staged["head"] == candidate["head"] and
          staged["tree"] == candidate["tree"] and staged["image"] == IMAGE and staged["baseImage"] == BASE_IMAGE and
          staged["swift"] == receipt["host"]["swift"] and
          staged["buildManifestSHA256"] == b.sha(prior / "evidence/SHA256SUMS") and
          set(staged["libraries"]) == names, "stage binding")
    for name, row in staged["libraries"].items():
        path = target / "lib" / name
        b.req(b.sha(path) == row["sha256"] and path.stat().st_size == row["bytes"], "staged library drift")
    return q, names


def host(parent, receipt):
    b.req(sys.platform == "linux" and os.uname().machine == receipt["host"]["arch"] == "aarch64", "ARM64 build/guest continuity required")
    b.req(os.getuid() == os.geteuid() == receipt["host"]["uid"] != 0 and
          os.getgid() == os.getegid() == receipt["host"]["gid"], "build/guest owner continuity")
    b.req(os.uname().release == receipt["host"]["kernel"], "kernel changed since build")
    b.req(sys.version_info >= (3, 12) and shutil.disk_usage(parent).free >= 1024**3, "Python/storage preflight")
    for process in ("swift-build", "swift-test", "swift-frontend", "Runner.Worker", "Runner.Listener"):
        b.req(subprocess.run(["/usr/bin/pgrep", "-x", process], env=ENV,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 1, "active build/runner or failed probe")
    device = P("/dev/fuse").lstat()
    b.req(stat.S_ISCHR(device.st_mode) and os.access("/dev/fuse", os.R_OK | os.W_OK), "FUSE device unavailable")
    for path in map(P, ("/", "/usr", "/usr/bin", "/usr/bin/fusermount3")):
        info = path.lstat()
        b.req(info.st_uid == 0 and not info.st_mode & 0o022 and
              (stat.S_ISREG(info.st_mode) if path.name == "fusermount3" else stat.S_ISDIR(info.st_mode)), "untrusted helper ancestry")
    helper = P("/usr/bin/fusermount3")
    b.req(os.access(helper, os.X_OK), "helper not executable")
    files = b.capture(["/usr/bin/dpkg-query", "-L", "fuse3"], env=ENV).decode().splitlines()
    declared = [name for name in files if name in ("/bin/fusermount3", "/usr/bin/fusermount3") and P(name).resolve(strict=True) == helper]
    b.req(len(declared) == 1, "helper package file")
    owner = b.capture(["/usr/bin/dpkg-query", "-S", declared[0]], env=ENV).decode().strip()
    b.req(owner in ("fuse3: " + declared[0], "fuse3:arm64: " + declared[0]), "helper package ownership")
    b.req(not b.capture(["/usr/bin/dpkg", "-V", "fuse3"], env=ENV).strip(), "helper package drift")
    propagation = b.capture(["/usr/bin/findmnt", "-n", "-o", "PROPAGATION", "-T", "/tmp"], env=ENV).decode().strip()
    b.req(propagation == "private", "/tmp propagation must be private")
    mounts = P("/proc/self/mountinfo").read_text()
    b.req(not re.search(r" /tmp/mcpfs-(?:native-|fs02b-)[^ ]+| - fuse mcpfs-[^ ]+", mounts), "residual MCPFS mount")
    effective = re.search(r"^CapEff:\s+([0-9a-f]+)$", P("/proc/self/status").read_text(), re.M)
    b.req(effective and int(effective[1], 16) == 0, "effective capabilities present")
    return {"arch": os.uname().machine, "uid": os.geteuid(), "gid": os.getegid(), "kernel": os.uname().release,
        "python": sys.version, "swiftCompilerRequired": False, "freeBytes": shutil.disk_usage(parent).free,
        "mountNamespace": os.readlink("/proc/self/ns/mnt"), "propagation": propagation,
        "helperSHA256": b.sha(helper), "helperMode": oct(stat.S_IMODE(helper.stat().st_mode)),
        "helperVersion": b.capture([helper, "--version"], env=ENV).decode().strip(),
        "helperPackage": b.capture(["/usr/bin/dpkg-query", "-W", "-f=${Package} ${Version} ${Architecture}\n", "fuse3"], env=ENV).decode().strip(),
        "helperPackageOwner": owner, "deviceMajor": os.major(device.st_rdev), "deviceMinor": os.minor(device.st_rdev)}


def admission(a, candidate):
    prior, src, receipt = verify_build(a.build_run, candidate)
    target = a.stage.resolve(strict=True)
    q, names = verify_stage(target, prior, receipt, candidate)
    parent = a.run_parent.resolve(strict=True)
    b.req(parent.is_dir() and parent.stat().st_uid == os.geteuid(), "run parent ownership")
    b.req(not parent.is_relative_to(prior) and not parent.is_relative_to(target), "output parent inside build/stage")
    info = host(parent, receipt)
    loader_args = argparse.Namespace(runtime=P(receipt["artifacts"][PRODUCTS[0]]["path"]),
        fixture=P(receipt["artifacts"][PRODUCTS[1]]["path"]), stage=target)
    loaded = q.loader(loader_args, names, {**ENV, "LD_LIBRARY_PATH": str(target / "lib")})
    return prior, src, receipt, target, parent, info, loaded


def run_physical(a, candidate, run):
    prior, src, receipt, target, parent, info, loaded = admission(a, candidate)
    build_hash = b.sha(prior / "evidence/SHA256SUMS")
    stage_hash = b.sha(target / "SHA256SUMS")
    b.req(a.build_manifest_sha256 == build_hash and a.stage_manifest_sha256 == stage_hash and
          a.helper_sha256 == info["helperSHA256"], "operator-reviewed hashes differ")
    evidence = run / "evidence"
    b.write(evidence / "binding.json", {"buildReceipt": receipt, "buildManifestSHA256": build_hash,
        "stageManifestSHA256": stage_hash, "stageReceipt": b.load(target / "stage-receipt.json")})
    b.write(evidence / "host-before.json", info)
    b.write(evidence / "loader-before.json", loaded)
    command = b.command_factory(run, src, physical=True)
    runtime, fixture = (receipt["artifacts"][name] for name in PRODUCTS)
    common = ["--execute", "--host-window-confirmed", "--runtime", runtime["path"],
        "--runtime-sha256", runtime["sha256"], "--fixture", fixture["path"], "--fixture-sha256", fixture["sha256"]]
    # Preserve the predecessor's four-case witness. Only the two target binary
    # environments gain the reviewed private Swift loader directory.
    original = (src / R / "Tools/qualify-foreground.py").read_text()
    derived = original
    anchor = 'ENV = {"PATH": "/usr/bin:/bin", "LC_ALL": "C"}'
    for old, new in ((anchor, anchor + '\nNATIVE_ENV = {**ENV, "LD_LIBRARY_PATH": ' + repr(str(target / "lib")) + '}'),
        ("env=ENV, stdin=subprocess.PIPE, stdout=fo", "env=NATIVE_ENV, stdin=subprocess.PIPE, stdout=fo"),
        ("env=ENV, stdin=subprocess.DEVNULL, stdout=ro", "env=NATIVE_ENV, stdin=subprocess.DEVNULL, stdout=ro")):
        b.req(derived.count(old) == 1, "foreground bridge context")
        derived = derived.replace(old, new, 1)
    compile(derived, "foreground-bridge.py", "exec")
    (evidence / "foreground-original.py").write_text(original)
    (evidence / "foreground-bridge.py").write_text(derived)
    (evidence / "foreground-bridge.diff").write_text("".join(difflib.unified_diff(original.splitlines(True), derived.splitlines(True))))
    output = command("q2-foreground", ["/usr/bin/python3", "-B", evidence / "foreground-bridge.py", *common,
        "--evidence-dir", evidence / "foreground"], timeout=600, merged=True)
    b.req(output.splitlines().count("FOREGROUND_NATIVE_MATRIX_PASS cases=4") == 1, "Q2 matrix receipt")
    for mode in ("json", "sse"):
        for sig in ("SIGINT", "SIGTERM"):
            b.req(output.splitlines().count(f"FOREGROUND_CASE_PASS {mode} {sig}") == 1, "Q2 case receipt")
    extra = ["--source-review-confirmed", "--helper-sha256", a.helper_sha256,
        "--stage", target, "--stage-manifest-sha256", stage_hash]
    output = command("q3-negative", ["/usr/bin/python3", "-B", src / R / "Tools/qualify-negative.py", *common, *extra,
        "--evidence-dir", evidence / "negative"], timeout=600, merged=True)
    b.req(output.splitlines().count("Q3_NATIVE_NEGATIVE_MATRIX_PASS cases=7; CROSS_UID_AND_PHYSICAL_HELPER_PHASE_NOT_RUN") == 1,
        "Q3 matrix receipt")
    names = ["discovery-SIGTERM"] + [mode + suffix for mode in ("json", "sse") for suffix in
        ("-pty-readonly", "-provider-loss", "-fresh-recovery")]
    for name in names:
        b.req(output.splitlines().count("Q3_CASE_PASS " + name) == 1, "Q3 case receipt")
    output = command("p02-surface", ["/usr/bin/python3", "-B", src / R / "Tools/qualify-surface.py", *common, *extra,
        "--evidence-dir", evidence / "surface"], timeout=300, merged=True)
    b.req(output.splitlines().count("P02_SURFACE_NATIVE_MATRIX_PASS cases=2; EXECUTION_GRANT_NOT_ADMITTED") == 1,
        "P02 matrix receipt")
    for mode in ("json", "sse"):
        b.req(output.splitlines().count("P02_SURFACE_CASE_PASS " + mode) == 1, "P02 case receipt")
    output = command("p03d-fidelity", ["/usr/bin/python3", "-B", src / R / "Tools/qualify-fidelity.py", *common, *extra,
        "--evidence-dir", evidence / "fidelity"], timeout=300, merged=True)
    b.req(output.splitlines().count("P03D_FIDELITY_NATIVE_MATRIX_PASS cases=2; PHYSICAL_CACHE_NOT_RUN") == 1, "P03-D matrix receipt")
    for mode in ("json", "sse"):
        b.req(output.splitlines().count("P03D_FIDELITY_CASE_PASS " + mode) == 1, "P03-D case receipt")
    _, _, _, _, _, after, loader_after = admission(a, candidate)
    b.write(evidence / "host-after.json", after)
    b.write(evidence / "loader-after.json", loader_after)
    b.req({k: v for k, v in info.items() if k != "freeBytes"} == {k: v for k, v in after.items() if k != "freeBytes"}, "host identity drift")
    b.req(loaded["dependencies"] == loader_after["dependencies"] and
          b.sha(prior / "evidence/SHA256SUMS") == build_hash and b.sha(target / "SHA256SUMS") == stage_hash, "artifact/loader drift")
    print("P03D_PHYSICAL_PASS_SCOPED cases=15; PHYSICAL_CACHE_NOT_RUN; SECURITY_REVIEW_REQUIRED; RELEASE_NOT_ADMITTED", flush=True)


def selftest():
    rows = {"a": {"mode": "100644", "blob": b.blob(b"hello\n")},
        "sub/file": {"mode": "100755", "blob": b.blob(b"data")}}
    with tempfile.TemporaryDirectory() as name:
        root = P(name)
        subprocess.run(["git", "init", "-q", root], check=True)
        (root / "a").write_bytes(b"hello\n")
        (root / "sub").mkdir()
        (root / "sub/file").write_bytes(b"data")
        (root / "sub/file").chmod(0o755)
        subprocess.run(["git", "-C", root, "add", "a", "sub/file"], check=True)
        b.req(tree_hash(rows) == b.capture(["git", "-C", root, "write-tree"]).decode().strip(), "tree referee")
    valid = "linux-vdso.so.1 (0x123)\nlibswiftCore.so => /usr/lib/swift/linux/libswiftCore.so (0x123)\n/lib/ld-linux-aarch64.so.1 (0xabc)\n"
    b.req(len(ldd_map(valid)) == 2, "loader referee")
    for invalid in (valid + valid, valid + "libx => not found\n", "", "bad"):
        try:
            ldd_map(invalid)
        except RuntimeError:
            pass
        else:
            raise RuntimeError("invalid loader admitted")
    print("P03D_PHYSICAL_REFEREE_SELFTEST_PASS; NO_FUSE")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=("selftest", "stage", "preflight", "physical"))
    parser.add_argument("--candidate", type=P, default=P(__file__).with_name("candidate.json"))
    for key in ("build-run", "stage", "run-parent"):
        parser.add_argument("--" + key, type=P)
    for key in ("image-id", "base-image-id", "build-manifest-sha256", "stage-manifest-sha256", "helper-sha256"):
        parser.add_argument("--" + key)
    for key in ("host-window-confirmed", "physical-storage-confirmed", "source-review-confirmed"):
        parser.add_argument("--" + key, action="store_true")
    a = parser.parse_args()
    if a.mode == "selftest":
        selftest()
        return 0
    candidate = b.load_candidate(a.candidate)
    b.req(a.build_run is not None and a.stage is not None, "build run and stage required")
    if a.mode == "stage":
        stage(a, candidate)
        return 0
    b.req(a.run_parent is not None, "run parent required")
    if a.mode == "preflight":
        prior, _, _, target, _, info, _ = admission(a, candidate)
        print(json.dumps(info, indent=2))
        print("BUILD_MANIFEST_SHA256=" + b.sha(prior / "evidence/SHA256SUMS"))
        print("STAGE_MANIFEST_SHA256=" + b.sha(target / "SHA256SUMS"))
        print("P03D_PHYSICAL_PREFLIGHT_PASS; PHYSICAL_NOT_RUN")
        return 0
    b.req(a.host_window_confirmed and a.physical_storage_confirmed and a.source_review_confirmed, "explicit host/storage/source review required")
    b.req(all(value and re.fullmatch("[0-9a-f]{64}", value) for value in (
        a.build_manifest_sha256, a.stage_manifest_sha256, a.helper_sha256)), "reviewed manifest/helper hashes required")
    parent = a.run_parent.resolve(strict=True)
    b.req(parent.is_dir() and parent.stat().st_uid == os.geteuid(), "run parent ownership")
    prior = a.build_run.resolve(strict=True)
    target = a.stage.resolve(strict=True)
    b.req(not parent.is_relative_to(prior) and not parent.is_relative_to(target), "output parent inside build/stage")
    run = P(tempfile.mkdtemp(prefix="P03D-PHYSICAL-", dir=parent))
    (run / "evidence").mkdir(mode=0o700)
    print("RUN=" + str(run), flush=True)
    status = "HOLD"
    try:
        run_physical(a, candidate, run)
        status = "PASS_SCOPED"
    except (Exception, KeyboardInterrupt) as error:
        b.write(run / "evidence/failure.json", {"type": type(error).__name__, "reason": str(error)})
        print("HOLD: " + str(error), file=sys.stderr, flush=True)
    finally:
        b.pack(run, "physical", status, candidate)
    return 0 if status == "PASS_SCOPED" else 2


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (Exception, KeyboardInterrupt) as error:
        print("HOLD: " + str(error), file=sys.stderr, flush=True)
        sys.exit(2)

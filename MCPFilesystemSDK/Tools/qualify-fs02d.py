#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Isolated SDK consumer build on an admitted Linux Swift 6.4.2 host.

Default is read-only preflight. Execution can fetch the exact locked graph only
in an explicitly approved diagnostic window. Never alters the original checkout,
shared runner, existing caches, root lock, or RC1 ref. No mounting in this script.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import signal
import subprocess
import sys
import tarfile
sys.dont_write_bytecode = True
import fs02d_contract as c
from fs02d_resources import package_resources, inventory as resource_inventory

# The original RC1 graph anchor remains in c.RC1. The experimental
# qualification source is now an overlay of the owner-side CPW02-R4 tree.
PARENT = '073af7f74f5876c5704d72ac8e3f044e3ac13258'
PARENT_TREE = 'a42e95360ff5a25fef86dbe5cd41a76fabc7bfb8'
D12 = 'be8c76963fe2d563af77eff9e0941b818c5f3a40'
D34_R1 = '777d42ea793b8cb47310454ee08bc286215db728'
HTTP_TRANSPORT_BLOB = 'b70dac7a3f8ad2b902989c912b1d4fbb8881a58c'
HTTP_WRITER_BLOB = '6b0f023f119b6db038779f077d50d397b6c39021'


def baseline_receipt():
    return {'rc1': c.RC1, 'd12': D12, 'd34R1': D34_R1, 'sdkBase': PARENT,
            'sdkBaseTree': PARENT_TREE, 'httpTransportBlob': HTTP_TRANSPORT_BLOB,
            'httpResponseWriterBlob': HTTP_WRITER_BLOB}


def require(ok, label):
    c.require(ok, label)


def write_json(path, value):
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + '\n')


def git(root, *args):
    return subprocess.check_output(['git', '-C', str(root), *args], timeout=30)


def verify_checkout(root, head, tree):
    require(re.fullmatch('[0-9a-f]{40}', head) and re.fullmatch('[0-9a-f]{40}', tree), 'exact SHA arguments')
    for key, value in baseline_receipt().items():
        require(re.fullmatch('[0-9a-f]{40}', value), 'invalid baseline identity: ' + key)
    require(git(root, 'rev-parse', 'HEAD').decode().strip() == head, 'candidate head mismatch')
    require(git(root, 'rev-parse', 'HEAD^{tree}').decode().strip() == tree, 'candidate tree mismatch')
    require(git(root, 'rev-parse', 'HEAD^').decode().strip() == PARENT, 'candidate parent mismatch')
    require(git(root, 'rev-parse', PARENT + '^{tree}').decode().strip() == PARENT_TREE, 'CPW02-R4 tree mismatch')
    require(git(root, 'rev-parse', PARENT + '~4').decode().strip() == c.RC1, 'RC1 ancestry mismatch')
    require(git(root, 'rev-parse', c.RC1 + '^{tree}').decode().strip() == c.RC1_TREE, 'RC1 tree mismatch')
    require(not git(root, 'status', '--porcelain', '--untracked-files=all'), 'source checkout dirty')
    diff = git(root, 'diff', '--no-renames', '--name-status', PARENT, head).decode().splitlines()
    require(diff and all(row.startswith('A\tExperimental/') for row in diff), 'nonexperimental source delta')
    require(c.git_blob((root / 'Sources/MCPHTTP/HTTPTransport.swift').read_bytes()) == HTTP_TRANSPORT_BLOB, 'owner HTTP transport drift')
    require(c.git_blob((root / 'Sources/MCPHTTP/HTTPResponseWriter.swift').read_bytes()) == HTTP_WRITER_BLOB, 'owner HTTP writer drift')
    require(c.git_blob((root / 'Package.swift').read_bytes()) == c.ROOT_MANIFEST, 'root manifest changed')
    lock = c.canonical_lock((root / 'Package.resolved').read_bytes())
    require(c.git_blob((root / 'Tools/Qualification/RemoteLinux/qualification_support.py').read_bytes()) == c.SUPERVISOR_BLOB, 'supervisor changed')
    return lock


def inventory(root):
    rows = {}
    for entry in git(root, 'ls-tree', '-r', '-z', 'HEAD').split(b'\0'):
        if not entry:
            continue
        header, path = entry.split(b'\t', 1)
        mode, kind, sha = header.decode().split()
        name = path.decode('utf-8')
        require(kind == 'blob' and mode in ('100644', '100755', '120000') and name not in rows, 'unsupported source entry')
        rows[name] = [mode, sha]
    return rows


def verify_source(source, rows):
    for name, (mode, sha) in rows.items():
        path = source / name
        if mode == '120000':
            require(path.is_symlink(), 'expected source symlink: ' + name)
            raw = os.fsencode(os.readlink(path))
        else:
            require(path.is_file() and not path.is_symlink(), 'expected source file: ' + name)
            raw = path.read_bytes()
            require(bool(path.stat().st_mode & 0o111) == (mode == '100755'), 'source executable bit: ' + name)
        require(c.git_blob(raw) == sha, 'source blob mismatch: ' + name)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--checkout', type=Path, required=True)
    parser.add_argument('--head', required=True)
    parser.add_argument('--tree', required=True)
    parser.add_argument('--run-dir', type=Path, required=True)
    parser.add_argument('--execute', action='store_true')
    parser.add_argument('--host-window-confirmed', action='store_true')
    parser.add_argument('--physical-storage-confirmed', action='store_true')
    parser.add_argument('--graph-window-confirmed', action='store_true')
    args = parser.parse_args()
    root = args.checkout.resolve(strict=True)
    run = args.run_dir.resolve()
    require(not run.exists() and run.parent.is_dir() and not run.is_relative_to(root), 'fresh run directory outside source required')
    lock = verify_checkout(root, args.head, args.tree)
    version = subprocess.run(['swift', '--version'], capture_output=True, text=True, timeout=30) if shutil.which('swift') else None
    mem = 0
    if Path('/proc/meminfo').is_file():
        mem = int(re.search(r'^MemAvailable:\s+(\d+)', Path('/proc/meminfo').read_text(), re.M).group(1)) * 1024
    checks = {'linux': sys.platform == 'linux', 'non_root': os.geteuid() != 0,
              'arch': platform.machine() == 'aarch64',
              'swift642': version is not None and version.returncode == 0 and 'Swift version 6.4.2 (swift-6.4.2-RELEASE)' in version.stdout,
              'disk16GiB': shutil.disk_usage(run.parent).free >= c.ENTRY, 'ram8GiB': mem >= 8 * c.GIB}
    print(json.dumps(checks, sort_keys=True), flush=True)
    if not all(checks.values()):
        print('FS02D_HOST_HOLD', flush=True); return 2
    if not args.execute:
        print('FS02D_PREFLIGHT_ONLY', flush=True); return 0
    require(args.host_window_confirmed and args.physical_storage_confirmed and args.graph_window_confirmed,
            'explicit host, physical storage and diagnostic graph windows required')
    run.mkdir(mode=0o700)
    source = run / 'Swift-MCP-SDK'; source.mkdir(mode=0o700)
    logs = run / 'logs'; logs.mkdir()
    rows = inventory(root)
    write_json(run / 'source-identity.json', {'head': args.head, 'tree': args.tree, **baseline_receipt(), 'mcpfs': c.MCPFS, 'entries': rows})
    with (run / 'source.tar').open('wb') as stream:
        subprocess.run(['git', '-C', str(root), 'archive', '--format=tar', 'HEAD'], stdout=stream, check=True, timeout=60)
    with tarfile.open(run / 'source.tar') as archive:
        archive.extractall(source, filter='data')
    verify_source(source, rows)
    package = source / 'Experimental/MCPFilesystemSDK'
    manifest = (package / 'Package.swift').read_bytes()
    seed = c.seed(lock, manifest)
    native_lock = package / 'Package.resolved'
    require(not native_lock.exists(), 'unexpected existing consumer lock')
    native_lock.write_bytes(seed)
    (run / 'consumer-seed.json').write_bytes(seed)
    sys.path.insert(0, str(source / 'Tools/Qualification/RemoteLinux'))
    from qualification_support import enable_subreaper, execute_owned, workspace_checkouts
    enable_subreaper()
    cancelled = False
    def cancel(_signum, _frame):
        nonlocal cancelled
        cancelled = True
    signal.signal(signal.SIGINT, cancel); signal.signal(signal.SIGTERM, cancel)
    home = run / 'home'; home.mkdir(mode=0o700)
    env = {'PATH': os.environ['PATH'], 'HOME': str(home), 'LANG': 'C.UTF-8', 'LC_ALL': 'C.UTF-8',
           'GIT_TERMINAL_PROMPT': '0', 'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': '/dev/null', 'NO_COLOR': '1'}
    if version:
        (run / 'toolchain.txt').write_text(version.stdout + version.stderr)
    (run / 'host.txt').write_text(platform.platform() + '\n' + platform.machine() + '\n' + Path('/etc/os-release').read_text())

    def command(name, argv, timeout=1800):
        with (logs / (name + '.stdout')).open('wb') as out, (logs / (name + '.stderr')).open('wb') as err:
            result = execute_owned(argv, env=env, stdout=out, stderr=err, free_bytes=lambda: shutil.disk_usage(run).free,
                                   minimum=c.LIVE, timeout=timeout, cancelled=lambda: cancelled)
        write_json(logs / (name + '.json'), {'argv': argv, **result})
        print(name, result, flush=True)
        require(result['exit'] == 0 and result['reason'] == 'completed' and result['cleanup'] == 'JOINED', name + ' HOLD')
        return (logs / (name + '.stdout')).read_text(), (logs / (name + '.stderr')).read_text()

    # These are host-independent referee controls, separate from SDK tests.
    command('operator-contracts', ['python3', '-B', str(package / 'Tools/test_fs02d_contract.py')], timeout=30)
    command('transport-contracts', ['python3', '-B', str(package / 'Tools/test_fs02d34.py')], timeout=30)
    command('baseline-contracts', ['python3', '-B', str(package / 'Tools/test_fs02d34_baseline.py')], timeout=30)
    command('lifecycle-contracts', ['python3', '-B', str(package / 'Tools/test_fs02d5.py')], timeout=30)
    scratch = run / 'sdk-scratch'
    def flags(pkg, build):
        return ['--package-path', str(pkg), '--scratch-path', str(build), '--disable-dependency-cache',
                '--manifest-cache', 'local', '--disable-automatic-resolution', '--skip-update']
    opts = flags(package, scratch)
    command('resolve', ['swift', 'package', *opts, 'resolve'])
    def audit(label):
        raw = native_lock.read_bytes()
        (run / (label + '-lock.json')).write_bytes(raw)
        c.verify_lock(lock, c.strict_json(raw), manifest)
        graph, _ = command(label + '-graph', ['swift', 'package', *opts, 'show-dependencies', '--format', 'json'])
        state = c.strict_json((scratch / 'workspace-state.json').read_bytes())
        write_json(run / (label + '-workspace.json'), state)
        filtered = c.audit_graph(lock, c.strict_json(graph), state, source)
        checkouts = workspace_checkouts(c.pins(lock), filtered, scratch / 'checkouts')
        records = {}
        for identity, path in sorted(checkouts.items()):
            revision = git(path, 'rev-parse', 'HEAD').decode().strip()
            require(revision == c.pins(lock)[identity]['state']['revision'], 'checkout revision mismatch: ' + identity)
            require(not git(path, 'status', '--porcelain', '--untracked-files=all'), 'dirty dependency: ' + identity)
            records[identity] = {'revision': revision, 'tree': git(path, 'rev-parse', 'HEAD^{tree}').decode().strip()}
        write_json(run / (label + '-checkouts.json'), records)
        return records, checkouts
    before, before_paths = audit('before')
    for config in ('debug', 'release'):
        out, err = command('sdk-' + config, ['swift', 'test', *opts, '--jobs', '2', '-c', config])
        c.verify_tests(out + '\n' + err)
    bundle = run / 'native-bundle'; bundle.mkdir()
    bin_dir = bundle / 'bin'; bin_dir.mkdir()
    def build_product(pkg, build, name, label):
        options = flags(pkg, build)
        command(label, ['swift', 'build', *options, '--jobs', '2', '-c', 'release', '--static-swift-stdlib', '--product', name])
        path, _ = command(label + '-bin-path', ['swift', 'build', *options, '-c', 'release', '--static-swift-stdlib', '--show-bin-path'])
        directory = Path(path.strip()).resolve(strict=True)
        require(directory.is_relative_to(build.resolve()), 'unexpected binary path')
        binary = directory / name
        require(binary.is_file() and not binary.is_symlink(), 'missing binary')
        shutil.copyfile(binary, bin_dir / name); (bin_dir / name).chmod(0o700)
        require((bin_dir / name).read_bytes() == binary.read_bytes(), 'binary copy mismatch')
        if name == 'mcpfs-sdk-probe':
            package_resources(directory, scratch, source, before_paths['swift-json'], bin_dir, run / 'resource-packaging.json')
        else:
            require(not any(p.name.endswith(('.bundle', '.resources')) for p in directory.iterdir()), 'unexpected helper resource bundle')
        out, _ = command(label + '-ldd', ['ldd', str(bin_dir / name)], timeout=30)
        require('not found' not in out, 'missing runtime library')
    build_product(package, scratch, 'mcpfs-sdk-probe', 'sdk-probe')
    linux = source / 'Experimental/MCPFilesystemLinux'
    build_product(linux, run / 'helper-scratch', 'mcpfs-invoke', 'helper')
    after, after_paths = audit('after')
    require(after == before and after_paths == before_paths, 'dependency checkout drift')
    for name, info in c.strict_json((run / 'resource-packaging.json').read_bytes()).items():
        require(resource_inventory(Path(info['origin'])) == info['files']
                and resource_inventory(bin_dir / name) == info['files'], 'resource bundle drift')
    verify_source(source, rows); verify_checkout(root, args.head, args.tree)
    # Do not qualify a relocated runtime while its original build path is
    # visible. The outer launcher uses a separate offline container.
    for name in ('run-fs02b-mount.py', 'sdk_fixture_contract.py'):
        shutil.copyfile(linux / 'Tools' / name, bundle / name)
    for name in ('transport_matrix.py', 'lifecycle_matrix.py'):
        shutil.copyfile(package / 'Tools' / name, bundle / name)
    shutil.copyfile(source / 'Tools/Qualification/RemoteLinux/qualification_support.py', bundle / 'qualification_support.py')
    write_json(bundle / 'source-receipt.json', {'head': args.head, 'tree': args.tree, 'pinCount': len(before),
        'toolchain': version.stdout.strip(), 'arch': platform.machine(), 'graphStatus': 'diagnostic exact pins, not RC1 admission', **baseline_receipt(), 'transportMatrix': ['inprocess', 'stdio', 'http-json', 'http-sse'],
        'd34Reviewed': '9c9c775878f29e0ca75350ece9f6bdd16e05cde1', 'faultMatrix': ['interrupt', 'loss', 'eof']})
    files = sorted(p for p in bundle.rglob('*') if p.is_file())
    (bundle / 'ARTIFACT-SHA256SUMS').write_text(''.join(hashlib.sha256(p.read_bytes()).hexdigest() + '  ' + str(p.relative_to(bundle)) + '\n' for p in files))
    print('FS02D34_BUILD_PASS; isolated transport matrix not run', flush=True)
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ValueError, KeyError, subprocess.SubprocessError) as error:
        print('FS02D_HOLD: ' + str(error), file=sys.stderr, flush=True)
        sys.exit(2)

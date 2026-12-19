#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Run the same fixture over four real transports. No arbitrary server or endpoint."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import time
sys.dont_write_bytecode = True
from sdk_fixture_contract import SDK_JOIN, verify_join
from qualification_support import enable_subreaper, execute_owned

MODES = ('inprocess', 'stdio', 'http-json', 'http-sse')
LIMIT = 2 * 1024 * 1024


def require(ok, label):
    if not ok:
        raise RuntimeError(label)


def sha(path):
    with path.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()


def read_log(path):
    require(path.stat().st_size <= LIMIT, 'diagnostic log limit')
    return path.read_text()


def verify_bundle(bundle):
    manifest = bundle / 'ARTIFACT-SHA256SUMS'
    require(manifest.is_file() and not manifest.is_symlink(), 'manifest missing')
    rows = {}
    for line in read_log(manifest).splitlines():
        require(re.fullmatch(r'[0-9a-f]{64}  [A-Za-z0-9_./-]+', line), 'invalid artifact manifest entry')
        digest, name = line.split('  ', 1)
        p = Path(name)
        require(not p.is_absolute() and p.as_posix() == name and all(x not in ('', '.', '..') for x in name.split('/'))
                and name not in rows and name != manifest.name, 'unsafe or duplicate artifact path')
        rows[name] = digest
    actual = {}
    for p in bundle.rglob('*'):
        s = p.lstat()
        require(not stat.S_ISLNK(s.st_mode) and (stat.S_ISDIR(s.st_mode) or stat.S_ISREG(s.st_mode)), 'unsafe artifact node')
        if stat.S_ISREG(s.st_mode) and p != manifest:
            actual[str(p.relative_to(bundle))] = sha(p)
    require(rows == actual, 'artifact inventory or digest mismatch')
    for name in ('bin/mcpfs-sdk-probe', 'bin/mcpfs-invoke'):
        p = bundle / name
        require(p.stat().st_uid == os.getuid() and os.access(p, os.X_OK)
                and p.stat().st_mode & 0o6022 == 0, 'untrusted executable permissions')
    require({'run-fs02b-mount.py', 'sdk_fixture_contract.py', 'qualification_support.py',
             'transport_matrix.py', 'source-receipt.json'} <= rows.keys(), 'missing matrix tools')
    return rows


def server_join(mode):
    return ('FS02D_EXTERNAL_SERVER_JOIN transport=' + mode +
            ' active=0 queued=0 requests=0 leases=0 inspections=0 subscriptions=0 bufferedBytes=0 eventBytes=0'
            ' reads=3 echo=3 text=1 fail=1 denied=0')


def ready_port(text, mode):
    # During startup the writer may still be completing a line.
    lines = [line.rstrip('\r\n') for line in text.splitlines(keepends=True)
             if line.endswith('\n') and line.startswith('FS02D_EXTERNAL_READY')]
    if not lines:
        return None
    require(len(lines) == 1, 'duplicate readiness')
    m = re.fullmatch('FS02D_EXTERNAL_READY transport=' + re.escape(mode) + r' port=([0-9]{1,5})', lines[0])
    require(m is not None and 1 <= int(m[1]) <= 65535, 'invalid HTTP ready receipt')
    return int(m[1])


def verify_receipts(mode, phase, client_output, server_output=''):
    lines = client_output.splitlines()
    require([x for x in lines if x.startswith('FS02D_SDK_JOIN')] == [SDK_JOIN], 'SDK receipt mismatch')
    if phase == 'mount':
        verify_join(client_output)
        require(lines.count('FS02D_SDK_OPERATIONS_PASS') == 1 and lines.count('FS02D_SDK_MOUNT_PASS') == 1, 'native mount marker')
    else:
        require(lines.count('FS02D_SDK_SELFTEST_PASS') == 1, 'selftest marker')
    clients = [x for x in lines if x.startswith('FS02D_EXTERNAL_CLIENT_JOIN')]
    if mode == 'inprocess':
        require(not clients and not server_output and not any(x.startswith('FS02D_EXTERNAL_SERVER_JOIN') for x in lines), 'unexpected external receipt')
        return
    post = 'notRunning childJoined=true' if mode == 'stdio' else 'alreadyShutdown'
    require(clients == ['FS02D_EXTERNAL_CLIENT_JOIN transport=' + mode + ' postClose=' + post], 'client close receipt')
    server_lines = lines if mode == 'stdio' else server_output.splitlines()
    require([x for x in server_lines if x.startswith('FS02D_EXTERNAL_SERVER_JOIN')] == [server_join(mode)], 'server join receipt')
    if mode == 'stdio':
        require(server_lines.count('FS02D_EXTERNAL_READY transport=stdio') == 1 and not server_output, 'STDIO readiness receipt')
    else:
        require(ready_port(server_output, mode) is not None, 'HTTP readiness receipt')


def residual_mounts():
    return [line for line in Path('/proc/self/mountinfo').read_text().splitlines()
            if line.split()[4].startswith('/tmp/mcpfs-fs02b-')]


def worker(bundle, out, mode, phase):
    rows = verify_bundle(bundle)
    probe, helper = bundle / 'bin/mcpfs-sdk-probe', bundle / 'bin/mcpfs-invoke'
    out = out.resolve(strict=True)
    env = {'PATH': '/usr/bin:/bin', 'HOME': str(out), 'LANG': 'C.UTF-8', 'LC_ALL': 'C.UTF-8'}
    server = None
    port = None
    with (out / 'server.stdout').open('xb') as sout, (out / 'server.stderr').open('xb') as serr:
        try:
            if mode.startswith('http-'):
                server = subprocess.Popen([str(probe), '--fixture-server', mode], stdin=subprocess.PIPE,
                    stdout=sout, stderr=serr, cwd=out, env=env)
                (out / 'server.pid').write_text(str(server.pid) + '\n')
                deadline = time.monotonic() + 15
                while port is None:
                    require(server.poll() is None and time.monotonic() < deadline, 'HTTP child readiness HOLD')
                    port = ready_port(read_log(out / 'server.stderr'), mode)
                    if port is None:
                        time.sleep(.02)
                (out / 'endpoint.json').write_text(json.dumps({'pid': server.pid, 'host': '127.0.0.1',
                    'port': port, 'transport': mode}) + '\n')
            if phase == 'selftest':
                argv = [str(probe)]
                if mode != 'inprocess':
                    argv += ['--external', mode]
                    if port is not None:
                        argv += ['--port', str(port)]
                argv += ['--self-test']
            else:
                argv = [sys.executable, '-B', str(bundle / 'run-fs02b-mount.py'), '--sdk-fixture',
                    '--sdk-transport', mode, '--probe-binary', str(probe), '--probe-sha256', rows['bin/mcpfs-sdk-probe'],
                    '--tool-helper', str(helper), '--tool-helper-sha256', rows['bin/mcpfs-invoke'],
                    '--execute', '--host-window-confirmed']
                if port is not None:
                    argv += ['--sdk-port', str(port)]
            (out / 'client.argv.json').write_text(json.dumps(argv, indent=2) + '\n')
            with (out / 'client.log').open('xb') as log:
                # The outer reviewed subreaper owns all descendants, including
                # on timeout or abnormal termination of this worker.
                result = subprocess.run(argv, cwd=out, env=env, stdin=subprocess.DEVNULL,
                    stdout=log, stderr=subprocess.STDOUT, timeout=100)
            (out / 'client.exit').write_text(str(result.returncode) + '\n')
            require(result.returncode == 0, 'client fixture HOLD')
        finally:
            if server is not None:
                # EOF is the only graceful stop signal. Record real exit; any
                # timeout or forced termination is a failing qualification.
                forced = False
                try:
                    server.stdin.close()
                finally:
                    try:
                        server.wait(timeout=15)
                    except subprocess.TimeoutExpired:
                        forced = True
                        server.kill()
                        server.wait(timeout=5)
                    (out / 'server.exit.json').write_text(json.dumps({'exit': server.returncode, 'forced': forced}) + '\n')
    if server is not None:
        require(server.returncode == 0 and not forced, 'HTTP server did not join gracefully')
    client_output = read_log(out / 'client.log')
    server_output = read_log(out / 'server.stderr') if server is not None else ''
    print(client_output, end='', flush=True)
    if server is not None:
        print(server_output, end='', flush=True)
    verify_receipts(mode, phase, client_output, server_output)
    require(verify_bundle(bundle) == rows, 'artifact drift')
    if phase == 'mount':
        require(not residual_mounts(), 'residual mount')
    print('FS02D_TRANSPORT_PASS transport=' + mode + ' phase=' + phase, flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bundle', required=True, type=Path)
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--phase', choices=('selftest', 'mount'), required=True)
    parser.add_argument('--mode', action='append', choices=MODES)
    parser.add_argument('--host-window-confirmed', action='store_true')
    parser.add_argument('--worker', action='store_true', help=argparse.SUPPRESS)
    args = parser.parse_args()
    require(sys.platform == 'linux' and os.geteuid() != 0, 'non-root Linux required')
    bundle = args.bundle.resolve(strict=True)
    require(bundle == args.bundle.absolute() and bundle.is_dir(), 'exact bundle path required')
    output = args.output.resolve()
    require(not output.is_relative_to(bundle) and not bundle.is_relative_to(output), 'separate output required')
    modes = args.mode or list(MODES)
    require(len(modes) == len(set(modes)), 'duplicate transport selection')
    if args.worker:
        require(len(modes) == 1 and output.is_dir(), 'invalid worker arguments')
        worker(bundle, output, modes[0], args.phase)
        return
    rows = verify_bundle(bundle)
    if args.phase == 'mount':
        require(args.host_window_confirmed, 'explicit native host window required')
        require(not residual_mounts(), 'residual mount before qualification')
        require(not subprocess.check_output(['docker', 'ps', '-q'], text=True, timeout=15).strip(), 'active container')
        for proc in ('Runner.Worker', 'Runner.Listener'):
            require(subprocess.run(['pgrep', '-x', proc], stdout=subprocess.DEVNULL).returncode == 1, 'runner active or probe failed')
    output.mkdir(mode=0o700)
    enable_subreaper()
    cancelled = False
    def cancel(*_):
        nonlocal cancelled
        cancelled = True
    signal.signal(signal.SIGINT, cancel)
    signal.signal(signal.SIGTERM, cancel)
    env = {'PATH': '/usr/bin:/bin', 'HOME': str(output), 'LANG': 'C.UTF-8', 'LC_ALL': 'C.UTF-8'}
    for mode in modes:
        out = output / mode
        out.mkdir(mode=0o700)
        argv = [sys.executable, '-B', str(bundle / 'transport_matrix.py'), '--worker',
                '--bundle', str(bundle), '--output', str(out), '--phase', args.phase, '--mode', mode]
        with (out / 'worker.stdout').open('xb') as stdout, (out / 'worker.stderr').open('xb') as stderr:
            result = execute_owned(argv, env=env, stdout=stdout, stderr=stderr,
                free_bytes=lambda: shutil.disk_usage(output).free, minimum=4 * 1024**3,
                timeout=150, cancelled=lambda: cancelled)
        (out / 'worker.json').write_text(json.dumps({'argv': argv, **result}, indent=2) + '\n')
        if args.phase == 'mount':
            (out / 'post-mountinfo.txt').write_text(Path('/proc/self/mountinfo').read_text())
            require(not residual_mounts(), 'residual mount; preserve evidence')
        print(read_log(out / 'worker.stdout'), end='', flush=True)
        print(read_log(out / 'worker.stderr'), end='', file=sys.stderr, flush=True)
        require(result['exit'] == 0 and result['reason'] == 'completed' and result['cleanup'] == 'JOINED'
                and result['error_type'] is None, 'transport worker HOLD: ' + mode)
    require(verify_bundle(bundle) == rows, 'artifact drift after matrix')
    print('FS02D_TRANSPORT_MATRIX_PASS phase=' + args.phase + ' modes=' + ','.join(modes), flush=True)


if __name__ == '__main__':
    try:
        main()
    except (OSError, RuntimeError, ValueError, KeyError, subprocess.SubprocessError) as error:
        print('FS02D_TRANSPORT_MATRIX_HOLD: ' + str(error), file=sys.stderr, flush=True)
        sys.exit(2)

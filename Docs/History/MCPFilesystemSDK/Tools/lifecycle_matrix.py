#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""D5: exact Linux FUSE socket-channel fault witnesses, not kernel mounts."""
import argparse
import errno
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import time
sys.dont_write_bytecode = True
from transport_matrix import MODES, require, verify_bundle, read_log
from qualification_support import enable_subreaper, execute_owned

FAULTS = ('interrupt', 'loss', 'eof')
APPEND = 0x50004D70
RUN = 0x4D71
NEXT = 0x90004D72
PAYLOAD = b'{"witness":9007199254740993}'


def json_file(path, data):
    with path.open('x') as out:
        json.dump(data, out, indent=2, sort_keys=True)
        out.write('\n')


def request(op, unique, inode, body=b''):
    return struct.pack('<IIQQIIII', 40 + len(body), op, unique, inode, os.getuid(), os.getgid(), os.getpid(), 0) + body


def ioctl(handle, command, input_bytes=b'', output=0):
    return struct.pack('<QIIQII', handle, 0, command, 0, len(input_bytes), output) + input_bytes


def frame(data):
    require(len(data) <= 4092, 'frame bound')
    return struct.pack('<I', len(data)) + data + bytes(4092 - len(data))


def parse_reply(packet, unique, expected, size):
    require(len(packet) >= 16, 'short FUSE reply')
    length, error, actual = struct.unpack_from('<IiQ', packet)
    require(length == len(packet) and actual == unique and error in expected and length == (16 if error else size),
            'FUSE reply correlation/errno/size: ' + repr((length, error, actual, unique)))
    return error, packet[16:]


class Wire:
    def __init__(self, peer, evidence):
        self.peer = peer
        self.peer.settimeout(12)
        self.evidence = evidence
        self.unique = 0
        self.responses = []
        self.closed = False

    def record(self, direction, packet):
        self.evidence.write(json.dumps({'direction': direction, 'hex': packet.hex()}) + '\n')
        self.evidence.flush()

    def send(self, op, inode, body=b''):
        self.unique += 1
        packet = request(op, self.unique, inode, body)
        require(self.peer.send(packet) == len(packet), 'short FUSE request')
        self.record('send', packet)
        return self.unique

    def reply(self, unique, expected=(0,), size=16):
        packet, ancillary, flags, _ = self.peer.recvmsg(8192)
        require(not ancillary and not flags & (socket.MSG_TRUNC | socket.MSG_CTRUNC), 'truncated FUSE reply')
        self.record('receive', packet)
        require(unique not in self.responses, 'duplicate reply')
        error, body = parse_reply(packet, unique, expected, size)
        self.responses.append(unique)
        return error, body

    def exchange(self, op, inode, body=b'', expected=(0,), size=16):
        return self.reply(self.send(op, inode, body), expected, size)

    def setup(self):
        _, payload = self.exchange(26, 0, struct.pack('<IIII', 7, 41, 0, 0), size=80)
        require(struct.unpack_from('<IIII', payload) == (7, 31, 0, 0), 'FUSE negotiation drift')
        ino = 1
        for name in (b'tools\0', b'effect\0'):
            _, payload = self.exchange(1, ino, name, size=144)
            ino = struct.unpack_from('<Q', payload)[0]
            require(ino > 1, 'invalid tool inode')
        _, payload = self.exchange(14, ino, bytes(8), size=32)
        handle = struct.unpack_from('<Q', payload)[0]
        require(handle > 0, 'invalid tool handle')
        _, payload = self.exchange(39, ino, ioctl(handle, APPEND, frame(PAYLOAD)), size=32)
        require(payload == bytes(16), 'APPEND reply')
        return ino, handle

    def close(self):
        if not self.closed:
            self.peer.close()
            self.closed = True

    def finish(self, fault, ino, handle, active):
        if fault == 'eof':
            # Close while the provider is still in-flight, without DESTROY.
            self.close()
            self.evidence.write(json.dumps({'direction': 'peer-close', 'active': active}) + '\n')
            self.evidence.flush()
            return {'active': active, 'errno': None, 'destroyed': False, 'replyIDs': self.responses}
        if fault == 'interrupt':
            self.send(36, 0, struct.pack('<Q', active))
            error, _ = self.reply(active, (-errno.EINTR,))
        else:
            error, _ = self.reply(active, (-errno.EIO, -errno.EINTR))
        # Failure after RUN sealed the handle is terminal. A retry or stale
        # NEXT data must not invoke a second effect or surface a success.
        self.exchange(39, ino, ioctl(handle, RUN), expected=(-errno.EALREADY,))
        _, payload = self.exchange(39, ino, ioctl(handle, NEXT, output=4096), size=4128)
        require(payload == bytes(4112), 'failed invocation retained output')
        self.exchange(18, ino, struct.pack('<Q', handle) + bytes(16))
        self.exchange(38, 0)
        packet = self.peer.recv(8192)
        self.record('receive-eof', packet)
        require(packet == b'', 'extra FUSE reply or descriptor not closed')
        self.close()
        return {'active': active, 'errno': error, 'destroyed': True,
                'retryErrno': -errno.EALREADY, 'nextBytes': 0, 'replyIDs': self.responses}


def server_join(mode, fault):
    return ('FS02D5_SERVER_JOIN mode=' + mode + ' fault=' + fault +
            ' entries=1 cancelled=1 active=0 queued=0 requests=0 leases=0 inspections=0 queuedInspections=0 subscriptions=0 bufferedBytes=0 eventBytes=0')


def ready_port(text, mode):
    lines = [line.rstrip('\r\n') for line in text.splitlines(keepends=True)
             if line.endswith('\n') and line.startswith('FS02D5_READY')]
    if not lines:
        return None
    require(len(lines) == 1, 'duplicate readiness')
    m = re.fullmatch('FS02D5_READY mode=' + re.escape(mode) + r' port=([0-9]{1,5})', lines[0])
    require(m is not None and 1 <= int(m[1]) <= 65535, 'invalid D5 ready endpoint')
    return int(m[1])


def marker(path):
    if not path.exists():
        return None
    require(path.is_file() and not path.is_symlink() and path.stat().st_size <= 4096, 'invalid effect marker')
    text = path.read_text()
    return text if text.endswith('\n') else None


def wait_for(predicate, proc, label, timeout=15):
    deadline = time.monotonic() + timeout
    while True:
        require(proc.poll() is None and time.monotonic() < deadline, label)
        result = predicate()
        if result is not None:
            return result
        time.sleep(.01)


def entry_pid(text, mode, fault):
    match = re.fullmatch('D5_EFFECT_ENTRY mode=' + re.escape(mode) + ' fault=' + re.escape(fault) + r' pid=([1-9][0-9]*)\n', text)
    require(match is not None, 'wrong effect witness')
    return int(match[1])


def provider_identity(pid, probe, client, server, mode):
    # No signal sent by this witness. Inspect the actual provider process before
    # triggering loss, and retain the positive identity evidence.
    proc = Path('/proc') / str(pid)
    require(proc.stat().st_uid == os.getuid() and Path(os.readlink(proc / 'exe')) == probe, 'unexpected provider executable')
    fields = dict(line.split(':', 1) for line in (proc / 'status').read_text().splitlines() if ':' in line)
    parent = int(fields['PPid'])
    if mode == 'inprocess':
        require(pid == client.pid, 'inprocess provider PID mismatch')
    elif mode == 'stdio':
        require(pid != client.pid and parent == client.pid, 'STDIO child ownership mismatch')
    else:
        require(pid == server.pid and parent == os.getpid(), 'HTTP child ownership mismatch')
    return {'pid': pid, 'ppid': parent, 'exe': str(probe), 'uid': os.getuid()}


def verify_receipts(mode, fault, client_log, server_log, entries, terminal, wire, server_exit):
    all_lines = client_log.splitlines() + server_log.splitlines()
    require(entries == ['entry-1'], 'effect replay or missing entry')
    abrupt = fault == 'loss' and mode != 'inprocess'
    require(terminal == ('crash\n' if abrupt else 'cancelled\n'), 'provider terminal mismatch')
    audit = [line for line in all_lines if line.startswith('FS02D5_AUDIT')]
    prefix = 'FS02D5_AUDIT mode=' + mode + ' fault=' + fault + ' discover=1 toolPages=1 calls=1 finished=3 outcome='
    require(len(audit) == 1, 'missing/duplicate audit')
    match = re.fullmatch(re.escape(prefix) + r'(threw|returned) toolFrames=([0-9]+)', audit[0])
    require(match is not None and (fault != 'loss' or match[1] == 'threw') and (not abrupt or match[2] == '0'), 'transport outcome mismatch')
    desc = 'FS02D5_DESCRIPTOR_JOIN mode=' + mode + ' fault=' + fault + ' negotiated=true destroyed=' + str(fault != 'eof').lower() + ' viewClosed=true'
    require([x for x in all_lines if x.startswith('FS02D5_DESCRIPTOR_JOIN')] == [desc], 'descriptor join mismatch')
    post = {'inprocess': 'closed', 'stdio': 'notRunning childExit=' + ('73' if abrupt else '0')}.get(mode, 'alreadyShutdown')
    require([x for x in all_lines if x.startswith('FS02D5_CLIENT_JOIN')] == ['FS02D5_CLIENT_JOIN mode=' + mode + ' postClose=' + post], 'client join mismatch')
    require([x for x in all_lines if x.startswith('FS02D5_SERVER_JOIN')] == ([] if abrupt else [server_join(mode, fault)]), 'server join mismatch')
    require(all_lines.count('FS02D5_CLIENT_PASS mode=' + mode + ' fault=' + fault) == 1, 'client pass marker')
    if mode.startswith('http-'):
        require(ready_port(server_log, mode) is not None and server_exit == {'exit': 73 if abrupt else 0, 'forced': False}, 'HTTP server exit mismatch')
    else:
        require(server_exit is None and not server_log, 'unexpected external supervisor server')
    if mode == 'stdio':
        require(client_log.splitlines().count('FS02D5_READY mode=stdio') == 1, 'STDIO readiness mismatch')
    require(wire['active'] == 6 and wire['destroyed'] == (fault != 'eof'), 'wire termination mismatch')
    if fault == 'eof':
        require(wire == {'active': 6, 'errno': None, 'destroyed': False, 'replyIDs': list(range(1, 6))}, 'EOF receipt mismatch')
    else:
        expected = [-errno.EINTR] if fault == 'interrupt' else [-errno.EIO, -errno.EINTR] if mode == 'inprocess' else [-errno.EIO]
        ids = list(range(1, 7)) + (list(range(8, 12)) if fault == 'interrupt' else list(range(7, 11)))
        require(wire['errno'] in expected and wire['retryErrno'] == -errno.EALREADY and wire['nextBytes'] == 0 and wire['replyIDs'] == ids, 'no replay or wire receipt mismatch')


def worker(bundle, out, mode, fault):
    rows = verify_bundle(bundle)
    probe = bundle / 'bin/mcpfs-sdk-probe'
    env = {'PATH': '/usr/bin:/bin', 'HOME': str(out), 'LANG': 'C.UTF-8', 'LC_ALL': 'C.UTF-8'}
    server = client = None
    server_exit = None
    with (out / 'server.stdout').open('xb') as sout, (out / 'server.stderr').open('xb') as serr, \
         (out / 'client.log').open('xb') as cout, (out / 'wire.jsonl').open('x') as trace:
        peer, child = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        wire = Wire(peer, trace)
        try:
            port = None
            if mode.startswith('http-'):
                argv = [str(probe), '--d5-server', mode, fault, str(out)]
                json_file(out / 'server.argv.json', argv)
                server = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=sout, stderr=serr, cwd=out, env=env)
                port = wait_for(lambda: ready_port(read_log(out / 'server.stderr'), mode), server, 'HTTP ready deadline')
                json_file(out / 'endpoint.json', {'pid': server.pid, 'host': '127.0.0.1', 'port': port, 'mode': mode})
            argv = [str(probe), '--d5-client', mode, fault, str(out), str(child.fileno())]
            if port is not None:
                argv.append(str(port))
            json_file(out / 'client.argv.json', argv)
            client = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=cout, stderr=subprocess.STDOUT,
                                      pass_fds=(child.fileno(),), cwd=out, env=env)
            child.close()
            ino, handle = wire.setup()
            active = wire.send(39, ino, ioctl(handle, RUN))
            witness = wait_for(lambda: marker(out / 'entry-1'), client, 'provider entry deadline')
            pid = entry_pid(witness, mode, fault)
            json_file(out / 'provider.json', provider_identity(pid, probe, client, server, mode))
            require(marker(out / 'terminal') is None, 'provider already terminal before injection')
            readable, _, _ = select.select([peer], [], [], 0)
            require(not readable, 'response before fault injection')
            if fault == 'loss':
                (out / 'lose.tmp').write_text('lose\n')
                os.rename(out / 'lose.tmp', out / 'lose')
            json_file(out / 'injection.json', {'mode': mode, 'fault': fault, 'active': active, 'provider': pid, 'preterminal': True})
            receipt = wire.finish(fault, ino, handle, active)
            json_file(out / 'wire-receipt.json', receipt)
            status = client.wait(timeout=15)
            json_file(out / 'client.exit.json', {'exit': status})
            require(status == 0, 'D5 client HOLD')
            json_file(out / 'before-server-stop.json', {'terminal': marker(out / 'terminal')})
        finally:
            child.close()
            wire.close()
            if server is not None:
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
                    server_exit = {'exit': server.returncode, 'forced': forced}
                    json_file(out / 'server.exit.json', server_exit)
            # Failed client is reaped by the outer subreaper, not masked here.
    client_log, server_log = read_log(out / 'client.log'), read_log(out / 'server.stderr') if server else ''
    print(client_log, end='', flush=True)
    if server:
        print(server_log, end='', flush=True)
    verify_receipts(mode, fault, client_log, server_log, sorted(p.name for p in out.glob('entry-*')),
                    marker(out / 'terminal'), receipt, server_exit)
    require(verify_bundle(bundle) == rows, 'D5 artifact drift')
    print('FS02D5_CASE_PASS mode=' + mode + ' fault=' + fault + ' channel=testSocket', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bundle', required=True, type=Path)
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--worker', nargs=2, metavar=('MODE', 'FAULT'), help=argparse.SUPPRESS)
    args = parser.parse_args()
    require(sys.platform == 'linux' and os.geteuid() != 0 and sys.byteorder == 'little', 'non-root little-endian Linux required')
    bundle = args.bundle.resolve(strict=True)
    out = args.output.resolve()
    require(bundle == args.bundle.absolute() and not out.is_relative_to(bundle) and not bundle.is_relative_to(out), 'separate exact paths required')
    if args.worker:
        mode, fault = args.worker
        require(mode in MODES and fault in FAULTS and out.is_dir(), 'invalid D5 worker')
        worker(bundle, out, mode, fault)
        return
    rows = verify_bundle(bundle)
    require('lifecycle_matrix.py' in rows, 'D5 tool outside manifest')
    out.mkdir(mode=0o700)
    enable_subreaper()
    cancelled = False
    def cancel(*_):
        nonlocal cancelled
        cancelled = True
    signal.signal(signal.SIGINT, cancel)
    signal.signal(signal.SIGTERM, cancel)
    env = {'PATH': '/usr/bin:/bin', 'HOME': str(out), 'LANG': 'C.UTF-8', 'LC_ALL': 'C.UTF-8'}
    for mode in MODES:
        for fault in FAULTS:
            case = out / (mode + '-' + fault)
            case.mkdir(mode=0o700)
            argv = [sys.executable, '-B', str(bundle / 'lifecycle_matrix.py'), '--bundle', str(bundle), '--output', str(case), '--worker', mode, fault]
            with (case / 'worker.stdout').open('xb') as stdout, (case / 'worker.stderr').open('xb') as stderr:
                result = execute_owned(argv, env=env, stdout=stdout, stderr=stderr,
                    free_bytes=lambda: shutil.disk_usage(out).free, minimum=4 * 1024**3, timeout=80, cancelled=lambda: cancelled)
            json_file(case / 'worker.json', {'argv': argv, **result})
            print(read_log(case / 'worker.stdout'), end='', flush=True)
            print(read_log(case / 'worker.stderr'), end='', file=sys.stderr, flush=True)
            require(result['exit'] == 0 and result['reason'] == 'completed' and result['cleanup'] == 'JOINED' and result['error_type'] is None, 'D5 worker HOLD: ' + case.name)
            require(read_log(case / 'worker.stdout').splitlines().count('FS02D5_CASE_PASS mode=' + mode + ' fault=' + fault + ' channel=testSocket') == 1, 'missing worker terminal')
    require(verify_bundle(bundle) == rows, 'D5 artifact drift after matrix')
    print('FS02D5_FAULT_MATRIX_PASS modes=inprocess,stdio,http-json,http-sse cases=12 channel=testSocket', flush=True)


if __name__ == '__main__':
    try:
        main()
    except (OSError, RuntimeError, ValueError, KeyError, subprocess.SubprocessError) as error:
        print('FS02D5_HOLD: ' + str(error), file=sys.stderr, flush=True)
        sys.exit(2)

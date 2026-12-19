#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Synthetic referee controls and local real SOCK_SEQPACKET framing controls."""
import errno
import io
from pathlib import Path
import socket
import struct
import sys
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor

TOOLS = Path(__file__).resolve().parent
sys.path.insert(0, str(TOOLS.parents[1] / 'MCPFilesystemLinux/Tools'))
sys.path.insert(0, str(TOOLS.parents[2] / 'Tools/Qualification/RemoteLinux'))
import lifecycle_matrix as m


def response(unique, err=0, payload=b''):
    return struct.pack('<IiQ', 16 + len(payload), err, unique) + payload


def valid(mode, fault):
    abrupt = fault == 'loss' and mode != 'inprocess'
    client = [f'FS02D5_AUDIT mode={mode} fault={fault} discover=1 toolPages=1 calls=1 finished=3 outcome=threw toolFrames=0',
              f'FS02D5_DESCRIPTOR_JOIN mode={mode} fault={fault} negotiated=true destroyed={str(fault != "eof").lower()} viewClosed=true',
              f'FS02D5_CLIENT_PASS mode={mode} fault={fault}']
    post = {'inprocess': 'closed', 'stdio': 'notRunning childExit=' + ('73' if abrupt else '0')}.get(mode, 'alreadyShutdown')
    client.append(f'FS02D5_CLIENT_JOIN mode={mode} postClose={post}')
    server = []
    exit = None
    if mode.startswith('http-'):
        server.append(f'FS02D5_READY mode={mode} port=43210')
        exit = {'exit': 73 if abrupt else 0, 'forced': False}
    if mode == 'stdio':
        client.append('FS02D5_READY mode=stdio')
    if not abrupt:
        (server if mode.startswith('http-') else client).append(m.server_join(mode, fault))
    wire = {'active': 6, 'errno': None, 'destroyed': False, 'replyIDs': list(range(1, 6))}
    if fault != 'eof':
        wire.update(errno=-errno.EINTR if fault == 'interrupt' else -errno.EIO, destroyed=True,
                    retryErrno=-errno.EALREADY, nextBytes=0,
                    replyIDs=list(range(1, 7)) + (list(range(8, 12)) if fault == 'interrupt' else list(range(7, 11))))
    return ['\n'.join(client) + '\n', '\n'.join(server) + '\n' if server else '', ['entry-1'], 'crash\n' if abrupt else 'cancelled\n', wire, exit]


class Receipts(unittest.TestCase):
    def test_all_twelve(self):
        for mode in m.MODES:
            for fault in m.FAULTS:
                with self.subTest(mode=mode, fault=fault):
                    m.verify_receipts(mode, fault, *valid(mode, fault))

    def reject(self, mode, fault, transform):
        args = valid(mode, fault)
        transform(args)
        with self.assertRaises(RuntimeError):
            m.verify_receipts(mode, fault, *args)

    def test_replay_and_wrong_terminal(self):
        self.reject('stdio', 'loss', lambda a: a[2].append('entry-2'))
        self.reject('http-json', 'loss', lambda a: a.__setitem__(3, 'cancelled\n'))
        self.reject('inprocess', 'eof', lambda a: a.__setitem__(3, 'unexpected\n'))

    def test_audit_and_descriptor(self):
        for source, target in [('calls=1', 'calls=2'), ('finished=3', 'finished=2'), ('outcome=threw', 'outcome=returned'),
                               ('toolFrames=0', 'toolFrames=1'), ('destroyed=true', 'destroyed=false'), ('viewClosed=true', 'viewClosed=false')]:
            self.reject('stdio', 'loss', lambda a: a.__setitem__(0, a[0].replace(source, target)))

    def test_join_and_exit(self):
        self.reject('http-sse', 'interrupt', lambda a: a[5].update(forced=True))
        self.reject('http-json', 'loss', lambda a: a[5].update(exit=0))
        self.reject('stdio', 'loss', lambda a: a.__setitem__(0, a[0].replace('childExit=73', 'childExit=0')))
        self.reject('http-sse', 'eof', lambda a: a.__setitem__(1, a[1].replace('active=0', 'active=1')))

    def test_errno_replay_and_output(self):
        for field, value in [('errno', 0), ('retryErrno', 0), ('nextBytes', 5), ('replyIDs', [1, 2, 3, 4, 5, 6, 7])]:
            self.reject('http-json', 'loss', lambda a: a[4].update({field: value}))
        self.reject('stdio', 'interrupt', lambda a: a[4].update(errno=-errno.EIO))
        self.reject('http-sse', 'eof', lambda a: a[4].update(destroyed=True))

    def test_readiness_and_entry(self):
        self.assertIsNone(m.ready_port('FS02D5_READY mode=http-json port=42', 'http-json'))
        self.assertEqual(m.ready_port('FS02D5_READY mode=http-json port=42\n', 'http-json'), 42)
        for bad in ['FS02D5_READY mode=http-sse port=42\n', 'FS02D5_READY mode=http-json port=0\n',
                    'FS02D5_READY mode=http-json port=42\n' * 2]:
            with self.assertRaises(RuntimeError):
                m.ready_port(bad, 'http-json')
        self.assertEqual(m.entry_pid('D5_EFFECT_ENTRY mode=stdio fault=loss pid=42\n', 'stdio', 'loss'), 42)
        with self.assertRaises(RuntimeError):
            m.entry_pid('D5_EFFECT_ENTRY mode=stdio fault=eof pid=42\n', 'stdio', 'loss')


class Wire(unittest.TestCase):
    def test_exact_frame_and_reply(self):
        self.assertEqual(len(m.frame(m.PAYLOAD)), 4096)
        self.assertEqual(m.frame(m.PAYLOAD)[4:4 + len(m.PAYLOAD)], m.PAYLOAD)
        body = m.ioctl(42, m.APPEND, m.frame(m.PAYLOAD))
        self.assertEqual(struct.unpack_from('<QIIQII', body), (42, 0, 0x50004D70, 0, 4096, 0))
        self.assertEqual(m.parse_reply(response(4, -errno.EIO), 4, (-errno.EIO,), 16), (-errno.EIO, b''))
        for packet in [b'', response(5, -errno.EIO), response(4), response(4, -errno.EIO, b'x')]:
            with self.assertRaises(RuntimeError):
                m.parse_reply(packet, 4, (-errno.EIO,), 16)

    def fixture(self, fault, extra=False):
        left, right = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        right.settimeout(3)
        wire = m.Wire(left, io.StringIO())
        left.settimeout(3)
        def peer():
            with right:
                def take(op):
                    raw = right.recv(8192)
                    length, opcode, unique, inode = struct.unpack_from('<IIQQ', raw)
                    self.assertEqual((length, opcode), (len(raw), op))
                    return unique, inode, raw[40:]
                def send(unique, err=0, payload=b''):
                    right.send(response(unique, err, payload))
                u, _, b = take(26); self.assertEqual(b, struct.pack('<IIII', 7, 41, 0, 0)); send(u, payload=struct.pack('<IIII', 7, 31, 0, 0) + bytes(48))
                for name, inode in [(b'tools\0', 2), (b'effect\0', 3)]:
                    u, _, b = take(1); self.assertEqual(b, name); send(u, payload=struct.pack('<Q', inode) + bytes(120))
                u, _, _ = take(14); send(u, payload=struct.pack('<Q', 5) + bytes(8))
                u, _, b = take(39); self.assertEqual(b, m.ioctl(5, m.APPEND, m.frame(m.PAYLOAD))); send(u, payload=bytes(16))
                active, _, b = take(39); self.assertEqual(b, m.ioctl(5, m.RUN))
                if fault == 'eof':
                    self.assertEqual(right.recv(8192), b''); return
                if fault == 'interrupt':
                    _, _, b = take(36); self.assertEqual(b, struct.pack('<Q', active))
                send(active, -errno.EINTR if fault == 'interrupt' else -errno.EIO)
                u, _, b = take(39); self.assertEqual(b, m.ioctl(5, m.RUN)); send(u, -errno.EALREADY)
                u, _, b = take(39); self.assertEqual(b, m.ioctl(5, m.NEXT, output=4096)); send(u, payload=bytes(4112))
                u, _, _ = take(18); send(u)
                u, _, _ = take(38); send(u)
                if extra:
                    send(u)
        with ThreadPoolExecutor(max_workers=1) as pool:
            task = pool.submit(peer)
            try:
                ino, handle = wire.setup()
                active = wire.send(39, ino, m.ioctl(handle, m.RUN))
                if extra:
                    with self.assertRaisesRegex(RuntimeError, 'extra FUSE reply'):
                        wire.finish(fault, ino, handle, active)
                else:
                    self.assertEqual(wire.finish(fault, ino, handle, active), valid('stdio', fault)[4])
            finally:
                wire.close()
            task.result(timeout=3)

    def test_real_socket_controls(self):
        for fault in m.FAULTS:
            with self.subTest(fault=fault):
                self.fixture(fault)

    def test_extra_reply_rejected(self):
        self.fixture('interrupt', extra=True)


if __name__ == '__main__':
    unittest.main(verbosity=2)

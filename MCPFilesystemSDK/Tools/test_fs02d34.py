#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Negative and positive referee controls; no SDK or FUSE execution."""
import hashlib
from pathlib import Path
import tempfile
import sys
import unittest
sys.dont_write_bytecode = True
TOOLS = Path(__file__).resolve().parent
sys.path.insert(0, str(TOOLS.parents[1] / 'MCPFilesystemLinux/Tools'))
sys.path.insert(0, str(TOOLS.parents[2] / 'Tools/Qualification/RemoteLinux'))
import fs02d_resources as resources
import transport_matrix as matrix


class Receipts(unittest.TestCase):
    def make(self, mode, phase):
        client = matrix.SDK_JOIN + '\n'
        if phase == 'mount':
            client += 'FS02D_SDK_OPERATIONS_PASS\nFS02B_DESCRIPTOR_JOIN negotiated=true destroyed=false reads=3 calls=5\nFS02D_SDK_MOUNT_PASS\n'
        else:
            client += 'FS02D_SDK_SELFTEST_PASS\n'
        server = ''
        if mode == 'stdio':
            client += 'FS02D_EXTERNAL_CLIENT_JOIN transport=stdio postClose=notRunning childJoined=true\n'
            client += 'FS02D_EXTERNAL_READY transport=stdio\n' + matrix.server_join(mode) + '\n'
        elif mode.startswith('http-'):
            client += 'FS02D_EXTERNAL_CLIENT_JOIN transport=' + mode + ' postClose=alreadyShutdown\n'
            server = 'FS02D_EXTERNAL_READY transport=' + mode + ' port=43210\n' + matrix.server_join(mode) + '\n'
        return client, server

    def test_all_eight_positive_receipts(self):
        for mode in matrix.MODES:
            for phase in ('selftest', 'mount'):
                with self.subTest(mode=mode, phase=phase):
                    matrix.verify_receipts(mode, phase, *self.make(mode, phase))

    def test_reject_cross_transport(self):
        client, server = self.make('http-json', 'mount')
        with self.assertRaises(RuntimeError):
            matrix.verify_receipts('http-sse', 'mount', client, server)

    def test_reject_missing_duplicate_or_wrong_counts(self):
        client, server = self.make('stdio', 'mount')
        for change in (client.replace(matrix.SDK_JOIN, ''), client + matrix.SDK_JOIN + '\n',
                       client.replace('denied=0', 'denied=1'), client.replace('childJoined=true', 'childJoined=false'),
                       client.replace('reads=3 calls=5', 'reads=3 calls=6')):
            with self.assertRaises(RuntimeError):
                matrix.verify_receipts('stdio', 'mount', change, server)

    def test_reject_server_not_joined(self):
        client, server = self.make('http-json', 'selftest')
        for change in ('', server.replace('active=0', 'active=1'), server + matrix.server_join('http-json') + '\n'):
            with self.assertRaises(RuntimeError):
                matrix.verify_receipts('http-json', 'selftest', client, change)

    def test_ready_port_exact(self):
        self.assertIsNone(matrix.ready_port('diagnostic\n', 'http-json'))
        self.assertEqual(matrix.ready_port('FS02D_EXTERNAL_READY transport=http-json port=1234\n', 'http-json'), 1234)
        for text in ('FS02D_EXTERNAL_READY transport=http-sse port=1234\n',
                     'FS02D_EXTERNAL_READY transport=http-json port=0\n',
                     'FS02D_EXTERNAL_READY transport=http-json port=65536\n',
                     'FS02D_EXTERNAL_READY transport=http-json port=1234\n' * 2):
            with self.assertRaises(RuntimeError):
                matrix.ready_port(text, 'http-json')


class Packaging(unittest.TestCase):
    def test_payload_exact_inventory(self):
        with tempfile.TemporaryDirectory() as root:
            a, b = Path(root) / 'source', Path(root) / 'emitted'
            a.mkdir(); b.mkdir()
            for p in (a, b):
                (p / 'schema.json').write_bytes(b'fixture')
            expected = {'schema.json': resources.blob(a / 'schema.json')}
            resources.verify_payload(a, b, expected)
            (b / 'schema.json').write_bytes(b'wrong')
            with self.assertRaises(RuntimeError):
                resources.verify_payload(a, b, expected)
            (b / 'schema.json').write_bytes(b'fixture')
            (b / 'extra').write_bytes(b'extra')
            with self.assertRaises(RuntimeError):
                resources.verify_payload(a, b, expected)
            (b / 'extra').unlink()
            (a / 'schema.json').write_bytes(b'wrong')
            (b / 'schema.json').write_bytes(b'wrong')
            with self.assertRaises(RuntimeError):
                resources.verify_payload(a, b, expected)

    def test_symlink_resource_rejected(self):
        with tempfile.TemporaryDirectory() as root:
            p = Path(root)
            (p / 'regular').write_bytes(b'fixture')
            (p / 'alias').symlink_to('regular')
            with self.assertRaises(RuntimeError):
                resources.inventory(p)

    def test_manifest_exact_and_negative_controls(self):
        with tempfile.TemporaryDirectory() as root:
            p = Path(root)
            (p / 'bin').mkdir()
            for name in ('bin/mcpfs-sdk-probe', 'bin/mcpfs-invoke', 'run-fs02b-mount.py',
                         'sdk_fixture_contract.py', 'qualification_support.py', 'transport_matrix.py', 'source-receipt.json'):
                path = p / name
                path.write_bytes(b'fixture')
                path.chmod(0o700)
            manifest = p / 'ARTIFACT-SHA256SUMS'
            rows = ''.join(hashlib.sha256(f.read_bytes()).hexdigest() + '  ' + str(f.relative_to(p)) + '\n'
                           for f in sorted(p.rglob('*')) if f.is_file())
            manifest.write_text(rows)
            self.assertEqual(len(matrix.verify_bundle(p)), 7)
            for change in (rows + rows.splitlines()[0] + '\n', rows + 'a' * 64 + '  ../escape\n',
                           rows.replace('bin/mcpfs-sdk-probe', 'bin/missing')):
                manifest.write_text(change)
                with self.assertRaises(RuntimeError):
                    matrix.verify_bundle(p)
            manifest.write_text(rows)
            (p / 'bin/mcpfs-sdk-probe').write_bytes(b'wrong')
            with self.assertRaises(RuntimeError):
                matrix.verify_bundle(p)


if __name__ == '__main__':
    unittest.main(verbosity=2)

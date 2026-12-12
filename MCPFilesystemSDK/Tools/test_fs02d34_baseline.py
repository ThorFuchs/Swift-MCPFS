#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Synthetic Git authority controls for the CPW02-R4 experimental overlay."""
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import importlib.util

spec = importlib.util.spec_from_file_location('qualify_fs02d', Path(__file__).with_name('qualify-fs02d.py'))
q = importlib.util.module_from_spec(spec)
spec.loader.exec_module(q)


class LiteralAuthority(unittest.TestCase):
    # Do not mock q or c here. These identities are the independently
    # rehashed CPW02-R4 owner blobs, not synthetic Git fixture values.
    def test_owner_blob_literals(self):
        expected = {
            'httpTransportBlob': 'b70dac7a3f8ad2b902989c912b1d4fbb8881a58c',
            'httpResponseWriterBlob': '6b0f023f119b6db038779f077d50d397b6c39021',
        }
        receipt = q.baseline_receipt()
        for name, value in receipt.items():
            with self.subTest(identity=name):
                self.assertRegex(value, r'\A[0-9a-f]{40}\Z')
        for name, value in expected.items():
            with self.subTest(identity=name):
                self.assertEqual(receipt[name], value)

    def test_launcher_receipt_literals(self):
        launcher = Path(__file__).with_name('fs02d34-docker.sh').read_text()
        expected = {
            'sdkBase': q.PARENT, 'sdkBaseTree': q.PARENT_TREE,
            'd34R1': q.D34_R1,
            'httpTransportBlob': 'b70dac7a3f8ad2b902989c912b1d4fbb8881a58c',
            'httpResponseWriterBlob': '6b0f023f119b6db038779f077d50d397b6c39021',
        }
        for name, value in expected.items():
            with self.subTest(identity=name):
                prefix = "assert r['" + name + "'] == "
                self.assertEqual([line for line in launcher.splitlines() if line.startswith(prefix)],
                                 [prefix + repr(value)])


class Baseline(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name).resolve()
        self.git('init', '-q')
        self.git('config', 'user.name', 'Fixture')
        self.git('config', 'user.email', 'fixture@example.invalid')
        self.git('config', 'commit.gpgsign', 'false')
        self.git('config', 'core.hooksPath', '/dev/null')
        self.write('Package.swift', 'manifest\n')
        self.write('Package.resolved', json.dumps({'version': 3, 'originHash': '0' * 64, 'pins': [
            {'identity': 'remote-' + str(i), 'kind': 'remoteSourceControl',
             'location': 'https://github.com/example/remote-' + str(i) + '.git',
             'state': {'version': '1.0.0', 'revision': 'a' * 40}} for i in range(27)]}))
        self.write('Tools/Qualification/RemoteLinux/qualification_support.py', '# fixture\n')
        self.write('Sources/MCPHTTP/HTTPTransport.swift', 'old transport\n')
        self.write('Sources/MCPHTTP/HTTPResponseWriter.swift', 'old writer\n')
        self.commit('RC1')
        rc1 = self.git('rev-parse', 'HEAD')
        rc_tree = self.git('rev-parse', 'HEAD^{tree}')
        self.write('Sources/MCPHTTP/HTTPTransport.swift', 'new transport\n')
        self.commit('R1')
        self.write('Docs/r2.md', 'R2\n')
        self.commit('R2')
        self.write('Sources/MCPHTTP/HTTPResponseWriter.swift', 'new writer\n')
        self.commit('R3')
        self.write('Docs/r4.md', 'R4\n')
        self.commit('R4')
        parent = self.git('rev-parse', 'HEAD')
        parent_tree = self.git('rev-parse', 'HEAD^{tree}')
        cp = patch.multiple(q.c, RC1=rc1, RC1_TREE=rc_tree,
            ROOT_MANIFEST=self.blob('Package.swift'), ROOT_LOCK=self.blob('Package.resolved'),
            SUPERVISOR_BLOB=self.blob('Tools/Qualification/RemoteLinux/qualification_support.py'))
        qp = patch.multiple(q, PARENT=parent, PARENT_TREE=parent_tree,
            HTTP_TRANSPORT_BLOB=self.blob('Sources/MCPHTTP/HTTPTransport.swift'),
            HTTP_WRITER_BLOB=self.blob('Sources/MCPHTTP/HTTPResponseWriter.swift'))
        cp.start(); self.addCleanup(cp.stop)
        qp.start(); self.addCleanup(qp.stop)
        self.write('Experimental/fixture.swift', 'overlay\n')
        self.commit('overlay')

    def git(self, *args):
        return subprocess.check_output(['git', '-C', str(self.root), *args], stderr=subprocess.PIPE,
                                       timeout=15).decode().strip()

    def write(self, name, content):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)

    def blob(self, path):
        return q.c.git_blob((self.root / path).read_bytes())

    def commit(self, label):
        self.git('add', '--all')
        self.git('commit', '-qm', label)

    def verify(self):
        return q.verify_checkout(self.root, self.git('rev-parse', 'HEAD'), self.git('rev-parse', 'HEAD^{tree}'))

    def test_exact_overlay(self):
        self.assertEqual(len(q.c.pins(self.verify())), 27)
        self.assertEqual(q.baseline_receipt()['sdkBase'], q.PARENT)
        self.assertEqual(q.baseline_receipt()['d34R1'], q.D34_R1)

    def test_wrong_parent(self):
        self.git('checkout', '--detach', 'HEAD^')
        with self.assertRaisesRegex(RuntimeError, 'candidate parent mismatch'):
            self.verify()

    def test_wrong_tree_or_ancestry(self):
        for owner, name, label in ((q, 'PARENT_TREE', 'CPW02-R4 tree mismatch'),
                                   (q.c, 'RC1', 'RC1 ancestry mismatch'),
                                   (q.c, 'RC1_TREE', 'RC1 tree mismatch')):
            with self.subTest(name=name), patch.object(owner, name, '0' * 40):
                with self.assertRaisesRegex(RuntimeError, label):
                    self.verify()

    def test_nonexperimental_delta(self):
        self.write('Sources/MCPHTTP/HTTPTransport.swift', 'unexpected mutation\n')
        self.git('add', '--all')
        self.git('commit', '--amend', '-q', '--no-edit')
        with self.assertRaisesRegex(RuntimeError, 'nonexperimental source delta'):
            self.verify()

    def test_dirty_source(self):
        self.write('Experimental/dirty', 'dirty\n')
        with self.assertRaisesRegex(RuntimeError, 'source checkout dirty'):
            self.verify()

    def test_owner_blob_and_graph_drift(self):
        for owner, name, label in ((q, 'HTTP_TRANSPORT_BLOB', 'owner HTTP transport drift'),
                                   (q, 'HTTP_WRITER_BLOB', 'owner HTTP writer drift'),
                                   (q.c, 'ROOT_MANIFEST', 'root manifest changed'),
                                   (q.c, 'ROOT_LOCK', 'root lock blob mismatch'),
                                   (q.c, 'SUPERVISOR_BLOB', 'supervisor changed')):
            with self.subTest(name=name), patch.object(owner, name, '0' * 40):
                with self.assertRaisesRegex(RuntimeError, label):
                    self.verify()


if __name__ == '__main__':
    unittest.main(verbosity=2)

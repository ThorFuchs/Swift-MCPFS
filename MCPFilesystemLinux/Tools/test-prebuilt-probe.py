#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Local identity-admission controls; never mounts or executes fixture binaries."""
import hashlib
import importlib.util
import os
import pathlib
import shutil
import struct
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('mount_runner', pathlib.Path(__file__).with_name('run-fs02b-mount.py'))
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)


class ProbeAdmission(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.probe = pathlib.Path(self.tmp.name) / 'probe'
        shutil.copyfile('/bin/true', self.probe)
        self.probe.chmod(0o700)

    def sha(self):
        return hashlib.sha256(self.probe.read_bytes()).hexdigest()

    def test_native_elf(self):
        self.assertEqual(runner.validate_probe(self.probe, self.sha()), self.probe.resolve())

    def test_digest_mismatch(self):
        with self.assertRaisesRegex(RuntimeError, 'SHA-256 mismatch'):
            runner.validate_probe(self.probe, '0' * 64)

    def test_bad_digest_format(self):
        with self.assertRaisesRegex(RuntimeError, 'invalid probe SHA-256'):
            runner.validate_probe(self.probe, 'bad')

    def test_foreign_machine(self):
        data = bytearray(self.probe.read_bytes())
        machine = 183 if os.uname().machine == 'x86_64' else 62
        struct.pack_into('<H', data, 18, machine)
        self.probe.write_bytes(data)
        with self.assertRaisesRegex(RuntimeError, 'architecture mismatch'):
            runner.validate_probe(self.probe, self.sha())

    def test_not_elf(self):
        self.probe.write_bytes(b'#!/bin/sh\n' + b' ' * 80)
        with self.assertRaisesRegex(RuntimeError, 'ELF64'):
            runner.validate_probe(self.probe, self.sha())

    def test_symlink(self):
        link = self.probe.with_name('link')
        link.symlink_to(self.probe)
        with self.assertRaisesRegex(RuntimeError, 'not a symlink'):
            runner.validate_probe(link, self.sha())

    def test_relative_path(self):
        with self.assertRaisesRegex(RuntimeError, 'absolute'):
            runner.validate_probe('probe', self.sha())

    def test_writable_or_nonexecutable(self):
        for mode in (0o777, 0o600, 0o4700):
            self.probe.chmod(mode)
            with self.assertRaisesRegex(RuntimeError, 'executable'):
                runner.validate_probe(self.probe, self.sha())


if __name__ == '__main__':
    unittest.main(verbosity=2)

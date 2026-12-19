#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
import copy
import hashlib
import json
from pathlib import Path
import sys
import unittest
import fs02d_contract as c
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'MCPFilesystemLinux/Tools'))
import sdk_fixture_contract as w


class Contract(unittest.TestCase):
    def setUp(self):
        self.lock = {'version': 3, 'originHash': '0' * 64, 'pins': [{'identity': 'remote',
            'kind': 'remoteSourceControl', 'location': 'https://github.com/test/remote.git',
            'state': {'version': '1.2.3', 'revision': 'a' * 40}}]}
        self.manifest = b'// test manifest\n'
        self.source = Path('/fixture/Swift-MCP-SDK')
        self.local = c.local_paths(self.source)
        self.graph = {'dependencies': [dict(identity=i, name=p.name, url=str(p), dependencies=[]) for i, p in self.local.items()] +
            [dict(identity='remote', name='Remote', url='https://github.com/test/remote', version='1.2.3', dependencies=[])]}
        self.state = {'version': 7, 'object': {'dependencies': [dict(packageRef=dict(identity=i,
            kind='fileSystem', name=p.name, location=str(p))) for i, p in self.local.items()] +
            [dict(packageRef=dict(identity='remote', kind='remoteSourceControl'))]}}

    def test_seed_exact_and_original_unchanged(self):
        before = copy.deepcopy(self.lock)
        value = c.strict_json(c.seed(self.lock, self.manifest))
        c.verify_lock(self.lock, value, self.manifest)
        self.assertEqual(value['originHash'], hashlib.sha256(self.manifest).hexdigest())
        self.assertEqual(self.lock, before)

    def test_pin_change_rejected(self):
        value = c.strict_json(c.seed(self.lock, self.manifest))
        value['pins'][0]['state']['revision'] = 'b' * 40
        with self.assertRaises(RuntimeError): c.verify_lock(self.lock, value, self.manifest)

    def test_duplicate_and_origin_rejected(self):
        value = c.strict_json(c.seed(self.lock, self.manifest))
        value['pins'].append(value['pins'][0])
        with self.assertRaises(RuntimeError): c.pins(value)
        with self.assertRaises(RuntimeError): c.verify_lock(self.lock, self.lock, self.manifest)
        with self.assertRaises(RuntimeError): c.strict_json('{"a":1,"a":2}')

    def test_wrong_root_blob_rejected(self):
        with self.assertRaises(RuntimeError): c.canonical_lock(json.dumps(self.lock).encode())

    def test_graph_positive(self):
        result = c.audit_graph(self.lock, self.graph, self.state, self.source)
        self.assertEqual(len(result['object']['dependencies']), 1)

    def test_graph_drift_rejected(self):
        for key, value in [('url', 'https://github.com/evil/remote'), ('version', '1.2.4'), ('identity', 'unknown')]:
            graph = copy.deepcopy(self.graph); graph['dependencies'][-1][key] = value
            with self.assertRaises(RuntimeError): c.audit_graph(self.lock, graph, self.state, self.source)
        graph = copy.deepcopy(self.graph); graph['dependencies'].pop()
        with self.assertRaises(RuntimeError): c.audit_graph(self.lock, graph, self.state, self.source)

    def test_local_path_and_workspace_drift_rejected(self):
        graph = copy.deepcopy(self.graph); graph['dependencies'][0]['url'] = '/other/Swift-MCP-SDK'
        with self.assertRaises(RuntimeError): c.audit_graph(self.lock, graph, self.state, self.source)
        state = copy.deepcopy(self.state); state['object']['dependencies'][0]['packageRef']['location'] = '/other'
        with self.assertRaises(RuntimeError): c.audit_graph(self.lock, self.graph, state, self.source)
        state = copy.deepcopy(self.state); state['version'] = 6
        with self.assertRaises(RuntimeError): c.audit_graph(self.lock, self.graph, state, self.source)

    def test_exact_named_test_receipts(self):
        text = '\n'.join('✔ Test ' + name + '() passed after 0.1 seconds.' for name in sorted(c.SDK_TESTS))
        text += '\n✔ Test run with 8 tests in 0 suites passed after 0.2 seconds.'
        c.verify_tests(text)
        for changed in [text.replace('8 tests', '7 tests'), text.replace(next(iter(c.SDK_TESTS)), 'otherTest'), text + '\n✘ failed after', text + '\nTest skipped']:
            with self.assertRaises(RuntimeError): c.verify_tests(changed)

    def test_echo_exact_integer_and_order(self):
        w.equal_object(b'{"padding":"z", "n":9007199254740993}', {'n': 9007199254740993, 'padding': 'z'})
        for raw in [b'{"n":9007199254740992}', b'{"n":9007199254740993.0}', b'{"n":9007199254740993,"n":9007199254740993}']:
            with self.assertRaises(RuntimeError): w.equal_object(raw, {'n': 9007199254740993})

    def test_error_envelope(self):
        w.tool_error(b'{"resultType":"complete","isError":true,"content":[{"type":"text","text":"fixture failure"}],"_meta":{}}')
        with self.assertRaises(RuntimeError): w.tool_error(b'{"isError":true}')

    def test_join_exact(self):
        desc = 'FS02B_DESCRIPTOR_JOIN negotiated=true destroyed=false reads=3 calls=5'
        text = w.SDK_JOIN + '\n' + desc
        w.verify_join(text)
        for altered in [desc, text.replace('calls=5', 'calls=6'), text.replace('closed=true', 'closed=false'), text + '\n' + desc]:
            with self.assertRaises(RuntimeError): w.verify_join(altered)


if __name__ == '__main__':
    unittest.main(verbosity=2)

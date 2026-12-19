# SPDX-License-Identifier: Apache-2.0
"""Pure source, lock, graph and receipt checks for the isolated consumer."""
import hashlib
import json
from pathlib import Path
import re

RC1 = '56485dd5b04d09ac57a7333fbdacea41676a622a'
RC1_TREE = '95bfbc457e9cd1ae351d5682c5fbaf334d18e94e'
ROOT_LOCK = '6493e53772128b4e70ef0c68c55184cd497bde45'
ROOT_MANIFEST = '85c8fb9e79cf7a825bafe2b682ce94eb78a76030'
MCPFS = '68231760ceeeeaaa18b56336821e343b1675683b'
SUPERVISOR_BLOB = '21ae112630b5e62d041b0c65a3f556742c32d3fb'
GIB = 1024 ** 3
ENTRY = 16 * GIB
LIVE = 4 * GIB
SDK_TESTS = frozenset({
    'realSDKResourceAndSkillProjection', 'realSDKExplicitToolExecutionAndExactJSON',
    'realSDKToolErrorIsNotTransportFailure', 'realSDKDiscoveryLimitsAndDefaultDeny',
    'realSDKHierarchicalNestedSkillProjection', 'realSDKMergedHandleInvocationExactInteger',
    'referenceOutputSelectionPreservesJSONKinds', 'sdkCryptoProviderMatchesIndependentDigest',
})


def require(ok, label):
    if not ok:
        raise RuntimeError(label)


def strict_json(raw):
    def pairs(items):
        result = {}
        for k, v in items:
            require(k not in result, 'duplicate JSON key')
            result[k] = v
        return result
    return json.loads(raw, object_pairs_hook=pairs)


def git_blob(raw):
    return hashlib.sha1(b'blob ' + str(len(raw)).encode() + b'\0' + raw).hexdigest()


def pins(lock):
    require(lock['version'] == 3 and set(lock) == {'version', 'originHash', 'pins'}, 'lock format')
    require(re.fullmatch('[0-9a-f]{64}', lock['originHash']), 'lock origin hash')
    rows = lock['pins']
    values = {row['identity']: row for row in rows}
    require(len(rows) == len(values), 'duplicate pin identity')
    for key, row in values.items():
        require(re.fullmatch('[a-z0-9_-]+', key) and set(row) == {'identity', 'kind', 'location', 'state'}, 'pin shape')
        require(row['kind'] == 'remoteSourceControl' and row['location'].startswith('https://github.com/'), 'pin origin')
        state = row['state']
        require(set(state) == {'version', 'revision'} and re.fullmatch('[0-9a-f]{40}', state['revision'])
                and isinstance(state['version'], str) and state['version'], 'pin state')
    return values


def canonical_lock(raw):
    require(git_blob(raw) == ROOT_LOCK, 'root lock blob mismatch')
    lock = strict_json(raw)
    require(len(pins(lock)) == 27, 'canonical pin inventory')
    return lock


def seed(lock, manifest):
    # Same single-root manifest SHA-256 formula reviewed in SEC04-B-R4.
    pins(lock)
    require(isinstance(manifest, bytes) and manifest, 'manifest bytes')
    value = {**lock, 'originHash': hashlib.sha256(manifest).hexdigest()}
    return (json.dumps(value, indent=2, sort_keys=True) + '\n').encode()


def verify_lock(lock, native, manifest):
    require(pins(lock) == pins(native), 'native pin inventory drift')
    require(native['originHash'] == hashlib.sha256(manifest).hexdigest(), 'native consumer origin drift')


def local_paths(source):
    return {path.name.lower(): path for path in (source, source / 'Experimental/MCPFilesystem',
            source / 'Experimental/MCPFilesystemLinux')}


def audit_graph(lock, graph, workspace, source):
    expected = pins(lock)
    local = local_paths(source)
    observed, local_seen = {}, set()
    pending = list(graph['dependencies'])
    seen = 0
    while pending:
        seen += 1
        require(seen <= 100_000, 'graph occurrence budget')
        node = pending.pop()
        identity = node['identity']
        if identity in local:
            require(node['name'] == local[identity].name and node['url'] == str(local[identity]), 'local graph identity')
            local_seen.add(identity)
        else:
            require(identity in expected, 'unknown graph identity: ' + identity)
            row = expected[identity]
            require(node['url'].removesuffix('.git').lower() == row['location'].removesuffix('.git').lower()
                    and node['version'] == row['state']['version'], 'graph source/version mismatch: ' + identity)
            observed[identity] = True
        pending.extend(node['dependencies'])
    require(set(observed) == set(expected) and local_seen == set(local), 'graph inventory mismatch')
    require(workspace['version'] == 7, 'unexpected workspace schema')
    remotes, locals_seen = [], set()
    for row in workspace['object']['dependencies']:
        ref = row['packageRef']
        identity = ref['identity']
        if ref['kind'] == 'remoteSourceControl':
            remotes.append(row)
        else:
            require(ref['kind'] == 'fileSystem' and identity in local and identity not in locals_seen
                    and ref['name'] == local[identity].name and ref['location'] == str(local[identity]), 'local workspace identity')
            locals_seen.add(identity)
    require(locals_seen == set(local), 'local workspace inventory')
    require(len(remotes) == len(expected) and {r['packageRef']['identity'] for r in remotes} == set(expected), 'remote workspace inventory')
    # The reviewed SDK-owned workspace_checkouts performs exact source, revision,
    # checkout path and directory-set checks on this filtered remote inventory.
    return {**workspace, 'object': {**workspace['object'], 'dependencies': remotes}}


def verify_tests(text):
    summaries = re.findall(r'Test run with (\d+) tests in \d+ suites passed', text)
    require(summaries == ['8'], 'expected exactly eight passing SDK test functions')
    for name in SDK_TESTS:
        require(len(re.findall(r'Test ' + re.escape(name) + r'\(\) passed', text)) == 1, 'missing/duplicate test receipt: ' + name)
    require('✘' not in text and 'failed after' not in text and 'skipped' not in text.lower(), 'unexpected test failure/skip')

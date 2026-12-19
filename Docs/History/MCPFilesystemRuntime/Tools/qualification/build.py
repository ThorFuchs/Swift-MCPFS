#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Exact-source P03 operator build; no install, CI dispatch or physical mount.

candidate.json is an external delivery manifest, deliberately not committed with
this runner: a candidate cannot contain its own Git commit/tree identity.
Exports source/manifest and owned-command helpers for the physical wrapper.
"""
import argparse
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tarfile
import tempfile

sys.dont_write_bytecode = True
P = Path
R = P('Experimental/MCPFilesystemRuntime')
H = P('Experimental/MCPFilesystemHost')
B = P('Experimental/MCPFilesystemMountBroker')
L = P('Experimental/MCPFilesystemLinux')
V = P('Experimental/MCPFilesystem')
GIB = 1024 ** 3
LOCAL = ['Swift-MCP-SDK', 'MCPFilesystem', 'MCPFilesystemSDK',
         'MCPFilesystemLinux', 'MCPFilesystemHost', 'MCPFilesystemMountBroker']
LINKS = {
    'Examples/HTTPServer/Sources/ExampleSupport/ExampleCatalog.swift':
        '48ce4ff9304b77adf54204b6643ad8717d55d724',
    'Examples/StdioServer/Sources/ExampleSupport/ExampleCatalog.swift':
        'ea227b1e376976dba25063029a19d2669f967cf1',
}
RUNTIME_NAMES = ['actualSDKHTTPAndDescriptorPath', 'helperRequiredBeforeCredentialOrHandoff',
                 'exchangeFailureLatchesAndNeverReplays', 'ordinaryRequestCancellationDoesNotRetireTransport',
                 'p03MultipartTemplateHTTPAndDescriptorPath', 'p03CatalogSubscriptionHTTP',
                 'p03DValidatedEnvelopeHTTP', 'p03DCacheSubscriptionHTTP', 'p03DDynamicSkillsHTTP',
                 'p03DExactEnvelopePublicAPI', 'p03DLegacyZeroTTLPublicAPI', 'p03DInvalidEnvelopeNeverReturnsOrRetries',
                 'p03DDynamicDirectoryRejectsHostilePages', 'p03DDynamicAuthorityCannotCrossClientOrReturnWrongFrontmatter']
HTTP_MATRIX_NAMES = ('actualSDKHTTPAndDescriptorPath', 'p03MultipartTemplateHTTPAndDescriptorPath',
                     'p03DValidatedEnvelopeHTTP', 'p03DDynamicSkillsHTTP')
SUPPORT = P('Tools/Qualification/RemoteLinux/qualification_support.py')
SUPPORT_BLOB = '21ae112630b5e62d041b0c65a3f556742c32d3fb'
ROOT_LOCK_BLOB = '6493e53772128b4e70ef0c68c55184cd497bde45'
RUNNER = R / 'Tools/qualification/build.py'


def req(ok, why):
    if not ok:
        raise RuntimeError(why)


def sha(path):
    with P(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def blob(data):
    return hashlib.sha1(f'blob {len(data)}\0'.encode() + data).hexdigest()


def unique(rows):
    result = {}
    for key, value in rows:
        req(key not in result, 'duplicate JSON key')
        result[key] = value
    return result


def load(path):
    return json.loads(P(path).read_bytes(), object_pairs_hook=unique)


def write(path, value):
    P(path).write_text(json.dumps(value, indent=2, sort_keys=True) + '\n')


def load_candidate(path):
    candidate = load(path)
    required = {'schemaVersion', 'head', 'tree', 'parent', 'rootLockBlob', 'sourceCount', 'tests'}
    req(isinstance(candidate, dict) and set(candidate) == required and
        type(candidate['schemaVersion']) is int and candidate['schemaVersion'] == 1,
        'candidate manifest shape')
    for name in ('head', 'tree', 'parent', 'rootLockBlob'):
        req(isinstance(candidate[name], str) and re.fullmatch('[0-9a-f]{40}', candidate[name]),
            'candidate identity: ' + name)
    req(candidate['rootLockBlob'] == ROOT_LOCK_BLOB, 'original root dependency lock required')
    req(type(candidate['sourceCount']) is int and 1 <= candidate['sourceCount'] <= 100_000,
        'candidate source count')
    tests = candidate['tests']
    req(isinstance(tests, dict) and set(tests) == {'host', 'broker', 'linux', 'filesystem', 'runtime'},
        'candidate test inventory')
    for name, row in tests.items():
        req(isinstance(row, dict) and set(row) == {'functions', 'cases'} and
            type(row['functions']) is int and type(row['cases']) is int and
            1 <= row['functions'] <= row['cases'] <= 100_000, 'candidate test count: ' + name)
    req(tests['host'] == {'functions': 63, 'cases': 149} and
        tests['broker'] == {'functions': 10, 'cases': 25} and
        tests['runtime'] == {'functions': 14, 'cases': 18} and
        tests['filesystem'] == {'functions': 55, 'cases': 92} and
        tests['linux'] == {'functions': 32, 'cases': 32}, 'fixed suite counts changed')
    return candidate


def capture(argv, *, env=None, timeout=60):
    return subprocess.check_output([str(x) for x in argv], env=env,
                                   stderr=subprocess.STDOUT, timeout=timeout)


def git(root, *args):
    return capture(['git', '-C', root, *args]).decode().strip()


def pins(lock):
    req(isinstance(lock, dict) and set(lock) == {'version', 'originHash', 'pins'} and
        lock['version'] == 3, 'lock shape')
    rows = lock['pins']
    req(isinstance(rows, list), 'lock pin list')
    result = {row['identity']: row for row in rows}
    req(len(rows) == len(result) == 27, 'expected 27 exact pins')
    for identity, row in result.items():
        req(row['kind'] == 'remoteSourceControl' and row['location'].startswith('https://github.com/') and
            re.fullmatch('[0-9a-f]{40}', row['state']['revision']) and row['state']['version'],
            'invalid dependency pin: ' + identity)
    return result


def expected_source(repo, candidate):
    req(git(repo, 'rev-parse', 'HEAD') == candidate['head'] and
        git(repo, 'rev-parse', 'HEAD^{tree}') == candidate['tree'] and
        git(repo, 'rev-list', '--parents', '-n', '1', 'HEAD').split() ==
        [candidate['head'], candidate['parent']], 'wrong source identity')
    req(not git(repo, 'status', '--porcelain', '--untracked-files=all'), 'source checkout dirty')
    req(git(repo, 'rev-parse', 'HEAD:Package.resolved') == candidate['rootLockBlob'],
        'root lock identity')
    rows = {}
    for item in capture(['git', '-C', repo, 'ls-tree', '-r', '-z', candidate['head']]).split(b'\0'):
        if not item:
            continue
        meta, raw_name = item.split(b'\t', 1)
        mode, kind, oid = meta.decode().split()
        name = raw_name.decode()
        req(not P(name).is_absolute() and '..' not in P(name).parts and name not in rows,
            'invalid tracked path')
        req(kind == 'blob' and (mode in ('100644', '100755') or
            (mode == '120000' and LINKS.get(name) == oid)), 'unsupported tracked entry: ' + name)
        rows[name] = {'mode': mode, 'blob': oid}
    req(len(rows) == candidate['sourceCount'] and
        {name: row['blob'] for name, row in rows.items() if row['mode'] == '120000'} == LINKS,
        'unexpected exact source inventory')
    req(rows.get(str(SUPPORT)) == {'mode': '100644', 'blob': SUPPORT_BLOB},
        'owned supervisor identity changed')
    req(rows.get(str(RUNNER), {}).get('blob') == blob(P(__file__).read_bytes()),
        'delivery runner differs from exact candidate source')
    return rows


def verify_source(src, rows, seeded=False):
    src = P(src).resolve(strict=True)
    actual = set()
    for path in src.rglob('*'):
        name = str(path.relative_to(src))
        if path.is_symlink():
            req(name in LINKS and rows.get(name) == {'mode': '120000', 'blob': LINKS[name]} and
                path.resolve(strict=True).is_relative_to(src) and path.resolve().is_file(),
                'unexpected source symlink: ' + name)
            actual.add(name)
        elif path.is_file():
            req(stat.S_ISREG(path.stat().st_mode), 'non-regular source file: ' + name)
            actual.add(name)
        else:
            req(path.is_dir(), 'unsupported source entry: ' + name)
    allowed = set(rows) | ({str(R / 'Package.resolved')} if seeded else set())
    req(actual == allowed, 'source inventory drift: ' + str(sorted(actual ^ allowed)[:12]))
    for name, row in rows.items():
        path = src / name
        if row['mode'] == '120000':
            req(path.is_symlink() and blob(os.fsencode(os.readlink(path))) == row['blob'],
                'source symlink changed: ' + name)
        else:
            req(not path.is_symlink() and blob(path.read_bytes()) == row['blob'] and
                bool(path.stat().st_mode & 0o111) == (row['mode'] == '100755'),
                'source blob/mode changed: ' + name)


def create_source(repo, src, rows, candidate):
    src.mkdir(mode=0o700)
    raw = capture(['git', '-C', repo, 'archive', '--format=tar', candidate['head']], timeout=120)
    with tarfile.open(fileobj=io.BytesIO(raw)) as archive:
        archive.extractall(src, filter='data')
    verify_source(src, rows)


def host(run_parent, physical=False):
    req(sys.platform == 'linux' and os.uname().machine in ('aarch64', 'x86_64'),
        'Linux ARM64/x86_64 required')
    req(os.getuid() == os.geteuid() != 0 and os.getgid() == os.getegid(),
        'non-root real/effective identity required')
    req(sys.version_info >= (3, 12), 'Python >=3.12 required')
    req(shutil.disk_usage(run_parent).free >= (1 if physical else 16) * GIB,
        'insufficient free disk (build 16 GiB, physical 1 GiB)')
    version = capture(['swift', '--version']).decode()
    req(re.search(r'\bSwift version 6\.4\.2\b', version), 'Swift 6.4.2 required')
    if not physical:
        memory = re.search(r'^MemAvailable:\s+(\d+)', P('/proc/meminfo').read_text(), re.M)
        req(memory and int(memory[1]) >= 8 * 1024 ** 2, '8 GiB available memory required')
    for name in ('swift-build', 'swift-test', 'swift-frontend', 'Runner.Worker', 'Runner.Listener'):
        result = subprocess.run(['pgrep', '-x', name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        req(result.returncode == 1, 'other build/runner active or pgrep failed: ' + name)
    return {'swift': version, 'python': sys.version, 'kernel': os.uname().release,
            'arch': os.uname().machine, 'uid': os.geteuid(), 'gid': os.getegid(),
            'cc': capture(['cc', '--version']).decode(),
            'ccPath': str(P(shutil.which('cc')).resolve(strict=True)),
            'ccSHA256': sha(P(shutil.which('cc')).resolve(strict=True)),
            'git': capture(['git', '--version']).decode().strip(),
            'freeBytes': shutil.disk_usage(run_parent).free,
            'osRelease': P('/etc/os-release').read_text()}


def support_module(src):
    path = P(src) / SUPPORT
    req(not path.is_symlink() and blob(path.read_bytes()) == SUPPORT_BLOB,
        'owned supervisor content changed')
    spec = importlib.util.spec_from_file_location('mcpfs_owned_qualification_support', path)
    req(spec and spec.loader, 'owned supervisor cannot be loaded')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def command_factory(run, src, physical=False):
    support = support_module(src)
    support.enable_subreaper()
    cancelled = False

    def stop(*_):
        nonlocal cancelled
        cancelled = True

    signal.signal(signal.SIGINT, stop)
    signal.signal(signal.SIGTERM, stop)
    home = run / 'home'
    home.mkdir(mode=0o700, exist_ok=False)
    env = {'PATH': os.environ['PATH'], 'HOME': str(home), 'LANG': 'C.UTF-8', 'LC_ALL': 'C.UTF-8',
           'GIT_TERMINAL_PROMPT': '0', 'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': '/dev/null',
           'NO_COLOR': '1', 'PYTHONDONTWRITEBYTECODE': '1'}
    logs = run / 'evidence' / 'logs'
    logs.mkdir(exist_ok=True)

    def command(name, argv, timeout=3600, merged=False):
        req(re.fullmatch('[a-z0-9][a-z0-9-]*', name), 'invalid command label')
        argv = list(map(str, argv))
        print('=== ' + name + ' ===', flush=True)
        out_path, err_path = logs / (name + '.stdout'), logs / (name + '.stderr')
        with out_path.open('xb') as out, err_path.open('xb') as err:
            result = support.execute_owned(argv, env=env, stdout=out, stderr=out if merged else err,
                free_bytes=lambda: shutil.disk_usage(run).free, minimum=(1 if physical else 4) * GIB,
                timeout=timeout, cancelled=lambda: cancelled, grace=100 if physical else 10,
                hard=120 if physical else 20)
        write(logs / (name + '.json'), {'argv': argv, 'merged': merged, 'cwd': os.getcwd(), **result})
        print(result, flush=True)
        req(result['exit'] == 0 and result['reason'] == 'completed' and
            result['cleanup'] == 'JOINED', name + ' HOLD')
        return out_path.read_text(errors='replace')

    return command


def flags(package, scratch):
    return ['--package-path', str(package), '--scratch-path', str(scratch),
            '--disable-dependency-cache', '--manifest-cache', 'local',
            '--disable-automatic-resolution', '--skip-update']


def audit_graph(src, run, command, label, expected):
    package, scratch = src / R, run / 'sdk-scratch'
    native = load(package / 'Package.resolved')
    req(pins(native) == expected and native['originHash'] == sha(package / 'Package.swift'),
        'consumer lock drift')
    graph = json.loads(command(label + '-graph', ['swift', 'package', *flags(package, scratch),
                                               'show-dependencies', '--format', 'json']),
                       object_pairs_hook=unique)
    local = {name.lower(): src if name == 'Swift-MCP-SDK' else src / 'Experimental' / name
             for name in LOCAL}
    seen, local_seen, pending, occurrences = set(), set(), list(graph['dependencies']), 0
    while pending:
        node = pending.pop()
        occurrences += 1
        req(occurrences <= 100_000, 'graph budget')
        identity = node['identity']
        if identity in local:
            req(node['url'] == str(local[identity]), 'local graph source mismatch: ' + identity)
            local_seen.add(identity)
        else:
            req(identity in expected, 'unlocked graph identity: ' + identity)
            pin = expected[identity]
            req(node['url'].removesuffix('.git').lower() == pin['location'].removesuffix('.git').lower() and
                node['version'] == pin['state']['version'], 'graph source/version mismatch: ' + identity)
            seen.add(identity)
        pending.extend(node['dependencies'])
    req(seen == set(expected) and local_seen == set(local), 'graph inventory mismatch')
    state = load(scratch / 'workspace-state.json')
    req(state['version'] == 7, 'workspace version')
    remotes, locals_seen = [], set()
    for row in state['object']['dependencies']:
        ref, identity = row['packageRef'], row['packageRef']['identity']
        if ref['kind'] == 'remoteSourceControl':
            remotes.append(row)
        else:
            req(ref['kind'] == 'fileSystem' and identity in local and identity not in locals_seen and
                ref['location'] == str(local[identity]), 'workspace local source mismatch')
            locals_seen.add(identity)
    req(locals_seen == set(local), 'workspace local inventory')
    filtered = {**state, 'object': {**state['object'], 'dependencies': remotes}}
    paths = support_module(src).workspace_checkouts(expected, filtered, scratch / 'checkouts')
    records = {}
    for identity, path in sorted(paths.items()):
        revision = git(path, 'rev-parse', 'HEAD')
        req(revision == expected[identity]['state']['revision'] and
            not git(path, 'status', '--porcelain', '--untracked-files=all'),
            'dirty or wrong checkout: ' + identity)
        records[identity] = {'revision': revision, 'tree': git(path, 'rev-parse', 'HEAD^{tree}')}
    for name, value in [('checkouts', records), ('workspace', state), ('lock', native), ('graph', graph)]:
        write(run / 'evidence' / f'{label}-{name}.json', value)
    return {'checkouts': records, 'workspace': state, 'lock': native, 'graph': graph}


def canonical_graph(node):
    # Only traits on actual graph nodes are unordered. Preserve every other
    # field and the ordered dependency edge structure. No dropped duplicates.
    req(type(node) is dict and type(node.get('identity')) is str and
        type(node.get('dependencies')) is list, 'graph node shape')
    result = dict(node)
    if 'traits' in node:
        traits = node['traits']
        req(type(traits) is list and all(type(t) is str for t in traits) and
            len(traits) == len(set(traits)), 'invalid/duplicate graph traits')
        result['traits'] = sorted(traits)
    result['dependencies'] = [canonical_graph(child) for child in node['dependencies']]
    return result


def same_dependency_state(before, after):
    req(set(before) == set(after) == {'graph','lock','workspace','checkouts'}, 'dependency receipt shape')
    req(all(before[k] == after[k] for k in ('lock','workspace','checkouts')), 'lock, workspace or checkout drift')
    req(canonical_graph(before['graph']) == canonical_graph(after['graph']), 'semantic dependency graph drift')


def test_receipt(output, expected, names=()):
    summaries = re.findall(r'Test run with (\d+) tests? in \d+ suites? passed', output)
    req(summaries == [str(expected['functions'])], 'unexpected Swift Testing summary')
    req(not re.search(r'✘|failed after|\bskipped\b|(?:^|\n)(?:fatal )?error:', output, re.I),
        'failed/skipped/fatal test receipt')
    passed = re.findall(r'\bTest ([A-Za-z_][A-Za-z0-9_]*\([^\n()]*\))(?: with (\d+) test cases?)? passed', output)
    req(len(passed) == expected['functions'] and len({name for name, _ in passed}) == len(passed),
        'missing or duplicate function receipt')
    req(sum(int(count) if count else 1 for _, count in passed) == expected['cases'],
        'unexpected Swift Testing case count')
    for name in names:
        req(sum(1 for signature, _ in passed if signature.startswith(name + '(')) == 1,
            'missing named function receipt: ' + name)
    if names:
        for name in HTTP_MATRIX_NAMES:
            req(any(signature.startswith(name + '(') and count == '2' for signature, count in passed),
                'missing two-case integration summary: ' + name)
            for mode in ('json', 'sse'):
                pattern = r'\bmode\s*(?:→|=|:)\s*\.?' + mode + r'\b[^\n]*?\bto\s+' + re.escape(name) + r'\('
                req(re.search(pattern, output, re.I), 'missing named integration case: ' + name + '/' + mode)
    return {'functions': len(passed), 'cases': expected['cases'],
            'namedFunctions': {name: int(count) if count else 1 for name, count in passed}}


def bin_path(command, label, package, scratch, config, native=False):
    options = flags(package, scratch) if native else ['--package-path', package, '--scratch-path', scratch]
    output = command(label, ['swift', 'build', *options, '-c', config, '--show-bin-path'])
    path = P(output.strip()).resolve(strict=True)
    req(path.is_relative_to(scratch.resolve()), 'binary directory outside scratch')
    return path


def binary_record(path, scratch):
    req(path.is_file() and not path.is_symlink() and path.resolve() == path and
        path.is_relative_to(scratch.resolve()) and os.access(path, os.X_OK), 'missing or untrusted binary')
    return {'path': str(path), 'sha256': sha(path), 'bytes': path.stat().st_size}


def build(args, run, candidate):
    repo = args.checkout.resolve(strict=True)
    req(not run.is_relative_to(repo) and not repo.is_relative_to(run), 'run must be outside original checkout')
    rows = expected_source(repo, candidate)
    src = run / 'Swift-MCP-SDK'
    write(run / 'evidence' / 'source-inventory.json', rows)
    create_source(repo, src, rows, candidate)
    (run / 'evidence' / 'root-lock.json').write_bytes((src / 'Package.resolved').read_bytes())
    req(blob((src / 'Package.resolved').read_bytes()) == candidate['rootLockBlob'], 'root lock mismatch')
    lock, package, scratch = load(src / 'Package.resolved'), src / R, run / 'sdk-scratch'
    expected = pins(lock)
    req(not (package / 'Package.resolved').exists(), 'consumer lock already exists')
    write(package / 'Package.resolved', {**lock, 'originHash': sha(package / 'Package.swift')})
    command = command_factory(run, src)
    suites, cli_artifacts = {}, {}
    for tag, path in [('host', H), ('broker', B), ('linux', L), ('filesystem', V)]:
        for config in ('debug', 'release'):
            output = command(f'{tag}-{config}', ['swift', 'test', '--package-path', src / path,
                '--scratch-path', run / (tag + '-scratch'), '--jobs', '2', '-c', config], merged=True)
            suites[f'{tag}-{config}'] = test_receipt(output, candidate['tests'][tag])
            write(run / 'evidence' / 'test-receipts.json', suites)
            if tag == 'host':
                host_bin = bin_path(command, 'host-bin-path-' + config, src / H,
                                    run / 'host-scratch', config) / 'swift-mcpfs'
                cli_artifacts['portable-' + config] = binary_record(host_bin, run / 'host-scratch')
                write(run / 'evidence' / ('artifact-portable-' + config + '.json'), cli_artifacts['portable-' + config])
                for script, marker in [('check-cli.sh', 'P01A_CLI_PASS: 6 cases; configuration only, runtime NOT_RUN'),
                    ('check-doctor.sh', 'P01B1_DOCTOR_PASS: 6 cases; OS preflight only, runtime NOT_RUN'),
                    ('check-command-surface.sh', 'P02_COMMAND_SURFACE_PASS profile=portable cases=15; no transport/mount')]:
                    argv = ['bash', src / H / 'Tools' / script, host_bin]
                    if script == 'check-command-surface.sh':
                        argv.append('portable')
                    result = command('portable-' + script.removesuffix('.sh') + '-' + config, argv, timeout=120)
                    req(result.splitlines().count(marker) == 1, 'missing portable CLI control receipt')
    controls = run / 'control-bin'
    controls.mkdir(mode=0o700)
    for name, source in [('broker-controls', 'broker-controls.c'), ('helper-signal-witness', 'helper-signal-witness.c')]:
        executable = controls / name
        command('compile-' + name, ['cc', '-std=c11', '-O2', '-Wall', '-Wextra', '-Werror',
            '-I', src / B / 'Sources/CMCPFSMountBroker/include', src / B / 'Sources/CMCPFSMountBroker/Broker.c',
            src / B / 'Tools' / source, '-o', executable], timeout=120)
        if name == 'broker-controls':
            result = command(name, [executable], timeout=120)
            req(result.splitlines().count('BROKER_C_CONTROLS_PASS cases=12') == 1,
                'missing broker C control receipt')
        else:
            result = command('helper-signals', ['python3', '-B', src / B / 'Tools/qualify-helper-signals.py',
                                              executable], timeout=180)
            req(result.splitlines().count('HELPER_SIGNAL_MATRIX_PASS cases=4; synthetic helper, actual PTY/group signals') == 1,
                'missing helper signal matrix receipt')
            for phase in ('mount', 'unmount'):
                for sig in ('SIGINT', 'SIGTERM'):
                    req(result.splitlines().count(f'HELPER_SIGNAL_PASS {phase} {sig}') == 1,
                        'missing helper signal case receipt')
    options = flags(package, scratch)
    command('resolve', ['swift', 'package', *options, 'resolve'])
    before = audit_graph(src, run, command, 'before', expected)
    for config in ('debug', 'release'):
        output = command('runtime-' + config, ['swift', 'test', *options, '--jobs', '2', '-c', config], merged=True)
        suites['runtime-' + config] = test_receipt(output, candidate['tests']['runtime'], RUNTIME_NAMES)
        write(run / 'evidence' / 'test-receipts.json', suites)
        command('build-native-' + config, ['swift', 'build', *options, '--jobs', '2', '-c', config,
                                         '--product', 'swift-mcpfs-native'])
        native_bin = bin_path(command, 'native-bin-path-' + config, package, scratch, config,
                             native=True) / 'swift-mcpfs-native'
        cli_artifacts['native-' + config] = binary_record(native_bin, scratch)
        write(run / 'evidence' / ('artifact-native-' + config + '.json'), cli_artifacts['native-' + config])
        output = command('native-command-surface-' + config,
                         ['bash', src / H / 'Tools/check-command-surface.sh', native_bin, 'native'], timeout=120)
        req(output.splitlines().count('P02_COMMAND_SURFACE_PASS profile=native cases=15; no transport/mount') == 1,
            'missing native CLI control receipt')
        output = command('native-command-rejections-' + config,
                         ['python3', '-B', src / R / 'Tools/check-native-commands.py', native_bin], timeout=180)
        req(output.splitlines().count('P02_NATIVE_COMMAND_CONTROLS_PASS cases=12; NO_FUSE_MOUNT_OR_NETWORK') == 1,
            'missing compiled native rejection control receipt')
    command('build-mcpfs-runtime-http-fixture', ['swift', 'build', *options, '--jobs', '2', '-c', 'release',
                                               '--product', 'mcpfs-runtime-http-fixture'])
    release_dir = bin_path(command, 'bin-path', package, scratch, 'release', native=True)
    artifacts = {}
    for name in ('swift-mcpfs-native', 'mcpfs-runtime-http-fixture'):
        artifacts[name] = binary_record(release_dir / name, scratch)
        write(run / 'evidence' / ('artifact-' + name + '.json'), artifacts[name])
        dependencies = command('ldd-' + name, ['ldd', release_dir / name])
        req('not found' not in dependencies, 'unresolved shared libraries')
    after = audit_graph(src, run, command, 'after', expected)
    same_dependency_state(before, after)
    write(run / 'evidence' / 'graph-comparison.json', {'semanticMatch': True, 'rawGraphMatch': before['graph'] == after['graph'], 'normalization': 'graph-node trait ordering only'})
    verify_source(src, rows, True)
    req(expected_source(repo, candidate) == rows, 'original checkout drift')
    req(artifacts['swift-mcpfs-native'] == cli_artifacts['native-release'], 'release executable changed after qualification')
    for record in [*cli_artifacts.values(), *artifacts.values()]:
        req(sha(P(record['path'])) == record['sha256'], 'CLI binary drift')
    write(run / 'evidence' / 'cli-artifacts.json', cli_artifacts)
    write(run / 'evidence' / 'q1-receipt.json', {
        'status': 'Q1_PASS_SCOPED', 'head': candidate['head'], 'tree': candidate['tree'],
        'pinCount': 27, 'artifacts': artifacts, 'host': load(run / 'evidence' / 'host.json'),
        'tests': suites, 'physical': 'NOT_RUN',
    })
    print('P03D_Q1_PASS_SCOPED; PHYSICAL_NOT_RUN', flush=True)


def verify_manifest(evidence):
    evidence = P(evidence).resolve(strict=True)
    paths = set()
    for line in (evidence / 'SHA256SUMS').read_text().splitlines():
        digest, name = line.split('  ', 1)
        path = evidence / name
        req(re.fullmatch('[0-9a-f]{64}', digest) and not P(name).is_absolute() and
            '..' not in P(name).parts and name not in paths and path.is_file() and not path.is_symlink() and
            path.resolve().is_relative_to(evidence) and sha(path) == digest, 'evidence manifest mismatch')
        paths.add(name)
    actual = {str(path.relative_to(evidence)) for path in evidence.rglob('*')
              if path.is_file() and path != evidence / 'SHA256SUMS'}
    req(paths == actual, 'evidence inventory mismatch')


def pack(run, phase, status, candidate, archive_prefix='MCPFS-P03D'):
    evidence = run / 'evidence'
    write(evidence / 'disposition.json', {'phase': phase, 'status': status,
          'head': candidate['head'], 'tree': candidate['tree']})
    files = sorted(path for path in evidence.rglob('*') if path.is_file() and path != evidence / 'SHA256SUMS')
    req(all(not path.is_symlink() and path.resolve().is_relative_to(evidence.resolve()) for path in files),
        'unexpected evidence symlink')
    (evidence / 'SHA256SUMS').write_text(''.join(f'{sha(path)}  {path.relative_to(evidence)}\n' for path in files))
    verify_manifest(evidence)
    archive = run / f'{archive_prefix}-{phase.upper()}-Return.tar.gz'
    with tarfile.open(archive, 'x:gz') as stream:
        stream.add(evidence, arcname='evidence')
    (run / (archive.name + '.sha256')).write_text(f'{sha(archive)}  {archive.name}\n')
    print('RETURN=' + str(archive), flush=True)
    print('SHA256=' + sha(archive), flush=True)
    return archive


def selftest():
    req(blob(b'hello\n') == 'ce013625030ba8dba906f756967f9e9ca394464a', 'blob control')
    sample = 'Test alpha() passed\nTest beta(mode:) with 2 test cases passed\nTest run with 2 tests in 0 suites passed'
    test_receipt(sample, {'functions': 2, 'cases': 3})

    def rejects(action):
        try:
            action()
        except (RuntimeError, ValueError, KeyError, TypeError):
            return
        raise AssertionError('adversarial input accepted')

    for invalid in [sample.replace('2 tests in', '3 tests in'), sample.replace('2 test cases', '3 test cases'),
                    sample.replace('Test alpha() passed\n', ''), sample + '\nskipped',
                    sample + '\nTest alpha() passed', sample + '\nfatal error: failure', '']:
        rejects(lambda value=invalid: test_receipt(value, {'functions': 2, 'cases': 3}))
    # A previous real parallel log interleaved two completion prefixes. Keep
    # the final complete signature, not the spurious preceding text.
    interleaved = sample.replace('Test alpha() passed', 'Test partial note Test alpha() passed')
    req(test_receipt(interleaved, {'functions': 2, 'cases': 3})['namedFunctions'] ==
        {'alpha()': 1, 'beta(mode:)': 2}, 'parallel log signature')
    runtime = '\n'.join('Test ' + name + ('(mode:) with 2 test cases passed' if name in HTTP_MATRIX_NAMES
                                         else '() passed') for name in RUNTIME_NAMES)
    runtime += ''.join('\nTest case passing 1 argument mode → .' + mode + ' to ' + name + '(mode:) started.'
                       for name in HTTP_MATRIX_NAMES for mode in ('json', 'sse'))
    runtime += '\nTest run with 14 tests in 1 suite passed'
    test_receipt(runtime, {'functions': 14, 'cases': 18}, RUNTIME_NAMES)
    rejects(lambda: test_receipt(runtime.replace('mode → .sse to p03MultipartTemplateHTTPAndDescriptorPath',
        'mode → .wrong to p03MultipartTemplateHTTPAndDescriptorPath'), {'functions': 14, 'cases': 18}, RUNTIME_NAMES))
    with tempfile.TemporaryDirectory(prefix='mcpfs-build-selftest-') as name:
        root = P(name)
        source = root / 'source'
        source.mkdir()
        path = source / 'a'
        path.write_bytes(b'hello\n')
        rows = {'a': {'mode': '100644', 'blob': blob(path.read_bytes())}}
        verify_source(source, rows)
        path.write_bytes(b'changed')
        rejects(lambda: verify_source(source, rows))
        path.write_bytes(b'hello\n')
        path.chmod(0o755)
        rejects(lambda: verify_source(source, rows))
        path.chmod(0o644)
        (source / 'extra').write_text('untracked')
        rejects(lambda: verify_source(source, rows))
        evidence = root / 'evidence'
        evidence.mkdir()
        payload = evidence / 'a'
        payload.write_bytes(b'receipt')
        (evidence / 'SHA256SUMS').write_text(f'{sha(payload)}  a\n')
        verify_manifest(evidence)
        payload.write_text('mutated')
        rejects(lambda: verify_manifest(evidence))
        candidate = {'schemaVersion': 1, 'head': '1' * 40, 'tree': '2' * 40, 'parent': '3' * 40,
            'rootLockBlob': ROOT_LOCK_BLOB, 'sourceCount': 999, 'tests': {
                'host': {'functions': 63, 'cases': 149}, 'broker': {'functions': 10, 'cases': 25},
                'linux': {'functions': 32, 'cases': 32}, 'filesystem': {'functions': 55, 'cases': 92},
                'runtime': {'functions': 14, 'cases': 18}}}
        manifest = root / 'candidate.json'
        write(manifest, candidate)
        load_candidate(manifest)
        candidate['tests']['host']['cases'] = 132
        write(manifest, candidate)
        rejects(lambda: load_candidate(manifest))
        del candidate['tests']['runtime']
        write(manifest, candidate)
        rejects(lambda: load_candidate(manifest))
    node = {'identity':'root','dependencies':[{'identity':'hummingbird','version':'2.29.0','traits':['B','A'],'dependencies':[]}]}
    rev = {'identity':'root','dependencies':[{'identity':'hummingbird','version':'2.29.0','traits':['A','B'],'dependencies':[]}]}
    req(canonical_graph(node)==canonical_graph(rev), 'trait order control')
    for bad in (['A','A'], ['A','C'], 'AB'):
        other = {'identity':'root','dependencies':[{'identity':'hummingbird','version':'2.29.0','traits':bad,'dependencies':[]}]}
        rejects(lambda: req(canonical_graph(node)==canonical_graph(other), 'trait membership'))
    reordered = {'identity':'root','dependencies':[{'identity':'other','dependencies':[]}, *node['dependencies']]}
    rejects(lambda: req(canonical_graph(node)==canonical_graph(reordered), 'edge identity'))
    print('P03D_BUILD_SELFTEST_PASS (synthetic only)')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=['selftest', 'preflight', 'build'])
    parser.add_argument('--candidate', type=P, default=P(__file__).with_name('candidate.json'))
    parser.add_argument('--checkout', type=P)
    parser.add_argument('--run-parent', type=P)
    parser.add_argument('--host-window-confirmed', action='store_true')
    parser.add_argument('--physical-storage-confirmed', action='store_true')
    parser.add_argument('--graph-window-confirmed', action='store_true')
    args = parser.parse_args()
    if args.mode == 'selftest':
        selftest()
        return 0
    candidate = load_candidate(args.candidate)
    req(args.checkout is not None and args.run_parent is not None, '--checkout and --run-parent required')
    parent = args.run_parent.resolve(strict=True)
    req(parent.is_dir() and parent.stat().st_uid == os.geteuid(), 'run parent must be user owned')
    if args.mode == 'preflight':
        expected_source(args.checkout, candidate)
        print(json.dumps(host(parent), indent=2))
        print('P03D_Q1_PREFLIGHT_ONLY; NO_BUILD; PHYSICAL_NOT_RUN')
        return 0
    req(args.host_window_confirmed and args.physical_storage_confirmed and args.graph_window_confirmed,
        'explicit host, storage and graph window confirmation required')
    run = P(tempfile.mkdtemp(prefix='P03D-Q1-', dir=parent))
    (run / 'evidence').mkdir(mode=0o700)
    print('RUN=' + str(run), flush=True)
    status = 'HOLD'
    try:
        write(run / 'evidence' / 'candidate.json', candidate)
        write(run / 'evidence' / 'operator-request.json', {
            'argv': sys.argv, 'checkout': str(args.checkout.resolve()), 'runParent': str(parent),
            'hostWindowConfirmed': args.host_window_confirmed,
            'physicalStorageConfirmed': args.physical_storage_confirmed,
            'graphWindowConfirmed': args.graph_window_confirmed,
        })
        write(run / 'evidence' / 'host.json', host(parent))
        build(args, run, candidate)
        status = 'PASS_SCOPED'
    except (Exception, KeyboardInterrupt) as error:
        print('HOLD: ' + str(error), file=sys.stderr, flush=True)
        write(run / 'evidence' / 'failure.json', {'type': type(error).__name__, 'reason': str(error)})
    finally:
        pack(run, 'q1', status, candidate)
    return 0 if status == 'PASS_SCOPED' else 2


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (Exception, KeyboardInterrupt) as error:
        print('HOLD: ' + str(error), file=sys.stderr)
        sys.exit(2)

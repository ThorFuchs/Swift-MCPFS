#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Recover the exact R2 qualification checkout from a clone of the handoff branch.

Only local Git objects are used. Writes are confined to a fresh output directory.
--packet additionally verifies and replays the operator-held W1 R2 archive.
No Swift, Docker, credentials, FUSE, fetch from a network, or publication.
"""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import zipfile

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[4]
REVIEW = HERE / 'packet'
sys.dont_write_bytecode = True
sys.path.insert(0, str(REVIEW))
import prepare

ZIP_SHA256 = '0a3af85c142fff136a06d8976e35ec629453cf4722a47b1575f38f20b244cd4c'
KIT_NAME = 'MCPFS-RC-W1-R2'
REMOTE = ('f31a8a63a6aeee32952a6e138078a89205633ead', 'abe160cc3db63cffff6df0f01e1a9d745810249b')
require = prepare.require


def git(root, *args, data=None):
    cmd = ['git', '--no-replace-objects', '-c', 'core.hooksPath=/dev/null',
           '-c', 'core.fsmonitor=false', '-c', 'protocol.allow=never',
           '-c', 'protocol.file.allow=always', '-C', str(root), *map(str, args)]
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
    env.update(GIT_OPTIONAL_LOCKS='0', GIT_TERMINAL_PROMPT='0', GIT_CONFIG_NOSYSTEM='1',
               GIT_CONFIG_GLOBAL='/dev/null', GIT_NO_LAZY_FETCH='1')
    return subprocess.check_output(cmd, input=data, timeout=180, env=env).decode().strip()


def checkpoints():
    rows = json.loads((HERE / 'checkpoints.json').read_bytes())
    require(len(rows) == 2, 'expected R1 and R2')
    require(Path(git(REPO, 'rev-parse', '--show-toplevel')).resolve() == REPO, 'wrong repository root')
    for i, row in enumerate(rows):
        original = (prepare.PARENT, prepare.HEAD)[i]
        tree = (prepare.PARENT_TREE, prepare.TREE)[i]
        parent = (prepare.BASE, REMOTE[0])[i]
        require((row['remote'], row['original'], row['tree']) == (REMOTE[i], original, tree),
                'unexpected checkpoint')
        require(prepare.oid('commit', row['commitObject'].encode()) == original, 'commit metadata drift')
        require(git(REPO, 'show', '-s', '--format=%T %P', REMOTE[i]) == tree + ' ' + parent,
                'wrong remote tree or missing history. Fetch the pinned R2 commit with depth >= 3')
    require(git(REPO, 'rev-parse', prepare.BASE + '^{tree}') == prepare.BASE_TREE, 'D tree differs')
    return rows


def recover(rows, candidate):
    candidate.mkdir(mode=0o700)
    git(candidate, 'init', '--quiet')
    # Fetch into this new repo by immutable object ID, using only the local file transport.
    git(candidate, 'fetch', '--quiet', '--no-tags', '--depth=3', REPO, REMOTE[1])
    require(git(candidate, 'rev-parse', 'FETCH_HEAD') == REMOTE[1], 'wrong source tip')
    for row in rows:
        digest = git(candidate, 'hash-object', '-t', 'commit', '-w', '--stdin',
                     data=row['commitObject'].encode())
        require(digest == row['original'], 'cannot restore original Git object')
        require(git(candidate, 'rev-parse', digest + '^{tree}') == row['tree'], 'tree mismatch')
        git(candidate, 'diff', '--exit-code', '--no-ext-diff', row['remote'], digest, '--')
    git(candidate, 'switch', '--quiet', '-c', prepare.BRANCH, prepare.HEAD)
    require(not git(candidate, 'remote'), 'recovered checkout must have no remotes')
    git(candidate, 'fsck', '--strict', '--no-dangling')


def private_kit(raw, output):
    # The outer digest is fixed in source and checked before any extraction.
    require(hashlib.sha256(raw).hexdigest() == ZIP_SHA256, 'unexpected operator archive')
    with zipfile.ZipFile(io.BytesIO(raw)) as z:
        names = z.namelist()
        require(z.testzip() is None and len(names) == len(set(names)) == 54, 'ZIP inventory')
        hashes = z.read(KIT_NAME + '/SHA256SUMS').decode().splitlines()
        expected = {KIT_NAME + '/SHA256SUMS'}
        for line in hashes:
            digest, name = line.split('  ', 1)
            key = KIT_NAME + '/' + name
            require(not Path(name).is_absolute() and '..' not in Path(name).parts and key not in expected,
                    'bad packet member')
            require(hashlib.sha256(z.read(key)).hexdigest() == digest, 'packet hash mismatch')
            expected.add(key)
        require(set(names) == expected, 'unlisted packet files')
        z.extractall(output)
    kit = output / KIT_NAME
    for path in REVIEW.rglob('*'):
        if path.is_file():
            original = (kit / path.relative_to(REVIEW)).read_bytes()
            if path.name == 'physical_w1.py':
                # The public review copy omits the private guest's absolute stage path.
                original, count = re.subn(
                    rb"(?m)^STAGE=Path\('[^'\n]+'\)$",
                    b"# Source review copy. The sealed operator kit embeds the reviewed absolute path.\n"
                    b"STAGE=Path(os.environ['MCPFS_W1_REVIEWED_STAGE'])", original)
                require(count == 1, 'stage binding drift')
            require(original == path.read_bytes(), 'operator source mismatch: ' + path.name)
    print('OPERATOR_PACKET_VERIFIED', ZIP_SHA256, flush=True)
    return kit


def source_kit(candidate, output):
    # Include just the files needed by the original full-inventory verifier and C launcher.
    kit = output / 'source-check'
    kit.mkdir(mode=0o700)
    for name in ('prepare.py', 'candidate.json', 'local-broker.sh'):
        shutil.copyfile(REVIEW / name, kit / name)
    for name in prepare.PATHS:
        target = kit / 'source' / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(candidate / name, target)
    return kit


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True, help='new directory outside this clone')
    parser.add_argument('--packet', type=Path, help='optional sealed W1 R2 ZIP for private archive replay')
    parser.add_argument('--broker', action='store_true', help='also run Linux C and PTY controls as non-root')
    args = parser.parse_args()
    require(sys.version_info >= (3, 12), 'Python 3.12 or later required')
    require(not args.output.is_symlink() and not args.output.exists(), 'output already exists')
    output = args.output.resolve()
    require(not output.is_relative_to(REPO) and not REPO.is_relative_to(output), 'overlapping output')
    rows = checkpoints()
    raw = None
    if args.packet:
        require(args.packet.stat().st_size == 474289, 'operator archive size')
        raw = args.packet.read_bytes()
        require(hashlib.sha256(raw).hexdigest() == ZIP_SHA256, 'operator archive digest')
    os.umask(0o077)
    output.mkdir(mode=0o700)
    candidate = output / 'Swift-MCP-SDK'
    recover(rows, candidate)
    kit = private_kit(raw, output) if raw is not None else source_kit(candidate, output)
    verify = [sys.executable, '-B', kit / 'prepare.py', 'verify', '--repo', candidate]
    subprocess.run(verify, check=True, timeout=180)
    if raw is not None:
        subprocess.run([sys.executable, '-Bu', kit / 'offline.py', '--repo', candidate],
                       check=True, timeout=420)
    else:
        watch = candidate / prepare.Q
        for script, option in [('cache_witness.py', 'selftest'), ('test_audit.py', '-v')]:
            subprocess.run([sys.executable, '-B', watch / script, option], check=True, timeout=60)
        print('PRIVATE_ARCHIVE_REPLAY_NOT_RUN', flush=True)
    if args.broker:
        subprocess.run(['bash', kit / 'local-broker.sh', candidate], check=True, timeout=540)
    subprocess.run(verify, check=True, timeout=180)
    print('CANDIDATE=' + str(candidate))
    print(('PACK=' if raw is not None else 'SOURCE_CHECK=') + str(kit))
    print('NATIVE_NOT_RUN PHYSICAL_NOT_RUN RELEASE_NOT_ADMITTED')


if __name__ == '__main__':
    main()

#!/usr/bin/env python3
"""Assemble the private W1 R3 operator kit on the approved guest.

Inputs: a full clone that contains the public R3 candidate, and the R2 kit that
`restore.py --packet` already extracted and verified. Copies the reviewed R3
launcher files from this directory, carries forward exactly two private R2
bindings (the approved loader profile and the sealed guest stage path), writes a
fresh SHA256SUMS and imports the candidate. No network, Docker, build or mount.
"""
import argparse
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

import prepare

HERE = Path(__file__).resolve().parent
KIT = 'MCPFS-RC-W1-R3'
FILES = ['prepare.py', 'candidate.json', 'native.py', 'physical_w1.py', 'run-native.sh',
         'evidence/debug.log', 'evidence/debug.exit', 'evidence/release.log', 'evidence/release.exit',
         'reference/observer.json', 'reference/observer.patch']
LOADER = 'reference/p03d-loader.json'
STAGE_LINE = re.compile(rb"(?m)^STAGE=Path\('([^'\n]+)'\)$")
PUBLIC_STAGE = b"STAGE=Path(os.environ['MCPFS_W1_REVIEWED_STAGE'])"
require = prepare.require


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def verified_r2(r2):
    sums = {}
    for line in (r2 / 'SHA256SUMS').read_text().splitlines():
        digest, name = line.split('  ', 1)
        require(not Path(name).is_absolute() and '..' not in Path(name).parts and name not in sums, 'R2 sums')
        require(not (r2 / name).is_symlink() and sha(r2 / name) == digest, 'R2 kit member changed: ' + name)
        sums[name] = digest
    require(LOADER in sums and 'physical_w1.py' in sums, 'R2 kit lacks private bindings')
    stages = STAGE_LINE.findall((r2 / 'physical_w1.py').read_bytes())
    require(len(stages) == 1 and stages[0].startswith(b'/'), 'R2 sealed stage path')
    return stages[0]


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--repo', type=Path, required=True, help='full clone containing ' + prepare.HEAD)
    ap.add_argument('--r2-kit', type=Path, required=True, help='verified MCPFS-RC-W1-R2 directory')
    ap.add_argument('--output', type=Path, required=True, help='new private directory')
    a = ap.parse_args()
    require(sys.version_info >= (3, 12), 'Python 3.12 or later required')
    repo, r2 = a.repo.resolve(strict=True), a.r2_kit.resolve(strict=True)
    require(not a.output.is_symlink() and not a.output.exists(), 'output already exists')
    os.umask(0o077)
    a.output.mkdir(mode=0o700)
    out = a.output.resolve(strict=True)
    require(all(not out.is_relative_to(p) and not p.is_relative_to(out) for p in (repo, r2, HERE)), 'overlap')
    stage = verified_r2(r2)
    kit = out / KIT
    for name in FILES:
        source = HERE / name
        require(source.is_file() and not source.is_symlink(), 'missing reviewed file ' + name)
        (kit / name).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, kit / name)
    shutil.copyfile(r2 / LOADER, kit / LOADER)
    physical = (kit / 'physical_w1.py').read_bytes()
    require(physical.count(PUBLIC_STAGE) == 1, 'R3 stage placeholder drift')
    (kit / 'physical_w1.py').write_bytes(physical.replace(PUBLIC_STAGE, b"STAGE=Path('" + stage + b"')"))
    names = sorted(str(p.relative_to(kit)) for p in kit.rglob('*') if p.is_file())
    require(set(names) == set(FILES) | {LOADER}, 'kit inventory')
    (kit / 'SHA256SUMS').write_text(''.join(f'{sha(kit / n)}  {n}\n' for n in names))
    candidate = out / 'Swift-MCP-SDK'
    subprocess.run([sys.executable, '-B', kit / 'prepare.py', 'import', '--repo', repo, '--output', candidate],
                   check=True, timeout=600)
    subprocess.run(['sha256sum', '-c', '--quiet', 'SHA256SUMS'], cwd=kit, check=True, timeout=60)
    subprocess.run([sys.executable, '-B', kit / 'native.py', 'selftest'], cwd=kit, check=True, timeout=60)
    print('KIT=' + str(kit))
    print('CANDIDATE=' + str(candidate))
    print('R3_KIT_SHA256SUMS=' + sha(kit / 'SHA256SUMS'))
    print('W1_R3_KIT_ASSEMBLED; NATIVE_NOT_RUN; PHYSICAL_NOT_RUN; RELEASE_NOT_ADMITTED')


if __name__ == '__main__':
    main()

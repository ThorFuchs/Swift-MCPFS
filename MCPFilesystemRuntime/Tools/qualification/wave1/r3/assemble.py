#!/usr/bin/env python3
"""Assemble the private W1 R3 operator kit on the approved guest.

Inputs: a clean full clone checked out exactly at the reviewed packet commit,
and the operator-held R2 ZIP. The ZIP is pinned by its SHA-256 (the same value
`restore.py` enforces); the two private R2 bindings that R3 reuses, the approved
loader profile and the sealed guest stage path, are read directly from it after
its own manifest is checked. The eleven R3 launcher files are pinned by Git blob
ID and read from the object database, never from the worktree. Writes a fresh
SHA256SUMS and imports the candidate. No network, Docker, build or mount.
"""
import argparse
import hashlib
import io
import os
from pathlib import Path
import re
import subprocess
import sys
import zipfile

HERE = Path(__file__).resolve().parent
KIT = 'MCPFS-RC-W1-R3'
R3_DIR = 'Experimental/MCPFilesystemRuntime/Tools/qualification/wave1/r3/'
# Reviewed R3 launcher inputs: path -> Git blob ID. Content-addressed, so a
# changed file in the operator clone is refused instead of entering the kit.
FILES = {
    'prepare.py': '77c0634570f74509b1afda0810f011aaffcec293',
    'candidate.json': '960fa483684ec5f1d2de63d30e68b6e1006568a1',
    'native.py': 'a8f62d877ffc6e2bd816a227bb1e2620dd9660ae',
    'physical_w1.py': '16dc7608dc28cd540358f77ac1c88f1d64ba6b33',
    'run-native.sh': 'b6c6f1d01adebff745ea1f65637c9318fed3d29a',
    'evidence/debug.log': 'dce9c7e9a2556c7d96620e16e47febc4c3c49df5',
    'evidence/debug.exit': '573541ac9702dd3969c9bc859d2b91ec1f7e6e56',
    'evidence/release.log': 'f10b4278de41aee25b0d3b6aa115748aaf5dc350',
    'evidence/release.exit': '573541ac9702dd3969c9bc859d2b91ec1f7e6e56',
    'reference/observer.json': 'e29409c0cb8ab79a7cecc1c9f12eadd31d83cb11',
    'reference/observer.patch': 'c91d55d98cfbbd27476785ce1316176c55722da6',
}
# Operator-held R2 kit, identical to restore.ZIP_SHA256 and its size check.
R2_ZIP_SHA256 = '0a3af85c142fff136a06d8976e35ec629453cf4722a47b1575f38f20b244cd4c'
R2_ZIP_BYTES = 474289
R2_KIT = 'MCPFS-RC-W1-R2'
LOADER = 'reference/p03d-loader.json'
STAGE_LINE = re.compile(rb"(?m)^STAGE=Path\('([^'\n]+)'\)$")
PUBLIC_STAGE = b"STAGE=Path(os.environ['MCPFS_W1_REVIEWED_STAGE'])"


def require(ok, why):
    if not ok:
        raise RuntimeError(why)


def blob_id(data):
    return hashlib.sha1(b'blob %d\0' % len(data) + data).hexdigest()


def sha(data):
    return hashlib.sha256(data).hexdigest()


def git(repo, *args):
    return subprocess.check_output(['git', '--no-replace-objects', '-c', 'core.hooksPath=/dev/null',
        '-c', 'core.fsmonitor=false', '-C', str(repo), *map(str, args)],
        env={**os.environ, 'GIT_OPTIONAL_LOCKS': '0', 'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': '/dev/null'},
        timeout=180)


def reviewed_files(repo):
    require(not git(repo, 'status', '--porcelain', '--untracked-files=all').strip(), 'operator clone is dirty')
    head = git(repo, 'rev-parse', 'HEAD').decode().strip()
    out = {}
    for name, blob in FILES.items():
        tracked = git(repo, 'rev-parse', f'HEAD:{R3_DIR}{name}').decode().strip()
        require(tracked == blob, f'R3 launcher file differs from the reviewed blob: {name}')
        data = git(repo, 'cat-file', 'blob', blob)
        require(blob_id(data) == blob, 'object database corruption: ' + name)
        out[name] = data
    # This script must itself be the committed copy at HEAD.
    require(blob_id((HERE / 'assemble.py').read_bytes()) ==
            git(repo, 'rev-parse', f'HEAD:{R3_DIR}assemble.py').decode().strip(), 'assemble.py not at HEAD')
    return head, out


def private_bindings(packet):
    require(packet.stat().st_size == R2_ZIP_BYTES, 'R2 archive size')
    raw = packet.read_bytes()
    require(sha(raw) == R2_ZIP_SHA256, 'R2 archive digest differs from the pinned operator ZIP')
    with zipfile.ZipFile(io.BytesIO(raw)) as z:
        require(z.testzip() is None, 'R2 ZIP CRC')
        sums = {}
        for line in z.read(R2_KIT + '/SHA256SUMS').decode().splitlines():
            digest, name = line.split('  ', 1)
            require(not Path(name).is_absolute() and '..' not in Path(name).parts and name not in sums, 'R2 sums')
            sums[name] = digest
        loader, physical = z.read(f'{R2_KIT}/{LOADER}'), z.read(f'{R2_KIT}/physical_w1.py')
    require(sums.get(LOADER) == sha(loader) and sums.get('physical_w1.py') == sha(physical), 'R2 member digest')
    stages = STAGE_LINE.findall(physical)
    require(len(stages) == 1 and stages[0].startswith(b'/'), 'R2 sealed stage path')
    return loader, stages[0]


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--repo', type=Path, required=True, help='clean full clone at the reviewed packet commit')
    ap.add_argument('--packet', type=Path, required=True, help='operator-held MCPFS-RC-W1-R2.zip')
    ap.add_argument('--output', type=Path, required=True, help='new private directory')
    a = ap.parse_args()
    require(sys.version_info >= (3, 12), 'Python 3.12 or later required')
    require(os.geteuid() != 0, 'run as the unprivileged qualification user')
    require(all('@@' not in v for v in FILES.values()), 'unpinned launcher file')
    repo, packet = a.repo.resolve(strict=True), a.packet.resolve(strict=True)
    require(not a.output.is_symlink() and not a.output.exists(), 'output already exists')
    head, files = reviewed_files(repo)
    loader, stage = private_bindings(packet)
    os.umask(0o077)
    a.output.mkdir(mode=0o700)
    out = a.output.resolve(strict=True)
    require(not out.is_relative_to(repo) and not repo.is_relative_to(out) and not packet.is_relative_to(out), 'overlap')
    kit = out / KIT
    for name, data in files.items():
        if name == 'physical_w1.py':
            require(data.count(PUBLIC_STAGE) == 1, 'R3 stage placeholder drift')
            data = data.replace(PUBLIC_STAGE, b"STAGE=Path('" + stage + b"')")
        (kit / name).parent.mkdir(parents=True, exist_ok=True)
        (kit / name).write_bytes(data)
    (kit / LOADER).write_bytes(loader)
    names = sorted(str(p.relative_to(kit)) for p in kit.rglob('*') if p.is_file())
    require(set(names) == set(FILES) | {LOADER}, 'kit inventory')
    (kit / 'SHA256SUMS').write_text(''.join(f'{sha((kit / n).read_bytes())}  {n}\n' for n in names))
    candidate = out / 'Swift-MCP-SDK'
    subprocess.run([sys.executable, '-B', kit / 'prepare.py', 'import', '--repo', repo, '--output', candidate],
                   check=True, timeout=600)
    subprocess.run(['sha256sum', '-c', '--quiet', 'SHA256SUMS'], cwd=kit, check=True, timeout=60)
    subprocess.run([sys.executable, '-B', kit / 'native.py', 'selftest'], cwd=kit, check=True, timeout=60)
    print('PACKET_COMMIT=' + head)
    print('KIT=' + str(kit))
    print('CANDIDATE=' + str(candidate))
    print('R3_KIT_SHA256SUMS=' + sha((kit / 'SHA256SUMS').read_bytes()))
    print('W1_R3_KIT_ASSEMBLED; NATIVE_NOT_RUN; PHYSICAL_NOT_RUN; RELEASE_NOT_ADMITTED')


if __name__ == '__main__':
    main()

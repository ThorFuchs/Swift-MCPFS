#!/usr/bin/env python3
"""Seed and check MCPFS consumer package locks from the root SDK lock.

Maintainer decision of 16 Dec 2026: Experimental/ consumer packages carry no
committed Package.resolved. Development, CI and qualification seed it from the
root lock and resolve without automatic resolution, as native.py does. A plain
`swift build` in a consumer package otherwise drifts (18 of 27 pins observed).

    python3 -B seed-consumer-lock.py seed  [PACKAGE ...]
    swift build $(python3 -B seed-consumer-lock.py flags PACKAGE SCRATCH)
    python3 -B seed-consumer-lock.py check PACKAGE SCRATCH

`seed` without arguments seeds every Experimental/ package that declares a
package dependency. `check` compares the consumer lock and the actual
dependency checkouts with the root lock pins. No network access of its own.
"""
import hashlib
import json
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[3]
EXPERIMENTAL = ROOT / 'Experimental'


def fail(why):
    sys.exit('SEED_LOCK_FAIL: ' + why)


def root_lock():
    lock = json.loads((ROOT / 'Package.resolved').read_bytes())
    pins = lock.get('pins')
    if not isinstance(pins, list) or not pins:
        fail('root lock has no pins')
    return lock


def pins(lock):
    return {p['identity']: p['state'].get('revision') for p in lock['pins']}


def consumers():
    return sorted(p.parent for p in EXPERIMENTAL.glob('*/Package.swift')
                  if '.package(' in p.read_text())


def package(arg):
    path = Path(arg).resolve(strict=True)
    if path.parent != EXPERIMENTAL or not (path / 'Package.swift').is_file():
        fail('not an Experimental/ consumer package: ' + arg)
    return path


def seeded(path):
    lock = root_lock()
    origin = hashlib.sha256((path / 'Package.swift').read_bytes()).hexdigest()
    return json.dumps({**lock, 'originHash': origin}, indent=2, sort_keys=True) + '\n'


def seed(paths):
    for path in paths or consumers():
        target, text = path / 'Package.resolved', seeded(path)
        if target.is_symlink():
            fail('lock is a link: ' + str(target))
        if target.exists() and target.read_text() != text:
            # Never overwrite a drifted lock silently: remove it deliberately.
            fail('existing lock differs from the root lock: ' + str(target))
        target.write_text(text)
        print('SEEDED', target.relative_to(ROOT), len(root_lock()['pins']), 'pins')


def flags(path, scratch):
    return ['--package-path', str(path), '--scratch-path', str(scratch), '--disable-dependency-cache',
            '--manifest-cache', 'local', '--disable-automatic-resolution', '--skip-update']


def check(path, scratch):
    expected = pins(root_lock())
    lock = json.loads((path / 'Package.resolved').read_bytes())
    if pins(lock) != expected:
        fail('consumer lock pins differ from the root lock')
    state = json.loads((Path(scratch) / 'workspace-state.json').read_bytes())
    actual = {d['packageRef']['identity']: d['state'].get('checkoutState', {}).get('revision')
              for d in state['object']['dependencies'] if d['state'].get('name') == 'sourceControlCheckout'}
    drift = {k: (v, expected.get(k)) for k, v in actual.items() if expected.get(k) != v}
    if drift:
        fail('checkouts differ from the root lock: ' + json.dumps(drift, sort_keys=True))
    print('CONSUMER_LOCK_MATCHES_ROOT', path.relative_to(ROOT), f'checkouts={len(actual)}/{len(expected)}')


if __name__ == '__main__':
    if len(sys.argv) < 2 or sys.argv[1] not in ('seed', 'flags', 'check'):
        fail('usage: seed [PACKAGE ...] | flags PACKAGE SCRATCH | check PACKAGE SCRATCH')
    action, rest = sys.argv[1], sys.argv[2:]
    if action == 'seed':
        seed([package(a) for a in rest])
    elif len(rest) != 2:
        fail(action + ' needs PACKAGE SCRATCH')
    elif action == 'flags':
        print(subprocess.list2cmdline(flags(package(rest[0]), Path(rest[1]).resolve())))
    else:
        check(package(rest[0]), Path(rest[1]).resolve())

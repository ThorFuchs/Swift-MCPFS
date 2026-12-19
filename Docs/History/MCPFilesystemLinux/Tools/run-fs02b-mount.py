#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Explicit, non-root, fixture-only native mount qualification. Never installs dependencies."""
import argparse
import array
import fcntl
import errno
import hashlib
import re
import json
import os
import pathlib
import shutil
import socket
import stat
import struct
import subprocess
import sys
import tempfile
sys.dont_write_bytecode = True
from sdk_fixture_contract import equal_object, tool_error, verify_join


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def validate_probe(path, expected_sha256):
    """Admit an operator-built, native 64-bit ELF, not a script or foreign binary.

    This is identity checking, not sandboxing or an executable trust decision.
    Only pass a digest of a binary built from the reviewed fixture source.
    """
    require(re.fullmatch(r'[0-9a-f]{64}', expected_sha256) is not None, 'invalid probe SHA-256')
    path = pathlib.Path(path)
    require(path.is_absolute() and not path.is_symlink(), 'probe path must be absolute, not a symlink')
    path = path.resolve(strict=True)
    st = path.stat()
    require(stat.S_ISREG(st.st_mode) and st.st_uid == os.getuid(), 'probe must be a caller-owned regular file')
    require(os.access(path, os.X_OK) and not st.st_mode & (stat.S_ISUID | stat.S_ISGID | 0o022),
            'probe must be executable, not set-ID or group/world writable')
    require(64 <= st.st_size <= 256 * 1024 * 1024, 'probe size outside admitted bounds')
    machine = {'x86_64': 62, 'aarch64': 183}.get(os.uname().machine)
    with path.open('rb') as binary:
        header = binary.read(64)
        require(header[:7] == b'\x7fELF\x02\x01\x01' and len(header) == 64,
                'probe must be little-endian ELF64')
        kind, arch, version = struct.unpack_from('<HHI', header, 16)
        require(machine is not None and arch == machine and kind in (2, 3) and version == 1,
                'probe ELF type/architecture mismatch')
        binary.seek(0)
        digest = hashlib.file_digest(binary, 'sha256').hexdigest()
    require(digest == expected_sha256, 'probe SHA-256 mismatch')
    return path


def mounted(path):
    # mkdtemp uses an ASCII path without spaces; do not touch unrelated mounts.
    return any(line.split()[4] == str(path) for line in pathlib.Path('/proc/self/mountinfo').read_text().splitlines())


def validate_helper(path, digest):
    helper = validate_probe(path, digest)
    require(re.fullmatch(r'/[A-Za-z0-9._/-]+', str(helper)) is not None and len(os.fsencode(helper)) <= 4096,
            'tool helper path outside safe script alphabet')
    return helper


def witness(path, helper=None, sdk=False):
    root = pathlib.Path(path)
    require({'fixture', 'resources', 'tools'} <= set(os.listdir(root)), 'root listing')
    file = root / 'resources/foo/a/b'
    alias = root / 'fixture/resources/foo/a/b'
    require(file.read_bytes() == alias.read_bytes() == b'hello from MCPFS\n', 'resource bytes')
    require(file.stat().st_ino == alias.stat().st_ino, 'alias inode')
    if sdk:
        require(helper is not None, 'SDK witness requires helper')
        require((root / 'resources/foo/a/binary').read_bytes() == bytes([0, 255, 42]), 'SDK binary resource')
        skill = root / 'skills/demo/SKILL.md'
        skill_alias = root / 'fixture/resources/skill/demo/SKILL.md'
        require(skill.stat().st_ino == skill_alias.stat().st_ino, 'SDK skill inode alias')
        require(skill.read_bytes() == b'---\nname: demo\ndescription: A demo skill\n---\nRead the reference.\n', 'SDK skill markdown')
        require((root / 'skills/demo/references/data.bin').read_bytes() == bytes([0, 255, 42]), 'SDK skill supporting file')
        require((root / 'skills/extra/SKILL.md').read_bytes() == b'---\nname: extra\ndescription: Another skill\n---\nExtra.\n', 'SDK second skill page')
    tool = root / 'tools/echo'
    with tool.open('rb', buffering=0) as fh:
        expected = b'fixture echo' if helper is None else (
            "#!/bin/sh\nexec '" + str(helper) + "' \"$0\" \"$@\"\n").encode()
        require(fh.read() == expected, 'metadata or script bytes')
        payload = b'{"fixture":true}'
        frame = bytearray(struct.pack('<I', len(payload)) + payload + bytes(4092 - len(payload)))
        require(fcntl.ioctl(fh, 0x50004d70, frame, True) == 0, 'APPEND')
        require(fcntl.ioctl(fh, 0x00004d71, 0) == 1, 'RUN')
        result = bytearray(4096)
        require(fcntl.ioctl(fh, 0x90004d72, result, True) == 0, 'NEXT')
        n, = struct.unpack_from('<I', result)
        if sdk:
            require(0 < n <= 4092, 'SDK frame length')
            equal_object(bytes(result[4:4+n]), {'fixture': True})
        else:
            require(n == len(payload) and result[4:4+n] == payload, 'tool payload')
        result = bytearray(4096)
        require(fcntl.ioctl(fh, 0x90004d72, result, True) == 0 and result == bytes(4096), 'tool EOF')
        try:
            fcntl.ioctl(fh, 0x00004d71, 0)
        except OSError as exc:
            require(exc.errno == errno.EALREADY, 'duplicate RUN errno')
        else:
            raise RuntimeError('duplicate RUN accepted')
    print('FS02B_NATIVE_OPERATIONS_PASS', flush=True)
    if helper is None:
        return
    require(os.getxattr(file, 'user.mcp.uri') == b'foo://a/b', 'resource URI xattr')
    require(os.getxattr(tool, 'user.mcp.name') == b'echo', 'tool name xattr')
    require(os.getxattr(tool, 'user.mcp.mime_type') == b'text/x-shellscript', 'script MIME')
    require(set(os.listxattr(tool)) == {'user.mcp.name', 'user.mcp.mime_type'}, 'xattr list')
    require(stat.S_IMODE(tool.stat().st_mode) == 0o500, 'allowed executable mode')
    denied = root / 'tools/denied'
    require(stat.S_IMODE(denied.stat().st_mode) == 0o400, 'denied non-executable mode')

    def run(argv, code, expected=None, input_bytes=None):
        result = subprocess.run([str(x) for x in argv], input=input_bytes, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, timeout=10)
        require(result.returncode == code, 'helper exit mismatch: ' + str(result.returncode) + ' ' + repr(result.stderr[:512]))
        if expected is not None:
            require(result.stdout == expected, 'helper stdout mismatch')
        return result.stdout

    require(b'Usage:' in run([tool, '--help'], 0), 'mounted help')
    payload = b'{"n":9007199254740993,"padding":"' + b'z' * 8300 + b'"}'
    if sdk:
        equal_object(run([helper, tool, '--stdin'], 0, input_bytes=payload),
                     {'n': 9007199254740993, 'padding': 'z' * 8300})
        equal_object(run([tool, '--json', '{"n":9007199254740993}'], 0), {'n': 9007199254740993})
        run([root / 'tools/text', '{}'], 0, b'one\ntwo')
        tool_error(run([root / 'tools/fail', '{}'], 1))
    else:
        run([helper, tool, '--stdin'], 0, payload + b'\n', input_bytes=payload)
        run([tool, '--json', '{"n":9007199254740993}'], 0, b'{"n":9007199254740993}\n')
        run([root / 'tools/text', '{}'], 0, b'one\ntwo')
        run([root / 'tools/fail', '{}'], 1, b'{"isError":true}\n')
    run([helper, tool, '[]'], 2, b'')
    run([helper, denied, '{}'], 2, b'')
    run([helper, file, '{}'], 2, b'')
    print('FS02C_NATIVE_SCRIPT_PASS', flush=True)
    if sdk:
        print('FS02D_SDK_OPERATIONS_PASS', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--execute', action='store_true')
    parser.add_argument('--host-window-confirmed', action='store_true')
    parser.add_argument('--probe-binary', help='absolute path to reviewed, prebuilt native fixture')
    parser.add_argument('--probe-sha256', help='SHA-256 of that exact fixture binary')
    parser.add_argument('--tool-helper', help='opt in to executable tools with reviewed native helper')
    parser.add_argument('--tool-helper-sha256', help='exact SHA-256 of helper')
    parser.add_argument('--sdk-fixture', action='store_true', help='require actual SDK fixture and exact joined receipt')
    parser.add_argument('--sdk-transport', choices=('inprocess', 'stdio', 'http-json', 'http-sse'), default='inprocess')
    parser.add_argument('--sdk-port', type=int, help='supervisor-owned literal-loopback HTTP port')
    parser.add_argument('--witness', help=argparse.SUPPRESS)
    args = parser.parse_args()
    require(args.sdk_transport == 'inprocess' or (args.sdk_fixture and not args.witness),
            'external transport requires SDK fixture parent')
    require((args.sdk_transport.startswith('http-') and args.sdk_port is not None and 1 <= args.sdk_port <= 65535)
            or (not args.sdk_transport.startswith('http-') and args.sdk_port is None), 'invalid SDK endpoint')
    require(bool(args.probe_binary) == bool(args.probe_sha256), 'probe binary and SHA-256 must be supplied together')
    require(bool(args.tool_helper) == bool(args.tool_helper_sha256), 'tool helper and SHA-256 required together')
    tool_helper = validate_helper(args.tool_helper, args.tool_helper_sha256) if args.tool_helper else None
    if args.witness:
        require(not args.probe_binary and not args.execute and not args.host_window_confirmed, 'invalid witness arguments')
        witness(args.witness, tool_helper, sdk=args.sdk_fixture)
        return 0
    package = pathlib.Path(__file__).resolve().parents[1]
    prebuilt = validate_probe(args.probe_binary, args.probe_sha256) if args.probe_binary else None
    require(tool_helper is None or prebuilt is not None, 'executable fixture requires prebuilt probe')
    require(not args.sdk_fixture or (prebuilt is not None and tool_helper is not None), 'SDK fixture requires both prebuilt binaries')
    helper = shutil.which('fusermount3')
    device = pathlib.Path('/dev/fuse')
    checks = {'linux': sys.platform == 'linux', 'non_root': os.geteuid() != 0,
              'fuse_device': device.exists() and stat.S_ISCHR(device.stat().st_mode),
              'device_access': os.access(device, os.R_OK | os.W_OK), 'fusermount3': bool(helper),
              'swift_or_prebuilt': prebuilt is not None or bool(shutil.which('swift')), 'architecture': os.uname().machine in ('x86_64', 'aarch64')}
    print(json.dumps(checks, sort_keys=True), flush=True)
    if prebuilt:
        print('FS02B_PREBUILT_SHA256 ' + args.probe_sha256, flush=True)
    if tool_helper:
        print('FS02C_HELPER_SHA256 ' + args.tool_helper_sha256, flush=True)
    if not all(checks.values()):
        print('FS02B_HOST_HOLD', flush=True)
        return 2
    if not args.execute:
        print('FS02B_PREFLIGHT_ONLY', flush=True)
        return 0
    require(args.host_window_confirmed, 'explicit host window required')
    if prebuilt:
        probe = validate_probe(prebuilt, args.probe_sha256)
    else:
        subprocess.run(['swift', 'build', '--package-path', str(package), '--jobs', '2', '--product', 'mcpfs-fuse-probe'], check=True, timeout=600)
        binpath = subprocess.check_output(['swift', 'build', '--package-path', str(package), '--show-bin-path'], timeout=30, text=True).strip()
        probe = pathlib.Path(binpath) / 'mcpfs-fuse-probe'
    root = pathlib.Path(tempfile.mkdtemp(prefix='mcpfs-fs02b-', dir='/tmp'))
    mountpoint = root / 'mnt'
    mountpoint.mkdir(mode=0o700)
    fd = None
    mount_proc = None
    server = None
    try:
        parent, child = socket.socketpair()
        with parent, child:
            parent.settimeout(15)
            env = dict(os.environ, _FUSE_COMMFD=str(child.fileno()))
            env.pop('_FUSE_COMMFD2', None)
            options = 'ro,nosuid,nodev,default_permissions,fsname=mcpfs-fs02b' + (',noexec' if tool_helper is None else ',exec')
            mount_proc = subprocess.Popen([helper, '-o', options, '--', str(mountpoint)], env=env, pass_fds=(child.fileno(),))
            child.close()
            _, ancillary, flags, _ = parent.recvmsg(1, socket.CMSG_SPACE(4 * 4))
            descriptors = array.array('i')
            for level, kind, value in ancillary:
                if level == socket.SOL_SOCKET and kind == socket.SCM_RIGHTS:
                    descriptors.frombytes(value[:len(value) - len(value) % descriptors.itemsize])
            if flags & socket.MSG_CTRUNC or len(descriptors) != 1:
                for received in descriptors:
                    os.close(received)
                raise RuntimeError('invalid mount descriptor receipt')
            fd = descriptors[0]
            require(mount_proc.wait(timeout=15) == 0, 'fusermount3 failed')
        require(mounted(mountpoint), 'mountinfo missing')
        if prebuilt:
            validate_probe(probe, args.probe_sha256)
        command = [str(probe), '--fuse-fd', str(fd)]
        witness_command = [sys.executable, '-B', __file__, '--witness', str(mountpoint)]
        if tool_helper:
            validate_helper(tool_helper, args.tool_helper_sha256)
            command += ['--tool-helper', str(tool_helper)]
            witness_command += ['--tool-helper', str(tool_helper), '--tool-helper-sha256', args.tool_helper_sha256]
        if args.sdk_fixture:
            witness_command += ['--sdk-fixture']
        if args.sdk_transport != 'inprocess':
            prefix = ['--external', args.sdk_transport]
            if args.sdk_port is not None:
                prefix += ['--port', str(args.sdk_port)]
            command[1:1] = prefix
        server = subprocess.Popen(command, pass_fds=(fd,), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        os.close(fd)
        fd = None
        subprocess.run(witness_command, check=True, timeout=60)
        subprocess.run([helper, '-u', '--', str(mountpoint)], check=True, timeout=15)
        output, _ = server.communicate(timeout=15)
        print(output, end='', flush=True)
        require(server.returncode == 0, 'fixture process exit')
        if args.sdk_fixture:
            verify_join(output)
        else:
            expected_calls = 5 if tool_helper else 1
            receipt = re.search(r'^FS02B_DESCRIPTOR_JOIN negotiated=true destroyed=(true|false) reads=2 calls=' + str(expected_calls) + r'$', output, re.MULTILINE)
            require(receipt is not None, 'joined descriptor receipt')
        require(not mounted(mountpoint), 'mount remains')
        if prebuilt:
            validate_probe(probe, args.probe_sha256)
        if tool_helper:
            validate_helper(tool_helper, args.tool_helper_sha256)
        print('FS02B_NATIVE_FIXTURE_PASS', flush=True)
        if args.sdk_fixture:
            print('FS02D_SDK_MOUNT_PASS', flush=True)
        return 0
    finally:
        if fd is not None:
            os.close(fd)
        if mount_proc is not None and mount_proc.poll() is None:
            mount_proc.kill(); mount_proc.wait(timeout=5)
        try:
            if mounted(mountpoint):
                subprocess.run([helper, '-u', '--', str(mountpoint)], timeout=15, check=False)
        finally:
            if server is not None and server.poll() is None:
                server.terminate()
                try:
                    server.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    server.kill(); server.wait(timeout=5)
            if server is not None and server.stdout is not None and not server.stdout.closed:
                print(server.stdout.read(), end='', flush=True)
                server.stdout.close()
        if mounted(mountpoint):
            print('FS02B_CLEANUP_HOLD: ' + str(mountpoint), file=sys.stderr, flush=True)
        else:
            mountpoint.rmdir(); root.rmdir()


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        print('FS02B_ERROR: ' + str(error), file=sys.stderr, flush=True)
        sys.exit(1)

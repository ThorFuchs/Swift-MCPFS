#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""PTY/process-group characterization of the actual C broker, not fusermount/FUSE."""
import argparse, errno, json, os, pathlib, pty, re, select, signal, tempfile, time


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def run(binary, phase, sig, output):
    with tempfile.TemporaryDirectory(prefix='mcpfs-helper-signal-') as name:
        root = pathlib.Path(name)
        pid, master = pty.fork()
        if pid == 0:
            try: os.execv(binary, [binary, 'parent', phase, str(root)])
            except OSError: os._exit(127)
        raw = bytearray(); status = None; child = None; child_group = None
        deadline = time.monotonic() + 12
        try:
            while time.monotonic() < deadline:
                if select.select([master], [], [], .02)[0]:
                    try: data = os.read(master, 8192)
                    except OSError as ex:
                        if ex.errno != errno.EIO: raise
                        data = b''
                    raw.extend(data)
                marker = root / 'ready'
                if marker.exists():
                    fields = marker.read_text().split()
                    if len(fields) == 2 and b'PARENT_READY' in raw:
                        child, child_group = map(int, fields); break
                got, status = os.waitpid(pid, os.WNOHANG)
                require(not got, 'driver exited before helper marker')
                status = None
            require(child is not None, 'helper marker deadline')
            require(os.tcgetpgrp(master) == pid and os.getpgid(pid) == pid, 'not isolated foreground group')
            # The child is an owned test helper. The runtime alone must see the
            # foreground signal after the fix; no signal is sent to foreign PIDs.
            if sig == signal.SIGINT:
                os.write(master, b'\x03')  # actual terminal ISIG / foreground delivery
            else:
                os.killpg(pid, sig)
            time.sleep(.15)
            (root / 'release').touch(exist_ok=False)
            while time.monotonic() < deadline:
                if select.select([master], [], [], .02)[0]:
                    try: raw.extend(os.read(master, 8192))
                    except OSError as ex:
                        if ex.errno != errno.EIO: raise
                got, result = os.waitpid(pid, os.WNOHANG)
                if got:
                    status = result; break
            require(status is not None, 'driver did not join')
            while select.select([master], [], [], 0)[0]:
                try:
                    tail = os.read(master, 8192)
                    if not tail: break
                    raw.extend(tail)
                except OSError as ex:
                    if ex.errno == errno.EIO: break
                    raise
            code = os.waitstatus_to_exitcode(status)
            line = f'{phase} {sig.name} parentPGID={pid} helperPGID={child_group} exit={code}'
            output.write(line+'\n'+raw.decode(errors='replace')+'\n'); output.flush()
            matches=re.findall(rb'HELPER_RESULT status=(\d+) joined=([01]) stopped=([01]) descriptor=([01])(?:\r?\n|$)',raw)
            require(len(matches)==1,'missing or duplicate helper result')
            helper_status,joined,stopped,descriptor=map(int,matches[0])
            output.write('HELPER_SIGNAL_RECEIPT '+json.dumps({'phase':phase,'signal':sig.name,
                'signalRoute':'terminal VINTR' if sig==signal.SIGINT else 'owned foreground group',
                'parentPID':pid,'parentPGID':pid,'helperPID':child,'helperPGID':child_group,
                'parentExit':code,'helperStatus':helper_status,'joined':bool(joined),
                'stopObserved':bool(stopped),'descriptorValid':bool(descriptor)},sort_keys=True)+'\n'); output.flush()
            require(code == 0 and child_group == child and child_group != pid and
                    (helper_status,joined,stopped,descriptor)==(0,1,1,1),
                    'helper group isolation/ownership witness failed')
        finally:
            if status is None:
                # Only the still-unreaped PTY driver. Give its bounded helper
                # supervision time to join; no arbitrary process-group cleanup.
                (root / 'release').touch(exist_ok=True)
                end = time.monotonic()+10
                while time.monotonic()<end:
                    got, result=os.waitpid(pid,os.WNOHANG)
                    if got: status=result; break
                    time.sleep(.05)
                if status is None:
                    os.kill(pid,signal.SIGKILL); os.waitpid(pid,0)
            os.close(master)


def main():
    import sys
    p=argparse.ArgumentParser(); p.add_argument('binary', type=pathlib.Path); a=p.parse_args()
    binary=str(a.binary.resolve(strict=True)); failures=0
    for phase in ('mount','unmount'):
        for sig in (signal.SIGINT,signal.SIGTERM):
            try: run(binary,phase,sig,sys.stdout)
            except (RuntimeError,OSError) as ex:
                print(f'HELPER_SIGNAL_RED {phase} {sig.name}: {ex}',flush=True); failures+=1
            else: print(f'HELPER_SIGNAL_PASS {phase} {sig.name}',flush=True)
    if failures: return 1
    print('HELPER_SIGNAL_MATRIX_PASS cases=4; synthetic helper, actual PTY/group signals')
    return 0

if __name__=='__main__':
    raise SystemExit(main())

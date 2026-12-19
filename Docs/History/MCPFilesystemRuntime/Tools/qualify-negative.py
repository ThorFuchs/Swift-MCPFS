#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""P01-Q3-B native negative witnesses. No mount helper substitution or guessed unmount.
Run under the reviewed outer artifact/loader/host admission. Physical cases are
NOT_RUN until a real non-root private Linux namespace and reviewed ELF hashes.
"""
import argparse, errno, hashlib, json, os, pathlib, pty, re, select, signal, socket, stat, subprocess, sys, tempfile, termios, time
P = pathlib.Path
ENV = {'PATH':'/usr/bin:/bin','LC_ALL':'C'}


def need(ok, reason):
    if not ok: raise RuntimeError(reason)


def sha(path):
    with path.open('rb') as f: return hashlib.file_digest(f,'sha256').hexdigest()


def record(path, value):
    path.write_text(json.dumps(value, sort_keys=True, indent=2)+'\n')


def leaf_record(path, info):
    return {'path':str(path),'dev':info.st_dev,'ino':info.st_ino,
            'uid':info.st_uid,'gid':info.st_gid,'mode':oct(stat.S_IMODE(info.st_mode))}


def verified(path, digest, executable=False):
    need(path.is_absolute() and path.resolve(strict=True)==path and path.is_file() and not path.is_symlink(),'noncanonical artifact')
    s=path.stat(); need(s.st_uid in (0,os.geteuid()) and not s.st_mode&0o022 and sha(path)==digest,'artifact identity')
    if executable: need(os.access(path,os.X_OK),'artifact not executable')
    return str(path)


def stage_inventory(stage,digest):
    need(stage.is_absolute() and stage.resolve(strict=True)==stage and stage.is_dir(),'stage path')
    for directory in (stage,stage/'lib'):
        info=directory.lstat(); need(stat.S_ISDIR(info.st_mode) and info.st_uid==os.geteuid() and stat.S_IMODE(info.st_mode)==0o700,'private stage directory')
    verified(stage/'SHA256SUMS',digest)
    files={}
    for line in (stage/'SHA256SUMS').read_text().splitlines():
        match=re.fullmatch(r'([0-9a-f]{64})  ([A-Za-z0-9_./-]+)',line)
        need(match is not None,'stage manifest format'); expected,name=match.groups(); rel=P(name)
        need(not rel.is_absolute() and '..' not in rel.parts and name not in files and name!='SHA256SUMS','stage manifest path')
        verified(stage/rel,expected); files[name]=expected
    need(not any(p.is_symlink() for p in stage.rglob('*')),'stage symlink')
    need(set(files)=={str(p.relative_to(stage)) for p in stage.rglob('*') if p.is_file() and p!=stage/'SHA256SUMS'},'stage inventory')
    names={p.name for p in (stage/'lib').iterdir()}; need(len(names)==15,'15 staged library files required')
    for name in names:
        path=stage/'lib'/name; info=path.stat(); need(path.is_file() and info.st_uid==os.geteuid() and stat.S_IMODE(info.st_mode)==0o400,'staged library ownership/mode')
    return names


def loader(a,names,env):
    rows={}; all_staged=set(); raw={}
    for binary in (a.runtime,a.fixture):
        output=subprocess.check_output(['/usr/bin/ldd',str(binary)],env=env,stderr=subprocess.STDOUT,timeout=30).decode(); raw[binary.name]=output
        found={}; interpreter=False
        for line in output.splitlines():
            line=line.strip()
            if re.fullmatch(r'linux-vdso\.so\.1\s+\(0x[0-9a-fA-F]+\)',line): continue
            match=re.fullmatch(r'(\S+)\s+=>\s+(/\S+)\s+\(0x[0-9a-fA-F]+\)',line)
            if match: name,rawpath=match.groups()
            else:
                match=re.fullmatch(r'(/\S+)\s+\(0x[0-9a-fA-F]+\)',line); need(match is not None,'unresolved loader entry'); rawpath=match[1]; name='@interpreter:'+P(rawpath).name; interpreter=True
            path=P(rawpath); real=path.resolve(strict=True); info=real.stat(); need(name not in found and real.is_file(),'duplicate/invalid loader entry')
            if name in names:
                need(path==a.stage/'lib'/name and real==path,'staged loader path'); all_staged.add(name)
            else: need((real.is_relative_to(P('/usr/lib')) or real.is_relative_to(P('/lib'))) and info.st_uid==0 and not info.st_mode&0o022,'unexpected system loader entry')
            found[name]={'path':str(path),'realPath':str(real),'sha256':sha(real),'bytes':info.st_size}
        need(interpreter,'missing ELF interpreter'); rows[binary.name]=found
    need(all_staged==names,'staged loader inventory differs'); return {'dependencies':rows,'ldd':raw}


def snapshot():
    with open('/proc/self/mountinfo','rb') as f: raw=f.read(4_194_305)
    need(len(raw)<=4_194_304,'mountinfo limit'); return raw


def related(raw,path):
    return [line for line in raw.decode().splitlines() if line.split()[4]==str(path) or line.split()[4].startswith(str(path)+'/')]


def until(fn, live, seconds):
    end=time.monotonic()+seconds
    while time.monotonic()<end:
        val=fn()
        if val: return val
        need(live(),'owned process exited before witness'); time.sleep(.025)
    raise RuntimeError('witness deadline')


class Terminal:
    def __init__(self, argv, env, log):
        self.log=log.open('wb'); self.pid,self.fd=pty.fork(); self.code=None
        if self.pid==0:
            try:
                # Keep the actual terminal signal path, but do not echo VINTR
                # as "^C" into the first otherwise exact runtime receipt line.
                attrs=termios.tcgetattr(0)
                attrs[3]=(attrs[3] | termios.ISIG) & ~termios.ECHO
                termios.tcsetattr(0,termios.TCSANOW,attrs)
                os.execve(argv[0],argv,env)
            except (OSError,termios.error): os._exit(127)
    def drain(self):
        while select.select([self.fd],[],[],0)[0]:
            try: data=os.read(self.fd,8192)
            except OSError as e:
                if e.errno==errno.EIO: break
                raise
            if not data: break
            self.log.write(data); self.log.flush()
    def poll(self):
        self.drain()
        if self.code is None:
            pid,status=os.waitpid(self.pid,os.WNOHANG)
            if pid: self.code=os.waitstatus_to_exitcode(status); self.drain()
        return self.code
    def ctrl_c(self):
        need(self.poll() is None and os.tcgetpgrp(self.fd)==self.pid and os.getpgid(self.pid)==self.pid,'not own PTY foreground group')
        attrs=termios.tcgetattr(self.fd)
        need(attrs[3]&termios.ISIG and not attrs[3]&termios.ECHO and attrs[6][termios.VINTR] in (3,b'\x03'),'PTY VINTR configuration')
        os.write(self.fd,b'\x03')
    def terminate(self):
        if self.poll() is None: os.kill(self.pid,signal.SIGTERM)
    def wait(self, timeout):
        end=time.monotonic()+timeout
        while time.monotonic()<end:
            code=self.poll()
            if code is not None: return code
            time.sleep(.025)
        raise subprocess.TimeoutExpired('owned PTY runtime',timeout)
    def close(self):
        self.drain(); os.close(self.fd); self.log.close()


class Case:
    def __init__(self,evidence,name):
        self.dir=evidence/name; self.dir.mkdir(mode=0o700)
        self.events=[]; self.event('case-started',case=name)
        self.parent=P(tempfile.mkdtemp(prefix='mcpfs-native-q3-',dir='/tmp')); self.path=self.parent/'mnt'; self.path.mkdir(mode=0o700)
        self.original=self.path.stat(); self.before=snapshot(); self.mount=None
        need(not related(self.before,self.path),'occupied mountpoint')
        (self.dir/'before.mountinfo').write_bytes(self.before)
        record(self.dir/'leaf-before.json',leaf_record(self.path,self.original))
    def event(self,name,**facts):
        self.events.append({'event':name,'monotonicNS':time.monotonic_ns(),**facts})
        record(self.dir/'events.json',self.events)
    def observe(self,live):
        rows=until(lambda: related(snapshot(),self.path),live,30)
        need(len(rows)==1,'mount stack'); row=rows[0]; f=row.split(); i=f.index('-')
        need(f[4]==str(self.path) and f[i+1]=='fuse' and re.fullmatch(r'mcpfs-[0-9a-f-]{36}',f[i+2]),'mount identity')
        need(set(f[5].split(','))>={'ro','nosuid','nodev','noexec'},'mount flags')
        need(set(f[i+3].split(','))>={'default_permissions',f'user_id={os.geteuid()}',f'group_id={os.getegid()}'},'superblock flags')
        need(f[3]=='/' and not set(f[i+3].split(','))&{'allow_other','allow_root'},'unexpected root/access policy')
        need(i==6,'unexpected propagation/optional mount fields')
        need(all(r.split()[0]!=f[0] and f[i+2] not in r.split() for r in self.before.decode().splitlines()),'mount identity already present')
        self.mount=(f[0],f[i+2]); (self.dir/'mounted.mountinfo').write_text(row+'\n')
        self.event('mount-observed',mountID=f[0],source=f[i+2])
    def finish(self):
        after=snapshot(); (self.dir/'after.mountinfo').write_bytes(after)
        need(not related(after,self.path),'residual mount path')
        if self.mount:
            mid,source=self.mount; need(all(r.split()[0]!=mid and source not in r.split() for r in after.decode().splitlines()),'residual mount identity')
        s=self.path.stat(); record(self.dir/'leaf-after.json',leaf_record(self.path,s))
        need((s.st_dev,s.st_ino)==(self.original.st_dev,self.original.st_ino),'original leaf not restored')
        self.event('cleanup-verified',mountAbsent=True,originalLeafRestored=True)
        self.path.rmdir(); self.parent.rmdir()
    def hold(self):
        (self.dir/'hold.mountinfo').write_bytes(snapshot())
        failure=sys.exc_info()[1]
        self.event('case-hold',reason=str(failure) if failure else 'incomplete witness',retainedPath=str(self.parent))
        print('HOLD retained '+str(self.parent),flush=True)


def argv(a,port,case):
    return [str(a.runtime),'mount','--experimental-native',f'http://127.0.0.1:{port}/mcp',str(case.path),'--resources','--tools']


def fixture(a,case,mode,env,hold=False):
    f=(case.dir/'fixture.log').open('wb')
    proc=subprocess.Popen([str(a.fixture),mode]+(['--hold-read'] if hold else []),env=env,stdin=subprocess.PIPE,stdout=f,stderr=subprocess.STDOUT)
    f.close()
    return proc


def port_of(case,proc):
    m=until(lambda: re.search(r'^FIXTURE_READY port=(\d+)$',(case.dir/'fixture.log').read_text(),re.M),lambda:proc.poll() is None,15)
    port=int(m.group(1)); need(1<=port<=65535,'invalid fixture port'); return port


def receipt(case,stop,prepared,discovered):
    log=(case.dir/'runtime.log').read_text().replace('\r','')
    suffix=f'acquired=1 discovered={discovered} prepared={str(prepared).lower()} retired={str(prepared).lower()} closed=1 finalized={str(prepared).lower()} cleanupFailures=0'
    expected=f'MCPFS_RUNTIME_RECEIPT stop={stop} {suffix}'
    need(log.splitlines().count(expected)==1 and 'HOLD' not in log,'runtime lifecycle receipt mismatch')


def stop_owned(proc, graceful=False):
    if proc is None: return None
    if proc.poll() is not None: return {'pid':proc.pid,'exit':proc.returncode,'joined':True}
    if graceful and proc.stdin and not proc.stdin.closed: proc.stdin.close()
    else: proc.terminate()
    try: proc.wait(timeout=30)
    except subprocess.TimeoutExpired: print('HOLD owned process did not join: '+str(proc.pid),flush=True)
    return {'pid':proc.pid,'exit':proc.returncode,'joined':proc.returncode is not None}


def discovery(a,evidence,env):
    case=Case(evidence,'discovery-SIGTERM'); proc=None; ok=False
    try:
        with socket.socket() as listener:
            listener.bind(('127.0.0.1',0)); listener.listen(1); listener.settimeout(10)
            with (case.dir/'runtime.log').open('wb') as log:
                proc=subprocess.Popen(argv(a,listener.getsockname()[1],case),env=env,stdin=subprocess.DEVNULL,stdout=log,stderr=subprocess.STDOUT)
                conn,_=listener.accept()
                with conn:
                    conn.settimeout(3); raw=b''
                    while b'\r\n\r\n' not in raw and len(raw)<65536:
                        part=conn.recv(4096); need(part,'discovery request EOF'); raw+=part
                    headers=raw.split(b'\r\n\r\n',1)[0].lower()
                    need(b'mcp-method: server/discover' in headers.split(b'\r\n'),'not actual discovery request')
                    (case.dir/'discovery-request.bin').write_bytes(raw)
                    need(proc.poll() is None and not related(snapshot(),case.path),'premature mount or exit')
                    case.event('discovery-request-held',runtimePID=proc.pid,mountAbsent=True)
                    proc.send_signal(signal.SIGTERM); code=proc.wait(timeout=15)
            record(case.dir/'process-exits.json',{'runtime':code}); need(code==130,'discovery cancellation exit')
            receipt(case,'cancelled',False,0); case.finish(); ok=True
    finally:
        record(case.dir/'owned-processes.json',{'runtime':stop_owned(proc)})
        if not ok: case.hold()


DENY='''import errno,os,sys,json
results={}
for key,path,flags in [('write',sys.argv[1],os.O_WRONLY),('create',sys.argv[2],os.O_WRONLY|os.O_CREAT|os.O_EXCL)]:
 try:
  fd=os.open(path,flags,0o600); os.close(fd); results[key]=0
 except OSError as e: results[key]=e.errno
print(json.dumps(results)); sys.exit(0 if all(x in (errno.EROFS,errno.EACCES,errno.EPERM) for x in results.values()) else 1)
'''


def terminal_case(a,evidence,env,mode,label):
    case=Case(evidence,label); fx=term=None; terminal_result=None; ok=False
    try:
        fx=fixture(a,case,mode,env); port=port_of(case,fx)
        term=Terminal(argv(a,port,case),env,case.dir/'runtime.log')
        case.observe(lambda:term.poll() is None)
        resource=case.path/'resources/resource/demo/text'
        denied=subprocess.run(['/usr/bin/python3','-B','-c',DENY,str(resource),str(case.path/'must-not-create')],env=ENV,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=10)
        (case.dir/'write-denial.log').write_bytes(denied.stdout); need(denied.returncode==0,'physical write/create not denied')
        with (case.dir/'read.bin').open('wb') as out:
            read=subprocess.run(['/usr/bin/cat','--',str(resource)],env=ENV,stdout=out,stderr=subprocess.PIPE,timeout=15)
        need(read.returncode==0 and (case.dir/'read.bin').read_bytes()==b'Hello MCPFS','physical read failed')
        attrs=termios.tcgetattr(term.fd)
        record(case.dir/'pty.json',{'pid':term.pid,'foregroundPGID':os.tcgetpgrp(term.fd),'signal':'terminal VINTR',
            'isig':bool(attrs[3]&termios.ISIG),'echo':bool(attrs[3]&termios.ECHO),
            'vintr':attrs[6][termios.VINTR] if isinstance(attrs[6][termios.VINTR],int) else attrs[6][termios.VINTR][0]})
        case.event('terminal-vintr',runtimePID=term.pid,foregroundPGID=os.tcgetpgrp(term.fd))
        term.ctrl_c(); rc=term.wait(30)
        terminal_result={'pid':term.pid,'exit':rc,'joined':True}
        term.close(); term=None
        need(rc==130,'terminal signal exit'); receipt(case,'cancelled',True,1)
        fx.stdin.close(); fc=fx.wait(timeout=15)
        record(case.dir/'process-exits.json',{'runtime':rc,'fixture':fc,'reader':read.returncode,'writeProbe':denied.returncode})
        need(fc==0 and 'FIXTURE_JOIN reads=1 calls=0 connections=0 requests=0' in (case.dir/'fixture.log').read_text(),'fixture join')
        case.finish(); ok=True
    finally:
        if term is not None:
            term.terminate()
            try: term.wait(30)
            except subprocess.TimeoutExpired: print('HOLD owned PTY runtime not joined',flush=True)
            terminal_result={'pid':term.pid,'exit':term.code,'joined':term.code is not None}
            term.close()
        record(case.dir/'owned-processes.json',{'runtime':terminal_result,'fixture':stop_owned(fx,True)})
        if not ok: case.hold()


def loss(a,evidence,env,mode):
    case=Case(evidence,mode+'-provider-loss'); fx=runtime=reader=None; ok=False
    try:
        fx=fixture(a,case,mode,env,True); port=port_of(case,fx)
        with (case.dir/'runtime.log').open('wb') as log,(case.dir/'read.bin').open('wb') as out,(case.dir/'reader.stderr').open('wb') as err:
            runtime=subprocess.Popen(argv(a,port,case),env=env,stdin=subprocess.DEVNULL,stdout=log,stderr=subprocess.STDOUT)
            case.observe(lambda:runtime.poll() is None)
            reader=subprocess.Popen(['/usr/bin/cat','--',str(case.path/'resources/resource/demo/text')],env=ENV,stdout=out,stderr=err)
            until(lambda: (case.dir/'fixture.log').read_text().splitlines().count('FIXTURE_READ_ENTERED')==1,lambda:fx.poll() is None and runtime.poll() is None and reader.poll() is None,8)
            need(fx.poll() is None and reader.poll() is None and runtime.poll() is None,'read not active at fault')
            case.event('provider-entered-read-held',fixturePID=fx.pid,runtimePID=runtime.pid,readerPID=reader.pid,readBytes=(case.dir/'read.bin').stat().st_size)
            need((case.dir/'read.bin').stat().st_size==0,'provider released bytes before fault')
            # Exact owned synthetic fixture PID, no signal to arbitrary servers.
            fx.kill(); fc=fx.wait(timeout=5); rr=reader.wait(timeout=20); rc=runtime.wait(timeout=30)
            case.event('fault-outcomes-joined',fixtureExit=fc,readerExit=rr,runtimeExit=rc)
        record(case.dir/'process-exits.json',{'fixture':fc,'reader':rr,'runtime':rc,'providerEntryObserved':True,'fixtureCrashNotGracefulJoin':True})
        need(fc==-signal.SIGKILL and rr!=0 and rc==74 and (case.dir/'read.bin').read_bytes()==b'','fault outcome')
        need((case.dir/'fixture.log').read_text().splitlines().count('FIXTURE_READ_ENTERED')==1,'provider entry count')
        receipt(case,'sessionEnded(0)',True,1); case.finish(); ok=True
    finally:
        record(case.dir/'owned-processes.json',{'reader':stop_owned(reader),'runtime':stop_owned(runtime),'fixture':stop_owned(fx,True)})
        if not ok: case.hold()


def selftest():
    with tempfile.TemporaryDirectory() as d:
        log=P(d)/'runtime.log'
        expected='MCPFS_RUNTIME_RECEIPT stop=cancelled acquired=1 discovered=1 prepared=true retired=true closed=1 finalized=true cleanupFailures=0'
        code='import signal,sys,time; line='+repr(expected)+'; signal.signal(signal.SIGINT,lambda *_:(print(line,flush=True),sys.exit(130))); print("READY",flush=True); time.sleep(10)'
        term=Terminal([sys.executable,'-c',code],dict(os.environ),log)
        try:
            until(lambda: (term.drain() or b'READY' in log.read_bytes()),lambda:term.poll() is None,3)
            term.ctrl_c(); need(term.wait(3)==130,'PTY control')
        finally:
            term.terminate(); term.wait(5); term.close()
        case=argparse.Namespace(dir=P(d))
        receipt(case,'cancelled',True,1)
        valid=log.read_text()
        for bad in (valid+expected+'\n', valid.replace(expected,''), valid.replace('closed=1','closed=0'), valid+'BROKER_HOLD\n'):
            log.write_text(bad)
            try: receipt(case,'cancelled',True,1)
            except RuntimeError: pass
            else: raise RuntimeError('invalid lifecycle receipt accepted')
        # Exec failure must exit the forked child, never resume its supervisor.
        term=Terminal(['/no/such/q3-runtime'],ENV,P(d)/'exec-failure.log')
        try: need(term.wait(3)==127,'failed exec child did not exit')
        finally:
            term.terminate(); term.wait(5); term.close()
    print('Q3_NEGATIVE_HARNESS_SELFTEST_PASS cases=6; SYNTHETIC_RECEIPTS_AND_REAL_PTY; NO_FUSE')


def main():
    p=argparse.ArgumentParser(); p.add_argument('--selftest',action='store_true'); p.add_argument('--execute',action='store_true'); p.add_argument('--host-window-confirmed',action='store_true'); p.add_argument('--source-review-confirmed',action='store_true')
    for key in ('runtime','fixture','stage','evidence-dir'): p.add_argument('--'+key,type=P)
    for key in ('runtime-sha256','fixture-sha256','helper-sha256','stage-manifest-sha256'): p.add_argument('--'+key)
    a=p.parse_args()
    if a.selftest: selftest(); return 0
    need(a.execute and a.host_window_confirmed and a.source_review_confirmed,'explicit scope and host approval required')
    need(os.getuid()==os.geteuid()!=0 and os.getgid()==os.getegid(),'non-root required')
    need(subprocess.check_output(['/usr/bin/findmnt','-n','-o','PROPAGATION','-T','/tmp'],env=ENV).strip()==b'private','private mount propagation required')
    need(stat.S_ISCHR(P('/dev/fuse').lstat().st_mode) and os.access('/dev/fuse',os.R_OK|os.W_OK),'FUSE unavailable')
    need(all(x is not None for x in (a.runtime,a.fixture,a.stage,a.evidence_dir)) and all(x and re.fullmatch('[0-9a-f]{64}',x) for x in (a.runtime_sha256,a.fixture_sha256,a.helper_sha256,a.stage_manifest_sha256)),'artifact arguments')
    verified(a.runtime,a.runtime_sha256,True); verified(a.fixture,a.fixture_sha256,True); verified(P('/usr/bin/fusermount3'),a.helper_sha256,True)
    names=stage_inventory(a.stage,a.stage_manifest_sha256)
    lib=a.stage/'lib'; env={**ENV,'LD_LIBRARY_PATH':str(lib)}
    a.evidence_dir.mkdir(mode=0o700,parents=False,exist_ok=False)
    record(a.evidence_dir/'artifact-arguments.json',{'runtime':str(a.runtime),'runtimeSHA256':a.runtime_sha256,'fixture':str(a.fixture),'fixtureSHA256':a.fixture_sha256,'helperSHA256':a.helper_sha256,'libraryDir':str(lib),'stageManifestSHA256':a.stage_manifest_sha256,'mountNamespace':os.readlink('/proc/self/ns/mnt')})
    before=loader(a,names,env); record(a.evidence_dir/'loader-before.json',before)
    discovery(a,a.evidence_dir,env); print('Q3_CASE_PASS discovery-SIGTERM',flush=True)
    for mode in ('json','sse'):
        terminal_case(a,a.evidence_dir,env,mode,mode+'-pty-readonly'); print('Q3_CASE_PASS '+mode+'-pty-readonly',flush=True)
        loss(a,a.evidence_dir,env,mode); print('Q3_CASE_PASS '+mode+'-provider-loss',flush=True)
        terminal_case(a,a.evidence_dir,env,mode,mode+'-fresh-recovery'); print('Q3_CASE_PASS '+mode+'-fresh-recovery',flush=True)
    verified(a.runtime,a.runtime_sha256,True); verified(a.fixture,a.fixture_sha256,True); verified(P('/usr/bin/fusermount3'),a.helper_sha256,True)
    need(stage_inventory(a.stage,a.stage_manifest_sha256)==names,'stage inventory drift')
    after=loader(a,names,env); record(a.evidence_dir/'loader-after.json',after); need(before['dependencies']==after['dependencies'],'loader drift')
    print('Q3_NATIVE_NEGATIVE_MATRIX_PASS cases=7; CROSS_UID_AND_PHYSICAL_HELPER_PHASE_NOT_RUN'); return 0


if __name__=='__main__':
    try: sys.exit(main())
    except (OSError,RuntimeError,subprocess.SubprocessError,KeyboardInterrupt) as e:
        print('Q3_NATIVE_HOLD: '+str(e),file=sys.stderr,flush=True); sys.exit(2)

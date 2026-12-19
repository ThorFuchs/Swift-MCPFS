#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Wave 1 R2. Real SDK server, exported observer build and physical FUSE only.
One attempt per case. Driver timeouts are test bounds, not product deadlines.
"""
import argparse
import importlib.util
import json
import os
import pathlib
import re
import select
import signal
import stat
import subprocess
import sys
import time

P=pathlib.Path
URI='resource://demo/text'
SCRIPT=P(__file__).resolve()
ENV={'PATH':'/usr/bin:/bin','LC_ALL':'C'}
MODES={'host-cap-update':(30000,4000),'server-ttl':(2500,6000),'zero-ttl':(0,4000),
       'pending-update':(30000,4000),'owner-stop':(30000,4000),'catalog':(30000,4000),
       'disconnect':(30000,4000),'quiet-update':(30000,4000)}


def need(condition, reason):
    if not condition: raise RuntimeError(reason)


def hold_file(path):
    # Separate owned child so open/pread cannot block the referee. A retained fd
    # is intentionally reused, not replaced with a second open to fake stability.
    fd=os.open(path,os.O_RDONLY|os.O_CLOEXEC|os.O_NOFOLLOW)
    try:
        for raw in sys.stdin.buffer:
            if raw==b'close\n': return 0
            need(raw==b'read\n','reader command')
            value=os.pread(fd,128,0)
            need(re.fullmatch(rb'version-[1-9][0-9]{0,2}',value) is not None,'reader bytes')
            need(os.pread(fd,1,len(value))==b'','unexpected trailing bytes')
            sys.stdout.buffer.write(value+b'\n'); sys.stdout.buffer.flush()
        return 0
    finally: os.close(fd)


class PipeReader:
    def __init__(self, path):
        self.proc=subprocess.Popen(['/usr/bin/python3','-B',str(SCRIPT),'--hold-file',str(path)],
            env=ENV,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,bufsize=0)
        self.buffer=b''
    def read(self,timeout=2):
        self.proc.stdin.write(b'read\n'); self.proc.stdin.flush()
        end=time.monotonic()+timeout
        while b'\n' not in self.buffer:
            remaining=end-time.monotonic(); need(remaining>0,'held reader deadline')
            ready,_,_=select.select([self.proc.stdout],[],[],remaining)
            need(ready,'held reader deadline')
            chunk=os.read(self.proc.stdout.fileno(),128); need(chunk,'held reader EOF')
            self.buffer+=chunk; need(len(self.buffer)<=128,'held reader bound')
        value,self.buffer=self.buffer.split(b'\n',1)
        need(re.fullmatch(rb'version-[1-9][0-9]{0,2}',value) is not None,'held read identity')
        return value
    def close(self):
        if self.proc.poll() is None:
            self.proc.stdin.write(b'close\n'); self.proc.stdin.close()
        rc=self.proc.wait(timeout=3)
        need(rc==0 and self.proc.stderr.read(1024)==b'' and self.buffer==b'','held reader join')
        return rc


def seq(value):
    m=re.fullmatch(rb'version-([1-9][0-9]{0,2})',value)
    need(m is not None and 1<=int(m[1])<=128,'provider sequence bytes')
    return int(m[1])


class Control:
    def __init__(self,q,case,fixture): self.q=q; self.case=case; self.fixture=fixture; self.id=0; self.journal=[]
    def send(self,cmd,timeout=1.5):
        self.id+=1; tag=self.id
        need(self.fixture.poll() is None,'fixture ended before control')
        start=time.monotonic_ns()
        self.fixture.stdin.write(f'{cmd} {tag}\n'.encode()); self.fixture.stdin.flush()
        pattern=(rf'^CACHE_CONTROL id={tag} {cmd} reads=(\d+) subscriptions=(\d+)$' if cmd!='stop' else rf'^CACHE_CONTROL id={tag} stop$')
        def result():
            raw=(self.case.dir/'fixture.log').read_bytes(); need(len(raw)<=65536,'fixture output budget')
            matches=re.findall(pattern,raw.decode(),re.M); need(len(matches)<=1,'duplicate control receipt')
            return (matches[0],) if matches else None
        (match,)=self.q.until(result,lambda:self.fixture.poll() is None,timeout)
        end=time.monotonic_ns()
        row={'id':tag,'command':cmd,'sentNS':start,'receivedNS':end}
        if cmd!='stop': row.update(reads=int(match[0]),subscriptions=int(match[1]))
        self.journal.append(row); self.q.record(self.case.dir/'controls.json',self.journal)
        return row


class Observations:
    def __init__(self,q,case,path,control):
        self.q=q; self.case=case; self.path=path; self.control=control; self.reads=[]; self.children=[]
    def record(self,label,value,start,end,pid,same_fd=False):
        status=self.control.send('status')
        n=seq(value); need(status['reads']==n or same_fd,'provider counter / returned version mismatch')
        need(status['subscriptions']==1,'subscription ended before witness')
        index=len(self.reads)+1
        (self.case.dir/f'{index:03d}-{label}.bin').write_bytes(value)
        row={'index':index,'label':label,'version':n,'providerReads':status['reads'],'subscriptions':status['subscriptions'],
            'openOrReadStartNS':start,'readEndNS':end,'pid':pid,'sameFD':same_fd}
        self.reads.append(row); self.q.record(self.case.dir/'reads.json',self.reads)
        return row
    def open(self,label,keep=False):
        need(len(self.reads)<100,'read witness budget')
        start=time.monotonic_ns(); child=PipeReader(self.path); self.children.append(child)
        value=child.read(); end=time.monotonic_ns()
        row=self.record(label,value,start,end,child.proc.pid)
        if not keep: child.close()
        return row,child if keep else None
    def reread(self,label,child):
        start=time.monotonic_ns(); value=child.read(); end=time.monotonic_ns()
        return self.record(label,value,start,end,child.proc.pid,True)
    def warm(self):
        first,_=self.open('warm-origin')
        candidate,held=self.open('warm-held',keep=True)
        need(first['providerReads']==1,'first read sequence')
        assert_hit(first,candidate)
        return first,candidate,held
    def cleanup(self):
        result=[]
        for child in self.children:
            result.append(self.q.stop_owned(child.proc))
        self.q.record(self.case.dir/'readers-cleanup.json',result)
        return all(x['joined'] for x in result)


def assert_next(old,new):
    need(new['version']==old['version']+1 and new['providerReads']==old['providerReads']+1,'expected exactly one fresh provider read')


def assert_hit(old,new):
    need(new['version']==old['version'] and new['providerReads']==old['providerReads'],'expected cache hit without provider read')


def seen(case, token):
    raw=(case.dir/'runtime.log').read_bytes()
    need(len(raw)<=65536,'runtime log budget')
    count=raw.decode().splitlines().count('WATCH_'+token)
    need(count<=1,'duplicate observer '+token)
    return count == 1


def update(q,case,control,live):
    need(not seen(case,'UPDATED'),'notification preceded update command')
    row=control.send('update')
    need(row['reads']==1 and row['subscriptions']==1,'update publication state')
    q.until(lambda:seen(case,'UPDATED'),live,1.5)
    case.event('client-invalidated',controlID=row['id'])


def pending(q,case,obs,control,live):
    need(control.send('arm')['reads']==0,'barrier incorrectly armed')
    start=time.monotonic_ns()
    child=PipeReader(obs.path)
    obs.children.append(child)
    q.until(lambda:'CACHE_READ sequence=1' in (case.dir/'fixture.log').read_text().splitlines(),live,2)
    case.event('provider-blocked')
    update(q,case,control,live)
    need(control.send('release')['reads']==1,'pending provider count')
    value=child.read()
    old=obs.record('pending-origin',value,start,time.monotonic_ns(),child.proc.pid)
    new,_=obs.open('pending-fresh')
    assert_next(old,new)
    hit,_=obs.open('pending-hit')
    assert_hit(new,hit)
    retained=obs.reread('pending-held',child)
    need(retained['version']==1 and retained['providerReads']==2,'pending snapshot')
    child.close()
    case.event('pending-invalidation-observed')


def run_case(a,q,evidence,env,mode):
    ttl,cap=MODES[mode]; case=q.Case(evidence,mode)
    fixture=runtime=observations=None; ok=False
    try:
        with (case.dir/'fixture.log').open('xb') as log:
            fixture=subprocess.Popen([str(a.fixture),str(ttl)],env=env,stdin=subprocess.PIPE,stdout=log,stderr=subprocess.STDOUT)
        port=q.port_of(case,fixture)
        argv=[str(a.runtime),'mount','--experimental-native',f'http://127.0.0.1:{port}/mcp',str(case.path),'--resources','--watch-resource',URI,'--cache-ms',str(cap)]
        if mode=='catalog': argv.append('--watch-catalog')
        q.record(case.dir/'arguments.json',{'argv':argv,'serverTTLms':ttl,'hostCapms':cap,'transport':'sse','observer':'W1-R2'})
        with (case.dir/'runtime.log').open('xb') as log:
            started=time.monotonic_ns()
            runtime=subprocess.Popen(argv,env=env,stdin=subprocess.DEVNULL,stdout=log,stderr=subprocess.STDOUT)
        case.observe(lambda: fixture.poll() is None and runtime.poll() is None)
        live=lambda: fixture.poll() is None and runtime.poll() is None
        control=Control(q,case,fixture)
        q.until(lambda:seen(case,'ACK'),live,5)
        need(seen(case,'LISTEN'),'actual listen missing')
        case.event('client-ack-observed')
        status=control.send('status')
        need(status['subscriptions']==1 and status['reads']==0,'post-ack state')
        if mode=='quiet-update':
            # Start after seeing the ACK and the zero-read subscription receipt.
            deadline=time.monotonic_ns()+30_000_000_000
            while time.monotonic_ns()<deadline:
                need(live() and seen(case,'LISTEN') and not seen(case,'UPDATED'),'quiet watch changed')
                time.sleep(.025)
            case.event('quiet-complete')
            status=control.send('status')
            need(status['subscriptions']==1 and status['reads']==0,'quiet watch state')
        path=case.path/'resources/resource/demo/text'
        observations=Observations(q,case,path,control)
        if mode=='pending-update':
            pending(q,case,observations,control,live)
        elif mode=='zero-ttl':
            previous,_=observations.open('zero-first')
            need(previous['providerReads']==1,'zero TTL first read count')
            for i in range(2):
                row,_=observations.open('zero-fresh'); assert_next(previous,row); previous=row
            case.event('zero-ttl-uncached',reads=previous['providerReads'])
        else:
            original,old,held=observations.warm()
            case.event('cache-hit-proven',providerReads=old['providerReads'])
            if mode in ('host-cap-update','quiet-update'):
                # Deadline from earliest possible publication; fresh result MUST
                # arrive before this boundary, otherwise update != TTL evidence.
                early=original['openOrReadStartNS']+cap*1_000_000-200_000_000
                need(time.monotonic_ns()<early,'insufficient pre-expiry window')
                update(q,case,control,live)
                fresh,_=observations.open('update-observation')
                assert_next(old,fresh)
                need(fresh['readEndNS']<early,'fresh read not proven before TTL expiry')
                unchanged=observations.reread('old-fd-after-update',held)
                need(unchanged['version']==old['version'] and unchanged['providerReads']==fresh['providerReads'] and unchanged['pid']==old['pid'],'immutable old open snapshot')
                held.close()
                immediate,_=observations.open('post-update-hit'); assert_hit(fresh,immediate)
                case.event('notification-invalidated-before-expiry',earlyBoundaryNS=early,observedFreshNS=fresh['readEndNS'])
                if mode=='host-cap-update':
                    # No additional notification. Wait past the latest possible
                    # publication time + local cap, but still before server TTL.
                    end_ns=fresh['readEndNS']+cap*1_000_000+150_000_000
                    while time.monotonic_ns()<end_ns:
                        need(runtime.poll() is None and fixture.poll() is None,'retired before host cap witness'); time.sleep(.025)
                    expired,_=observations.open('host-cap-expired'); assert_next(fresh,expired)
                    need(expired['openOrReadStartNS']>=end_ns and expired['readEndNS']<fresh['openOrReadStartNS']+ttl*1_000_000,'host cap not isolated from server TTL')
                    case.event('host-cap-expiry-proven',providerReads=expired['providerReads'])
            elif mode=='server-ttl':
                held.close()
                end_ns=original['readEndNS']+ttl*1_000_000+150_000_000
                while time.monotonic_ns()<end_ns:
                    need(runtime.poll() is None and fixture.poll() is None,'retired before server TTL witness'); time.sleep(.025)
                expired,_=observations.open('server-ttl-expired'); assert_next(old,expired)
                need(expired['openOrReadStartNS']>=end_ns and expired['readEndNS']<original['openOrReadStartNS']+cap*1_000_000,'server TTL not isolated from host cap')
                case.event('server-ttl-expiry-proven',providerReads=expired['providerReads'])
            else:
                held.close()
        expected=observations.reads[-1]['providerReads']
        explicit=mode not in ('owner-stop','disconnect','catalog')
        need(live(),'premature retirement')
        if mode=='owner-stop':
            case.event('owner-stop-requested',pid=runtime.pid)
            runtime.send_signal(signal.SIGTERM)
        elif mode=='disconnect':
            # Deliberately lose only this case's owned loopback peer.
            case.event('peer-loss-requested',pid=fixture.pid)
            fixture.kill()
            fc=fixture.wait(timeout=3)
            need(fc==-signal.SIGKILL,'peer exit attribution')
            fixture.stdin.close()
        else:
            final=control.send('close' if explicit else 'catalog')
            need(final['reads']==expected,'unexpected provider read at retirement')
            case.event('server-subscription-close-requested' if explicit else 'catalog-published')
        rc=runtime.wait(timeout=16)
        elapsed=time.monotonic_ns()-started
        need(rc==(130 if mode=='owner-stop' else 74),'watch retirement exit')
        log=(case.dir/'runtime.log').read_text().splitlines()
        reasons=[line.split()[1][5:] for line in log if line.startswith('MCPFS_RUNTIME_RECEIPT stop=')]
        allowed=['cancelled'] if mode=='owner-stop' else ['monitorFailed(0)','sessionEnded(0)']
        need(len(reasons)==1 and reasons[0] in allowed,'watch retirement reason')
        q.receipt(case,reasons[0],True,1)
        case.event('runtime-joined',exit=rc,reason=reasons[0])
        q.record(case.dir/'runtime-exit.json',{'exit':rc,'reason':reasons[0],'elapsedNS':elapsed,'explicitServerClose':explicit})
        if mode!='disconnect':
            control.send('stop')
            fixture.stdin.close()
            fc=fixture.wait(timeout=15)
        lines=(case.dir/'fixture.log').read_text().splitlines()
        if mode!='disconnect':
            need(fc==0 and lines.count(f'CACHE_FIXTURE_JOIN reads={expected} connections=0 requests=0 subscriptions=0 active=0 leases=0')==1,'fixture join/counter receipt')
        entered=[int(m[1]) for line in lines if (m:=re.fullmatch(r'CACHE_READ sequence=(\d+)',line))]
        need(entered==list(range(1,expected+1)),'provider entry receipt mismatch')
        need(observations.cleanup(),'reader cleanup')
        case.finish(); need((case.dir/'before.mountinfo').read_bytes()==(case.dir/'after.mountinfo').read_bytes(),'mount table restoration')
        q.record(case.dir/'process-exits.json',{'runtime':rc,'fixture':fc,'providerReads':expected,'explicitOpens':sum(not x['sameFD'] for x in observations.reads),'sameFDReads':sum(x['sameFD'] for x in observations.reads)})
        ok=True
    finally:
        if observations is not None and not ok: observations.cleanup()
        q.record(case.dir/'owned-processes.json',{'runtime':q.stop_owned(runtime),'fixture':q.stop_owned(fixture,True)})
        if not ok: case.hold()


def selftest():
    need(seq(b'version-1')==1 and seq(b'version-128')==128,'sequence controls')
    for value in (b'version-0',b'version-129',b'version-01',b'wrong',b'version-1\n'):
        try: seq(value)
        except RuntimeError: pass
        else: raise RuntimeError('invalid payload admitted')
    a={'version':1,'providerReads':1}; b={'version':2,'providerReads':2}
    assert_hit(a,a); assert_next(a,b)
    for fn,x,y in [(assert_hit,a,b),(assert_next,a,a),(assert_next,a,{'version':3,'providerReads':3})]:
        try: fn(x,y)
        except RuntimeError: pass
        else: raise RuntimeError('invalid provider transition admitted')
    # Exercise the actual subprocess retained descriptor mechanism on an ordinary
    # file. This is explicitly not a FUSE or cache semantic witness.
    import tempfile
    with tempfile.TemporaryDirectory() as d:
        path=P(d)/'data'; path.write_bytes(b'version-1')
        reader=PipeReader(path)
        try:
            need(reader.read()==b'version-1','reader first')
            replacement=P(d)/'replacement'; replacement.write_bytes(b'version-2'); os.replace(replacement,path)
            need(reader.read()==b'version-1' and path.read_bytes()==b'version-2','retained descriptor control')
            reader.close()
        finally:
            if reader.proc.poll() is None: reader.proc.terminate(); reader.proc.wait(timeout=3)
    print('W1_R2_READER_SELFTEST_PASS; NO_FUSE')


def main():
    if sys.argv[1:]==['selftest']: selftest(); return 0
    if len(sys.argv)==3 and sys.argv[1]=='--hold-file': return hold_file(sys.argv[2])
    from audit import audit_case
    ap=argparse.ArgumentParser()
    ap.add_argument('--quiet-policy-confirmed',action='store_true')
    ap.add_argument('--reviewed-loader',type=P,required=True)
    ap.add_argument('--host-window-confirmed',action='store_true')
    for key in ('source','runtime','fixture','stage','evidence-dir'): ap.add_argument('--'+key,type=P,required=True)
    for key in ('runtime-sha256','fixture-sha256','helper-sha256','stage-manifest-sha256'): ap.add_argument('--'+key,required=True)
    ap.add_argument('--execute',action='store_true'); a=ap.parse_args()
    need(a.execute and a.host_window_confirmed and os.uname().machine=="aarch64" and os.getuid()==os.geteuid()!=0 and os.getgid()==os.getegid(),'explicit non-root execution required')
    need(subprocess.check_output(['/usr/bin/findmnt','-n','-o','PROPAGATION','-T','/tmp'],env=ENV).strip()==b'private','private propagation required')
    need(stat.S_ISCHR(P('/dev/fuse').lstat().st_mode) and os.access('/dev/fuse',os.R_OK|os.W_OK),'FUSE unavailable')
    spec=importlib.util.spec_from_file_location('q3',a.source/'Experimental/MCPFilesystemRuntime/Tools/qualify-negative.py'); q=importlib.util.module_from_spec(spec); spec.loader.exec_module(q)
    for path,digest in ((a.runtime,a.runtime_sha256),(a.fixture,a.fixture_sha256),(P('/usr/bin/fusermount3'),a.helper_sha256)):
        q.need(re.fullmatch('[0-9a-f]{64}',digest) is not None,'hash shape'); q.verified(path,digest,True)
    names=q.stage_inventory(a.stage,a.stage_manifest_sha256); env={**ENV,'LD_LIBRARY_PATH':str(a.stage/'lib')}
    a.evidence_dir.mkdir(mode=0o700,parents=False,exist_ok=False)
    before=q.loader(a,names,env); q.record(a.evidence_dir/'loader-before.json',before)
    need(before['dependencies']==json.loads(a.reviewed_loader.read_bytes())['dependencies'],'loader admission')
    modes=[m for m in MODES if m!='quiet-update' or a.quiet_policy_confirmed]
    for mode in modes:
        run_case(a,q,a.evidence_dir,env,mode)
        result=audit_case(a.evidence_dir/mode)
        q.record(a.evidence_dir/(mode+'.json'),result)
        print('W1_R2_CASE_PASS '+mode,flush=True)
    after=q.loader(a,names,env); q.record(a.evidence_dir/'loader-after.json',after)
    need(before['dependencies']==after['dependencies'] and q.stage_inventory(a.stage,a.stage_manifest_sha256)==names,'loader/stage drift')
    for path,digest in ((a.runtime,a.runtime_sha256),(a.fixture,a.fixture_sha256),(P('/usr/bin/fusermount3'),a.helper_sha256)): q.verified(path,digest,True)
    print(f'W1_R2_WATCH_COMPLETE cases={len(modes)}',flush=True); return 0

if __name__=='__main__':
    try: sys.exit(main())
    except (Exception,KeyboardInterrupt) as error: print('W1_R2_WATCH_HOLD: '+str(error),file=sys.stderr,flush=True); sys.exit(2)

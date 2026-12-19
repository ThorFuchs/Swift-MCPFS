# SPDX-License-Identifier: Apache-2.0
"""Synthetic referee controls. Never run a mount or retain simulated receipts."""
import json
from pathlib import Path
import tempfile
import unittest
from audit import audit_case, CLOCKS, NS, URI


def simulate(root, mode, *, late=False, early=False):
    path = root / mode
    path.mkdir()
    def write(name,obj):
        (path/(name+'.json')).write_text(json.dumps(obj))
    now=0
    def tick(ms=1):
        nonlocal now
        now+=ms*NS
        return now
    events,controls,rows,fixture,readers=[],[],[],['FIXTURE_READY port=4444'],[]
    def event(tag,**extra):
        events.append(dict(event=tag,monotonicNS=tick(),**extra))
    def control(action,n):
        c=dict(id=len(controls)+1,command=action,sentNS=tick(),receivedNS=tick())
        line=f"CACHE_CONTROL id={c['id']} {action}"
        if action!='stop':
            c.update(reads=n,subscriptions=1)
            line+=f' reads={n} subscriptions=1'
        fixture.append(line)
        controls.append(c)
        return c['id']
    def provider(n):
        fixture.append(f'CACHE_READ sequence={n}')
    def observe(label,version,count=None,start=None):
        if count is None:
            count=version
        same=count!=version
        if not same:
            readers.append(dict(pid=len(readers)+10,exit=0,joined=True))
        pid=readers[(0 if mode=='pending-update' else 1) if same else -1]['pid']
        i=len(rows)+1
        rows.append(dict(index=i,label=label,version=version,providerReads=count,subscriptions=1,
                         openOrReadStartNS=start or tick(),readEndNS=tick(),pid=pid,sameFD=same))
        (path/f'{i:03d}-{label}.bin').write_bytes(f'version-{version}'.encode())
        control('status',count)
    point='/tmp/synthetic/mnt'
    source='mcpfs-00000000-0000-0000-0000-000000000000'
    for phase in ('before','after'):
        (path/(phase+'.mountinfo')).write_text('2 1 0:9 / / rw - tmpfs tmpfs rw\n')
        write('leaf-'+phase,dict(mode='0o700',path=point,uid=1000,gid=1000,ino=10,dev=20))
    (path/'mounted.mountinfo').write_text(f'3 2 0:1 / {point} ro,noexec,nosuid,nodev - fuse {source} ro,default_permissions,user_id=1000,group_id=1000\n')
    ttl,cap=CLOCKS[mode]
    args=['/synthetic/swift-mcpfs-native','mount','--experimental-native','http://127.0.0.1:4444/mcp',
          point,'--resources','--watch-resource',URI,'--cache-ms',str(cap)]
    if mode=='catalog':
        args.append('--watch-catalog')
    write('arguments',dict(serverTTLms=ttl,hostCapms=cap,observer='W1-R2',argv=args,transport='sse'))
    event('case-started',case=mode)
    event('mount-observed',mountID='3',source=source)
    log=['WATCH_LISTEN','WATCH_ACK']
    event('client-ack-observed')
    control('status',0)
    if mode=='quiet-update':
        tick(30000)
        event('quiet-complete')
        control('status',0)
    def update():
        event('client-invalidated',controlID=control('update',1))
        log.append('WATCH_UPDATED')
    if mode=='pending-update':
        control('arm',0)
        start=tick()
        provider(1)
        event('provider-blocked')
        update()
        control('release',1)
        observe('pending-origin',1,start=start)
        provider(2)
        observe('pending-fresh',2)
        observe('pending-hit',2)
        observe('pending-held',1,2)
        event('pending-invalidation-observed')
    elif mode=='zero-ttl':
        for n in range(1,4):
            provider(n)
            observe('zero-first' if n==1 else 'zero-fresh',n)
        event('zero-ttl-uncached',reads=3)
    else:
        provider(1)
        observe('warm-origin',1)
        observe('warm-held',1)
        event('cache-hit-proven',providerReads=1)
        if mode in ('host-cap-update','quiet-update'):
            update()
            if late:
                tick(4000)
            provider(2)
            observe('update-observation',2)
            observe('old-fd-after-update',1,2)
            observe('post-update-hit',2)
            event('notification-invalidated-before-expiry',earlyBoundaryNS=rows[0]['openOrReadStartNS']+3800*NS,
                  observedFreshNS=rows[2]['readEndNS'])
            if mode=='host-cap-update':
                tick(4200)
                provider(3)
                observe('host-cap-expired',3)
                event('host-cap-expiry-proven',providerReads=3)
        if mode=='server-ttl':
            tick(2200 if early else 2700)
            provider(2)
            observe('server-ttl-expired',2)
            event('server-ttl-expiry-proven',providerReads=2)
    n=rows[-1]['providerReads']
    rc,fc,reason=74,0,'monitorFailed(0)'
    if mode=='disconnect':
        fc=-9
        event('peer-loss-requested',pid=5)
        log+=['WATCH_THROW syntheticEOF','WATCH_ERROR syntheticEOF']
    elif mode=='owner-stop':
        rc,reason=130,'cancelled'
        event('owner-stop-requested',pid=4)
        log+=['WATCH_THROW CancellationError','WATCH_CANCELLED']
    elif mode=='catalog':
        control('catalog',n)
        event('catalog-published')
        log+=['WATCH_CATALOG','WATCH_THROW watchEnded','WATCH_ENDED']
    else:
        control('close',n)
        event('server-subscription-close-requested')
        log+=['WATCH_RETURN','WATCH_ENDED']
    event('runtime-joined',exit=rc,reason=reason)
    log.append(f'MCPFS_RUNTIME_RECEIPT stop={reason} acquired=1 discovered=1 prepared=true retired=true closed=1 finalized=true cleanupFailures=0')
    if fc==0:
        control('stop',0)
        fixture.append(f'CACHE_FIXTURE_JOIN reads={n} connections=0 requests=0 subscriptions=0 active=0 leases=0')
    event('cleanup-verified',mountAbsent=True,originalLeafRestored=True)
    (path/'fixture.log').write_text('\n'.join(fixture)+'\n')
    (path/'runtime.log').write_text('\n'.join(log)+'\n')
    write('controls',controls)
    write('events',events)
    write('reads',rows)
    write('readers-cleanup',readers)
    write('runtime-exit',dict(exit=rc,reason=reason,elapsedNS=now,explicitServerClose=mode not in ('owner-stop','disconnect','catalog')))
    write('owned-processes',dict(runtime=dict(pid=4,exit=rc,joined=True),fixture=dict(pid=5,exit=fc,joined=True)))
    write('process-exits',dict(runtime=rc,fixture=fc,providerReads=n,explicitOpens=len(readers),sameFDReads=len(rows)-len(readers)))
    return path


class Referee(unittest.TestCase):
    def test_synthetic_scenarios(self):
        with tempfile.TemporaryDirectory() as d:
            for mode in CLOCKS:
                with self.subTest(case=mode):
                    self.assertEqual(audit_case(simulate(Path(d),mode))['case'],mode)
        print('SYNTHETIC_REFEREE_ACCEPTED',len(CLOCKS))

    def test_causality(self):
        with tempfile.TemporaryDirectory() as d:
            with self.assertRaisesRegex(ValueError,'explained by expiry'):
                audit_case(simulate(Path(d),'quiet-update',late=True))
            with self.assertRaisesRegex(ValueError,'TTL isolation'):
                audit_case(simulate(Path(d),'server-ttl',early=True))
        print('SYNTHETIC_CLOCKS_REJECTED 2')

    def test_corruption(self):
        tests=[
            ('quiet-update','runtime.log','WATCH_ACK',''),
            ('quiet-update','runtime.log','WATCH_ACK','WATCH_ACK\nWATCH_ACK'),
            ('quiet-update','runtime.log','WATCH_LISTEN','WATCH_LISTEN\nWATCH_LISTEN'),
            ('quiet-update','runtime.log','WATCH_UPDATED','WATCH_ALL'),
            ('quiet-update','events.json','30006000000','29006000000'),
            ('quiet-update','003-update-observation.bin','version-2','version-1'),
            ('quiet-update','reads.json','"sameFD": true','"sameFD": false'),
            ('quiet-update','reads.json','"providerReads": 2','"providerReads": 3'),
            ('host-cap-update','events.json','"earlyBoundaryNS": 3806000000','"earlyBoundaryNS": 9906000000'),
            ('host-cap-update','readers-cleanup.json','"joined": true','"joined": false'),
            ('server-ttl','after.mountinfo','tmpfs','changed'),
            ('zero-ttl','leaf-after.json','"ino": 10','"ino": 11'),
            ('zero-ttl','mounted.mountinfo','noexec','exec'),
            ('owner-stop','runtime.log','stop=cancelled','stop=monitorFailed(0)'),
            ('owner-stop','events.json','"pid": 4','"pid": 5'),
            ('disconnect','runtime.log','WATCH_THROW syntheticEOF\nWATCH_ERROR syntheticEOF','WATCH_RETURN\nWATCH_ENDED'),
            ('disconnect','owned-processes.json','"exit": -9','"exit": 0'),
            ('catalog','runtime.log','WATCH_CATALOG',''),
            ('catalog','runtime.log','MCPFS_RUNTIME_RECEIPT','MCPFS_RUNTIME_RECEIPT\nMCPFS_RUNTIME_RECEIPT'),
            ('pending-update','events.json','provider-blocked','no-barrier'),
            ('pending-update','fixture.log','CACHE_READ sequence=2','CACHE_READ sequence=3'),
            ('pending-update','controls.json','"command": "release"','"command": "update"')]
        for mode,filename,old,new in tests:
            with self.subTest(mode=mode,file=filename,change=old), tempfile.TemporaryDirectory() as d:
                path=simulate(Path(d),mode)
                file=path/filename
                self.assertIn(old,file.read_text())
                file.write_text(file.read_text().replace(old,new,1))
                with self.assertRaises(ValueError):
                    audit_case(path)
        print('SYNTHETIC_REFEREE_REJECTED',len(tests))


if __name__=='__main__':
    unittest.main()

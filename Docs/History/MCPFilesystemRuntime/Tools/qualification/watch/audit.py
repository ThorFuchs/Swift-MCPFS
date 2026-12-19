# SPDX-License-Identifier: Apache-2.0
"""Offline reconciliation. No subprocess, mount, server or late retry."""
import json
import re
from pathlib import Path

NS = 1_000_000
CLOCKS = {'host-cap-update':(30000,4000), 'server-ttl':(2500,6000), 'zero-ttl':(0,4000),
          'quiet-update':(30000,4000), 'pending-update':(30000,4000), 'owner-stop':(30000,4000),
          'catalog':(30000,4000), 'disconnect':(30000,4000)}
WARM = [('warm-origin',1,1), ('warm-held',1,1)]
TARGETED = ['host-cap-update','quiet-update']
TERMINALS = {'catalog':'catalog-published','disconnect':'peer-loss-requested','owner-stop':'owner-stop-requested'}
URI = 'resource://demo/text'


def require(ok, message):
    if not ok:
        raise ValueError(message)


def exactly(rows, field, value):
    found = [r for r in rows if r[field] == value]
    require(len(found) == 1, 'expected exactly one ' + str(value))
    return found[0]


def check_observer(lines, mode):
    observed = [line for line in lines if line.startswith('WATCH_')]
    tags = [line.split()[0].removeprefix('WATCH_') for line in observed]
    prefix = ['LISTEN','ACK']
    if mode in TARGETED + ['pending-update']:
        prefix.append('UPDATED')
    if mode == 'catalog':
        prefix.append('CATALOG')
    require(tags[:len(prefix)] == prefix, 'listener/ack/notification order')
    tail = tags[len(prefix):]
    if mode == 'owner-stop':
        require(tail in (['THROW','CANCELLED'], ['THROW','ERROR'], ['RETURN','CANCELLED']),
                'owner cancellation attribution')
    elif mode == 'disconnect':
        # The HTTP layer may report EOF as return. In that case the SDK must
        # explicitly reject the missing terminal response.
        require(tail == ['THROW','ERROR'] or
                (tail == ['RETURN','ERROR'] and 'noResponse' in observed[-1]),
                'disconnect was not an abnormal terminal')
        require(not any('CancellationError' in x for x in observed), 'ambiguous peer loss')
    elif mode == 'catalog':
        require(tail == ['THROW','ENDED'] and 'watchEnded' in observed[-2], 'catalog terminal')
    else:
        require(tail == ['RETURN','ENDED'], 'explicit completion attribution')
    for line in observed:
        if line.startswith(('WATCH_THROW','WATCH_ERROR')):
            require(len(line.split(maxsplit=1)) == 2, 'missing raw error')
        else:
            require(line == line.split()[0], 'unexpected observer payload')
    require(lines.index(observed[-1]) < next(i for i,s in enumerate(lines) if s.startswith('MCPFS_RUNTIME_RECEIPT')),
            'lifecycle completed before observer')
    return observed


def verify_mount(path, events):
    before = (path/'before.mountinfo').read_bytes()
    require(before and before == (path/'after.mountinfo').read_bytes(), 'mount table drift')
    leaf = json.loads((path/'leaf-before.json').read_bytes())
    require(leaf == json.loads((path/'leaf-after.json').read_bytes()) and leaf['mode'] == '0o700', 'leaf drift')
    mounted = (path/'mounted.mountinfo').read_text().splitlines()
    require(len(mounted)==1, 'mount stack')
    fields = mounted[0].split()
    mount = exactly(events,'event','mount-observed')
    require(len(fields)==10 and fields[0]==mount['mountID'] and fields[3:5]==['/',leaf['path']]
            and fields[6:9]==['-','fuse',mount['source']] and re.fullmatch('mcpfs-[0-9a-f-]{36}',fields[8]),
            'mount identity')
    require({'ro','noexec','nosuid','nodev'} <= set(fields[5].split(',')), 'mount flags')
    options = set(fields[9].split(','))
    require({'default_permissions','user_id='+str(leaf['uid']),'group_id='+str(leaf['gid'])} <= options
            and not options & {'allow_root','allow_other'}, 'mount owner flags')
    require(all(row.split()[0]!=fields[0] and fields[8] not in row.split() and row.split()[4]!=leaf['path']
                for row in before.decode().splitlines()), 'mount not unique')
    require(events[-1]['event']=='cleanup-verified' and events[-1]['mountAbsent'] is True
            and events[-1]['originalLeafRestored'] is True, 'cleanup receipt')
    return leaf


def audit_case(path, *, historical=False):
    path = Path(path)
    mode = path.name
    require(mode in CLOCKS and (not historical or mode in ('host-cap-update','server-ttl','zero-ttl')), 'scenario')
    ttl,cap = CLOCKS[mode]
    def read(name):
        return json.loads((path/(name+'.json')).read_bytes())
    rows,ctls,events = read('reads'),read('controls'),read('events')
    def event(name):
        return exactly(events,'event',name)['monotonicNS']
    def cmd(name):
        return exactly(ctls,'command',name)
    require(events[0]['case']==mode and events[0]['event']=='case-started'
            and all(a['monotonicNS']<b['monotonicNS'] for a,b in zip(events,events[1:]))
            and len({e['event'] for e in events})==len(events)
            and not any('hold' in e['event'] for e in events), 'events/order')
    leaf = verify_mount(path, events)
    args = read('arguments')
    argv = args['argv']
    require((args['serverTTLms'],args['hostCapms'])==(ttl,cap) and args['transport']=='sse'
            and argv[1:3]==['mount','--experimental-native'] and Path(argv[0]).name=='swift-mcpfs-native'
            and re.fullmatch(r'http://127\.0\.0\.1:\d+/mcp',argv[3])
            and argv[4:]==[leaf['path'],'--resources','--watch-resource',URI,'--cache-ms',str(cap)]
            + (['--watch-catalog'] if mode=='catalog' else []), 'invocation')
    runtime = (path/'runtime.log').read_text().splitlines()
    fixture = (path/'fixture.log').read_text().splitlines()
    require([line for line in fixture if line.startswith('FIXTURE_READY')]==
            ['FIXTURE_READY port='+argv[3].split(':')[-1].split('/')[0]],'fixture binding')
    require(not any('HOLD' in x for x in fixture+runtime), 'HOLD in logs')
    require(historical or args.get('observer')=='W1-R2','wrong observer')
    measured = [] if historical else check_observer(runtime,mode)
    expected = WARM.copy()
    if mode in TARGETED:
        if historical:
            expected += [('update-observation',1,1)]
        expected += [('update-observation',2,2),('old-fd-after-update',1,2),('post-update-hit',2,2)]
        if mode=='host-cap-update':
            expected += [('host-cap-expired',3,3)]
    elif mode=='pending-update':
        expected = [('pending-origin',1,1),('pending-fresh',2,2),('pending-hit',2,2),('pending-held',1,2)]
    elif mode=='zero-ttl':
        expected = [('zero-first',1,1),('zero-fresh',2,2),('zero-fresh',3,3)]
    elif mode=='server-ttl':
        expected += [('server-ttl-expired',2,2)]
    require([(r['label'],r['version'],r['providerReads']) for r in rows]==expected, 'provider/version sequence')
    require(len(list(path.glob('*.bin')))==len(rows),'unreconciled payloads')
    previous = event('mount-observed')
    log = []
    for i,c in enumerate(ctls,1):
        require(c['id']==i and previous<c['sentNS']<c['receivedNS'], 'control order')
        previous=c['receivedNS']
        line=f"CACHE_CONTROL id={i} {c['command']}"
        if c['command']!='stop':
            line+=f" reads={c['reads']} subscriptions={c['subscriptions']}"
        log.append(line)
    require([line for line in fixture if line.startswith('CACHE_CONTROL')]==log, 'control log mismatch')
    states = [c for c in ctls if c['command']=='status']
    setup = states[:-len(rows)]
    require(setup and setup[-1]['subscriptions']==1 and all(c['reads']==0 for c in setup)
            and setup[-1]['receivedNS'] < rows[0]['openOrReadStartNS'], 'pre-read subscription')
    if not historical:
        require(event('mount-observed')<event('client-ack-observed')<setup[0]['sentNS'] and
                len(setup)==(2 if mode=='quiet-update' else 1) and all(c['subscriptions']==1 for c in setup),
                'unconfirmed client ACK')
        if mode=='quiet-update':
            require(setup[0]['receivedNS']+30000*NS<=event('quiet-complete')<setup[1]['sentNS'], 'quiet interval')
    previous = setup[-1]['receivedNS']
    pids = []
    for i,(r,c) in enumerate(zip(rows,states[-len(rows):],strict=True),1):
        same = r['label'] in ('old-fd-after-update','pending-held')
        require(r['index']==i and r['sameFD'] is same and r['subscriptions']==c['subscriptions']==1 and
                r['providerReads']==c['reads'] and previous<r['openOrReadStartNS']<r['readEndNS']<c['sentNS'],
                'open/control ordering')
        require((path/f"{i:03d}-{r['label']}.bin").read_bytes()==f"version-{r['version']}".encode(), 'payload')
        if same:
            require(r['pid']==pids[0 if mode=='pending-update' else 1], 'held fd owner')
        else:
            require(r['pid']>0 and r['pid'] not in pids, 'reused reader pid')
            pids.append(r['pid'])
        previous=c['receivedNS']
    require(read('readers-cleanup')==[{'pid':pid,'exit':0,'joined':True} for pid in pids], 'reader cleanup')
    actions = [c['command'] for c in ctls if c['command']!='status']
    expected_actions = {'pending-update':['arm','update','release','close','stop'],
                        'disconnect':[], 'catalog':['catalog','stop'], 'owner-stop':['stop']}.get(
                            mode, (['update'] if mode in TARGETED else [])+['close','stop'])
    require(actions==expected_actions, 'controls')
    if mode in TARGETED or mode=='pending-update':
        published=cmd('update')
        require(published['subscriptions']==published['reads']==1, 'update admission')
        causal=published['receivedNS'] if historical else event('client-invalidated')
        if not historical:
            require(published['receivedNS']<causal and exactly(events,'event','client-invalidated')['controlID']==published['id'],
                    'update callback receipt')
        if mode=='pending-update':
            require(cmd('arm')['receivedNS']<rows[0]['openOrReadStartNS']<event('provider-blocked')<
                    published['sentNS']<causal<cmd('release')['sentNS']<rows[0]['readEndNS'], 'barrier order')
            fresh=rows[1]
            origin=rows[0]
        else:
            origin=rows[0]
            fresh=next(r for r in rows if r['version']==2)
            require(states[len(setup)+1]['receivedNS']<published['sentNS']<causal<rows[2]['openOrReadStartNS'],
                    'update order')
            e=exactly(events,'event','notification-invalidated-before-expiry')
            require(e['earlyBoundaryNS']==origin['openOrReadStartNS']+cap*NS-200*NS
                    and e['observedFreshNS']==fresh['readEndNS'], 'early bound receipt')
        require(fresh['readEndNS']<origin['openOrReadStartNS']+(min(ttl,cap,30000)-200)*NS,
                'update can be explained by expiry')
    if mode in ('host-cap-update','server-ttl'):
        base = fresh if mode=='host-cap-update' else rows[0]
        require(base['readEndNS']+(min(ttl,cap)+150)*NS<=rows[-1]['openOrReadStartNS']
                and rows[-1]['readEndNS']<base['openOrReadStartNS']+max(ttl,cap)*NS, 'TTL isolation')
    provider=rows[-1]['providerReads']
    require([x for x in fixture if x.startswith('CACHE_READ')]==
            [f'CACHE_READ sequence={i}' for i in range(1,provider+1)],'provider log')
    join=f'CACHE_FIXTURE_JOIN reads={provider} connections=0 requests=0 subscriptions=0 active=0 leases=0'
    require([x for x in fixture if x.startswith('CACHE_FIXTURE_JOIN')]==([] if mode=='disconnect' else [join]),'fixture join')
    rc=130 if mode=='owner-stop' else 74
    fc=-9 if mode=='disconnect' else 0
    exits=read('runtime-exit')
    reason=exits['reason']
    require(exits['exit']==rc and exits['explicitServerClose'] is (mode not in TERMINALS) and
            reason in (['cancelled'] if mode=='owner-stop' else ['monitorFailed(0)','sessionEnded(0)']), 'stop classification')
    terminal=event(TERMINALS.get(mode,'server-subscription-close-requested'))
    require(previous<terminal<event('cleanup-verified'), 'terminal order')
    if mode not in ('owner-stop','disconnect'):
        action=cmd('catalog' if mode=='catalog' else 'close')
        require(previous<action['sentNS']<action['receivedNS']<terminal and action['reads']==provider, 'terminal control')
    if not historical:
        require(terminal<event('runtime-joined')<event('cleanup-verified') and
                (mode=='disconnect' or event('runtime-joined')<cmd('stop')['sentNS']), 'runtime join order')
    expected_line = (f'MCPFS_RUNTIME_RECEIPT stop={reason} acquired=1 discovered=1 prepared=true '
                     'retired=true closed=1 finalized=true cleanupFailures=0')
    require([x for x in runtime if x.startswith('MCPFS_RUNTIME_RECEIPT')]==[expected_line], 'lifecycle')
    owned=read('owned-processes')
    require(set(owned)=={'runtime','fixture'} and len(set(pids+[x['pid'] for x in owned.values()]))==len(pids)+2
            and all(v['joined'] is True and v['exit']==(rc if k=='runtime' else fc) for k,v in owned.items()), 'owned cleanup')
    if mode in ('owner-stop','disconnect'):
        require(exactly(events,'event',TERMINALS[mode])['pid']==owned['runtime' if mode=='owner-stop' else 'fixture']['pid'],
                'terminal target')
    require(read('process-exits')==dict(runtime=rc,fixture=fc,providerReads=provider,explicitOpens=len(pids),
                                        sameFDReads=len(rows)-len(pids)), 'process counters')
    return dict(case=mode, historical=historical, providerReads=provider, versions=[r['version'] for r in rows],
                terminal=reason, observer=measured, restored=True)

#!/usr/bin/env python3
"""Offline packet checks. No Swift build, network dependency resolution or FUSE."""
import argparse
import ast
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zipfile

import native
import prepare

PACK=prepare.PACK
req=prepare.require
CACHE='MCPFS-P03E-CACHE-Return.tar.gz'
FIX='MCPFS-P03E-FIXTURE-Return.tar.gz'
R0='MCPFS-P03E-Closure-R0.zip'
R1='MCPFS-RC-W1-R1.zip'
DIGESTS={CACHE:'db0084e8c42d473f3d0c302b6df29432fe006bf90094aafa73b43903f782b976',
         FIX:'61e2f9029642b7005d671e4aad9140cf0f0618ad340c6dabdab3ae3e8105aa77',
         R0:'7fd66f823a879d5ba2ce248238f0e49fd2386f3d85b1800d23ee57b953c21da2',
         R1:'985cc3051912f780aeddec34caa9cee2239c36cdaefc014f111fe1540951f836'}


def history(b,audit,tmp):
    extracted={}
    for name,digest in DIGESTS.items():
        src=PACK/'archive'/name
        req(b.sha(src)==digest,'archive changed')
        dest=tmp/name
        dest.mkdir()
        if name.endswith('.zip'):
            with zipfile.ZipFile(src) as z:
                z.extractall(dest)
            evidence=dest/name[:-4]
        else:
            with tarfile.open(src,'r:gz') as z:
                z.extractall(dest,filter='data')
            evidence=dest/'evidence'
        if name==R1:
            # R1 used sha256sum on ./paths. Preserve the manifest bytes.
            entries=[line.split('  ./',1) for line in (evidence/'SHA256SUMS').read_text().splitlines()]
            actual=sorted(str(x.relative_to(evidence)) for x in evidence.rglob('*') if x.is_file() and x!=evidence/'SHA256SUMS')
            req(len(entries)==29 and sorted(x for h,x in entries)==actual and
                all(b.sha(evidence/x)==h for h,x in entries),'R1 inventory and hashes')
        else:
            b.verify_manifest(evidence)
        extracted[name]=evidence
        print('ARCHIVE',name,src.stat().st_size,digest,len((evidence/'SHA256SUMS').read_text().splitlines()))
    cache=extracted[CACHE]
    fix=extracted[FIX]
    for name in ('debug.log','debug.exit','release.log','release.exit'):
        req((extracted[R1]/'evidence'/name).read_bytes()==(PACK/'evidence'/name).read_bytes(),'R1 log origin')
    for tool in ('closure.py','cache_witness.py'):
        subprocess.run([sys.executable,'-B',tool,'selftest'],cwd=extracted[R0],check=True,timeout=60)
    binding=b.load(cache/'binding.json')
    req(b.load(cache/'disposition.json')=={'head':prepare.BASE,'tree':prepare.BASE_TREE,'status':'HOLD','phase':'cache'},
        'legacy status')
    req(binding['head']==prepare.BASE and binding['tree']==prepare.BASE_TREE and
        binding['fixture']==b.load(fix/'fixture-receipt.json') and
        binding['fixtureManifestSHA256']==b.sha(fix/'SHA256SUMS') and
        binding['runtime']==binding['fixture']['originalRuntime'] and
        b.blob((fix/'CacheFixture.swift').read_bytes())==binding['fixture']['overlayBlob'] and
        (fix/'CacheFixture.swift').read_bytes()==(extracted[R0]/'CacheFixture.swift').read_bytes(),
        'fixture binding')
    req(b.load(cache/'loader-before.json')['dependencies']==b.load(PACK/'reference/p03d-loader.json')['dependencies'],
        'prior loader binding')
    for mode in ('host-cap-update','server-ttl','zero-ttl'):
        print('ARCHIVED_CASE_RECHECK',json.dumps(audit.audit_case(cache/'cache'/mode,historical=True),sort_keys=True))
    held=cache/'cache/stream-deadline'
    events=b.load(held/'events.json')
    delta=events[-1]['monotonicNS']-events[-2]['monotonicNS']
    req(events[-2]['event']=='no-explicit-close-observe-finite-stream' and events[-1]['event']=='case-hold'
        and 'timed out after 16 seconds' in events[-1]['reason'] and delta==16157840668,'legacy timeout')
    req([x['version'] for x in b.load(held/'reads.json')]==[1,1]
        and b.load(held/'owned-processes.json')['runtime']['exit']==130 and
        (held/'runtime.log').read_text().startswith('MCPFS_RUNTIME_RECEIPT stop=cancelled ')
        and not (held/'after.mountinfo').exists() and not (held/'leaf-after.json').exists()
        and not (cache/'loader-after.json').exists(),'legacy terminal evidence')
    print('ARCHIVED_HOLD_PRESERVED 3/4 elapsedNS='+str(delta)+' driver_cleanup=130 no_natural_terminal')


def test_events(b,tmp):
    # Exercise the v0 parser independently of the console. Never exported.
    path=tmp/'parser-control.jsonl'
    i='T.S/example(mode:)/test.swift:8:2'
    records=[]
    def add(kind,**kwargs):
        records.append(dict(version=0,kind='test' if kind=='function' else 'event',payload=dict(kind=kind,**kwargs)))
    add('function',id=i,isParameterized=True,_testCases=[{'id':'one'},{'id':'two'}])
    add('runStarted')
    add('testStarted',testID=i)
    for case in ('one','two'):
        for what in ('testCaseStarted','testCaseEnded'):
            add(what,testID=i,_testCase={'id':case})
    add('testEnded',testID=i,messages=[{'symbol':'pass'}])
    add('runEnded',messages=[{'symbol':'pass'}])
    def check(values):
        path.write_text(''.join(json.dumps(x)+'\n' for x in values))
        return native.event_receipt(b,path,['T.S/example(mode:)'],'T')
    req(check(records)['cases']==2,'event control')
    for bad in [records[:-1],records[:3]+records[4:],records+records[3:5],records+records[:1],
                records+[dict(version=0,kind='event',payload=dict(kind='testSkipped'))],
                records+[dict(version=0,kind='event',payload=dict(kind='issueRecorded'))]]:
        try:
            check(bad)
        except RuntimeError:
            continue
        raise RuntimeError('invalid synthetic event accepted')
    print('SYNTHETIC_V0_ACCEPTED 1 REJECTED 6')


def run(repo):
    m=prepare.manifest()
    prepare.verify_candidate(repo,m)
    b,p,overlay,audit,plan=native.modules(repo)
    rows=b.expected_source(repo,m)
    req(p.tree_hash(rows)==m['tree'],'tracked tree')
    print('CANDIDATE',m['head'],m['tree'],len(rows))
    commands=[('cache_witness.py','selftest'),('test_audit.py','-v')]
    for file in sorted(list(PACK.glob('*.py'))+list((repo/prepare.Q).glob('*.py'))):
        ast.parse(file.read_text(),filename=str(file))
    subprocess.run(['bash','-n',PACK/'run-native.sh'],check=True)
    for tool,option in commands:
        subprocess.run([sys.executable,'-B',repo/prepare.Q/tool,option],check=True,timeout=60)
    for group,(target,suite,names) in native.SUITES.items():
        file=repo/(native.V if group=='portable' else native.R)/'Tests'/target/(suite+'.swift')
        raw=file.read_text()
        req(all(('func '+key+'(') in raw for key in names),'test function inventory')
        if group=='consumer':
            listed=raw.split('@Test(arguments: [',1)[1].split('])',1)[0].replace('RCWatchMode.','.')
            req([x.strip()[1:] for x in listed.split(',')]==list(native.MODES),'Swift mode inventory')
        print('PREPARED_NOT_RUN',group,len(names),'functions',sum(names.values()),'cases per configuration')
    print('PREPARED_NOT_RUN CLI',len(plan.CASES),'checks')
    native.selftest()
    with tempfile.TemporaryDirectory() as d:
        tmp=Path(d)
        history(b,audit,tmp)
        test_events(b,tmp)
        src=tmp/'Swift-MCP-SDK'
        ev=tmp/'evidence'
        ev.mkdir()
        b.create_source(repo,src,rows,m)
        lock=b.load(src/'Package.resolved')
        req(len(b.pins(lock))==27,'root pin count')
        package=src/b.R
        b.write(package/'Package.resolved',{**lock,'originHash':b.sha(package/'Package.swift')})
        derived=overlay.install(b,src,rows,ev)
        ref=b.load(PACK/'reference/observer.json')
        req(ref['candidate']==m['tree'] and p.tree_hash(derived)==ref['tree'] and
            {k:derived[k] for k in overlay.INPUTS}==ref['changed'] and
            b.sha(PACK/'reference/observer.patch')==b.sha(ev/'observer.patch')==ref['patchSHA256'],'observer identity')
        print('EXPORT_VERIFIED pins=27 OBSERVER_VERIFIED',ref['tree'])
        try:
            overlay.install(b,src,rows,ev)
        except RuntimeError:
            print('REJECTED repeated instrumentation')
        else:
            raise RuntimeError('overlay reapplication accepted')
        for script in ('W1.patch','R1-to-R2.patch','reference/observer.patch'):
            root=tmp/('patch-'+Path(script).stem)
            if script.startswith('reference'):
                shutil.copytree(src,root,symlinks=True)
                (root/b.R/'Package.resolved').unlink()
                cmd=['git','apply','-R',PACK/script]
                wanted=m['tree']
            else:
                root.mkdir()
                cmd=['git','apply',PACK/script]
                wanted=m['tree']
            prepare.git(root,'init','--quiet')
            if not script.startswith('reference'):
                commit=m['base'] if script=='W1.patch' else m['parent']
                raw=b.capture(['git','-C',repo,'archive','--format=tar',commit])
                import io
                with tarfile.open(fileobj=io.BytesIO(raw)) as archive:
                    archive.extractall(root,filter='data')
            subprocess.run(cmd,cwd=root,check=True)
            prepare.git(root,'add','--force','.')
            req(prepare.git(root,'write-tree')==wanted,'patch result '+script)
            print('PATCH_TREE_VERIFIED',script,wanted)
    prepare.verify_candidate(repo,m)
    print('OFFLINE_CHECKS_COMPLETE NATIVE_NOT_RUN PHYSICAL_NOT_RUN RELEASE_NOT_ADMITTED')


if __name__=='__main__':
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--repo',type=Path,required=True)
    run(ap.parse_args().repo.resolve(strict=True))

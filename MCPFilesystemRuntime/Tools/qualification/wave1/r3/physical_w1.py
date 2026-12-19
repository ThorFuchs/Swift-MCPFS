#!/usr/bin/env python3
"""W1 R3: offline review of a native build, or explicitly authorized ARM64 guest qualification.
The physical watch driver and its W1_R2_* receipts are unchanged source in the candidate."""
import argparse
import os
from pathlib import Path
import tempfile
import traceback
import native
import prepare

PACK=prepare.PACK
# Source review copy. The sealed operator kit embeds the reviewed absolute path.
STAGE=Path(os.environ['MCPFS_W1_REVIEWED_STAGE'])
STAGE_HASH='1ce84c5d6b6ae2b35aefc55343e79d551098690b5e404cc22275e736d25e702b'
HELPER='f02a72a71fe768cfe48238e247470d6e42efe39d66b1be2509ce0a34ede978ad'
LOADER=PACK/'reference/p03d-loader.json'
req=prepare.require


def review(repo,prior,digest,modules):
    b,p,overlay,audit,plan=modules
    ev=prior/'evidence'
    req(b.sha(ev/'SHA256SUMS')==digest,'native manifest differs from reviewed digest')
    b.verify_manifest(ev)
    m=prepare.manifest()
    prepare.verify_candidate(repo,m)
    req(b.load(ev/'candidate.json')==m,'candidate drift')
    src=prior/'Swift-MCP-SDK'
    req(src.resolve(strict=True)==src,'noncanonical export')
    rows=b.expected_source(repo,m)
    req(b.load(ev/'source-inventory.json')==rows and p.tree_hash(rows)==m['tree'],'source inventory')
    derived,_,patch=overlay.derive(b,repo,rows)
    req(b.load(ev/'observer-inventory.json')==derived and (ev/'observer.patch').read_text()==patch
        and (PACK/'reference/observer.patch').read_text()==patch,'observer provenance')
    b.verify_source(src,derived,seeded=True)
    status=b.load(ev/'result.json')
    req(status['status']=='PASS_SCOPED_PENDING_REVIEW' and status['source']==status['dependencyGraph']=='VERIFIED'
        and status['release']=='NOT_ADMITTED' and status['image']==native.IMAGE and status['head']==m['head']
        and status['tree']==m['tree'] and status['observerTree']==p.tree_hash(derived)
        and status['pinCount']==27 and status['physical']=='NOT_RUN','native status')
    req(status['quiet'] in ('BLOCKED_POLICY','PASS_SCOPED_TCP_SSE_NOT_FUSE'),'quiet disposition')
    expected_groups=['portable','consumer','malformed']+(['quiet'] if status['quiet'].startswith('PASS_') else [])
    reviews={g+'-'+c:native.review_test(b,ev,g,c) for g in expected_groups for c in ('debug','release')}
    req(reviews==b.load(ev/'test-receipts.json')==status['tests'] and
        sum(x['cases'] for x in reviews.values())==status['caseExecutions'],'test reconciliation')
    commands=set(reviews)|{'resolve','audit-selftest','reader-selftest','before-graph','after-graph',
                           'build-clean','pristine-bin','cli-plan',*['build-'+k for k in native.PRODUCTS]}
    req(commands=={path.stem for path in (ev/'logs').glob('*.json')},'command population')
    for key in commands:
        record=b.load(ev/'logs'/(key+'.json'))
        req(record['exit']==0 and record['reason']=='completed' and record['cleanup']=='JOINED','failed command '+key)
    lock=b.load(src/'Package.resolved')
    req(lock==b.load(ev/'root-lock.json'),'root lock')
    pins=b.pins(lock)
    states=[{key:b.load(ev/(phase+'-'+key+'.json')) for key in ('lock','checkouts','graph','workspace')}
            for phase in ('before','after')]
    b.same_dependency_state(*states)
    req(b.pins(states[0]['lock'])==pins and states[0]['lock']==b.load(src/b.R/'Package.resolved') and
        {k:v['revision'] for k,v in states[0]['checkouts'].items()}=={k:v['state']['revision'] for k,v in pins.items()},
        'dependency state')
    artifacts=b.load(ev/'artifacts.json')
    req(set(artifacts)==set(native.PRODUCTS),'artifact set')
    for name,row in artifacts.items():
        binary=Path(row['path'])
        req(binary.name==name and row==b.binary_record(binary,prior/'sdk-scratch'),'artifact mismatch')
    clean=b.load(ev/'pristine-artifact.json')
    cli=b.load(ev/'cli.json')
    req(artifacts[native.PRODUCTS[0]]['sha256']!=clean['sha256']==cli['binarySHA256'],'CLI identity')
    req(set(cli['receipts'])==set(plan.CASES) and status['cliPlanCases']==len(plan.CASES),'CLI set')
    for name,(argv,want) in plan.CASES.items():
        row=cli['receipts'][name]
        receipt=([0,f'CONFIGURATION_VALID: {want} server(s); runtime admission NOT_RUN\n','']
                 if isinstance(want,int) else [64,'',f'CONFIGURATION_REJECTED: {want}\n'])
        req(row['expected']==row['received']==receipt and row['argv']==[clean['path'],'check',*argv],'CLI '+name)
    host=b.load(ev/'host.json')
    req(host['image']==native.IMAGE and host['curlSHA256']==native.CURL and host['arch']=='aarch64' and 'Swift version 6.4.2 ' in host['swift'] and
        host['ccSHA256']=='4e728469f9e60e201cb9e29860837a90857aea0edffa897246ca61ce378c714a','toolchain')
    return {'nativeManifestSHA256':digest,'candidate':m,'host':host,'status':status,'artifacts':artifacts}


def inspect_guest(modules,receipt,parent,src,ev,phase):
    b,p,overlay,audit,plan=modules
    host=p.host(parent,receipt)
    req(host['helperSHA256']==HELPER,'helper changed')
    b.write(ev/('host-'+phase+'.json'),host)
    q=p.q3_module(src)
    names=q.stage_inventory(STAGE,STAGE_HASH)
    env={'PATH':'/usr/bin:/bin','LC_ALL':'C','LD_LIBRARY_PATH':str(STAGE/'lib')}
    runtime,fixture=[receipt['artifacts'][name] for name in native.PRODUCTS]
    for row in (runtime,fixture):
        q.verified(Path(row['path']),row['sha256'],True)
    args=argparse.Namespace(stage=STAGE,runtime=Path(runtime['path']),fixture=Path(fixture['path']))
    loaded=q.loader(args,names,env)
    b.write(ev/('loader-'+phase+'.json'),loaded)
    req(loaded['dependencies']==b.load(LOADER)['dependencies'],'loader differs from approved guest')
    return loaded['dependencies']


def execute(a,repo,prior,receipt,modules):
    b,p,overlay,audit,plan=modules
    req(a.host_window_confirmed and a.source_review_confirmed and a.physical_storage_confirmed
        and a.run_parent is not None,'physical execution requires reviewed source, host and storage windows')
    if a.quiet_policy_confirmed:
        req(receipt['status']['quiet']=='PASS_SCOPED_TCP_SSE_NOT_FUSE','W02 TCP/SSE review required')
    parent=a.run_parent.resolve(strict=True)
    req(all(not parent.is_relative_to(path) and not path.is_relative_to(parent)
            for path in (repo,prior,PACK,STAGE)),'overlapping inputs/output')
    req(os.getuid()==os.geteuid()!=0 and os.uname().machine=='aarch64','unprivileged ARM64 guest required')
    run=Path(tempfile.mkdtemp(prefix='MCPFS-W1-watch-',dir=parent))
    print('RUN='+str(run),flush=True)
    src=prior/'Swift-MCP-SDK'
    ev=run/'evidence'
    ev.mkdir(mode=0o700)
    status='HOLD'
    try:
        b.write(ev/'binding.json',{**receipt,'stageManifestSHA256':STAGE_HASH,'helperSHA256':HELPER,
                                  'observerOnly':True,'w02Requested':a.quiet_policy_confirmed})
        before=inspect_guest(modules,receipt,parent,src,ev,'before')
        runtime,fixture=[receipt['artifacts'][name] for name in native.PRODUCTS]
        command=b.command_factory(run,src,physical=True)
        args=['/usr/bin/python3','-B',src/native.TOOLS/'watch/cache_witness.py','--source',src,
              '--runtime',runtime['path'],'--runtime-sha256',runtime['sha256'],'--fixture',fixture['path'],
              '--fixture-sha256',fixture['sha256'],'--stage',STAGE,'--stage-manifest-sha256',STAGE_HASH,
              '--helper-sha256',HELPER,'--reviewed-loader',LOADER,'--evidence-dir',ev/'watch',
              '--host-window-confirmed','--execute']
        if a.quiet_policy_confirmed:
            args.append('--quiet-policy-confirmed')
        out=command('watch',args,timeout=900,merged=True)
        modes=[k for k in audit.CLOCKS if k!='quiet-update' or a.quiet_policy_confirmed]
        req(out.splitlines()==['W1_R2_CASE_PASS '+k for k in modes]+['W1_R2_WATCH_COMPLETE cases='+str(len(modes))],
            'physical matrix output')
        req({x.name for x in (ev/'watch').iterdir() if x.is_dir()}==set(modes),'physical case inventory')
        records={mode:audit.audit_case(ev/'watch'/mode) for mode in modes}
        for mode,record in records.items():
            req(record==b.load(ev/'watch'/(mode+'.json')),'case review '+mode)
        req(receipt==review(repo,prior,a.native_manifest_sha256,modules),'post-run drift')
        req(inspect_guest(modules,receipt,parent,src,ev,'after')==before,'post-run loader drift')
        b.write(ev/'review.json',{'cases':records,'W02':'SCOPED' if a.quiet_policy_confirmed else 'BLOCKED_POLICY',
            'W09':'BLOCKED_POLICY','missingAckBound':'BLOCKED_POLICY','release':'NOT_ADMITTED'})
        status='SCOPED_OBSERVER_PENDING_REVIEW'
    except BaseException:
        (ev/'error.txt').write_text(traceback.format_exc())
        raise
    finally:
        b.pack(run,'watch',status,prepare.manifest(),archive_prefix='MCPFS-RC-W1-R3')
        print('WATCH_STATUS='+status,flush=True)


if __name__=='__main__':
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument('action',choices=['review','run'])
    for name in ('repo','native-run','run-parent'):
        ap.add_argument('--'+name,type=Path,required=name!='run-parent')
    ap.add_argument('--native-manifest-sha256',required=True)
    for name in ('host-window-confirmed','source-review-confirmed','physical-storage-confirmed','quiet-policy-confirmed'):
        ap.add_argument('--'+name,action='store_true')
    a=ap.parse_args()
    repo=a.repo.resolve(strict=True)
    prior=a.native_run.resolve(strict=True)
    prepare.verify_candidate(repo,prepare.manifest())
    modules=native.modules(repo)
    receipt=review(repo,prior,a.native_manifest_sha256,modules)
    print('W1_NATIVE_RECEIPTS_RECONCILED',receipt['status']['caseExecutions'])
    if a.action=='run':
        execute(a,repo,prior,receipt,modules)

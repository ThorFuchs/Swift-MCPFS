#!/usr/bin/env python3
"""Focused W1 R3 native consumer controls, on an admitted qualification image only.
R3 = R2 controls plus the W05 malformed-wire suite on public candidate 011cd1c.
Reuses the exact P03-D source-export, graph, and owned-process supervision code.
Does not perform FUSE, change SDK source, or admit the final shared successor.
"""
import argparse, hashlib, importlib.util, json, os, re, sys, tempfile, traceback
from pathlib import Path
import prepare
from collections import Counter
sys.dont_write_bytecode=True
P=Path; PACK=P(__file__).resolve().parent
V='Experimental/MCPFilesystem'; R='Experimental/MCPFilesystemRuntime'
RUNNER=R+'/Tools/qualification/build.py'
RUNNER_BLOB='40d3423c207432e443141b9e1c09fcf275171f3a'
PORTABLE_NAMES={
'exactAckIsByteExactNotCanonicalEquivalence':1,'duplicateClaimDoesNotStartSecondLifetime':1,
'duplicateAckRevokesCacheAuthorityPermanently':1,'lateAckAfterEndCannotReanimate':1,
'invalidEventBeforeAckPermanentlyEndsAuthority':1,'cacheExpiryDoesNotConsumeWatchAuthority':1,
'cacheDeadlineIsAbsoluteNotRefreshedByPublication':1,'zeroNegativeAndMissingTTLDoNotEndWatch':1,
'detachedTicketCannotRemoveLaterReadyValue':1,'retiredLedgerCannotPublishPendingEntriesIntoNewGeneration':1,
'catalogChangeAndForeignResourceDoNotShareRetiredAuthority':1,'multipartAndEnvelopeStayUncachedEvenWithValidAck':1}
CONSUMER_NAMES={'terminalAuthorityNeverReopens':15,'shutdownDuringReadCannotReopenAuthority':1,'readEnteredBeforeAckCannotSeedCacheAfterAck':1,'notificationDetachesInFlightPublication':1}
MODES=('exactClose','partialAck','duplicateAck','foreignAck','preAckUpdate','preAckCompletion','foreignUpdate','disconnect','catalog','duplicateURI','foreignURI','missingCatalog','missingTerminal','miscorrelatedUpdate','malformedUpdate')
QUIET_NAMES={'quietThirtySecondsThenCausalUpdateAndExplicitCompletion':1}
MALFORMED_NAMES={'malformedWireIsNeverGracefulAndNeverReopens':5}
MW_MODES=('invalidJSONEvent','truncatedEvent','nonObjectEvent','eofWithoutTerminal','wrongContentType')
PARAMETERIZED={'terminalAuthorityNeverReopens':MODES,'malformedWireIsNeverGracefulAndNeverReopens':MW_MODES}
req=prepare.require
TOOLS=R+'/Tools/qualification'
IMAGE='sha256:a56214cbbd2fb97d8b76547f5c47976f7de81f398c1905ab760d3b90ce883fc6'
CURL='e54699c60c2fe0936dbfab15934d3b6a097385c505d0b5cb4c9c8aa36df8b5f3'
PRODUCTS=('swift-mcpfs-native','mcpfs-runtime-http-fixture')
SUITES={'portable':('MCPFilesystemTests','RCWatchLifetimeTests',PORTABLE_NAMES),
        'consumer':('MCPFilesystemRuntimeTests','RCWatchConsumerTests',CONSUMER_NAMES),
        'malformed':('MCPFilesystemRuntimeTests','RCWatchMalformedWireTests',MALFORMED_NAMES),
        'quiet':('MCPFilesystemRuntimeTests','RCWatchQuietHTTPTests',QUIET_NAMES)}


def receipt(output,names):
    summaries=re.findall(r'Test run with (\d+) tests? in \d+ suites? passed',output)
    req(summaries==[str(len(names))],'wrong suite terminal summary')
    req(not re.search(r'✘|failed after|with known issue|\bskipped\b|(?:^|\n)(?:fatal )?error:',output,re.I),'failed/skipped/fatal test receipt')
    rows=re.findall(r'\bTest ([A-Za-z_][A-Za-z0-9_]*)\([^\n()]*\)(?: with (\d+) test cases?)? passed',output)
    actual={name:int(n) if n else 1 for name,n in rows}
    req(len(rows)==len(actual) and actual==names,'wrong named test/case population')
    for function,modes in PARAMETERIZED.items():
        if function in names:
            values=re.findall(r'\bmode\s*(?:→|=|:)\s*(?:\w+\.)*\.?([A-Za-z0-9_]+)\s+to\s+'+function+r'\(',output)
            req(Counter(values)==Counter(modes),'wrong named arguments')
    return {'functions':len(names),'cases':sum(names.values()),'names':actual}

def selftest():
    for c in ('debug','release'):
        req((PACK/'evidence'/f'{c}.exit').read_text().strip()=='0','local nonzero')
        receipt((PACK/'evidence'/f'{c}.log').read_text(),PORTABLE_NAMES)
    # Synthetic parser controls; these are not native evidence.
    s='\n'.join(f'◇ Passing 1 argument mode → {m} to terminalAuthorityNeverReopens(mode:)' for m in MODES)+'\n'
    s+='\n'.join(f'✔ Test {n}()'+(f' with {k} test cases' if k!=1 else '')+' passed after 0.1 seconds.' for n,k in CONSUMER_NAMES.items())+'\n✔ Test run with 4 tests in 1 suite passed after 0.1 seconds.\n'
    receipt(s,CONSUMER_NAMES)
    for bad in (s.replace('mode → partialAck','mode → exactClose'),s.replace('15 test cases','14 test cases'),s.replace('4 tests in','0 tests in'),s+'\n✘ failure',s.replace('notificationDetachesInFlightPublication','unexpectedTest'),s+'\nskipped',s+'\nwith known issue',s+'\n'+s.splitlines()[0]):
        try: receipt(bad,CONSUMER_NAMES)
        except RuntimeError: pass
        else: raise RuntimeError('negative parser control accepted')
    m='\n'.join(f'◇ Test case passing 1 argument mode → .{x} to malformedWireIsNeverGracefulAndNeverReopens(mode:) started.' for x in MW_MODES)
    m+='\n✔ Test malformedWireIsNeverGracefulAndNeverReopens(mode:) with 5 test cases passed after 0.7 seconds.\n✔ Test run with 1 test in 1 suite passed after 0.7 seconds.\n'
    receipt(m,MALFORMED_NAMES)
    for bad in (m.replace('.nonObjectEvent','.invalidJSONEvent'),m.replace('5 test cases','4 test cases'),
                m+'\n✘ failure',m.replace('wrongContentType to','unexpectedMode to'),m+'\n'+m.splitlines()[0]):
        try: receipt(bad,MALFORMED_NAMES)
        except RuntimeError: pass
        else: raise RuntimeError('negative malformed parser control accepted')
    print('W1_R3_REFEREE_SELFTEST_PASS; LOCAL_PORTABLE_LOGS_2; SYNTHETIC_NEGATIVES_13')

def helper(repo):
    path=repo/RUNNER
    req(not path.is_symlink() and prepare.oid('blob',path.read_bytes())==RUNNER_BLOB,'P03-D runner identity changed')
    spec=importlib.util.spec_from_file_location('p03d_verified_runner',path);req(spec and spec.loader,'cannot load runner')
    m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m);return m

def event_receipt(b,path, items, target):
    # The explicit v0 Swift Testing event stream binds full IDs including source
    # location, avoiding ambiguity from parallel console lines/display names.
    b.req(path.is_file() and path.stat().st_size <= 256 * 1024**2, 'missing/oversized event stream')
    records=[json.loads(line,object_pairs_hook=b.unique) for line in path.read_text().splitlines()]
    b.req(records and all(row.get('version')==0 and row.get('kind') in ('test','event') for row in records),'event stream schema')
    definitions={}; starts=Counter(); ends=Counter(); case_starts=Counter(); case_ends=Counter(); run=Counter()
    for row in records:
        v=row['payload']; kind=v['kind']
        if row['kind']=='test':
            if kind=='function':
                identity=v['id']; b.req(identity not in definitions,'duplicate test ID'); definitions[identity]=v
            continue
        b.req(kind not in ('issueRecorded','testSkipped'),'Swift Testing issue/skip: '+target)
        if kind in ('runStarted','runEnded'):
            run[kind]+=1
            if kind=='runEnded': b.req(any(x.get('symbol')=='pass' for x in v.get('messages',[])),'run did not pass')
        if kind=='testStarted': starts[v['testID']]+=1
        if kind=='testEnded':
            ends[v['testID']]+=1; b.req(any(x.get('symbol')=='pass' for x in v.get('messages',[])),'test did not pass')
        if kind in ('testCaseStarted','testCaseEnded'):
            identity=(v['testID'],v['_testCase']['id'])
            (case_starts if kind=='testCaseStarted' else case_ends)[identity]+=1
    expected=[x for x in items if x.endswith(')')]
    if expected:
        b.req(run==Counter({'runStarted':1,'runEnded':1}),'event run lifecycle')
    def specifier(identity):
        match=re.fullmatch(r'(.+?\([^()]*\))/[^\n]+:\d+:\d+',identity)
        b.req(match is not None,'unrecognized Swift Testing ID')
        return match[1]
    b.req(Counter(specifier(x) for x in definitions)==Counter(expected),'full Swift Testing ID inventory differs')
    b.req(case_starts==case_ends and all(n==1 for n in case_starts.values()),'parameterized case lifecycle mismatch')
    result=[]
    for identity,v in sorted(definitions.items()):
        b.req(starts[identity]==ends[identity]==1,'test start/end missing or duplicated: '+identity)
        cases=[k[1] for k in case_starts if k[0]==identity]
        if v.get('isParameterized'):
            declared=[x['id'] for x in v.get('_testCases',[])]
            b.req(cases and Counter(cases)==Counter(declared),'parameterized case inventory differs: '+identity)
        else: b.req(not cases,'unexpected nonparameterized case event')
        result.append({'id':identity,'cases':len(cases) if cases else 1})
    b.req(all(k[0] in definitions for k in case_starts),'unknown test case ID')
    return {'eventSHA256':b.sha(path),'functions':len(result),'cases':sum(x['cases'] for x in result),'tests':result}



def modules(repo):
    b=helper(repo)
    sys.modules['build']=b
    sys.path[0:0]=[str(repo/TOOLS),str(repo/TOOLS/'watch')]
    import physical, overlay, audit, plan_controls
    req(Path(physical.__file__).resolve()==repo/TOOLS/'physical.py','helper resolution')
    for module in (overlay,audit,plan_controls):
        req(Path(module.__file__).resolve()==repo/TOOLS/'watch'/(module.__name__+'.py'),'watch helper resolution')
    return b,physical,overlay,audit,plan_controls


def run_tests(b,command,ev,options,config,group):
    target,suite,names=SUITES[group]
    label=group+'-'+config
    args=['swift','test',*options,'--jobs','2','-c',config]
    if group=='quiet':
        args=['/usr/bin/env','MCPFS_W1_QUIET_APPROVED=1',*args]
    stream=ev/(label+'.jsonl')
    out=command(label,[*args,'--no-parallel','--filter',suite,'--event-stream-output-path',stream,
                       '--event-stream-version','0'],timeout=300 if group=='quiet' else 7200,merged=True)
    return review_test(b,ev,group,config,out)


def review_test(b,ev,group,config,out=None):
    target,suite,names=SUITES[group]
    label=group+'-'+config
    if out is None:
        out=(ev/'logs'/(label+'.stdout')).read_text()
    summary=receipt(out,names)
    specifiers=[target+'.'+suite+'/'+name+('(mode:)' if name in PARAMETERIZED else '()') for name in names]
    events=event_receipt(b,ev/(label+'.jsonl'),specifiers,target)
    req((summary['cases'],summary['functions'])==(events['cases'],events['functions']),'event totals')
    for item in events['tests']:
        signature=item['id'].split('/')[1].split('(')[0]
        req(item['cases']==names[signature],'test case count '+signature)
    return {**summary,'eventStream':events}


def native(a):
    repo=a.repo.resolve(strict=True);parent=a.run_parent.resolve(strict=True)
    req(not parent.is_relative_to(repo) and not repo.is_relative_to(parent),'run overlaps candidate')
    m=prepare.manifest()
    prepare.verify_candidate(repo,m); old,phys,overlay,audit,plan=modules(repo)
    req(os.environ.get('MCPFS_W1_IMAGE')==IMAGE,'use run-native.sh to check the approved image')
    h=old.host(parent)
    req(h['arch']=='aarch64','this launcher is ARM64 only')
    h['image']=IMAGE
    h['curlSHA256']=old.sha(P('/usr/bin/curl'))
    req(h['curlSHA256']==CURL and h['ccSHA256']=='4e728469f9e60e201cb9e29860837a90857aea0edffa897246ca61ce378c714a','toolchain drift')
    h['curlVersion']=old.capture(['/usr/bin/curl','--version']).decode()
    run=P(tempfile.mkdtemp(prefix='MCPFS-RC-W1-R3-',dir=parent));(run/'evidence').mkdir();print('RUN='+str(run),flush=True)
    ev=run/'evidence'
    status={'image':IMAGE,'status':'HOLD','head':m['head'],'tree':m['tree'],'tests':{},'physical':'NOT_RUN','release':'NOT_ADMITTED','quiet':'BLOCKED_POLICY'}
    try:
        old.write(run/'evidence'/'host.json',h);old.write(run/'evidence'/'candidate.json',m)
        rows=old.expected_source(repo,m);src=run/'Swift-MCP-SDK';old.write(run/'evidence'/'source-inventory.json',rows)
        req(phys.tree_hash(rows)==m['tree'],'source tree')
        old.create_source(repo,src,rows,m)
        (ev/'root-lock.json').write_bytes((src/'Package.resolved').read_bytes())
        lock=old.load(src/'Package.resolved');expected=old.pins(lock);package=src/R;scratch=run/'sdk-scratch'
        req(not (package/'Package.resolved').exists(),'consumer lock already exists')
        old.write(package/'Package.resolved',{**lock,'originHash':old.sha(package/'Package.swift')})
        command=old.command_factory(run,src)
        watch=src/TOOLS/'watch'
        command('audit-selftest',['python3','-B',watch/'test_audit.py','-v'],timeout=60,merged=True)
        command('reader-selftest',['python3','-B',watch/'cache_witness.py','selftest'],timeout=60,merged=True)
        options=old.flags(package,scratch)
        command('resolve',['swift','package',*options,'resolve'])
        before=old.audit_graph(src,run,command,'before',expected)
        for c in ('debug','release'):
            groups=['portable','consumer','malformed']+(['quiet'] if a.quiet_policy_confirmed else [])
            for group in groups:
                chosen=['--package-path',src/V,'--scratch-path',run/'portable-scratch'] if group=='portable' else options
                status['tests'][group+'-'+c]=run_tests(old,command,ev,chosen,c,group)
                old.write(ev/'test-receipts.json',status['tests'])
        command('build-clean',['swift','build',*options,'--jobs','2','-c','release','--product',PRODUCTS[0]],timeout=7200)
        bin_dir=old.bin_path(command,'pristine-bin',package,scratch,'release',native=True)
        pristine=old.binary_record(bin_dir/PRODUCTS[0],scratch)
        old.write(ev/'pristine-artifact.json',pristine)
        log=command('cli-plan',['python3','-B',watch/'plan_controls.py',pristine['path'],ev/'cli.json'],timeout=300,merged=True)
        req(log.splitlines()==['W1_CLI_PLAN_PASS cases='+str(len(plan.CASES))] and
            pristine==old.binary_record(bin_dir/PRODUCTS[0],scratch),'clean CLI checks')
        old.verify_source(src,rows,seeded=True)
        derived=overlay.install(old,src,rows,ev)
        old.write(ev/'observer-inventory.json',derived)
        status['observerTree']=phys.tree_hash(derived)
        req(status['observerTree']==json.loads((PACK/'reference/observer.json').read_text())['tree'],'observer drift')
        artifacts={}
        for product in PRODUCTS:
            command('build-'+product,['swift','build',*options,'--jobs','2','-c','release','--product',product],timeout=7200)
            artifacts[product]=old.binary_record(bin_dir/product,scratch)
            old.write(ev/'artifacts.json',artifacts)
        req(artifacts[PRODUCTS[0]]['sha256']!=pristine['sha256'],'missing instrumentation')
        after=old.audit_graph(src,run,command,'after',expected);old.same_dependency_state(before,after)
        old.verify_source(src,derived,seeded=True);prepare.verify_candidate(repo,m)
        req(artifacts=={k:old.binary_record(bin_dir/k,scratch) for k in PRODUCTS},'artifact drift')
        status['pinCount']=len(expected)
        status['cliPlanCases']=len(plan.CASES)
        status['caseExecutions']=sum(t['cases'] for t in status['tests'].values())
        status['quiet']='PASS_SCOPED_TCP_SSE_NOT_FUSE' if a.quiet_policy_confirmed else 'BLOCKED_POLICY'
        status['status']='PASS_SCOPED_PENDING_REVIEW';status['dependencyGraph']='VERIFIED';status['source']='VERIFIED'
        old.write(run/'evidence'/'graph-comparison.json',{'semanticMatch':True,'rawGraphMatch':before['graph']==after['graph'],'normalization':'graph-node trait ordering only'})
    except BaseException as e:
        status['error']=str(e);(run/'evidence'/'error.txt').write_text(traceback.format_exc());raise
    finally:
        old.write(ev/'result.json',status);old.pack(run,'native',status['status'],m,archive_prefix='MCPFS-RC-W1-R3')
        print('NATIVE_MANIFEST_SHA256='+old.sha(ev/'SHA256SUMS'),flush=True)
        print('MCPFS_RC_W1_NATIVE_'+status['status']+'; PHYSICAL_NOT_RUN; RELEASE_NOT_ADMITTED',flush=True)

if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('mode',choices=['selftest','run']);p.add_argument('--repo',type=P);p.add_argument('--run-parent',type=P);p.add_argument('--quiet-policy-confirmed',action='store_true');p.add_argument('--host-window-confirmed',action='store_true');p.add_argument('--graph-window-confirmed',action='store_true');a=p.parse_args()
    if a.mode=='selftest': selftest()
    else:
        req(a.host_window_confirmed and a.graph_window_confirmed and a.repo is not None and a.run_parent is not None,'operator confirmations required')
        native(a)

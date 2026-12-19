#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Physical P03-D mounted envelope/template/dynamic skill witness.
Reuses the exact qualified Q3 Case and loader ownership primitives. No cache
or cross-UID witness, tool execution, arbitrary mounts or privileged setup.
"""
import argparse, importlib.util, json, os, pathlib, re, signal, stat, subprocess, sys
P = pathlib.Path
spec = importlib.util.spec_from_file_location('mcpfs_negative', P(__file__).with_name('qualify-negative.py'))
q = importlib.util.module_from_spec(spec); spec.loader.exec_module(q)

def read(a, case, name, path):
    out, err = case.dir/(name+'.bin'), case.dir/(name+'.stderr')
    with out.open('xb') as stdout, err.open('xb') as stderr:
        proc = subprocess.Popen(['/usr/bin/cat','--',str(path)], env=q.ENV, stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr)
        try:
            rc = proc.wait(timeout=15)
            q.need(rc==0, 'resource read failed: '+name)
        finally:
            cleanup=q.stop_owned(proc); q.record(case.dir/(name+'-cleanup.json'),cleanup)
    q.need(cleanup['joined'] and out.stat().st_size<=1_048_576 and err.stat().st_size==0,'resource output bound')
    q.record(case.dir/(name+'.json'),{'path':str(path),'exit':rc,'bytes':out.stat().st_size,'sha256':q.sha(out)})
    return out.read_bytes()

def decode(raw):
    def unique(rows):
        result={}
        for k,v in rows:
            q.need(k not in result,'duplicate envelope key'); result[k]=v
        return result
    return json.loads(raw,object_pairs_hook=unique)

def run_case(a,evidence,env,mode):
    case=q.Case(evidence,mode+'-fidelity'); fixture=runtime=None; ok=False
    try:
        with (case.dir/'fixture.log').open('xb') as log:
            fixture=subprocess.Popen([str(a.fixture),mode,'--p03d-envelope'],env=env,stdin=subprocess.PIPE,stdout=log,stderr=subprocess.STDOUT)
        port=q.port_of(case,fixture)
        argv=q.argv(a,port,case)+['--resource-envelope','--skills','--dynamic-skills',
            '--bind-template','resource://demo/items/{id}','resource://demo/items/a%20b','id','a b']
        q.record(case.dir/'runtime-arguments.json',argv)
        with (case.dir/'runtime.log').open('xb') as log:
            runtime=subprocess.Popen(argv,env=env,stdin=subprocess.DEVNULL,stdout=log,stderr=subprocess.STDOUT)
        case.observe(lambda: fixture.poll() is None and runtime.poll() is None)
        raw=decode(read(a,case,'envelope',case.path/'resources/resource/demo/text'))
        q.need(raw['resultType']=='complete' and type(raw['ttlMs']) is int and raw['ttlMs']==0 and raw['cacheScope']=='private','validated envelope metadata')
        q.need(raw['contents']==[{'uri':'resource://demo/text','mimeType':'text/plain','text':'first'},
            {'uri':'resource://demo/binary','mimeType':'application/octet-stream','blob':'AP8q'},
            {'uri':'resource://demo/text','text':'last'}] and isinstance(raw.get('_meta'),dict),'ordered contents/metadata')
        concrete=decode(read(a,case,'concrete',case.path/'resources/resource/demo/items/a%2520b'))
        q.need(concrete['contents']==[{'uri':'resource://demo/items/a%20b','text':'concrete'}], 'concrete grant result')
        q.need(read(a,case,'dynamic-root',case.path/'skills/dynamic/SKILL.md')==b'---\nname: dynamic\ndescription: Dynamic fixture\n---\nDynamic data.\n','dynamic frontmatter bytes')
        q.need(read(a,case,'dynamic-support',case.path/'skills/dynamic/references/data.bin')==bytes([0,255,42]),'dynamic supporting file')
        runtime.send_signal(signal.SIGTERM); rc=runtime.wait(timeout=30)
        q.need(rc==130,'runtime exit'); q.receipt(case,'cancelled',True,1)
        fixture.stdin.close(); fc=fixture.wait(timeout=15)
        q.need(fc==0 and (case.dir/'fixture.log').read_text().splitlines().count('FIXTURE_JOIN reads=2 calls=0 connections=0 requests=0')==1,'fixture join')
        q.record(case.dir/'process-exits.json',{'runtime':rc,'fixture':fc,'explicitReadCommands':4,'ordinaryProviderReads':2,'toolCalls':0})
        case.finish(); ok=True
    finally:
        q.record(case.dir/'owned-processes.json',{'runtime':q.stop_owned(runtime),'fixture':q.stop_owned(fixture,True)})
        if not ok: case.hold()

def main():
    p=argparse.ArgumentParser()
    for key in ('execute','host-window-confirmed','source-review-confirmed'):p.add_argument('--'+key,action='store_true')
    for key in ('runtime','fixture','stage','evidence-dir'):p.add_argument('--'+key,type=P,required=True)
    for key in ('runtime-sha256','fixture-sha256','helper-sha256','stage-manifest-sha256'):p.add_argument('--'+key,required=True)
    a=p.parse_args()
    q.need(a.execute and a.host_window_confirmed and a.source_review_confirmed,'explicit scope and host approval required')
    q.need(os.getuid()==os.geteuid()!=0 and os.getgid()==os.getegid(),'non-root identity required')
    q.need(subprocess.check_output(['/usr/bin/findmnt','-n','-o','PROPAGATION','-T','/tmp'],env=q.ENV).strip()==b'private','private propagation required')
    q.need(stat.S_ISCHR(P('/dev/fuse').lstat().st_mode) and os.access('/dev/fuse',os.R_OK|os.W_OK),'FUSE unavailable')
    q.need(all(re.fullmatch('[0-9a-f]{64}',v) for v in (a.runtime_sha256,a.fixture_sha256,a.helper_sha256,a.stage_manifest_sha256)),'invalid artifact hash')
    q.verified(a.runtime,a.runtime_sha256,True); q.verified(a.fixture,a.fixture_sha256,True); q.verified(P('/usr/bin/fusermount3'),a.helper_sha256,True)
    names=q.stage_inventory(a.stage,a.stage_manifest_sha256); env={**q.ENV,'LD_LIBRARY_PATH':str(a.stage/'lib')}
    a.evidence_dir.mkdir(mode=0o700,parents=False,exist_ok=False)
    q.record(a.evidence_dir/'artifact-arguments.json',{'runtimeSHA256':a.runtime_sha256,'fixtureSHA256':a.fixture_sha256,'helperSHA256':a.helper_sha256,'stageManifestSHA256':a.stage_manifest_sha256,'mountNamespace':os.readlink('/proc/self/ns/mnt')})
    before=q.loader(a,names,env); q.record(a.evidence_dir/'loader-before.json',before)
    for mode in ('json','sse'):
        run_case(a,a.evidence_dir,env,mode); print('P03D_FIDELITY_CASE_PASS '+mode,flush=True)
    after=q.loader(a,names,env); q.record(a.evidence_dir/'loader-after.json',after)
    q.need(before['dependencies']==after['dependencies'],'loader drift')
    q.verified(a.runtime,a.runtime_sha256,True); q.verified(a.fixture,a.fixture_sha256,True); q.verified(P('/usr/bin/fusermount3'),a.helper_sha256,True)
    q.need(q.stage_inventory(a.stage,a.stage_manifest_sha256)==names,'stage drift')
    print('P03D_FIDELITY_NATIVE_MATRIX_PASS cases=2; PHYSICAL_CACHE_NOT_RUN',flush=True)
    return 0

if __name__=='__main__':
    try: sys.exit(main())
    except (OSError,RuntimeError,ValueError,KeyError,subprocess.SubprocessError,KeyboardInterrupt) as error:
        print('P03D_FIDELITY_HOLD: '+str(error),file=sys.stderr,flush=True); sys.exit(2)

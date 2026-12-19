#!/usr/bin/env python3
"""Read-only verification and isolated Git import. No external remote operation."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess

PACK=Path(__file__).resolve().parent
BASE='80729818fb262567240967d082bb952dbe55d0d5'
BASE_TREE='640f31821ef298e8abb255d555e6d8c921055f21'
PARENT='d2942e4c8fb931b8f6c7d4515fc2512399df4867'
PARENT_TREE='faed25fe134d03dcc6a0b1c85b50f684d4838750'
HEAD='5408cb670707e110ccd2618c3cc6622435f9d3c4'
TREE='c9f256e72305b01fcdc48268c1860594b8abc274'
BRANCH='work/mcpfs-rc-w1-product-closure'
LOCK='6493e53772128b4e70ef0c68c55184cd497bde45'
R='Experimental/MCPFilesystemRuntime/'
Q=R+'Tools/qualification/watch/'
PATHS=['Experimental/MCPFilesystem/Tests/MCPFilesystemTests/RCWatchLifetimeTests.swift',
       R+'Tests/MCPFilesystemRuntimeTests/RCWatchConsumerTests.swift',
       R+'Tests/MCPFilesystemRuntimeTests/RCWatchQuietHTTPTests.swift',R+'WAVE1.md',
       *[Q+x for x in ('CacheFixture.swift','overlay.py','audit.py','test_audit.py','cache_witness.py','plan_controls.py')]]


def require(ok,why):
    if not ok:
        raise RuntimeError(why)


def oid(kind,data):
    return hashlib.sha1(f'{kind} {len(data)}\0'.encode()+data).hexdigest()


def git(repo,*args,raw=False):
    result=subprocess.check_output(['git','--no-replace-objects','-c','core.hooksPath=/dev/null',
        '-c','protocol.allow=never','-c','protocol.file.allow=always','-c','core.fsmonitor=false',
        '-C',str(repo),*map(str,args)],env={**os.environ,'GIT_OPTIONAL_LOCKS':'0','GIT_TERMINAL_PROMPT':'0',
        'GIT_CONFIG_NOSYSTEM':'1','GIT_CONFIG_GLOBAL':'/dev/null'},timeout=180)
    return result if raw else result.decode().strip()


def identity():
    adds={}
    for name in sorted(PATHS):
        path=PACK/'source'/name
        require(not path.is_symlink() and path.is_file(),name)
        data=path.read_bytes()
        adds[name]=dict(blob=oid('blob',data),mode='100644',bytes=len(data),sha256=hashlib.sha256(data).hexdigest())
    return dict(base=BASE,baseTree=BASE_TREE,parent=PARENT,parentTree=PARENT_TREE,head=HEAD,tree=TREE,
                branch=BRANCH,sourceCount=1004+len(PATHS),rootLockBlob=LOCK,additions=adds)


def manifest():
    m=identity()
    require(m==json.loads((PACK/'candidate.json').read_bytes()),'delivery identity mismatch')
    return m


def verify_candidate(repo,m):
    require(m==manifest(),'manifest drift')
    require(git(repo,'rev-parse','HEAD')==HEAD and git(repo,'rev-parse','HEAD^{tree}')==TREE,'candidate identity')
    require(git(repo,'rev-parse',BASE+'^{tree}')==BASE_TREE and git(repo,'rev-parse',PARENT+'^{tree}')==PARENT_TREE,
            'base lineage')
    require(git(repo,'rev-list','--parents','-n','2','HEAD').split()==[HEAD,PARENT,PARENT,BASE],'parent mismatch')
    require(git(repo,'rev-parse','HEAD:Package.resolved')==LOCK and
            len(json.loads((repo/'Package.resolved').read_bytes())['pins'])==27,'root lock')
    require(not git(repo,'status','--porcelain','--untracked-files=all'),'dirty worktree')
    require(git(repo,'diff','--name-status',BASE,HEAD).splitlines()==['A\t'+p for p in sorted(PATHS)],'scope drift')
    entries=git(repo,'ls-tree','-r','-z',HEAD,raw=True).split(b'\0')[:-1]
    require(len(entries)==m['sourceCount'],'unexpected inventory')
    for item in entries:
        meta,raw=item.split(b'\t',1)
        mode,kind,blob=meta.decode().split()
        name=raw.decode()
        path=repo/name
        require(kind=='blob' and mode in ('120000','100644','100755'),'unsupported tracked type')
        require(path.is_symlink()==(mode=='120000'),'symlink drift '+name)
        if path.is_symlink():
            require(path.resolve(strict=True).is_relative_to(repo),'link escapes candidate')
            data=os.fsencode(os.readlink(path))
        else:
            require(path.is_file() and bool(path.stat().st_mode & 0o111)==(mode=='100755'),'mode '+name)
            data=path.read_bytes()
        require(oid('blob',data)==blob,'worktree blob '+name)
        if name in PATHS:
            require(m['additions'][name]['blob']==blob and mode=='100644','unexpected addition '+name)


def materialize(src,dst):
    m=manifest()
    require(not dst.is_symlink() and not dst.exists(),'output must be new')
    dst=dst.parent.resolve(strict=True)/dst.name
    require(all(not dst.is_relative_to(p) and not p.is_relative_to(dst) for p in (src,PACK)),'overlapping directories')
    require(git(src,'rev-parse',BASE+'^{tree}')==BASE_TREE,'base unavailable')
    bundle=PACK/'W1.bundle'
    git(src,'bundle','verify',bundle)
    git(src,'clone','--no-hardlinks','--no-checkout','--',src,dst)
    try:
        git(dst,'cat-file','-e',BASE+'^{commit}')
    except subprocess.CalledProcessError:
        git(dst,'fetch','--no-tags',src,BASE)
    git(dst,'fetch','--no-tags',bundle,'refs/heads/'+BRANCH)
    require(git(dst,'rev-parse','FETCH_HEAD')==HEAD,'bundle tip')
    git(dst,'checkout','--detach',HEAD)
    git(dst,'switch','-c',BRANCH)
    git(dst,'remote','remove','origin')
    verify_candidate(dst,m)
    require(not git(dst,'remote'),'local candidate must have no push destination')
    return dst


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('action',choices=['import','verify'])
    p.add_argument('--repo',type=Path,required=True)
    p.add_argument('--output',type=Path)
    a=p.parse_args()
    root=a.repo.resolve(strict=True)
    if a.action=='import':
        require(a.output is not None,'--output required')
        root=materialize(root,a.output)
    else:
        verify_candidate(root,manifest())
    print('W1_R2_SOURCE_VERIFIED',root,HEAD,TREE,'blobs=1014 pins=27')

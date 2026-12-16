#!/usr/bin/env python3
"""W1 R3 read-only candidate verification and isolated Git import.

R3 is a public GitHub commit, so no private bundle or header reconstruction is
needed. The source of a full clone is fetched by exact object ID; the export has
no push destination. `generate` rebuilds the manifest from Git objects for an
independent reviewer; `verify` and `import` never rewrite it.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess

PACK=Path(__file__).resolve().parent
BASE='80729818fb262567240967d082bb952dbe55d0d5'
BASE_TREE='640f31821ef298e8abb255d555e6d8c921055f21'
PARENT='7e5b3ca9837489e42fd1dbe9c45f3b888e1863d9'
PARENT_TREE='9e0dd9418e6e215925ebafb80968d2817f1ad990'
HEAD='011cd1ca60f9c8b4b5d61232f9c0683d9a3ba90a'
TREE='541b42e1457578d1f4c7ccff8593712861974dbc'
# Exact first-parent lineage above the accepted P03-D base, newest first.
LINEAGE=[HEAD,PARENT,'29d79234775e256efe57b98a5e249d2c534bb058',
         'abe160cc3db63cffff6df0f01e1a9d745810249b','f31a8a63a6aeee32952a6e138078a89205633ead']
BRANCH='work/mcpfs-rc-w1-product-closure'
LOCK='6493e53772128b4e70ef0c68c55184cd497bde45'
BASE_COUNT=1004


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


def identity(repo):
    """Manifest from Git objects only (independent of any worktree)."""
    require(git(repo,'rev-parse',HEAD+'^{tree}')==TREE,'candidate tree unavailable')
    rows=git(repo,'diff','--name-status','--no-renames',BASE,HEAD).splitlines()
    require(rows and all(r.startswith('A\t') for r in rows),'R3 must only add paths above P03-D')
    adds={}
    for row in rows:
        name=row[2:]
        mode,kind,blob=git(repo,'ls-tree',HEAD,'--',name).split('\t')[0].split()
        require(kind=='blob' and mode=='100644','unexpected addition type '+name)
        data=git(repo,'cat-file','blob',blob,raw=True)
        adds[name]=dict(blob=blob,mode=mode,bytes=len(data),sha256=hashlib.sha256(data).hexdigest())
    return dict(base=BASE,baseTree=BASE_TREE,parent=PARENT,parentTree=PARENT_TREE,head=HEAD,tree=TREE,
                branch=BRANCH,sourceCount=BASE_COUNT+len(adds),rootLockBlob=LOCK,additions=adds)


def manifest():
    m=json.loads((PACK/'candidate.json').read_bytes())
    require(set(m)=={'base','baseTree','parent','parentTree','head','tree','branch','sourceCount',
                     'rootLockBlob','additions'},'manifest schema')
    require((m['base'],m['baseTree'],m['parent'],m['parentTree'],m['head'],m['tree'],m['branch'],m['rootLockBlob'])==
            (BASE,BASE_TREE,PARENT,PARENT_TREE,HEAD,TREE,BRANCH,LOCK),'manifest identity')
    require(m['sourceCount']==BASE_COUNT+len(m['additions']),'manifest count')
    return m


def verify_candidate(repo,m):
    require(m==manifest(),'manifest drift')
    require(git(repo,'rev-parse','HEAD')==HEAD and git(repo,'rev-parse','HEAD^{tree}')==TREE,'candidate identity')
    require(git(repo,'rev-parse',BASE+'^{tree}')==BASE_TREE and git(repo,'rev-parse',PARENT+'^{tree}')==PARENT_TREE,
            'base lineage')
    require(git(repo,'rev-list','--first-parent',BASE+'..HEAD').split()==LINEAGE and
            git(repo,'rev-list','--merges',BASE+'..HEAD')=='','lineage mismatch')
    require(git(repo,'rev-parse','HEAD:Package.resolved')==LOCK and
            len(json.loads((repo/'Package.resolved').read_bytes())['pins'])==27,'root lock')
    require(not git(repo,'status','--porcelain','--untracked-files=all'),'dirty worktree')
    require(identity(repo)==m,'scope drift')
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
        if name in m['additions']:
            row=m['additions'][name]
            require(row['blob']==blob and mode=='100644' and row['sha256']==hashlib.sha256(data).hexdigest(),
                    'unexpected addition '+name)


def materialize(src,dst):
    m=manifest()
    require(not dst.is_symlink() and not dst.exists(),'output must be new')
    dst=dst.parent.resolve(strict=True)/dst.name
    require(all(not dst.is_relative_to(p) and not p.is_relative_to(dst) for p in (src,PACK)),'overlapping directories')
    require(git(src,'rev-parse',HEAD+'^{tree}')==TREE,'candidate unavailable in source clone; fetch '+HEAD)
    git(src,'clone','--no-hardlinks','--no-checkout','--',src,dst)
    try:
        git(dst,'cat-file','-e',HEAD+'^{commit}')
    except subprocess.CalledProcessError:
        git(dst,'fetch','--no-tags',src,HEAD)
    git(dst,'checkout','--detach',HEAD)
    git(dst,'switch','-C',BRANCH)
    git(dst,'remote','remove','origin')
    verify_candidate(dst,m)
    require(not git(dst,'remote'),'local candidate must have no push destination')
    return dst


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('action',choices=['import','verify','generate'])
    p.add_argument('--repo',type=Path,required=True)
    p.add_argument('--output',type=Path)
    a=p.parse_args()
    root=a.repo.resolve(strict=True)
    if a.action=='generate':
        print(json.dumps(identity(root),indent=2,sort_keys=True))
        raise SystemExit(0)
    if a.action=='import':
        require(a.output is not None,'--output required')
        root=materialize(root,a.output)
    else:
        verify_candidate(root,manifest())
    m=manifest()
    print('W1_R3_SOURCE_VERIFIED',root,HEAD,TREE,f"blobs={m['sourceCount']} pins=27")

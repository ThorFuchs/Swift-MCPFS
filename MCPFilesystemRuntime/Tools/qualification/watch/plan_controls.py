#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Offline configuration controls. Only 'check' is passed to the native binary."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys

URL = 'https://service.invalid/mcp'
LEAF = '/tmp/mcpfs-policy-example/mnt'
PLAN = [URL, LEAF]
WATCH = ['--resources', '--watch-resource', 'resource://demo/text']
KEY = 'W1_FAKE_KEY'
CASES = {
    'minimal': (PLAN,1),
    'explicit-watch': (PLAN+WATCH+['--cache-ms','4000'],1),
    'two-servers': ([LEAF,'--server','a',URL,'--resources','--server','b',URL,'--skills'],2),
    'named-https-credential': (PLAN+['--bearer-token-env',KEY],1),
    'stdio-parse-only': (['stdio://',LEAF,'--','/does/not/exist'],1),
    'http-bearer': (['http://127.0.0.1/mcp',LEAF,'--bearer-token-env',KEY],'invalidCredentialReference'),
    'implicit-execution': (PLAN+['--execute-tools'],'invalidToolPolicy'),
    'execution-without-grant': (PLAN+['--tools','--execute-tools'],'invalidToolPolicy'),
    'grant-without-execution': (PLAN+['--tools','--allow-tool','demo'],'invalidToolPolicy'),
    'mixed-representations': (PLAN+['--resources','--resource-envelope','--resource-contents'],'invalidResourcePolicy'),
    'envelope-cache': (PLAN+WATCH+['--resource-envelope','--cache-ms','100'],'invalidResourcePolicy'),
    'zero-cap': (PLAN+WATCH+['--cache-ms','0'],'invalidResourcePolicy'),
    'over-cap': (PLAN+WATCH+['--cache-ms','30001'],'invalidResourcePolicy'),
    'unwatched-cache': (PLAN+['--resources','--cache-ms','1'],'invalidResourcePolicy'),
    'duplicate-watch': (PLAN+WATCH+WATCH[1:],'invalidResourcePolicy'),
    'catalog-without-resources': (PLAN+['--watch-catalog'],'invalidResourcePolicy'),
    'skills-require-grant': (PLAN+['--dynamic-skills'],'invalidResourcePolicy'),
    'duplicate-server': ([LEAF,'--server','demo',URL,'--server','demo',URL],'duplicateServer'),
    'user-info': (['https://example@service.invalid/mcp',LEAF],'invalidEndpoint'),
    'query': ([URL+'?a=synthetic',LEAF],'invalidEndpoint'),
    'relative': ([URL,'mnt'],'invalidMountpoint'),
    'dot-component': ([URL,'/tmp/../mnt'],'invalidMountpoint'),
    'unknown-option': (PLAN+['--unrecognized'],'invalidSyntax'),
}


def check(binary, output):
    digest=hashlib.sha256(binary.read_bytes()).hexdigest()
    results={}
    for name,(args,expected) in CASES.items():
        cmd=[str(binary),'check',*args]
        p=subprocess.run(cmd,capture_output=True,timeout=10,stdin=subprocess.DEVNULL,
                         env={'PATH':'/usr/bin:/bin','LC_ALL':'C',KEY:'synthetic-marker'})
        want=((0,f'CONFIGURATION_VALID: {expected} server(s); runtime admission NOT_RUN\n','')
              if isinstance(expected,int) else (64,'',f'CONFIGURATION_REJECTED: {expected}\n'))
        received=(p.returncode,p.stdout.decode(),p.stderr.decode())
        results[name]=dict(argv=cmd,expected=want,received=received)
        output.write_text(json.dumps(dict(binarySHA256=digest,receipts=results),indent=2)+'\n')
        if received!=want:
            raise RuntimeError('check control failed: '+name)
    if hashlib.sha256(binary.read_bytes()).hexdigest()!=digest:
        raise RuntimeError('binary changed')
    print(f'W1_CLI_PLAN_PASS cases={len(results)}')


if __name__=='__main__':
    check(Path(sys.argv[1]),Path(sys.argv[2]))

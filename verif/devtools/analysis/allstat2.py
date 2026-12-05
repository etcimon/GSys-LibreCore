import re, os
for t in ['deep100m','xl10b']:
    try:
        p='/opt/testharness/runs/hyp8-bootwitness-%s/output/run-hyp8.log'%t
        d=open(p,'rb').read()
        cycs=re.findall(rb'cycprog[^\n]*cyc=(\d+)', d)
        u=[m for m in re.finditer(rb'\[uart\] (.)', d, re.DOTALL)]
        ret=re.findall(rb'retired=(\d+)', d)
        sz=os.path.getsize(p)
        print(t, 'cyc', cycs[-1].decode() if cycs else 'starting', 'uart', len(u), 'retired', ret[-1].decode() if ret else '?', 'logsz', sz)
        # check for termination markers
        for marker in [b'CPU time used', b'max.?cycles', b'time.out', b'ASSERT']:
            if re.search(marker, d): print('  has marker:', marker)
    except Exception as e: print(t,'err',e)
# check running sims
import subprocess

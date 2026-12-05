import sys
sys.path.insert(0, '.devin-tmp')
from qsql_helper import run_remote_py
code = r'''
import re,pathlib
p=pathlib.Path('/opt/testharness/runs/mc-directed-l3pf4xpg-t1/output/mc_l3_stride_scan.log')
t=p.read_text(errors='replace') if p.exists() else ''
rows=[]
for m in re.finditer(r'\[cycprog\].*cyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)',t):
    rows.append((int(m.group(1)),int(m.group(2)),m.group(3)))
for cyc,ret,pc in rows[-20:]: print(cyc,ret,pc)
print('rows',len(rows),'maxcyc',max([r[0] for r in rows],default=0))
'''
run_remote_py(code, 40)

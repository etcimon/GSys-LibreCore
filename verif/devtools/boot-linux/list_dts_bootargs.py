import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd=r'''
python3 - <<'PY2'
from pathlib import Path
for p in sorted(Path('/opt/testharness/smt2pkg/lean').glob('g6lc-hyp8-init*.dts')):
 try:s=p.read_text()
 except:continue
 line=next((x.strip() for x in s.splitlines() if 'bootargs' in x),'')
 if line: print(p.name,len(line),line[:80], 'TAIL',line[-50:])
PY2
'''
p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()

echo SP_BEGIN
python3 - <<'PYEOF'
import json,subprocess
from pathlib import Path

def tail(path,n):
 with open(path,'rb') as f:
  f.seek(0,2); sz=f.tell(); f.seek(max(0,sz-n)); return sz,f.read()
for t in ['netbootw17diag','netbootw18full','netbootw20quietstrict']:
 d=Path('/opt/testharness/runs')/('hyp8-netwitness-'+t)/'output'
 print('\n==',t,'==')
 w=json.loads((d/'witness.json').read_text())
 ps=subprocess.run(['ps','-o','pid,etime,pcpu,pmem,stat','-p',str(w['pid'])],capture_output=True,text=True)
 print('pid',w['pid'],ps.stdout.replace('\n',' | '))
 rsz,rb=tail(d/'run-hyp8.log',100000)
 usz,ub=tail(d/'uart.txt',20000)
 print('sizes',rsz,usz)
 cyc=[]
 for line in rb.splitlines():
  if line.startswith(b'[cycprog]'):
   parts=line.decode(errors='replace').split()
   kv=dict((x.split('=',1)+[''])[:2] for x in parts if '=' in x)
   cyc.append((kv.get('cyc'),kv.get('retired'),kv.get('last_pc')))
 print('lastcyc',cyc[-4:])
 print('uart-full')
 print(ub.decode(errors='replace'))
 print('uart-end')
print('done')
PYEOF
echo SP_END

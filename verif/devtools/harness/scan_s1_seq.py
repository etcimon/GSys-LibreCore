import sys, base64
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
remote_code = r'''
import re
p='/opt/testharness/runs/hyp8-bootwitness-1cpu-rvfi/output/trace_rvfi_hart_00.dasm'
seq=[]
with open(p,'r',errors='replace') as f:
 for ln,line in enumerate(f,1):
  if line.startswith('1 0xffffffff80800142 '):
   m=re.search(r'x 9 (0x[0-9a-f]+)',line)
   if m: seq.append((ln,int(m.group(1),16)))
print('count',len(seq))
print('first',[(ln,hex(v)) for ln,v in seq[:12]])
print('last',[(ln,hex(v)) for ln,v in seq[-12:]])
prev=None
for i,(ln,v) in enumerate(seq):
 if prev is not None and v-prev[1] != 24:
  print('discontinuity idx',i,'prev',prev[0],hex(prev[1]),'new',ln,hex(v),'delta',hex((v-prev[1])%(1<<64)))
  print('context',[(a,hex(b)) for a,b in seq[max(0,i-5):i+8]])
  break
 prev=(ln,v)
else:
 print('no discontinuity')
# range exits
for i,(ln,v) in enumerate(seq):
 if not (0xffffffff80a0ba10 <= v < 0xffffffff80a0c5f8):
  print('first_out_of_table idx',i,'line',ln,hex(v),'prev',seq[i-1][0],hex(seq[i-1][1]) if i else None)
  break
'''
b64=base64.b64encode(remote_code.encode()).decode()
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run('printf %s '+b64+' | base64 -d > /tmp/scan_s1_seq.py && python3 /tmp/scan_s1_seq.py',check=False,capture=True,timeout=120)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-1000:])
finally: r.close()

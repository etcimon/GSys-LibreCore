import sys, base64
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
remote_code = r'''
import re
p='/opt/testharness/runs/hyp8-bootwitness-1cpu-rvfi/output/trace_rvfi_hart_00.dasm'
lo=0xffffffff80a0c5c0; hi=0xffffffff80a0c5ff
hits=[]
with open(p,'r',errors='replace') as f:
 for ln,line in enumerate(f,1):
  if ' mem 0xffffffff80a0c' not in line: continue
  m=re.search(r'mem (0x[0-9a-f]+)(?: (0x[0-9a-f]+))?',line)
  if not m: continue
  a=int(m.group(1),16)
  if lo <= a <= hi:
   hits.append((ln,line.strip()))
print('hits',len(hits))
for ln,l in hits[:100]: print(ln,l[:240])
print('last')
for ln,l in hits[-30:]: print(ln,l[:240])
'''
b64=base64.b64encode(remote_code.encode()).decode()
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run('printf %s '+b64+' | base64 -d > /tmp/scan_table_window.py && python3 /tmp/scan_table_window.py',check=False,capture=True,timeout=120)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-1000:])
finally: r.close()

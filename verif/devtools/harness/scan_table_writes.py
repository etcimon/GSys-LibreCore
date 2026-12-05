import sys, base64
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
remote_code = r'''
p='/opt/testharness/runs/hyp8-bootwitness-1cpu-rvfi/output/trace_rvfi_hart_00.dasm'
keys=['mem 0xffffffff80a0c5e0','mem 0xffffffff80a0c5e8','mem 0xffffffff80a0c5f0']
count={k:0 for k in keys}
examples={k:[] for k in keys}
with open(p,'r',errors='replace') as f:
 for ln,line in enumerate(f,1):
  for k in keys:
   if k in line:
    count[k]+=1
    if len(examples[k])<12: examples[k].append((ln,line.strip()))
print('counts',count)
for k in keys:
 print('KEY',k)
 for ln,l in examples[k]: print(ln,l[:220])
# stores that write the wrong value anywhere
wrong=[]
with open(p,'r',errors='replace') as f:
 for ln,line in enumerate(f,1):
  if ' 0xffffffff80800116' in line and 'mem ' in line:
   wrong.append((ln,line.strip()))
   if len(wrong)>=20: break
print('wrongvalue mem examples')
for ln,l in wrong: print(ln,l[:240])
'''
b64=base64.b64encode(remote_code.encode()).decode()
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run('printf %s '+b64+' | base64 -d > /tmp/scan_table_writes.py && python3 /tmp/scan_table_writes.py',check=False,capture=True,timeout=120)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-1000:])
finally: r.close()

import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
center=int(sys.argv[1]) if len(sys.argv)>1 else 15280364
span=int(sys.argv[2]) if len(sys.argv)>2 else 2000
r=th.Remote(th.HOST); r.start_master()
try:
 remote_py=r'''import re
center=CENTER; span=SPAN
path='/opt/testharness/runs/hyp8-bootwitness-1cpu-rvfi/output/trace_rvfi_hart_00.dasm'
start=max(1,center-span); end=center+span
interesting=[]
def interest(pc):
 return (0xffffffff808000f2 <= pc <= 0xffffffff80800146) or (0xffffffff8002e8f4 <= pc <= 0xffffffff8002e95e) or pc in (0xffffffff80657ea0,0xffffffff80657ec0,0xffffffff80657f30,0xffffffff80657f42)
lines=open(path,errors='replace')
pending=None
for ln,line in enumerate(lines,1):
 if ln<start: continue
 if ln>end: break
 m=re.match(r'core\s+0: 0x([0-9a-f]+)',line)
 if m:
  pc=int(m.group(1),16)
  pending=(ln,pc,line.strip()) if interest(pc) else None
  continue
 if pending and re.match(r'1 0x',line):
  print(pending[0],pending[2])
  print(' ',line.strip())
  pending=None
'''.replace('CENTER',str(center)).replace('SPAN',str(span))
 enc=base64.b64encode(remote_py.encode()).decode()
 p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=35)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()

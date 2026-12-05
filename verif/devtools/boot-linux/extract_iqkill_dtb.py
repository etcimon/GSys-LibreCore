import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote=r'''
from pathlib import Path
import struct
b=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf').read_bytes()
magic=b'\xd0\x0d\xfe\xed'
pos=[]; i=0
while True:
 j=b.find(magic,i)
 if j<0: break
 pos.append(j); i=j+1
print('dtb magics',len(pos),[hex(x) for x in pos[:10]])
for j in pos[:5]:
 if j+40<=len(b):
  totalsz=struct.unpack('>I',b[j+4:j+8])[0]
  print(hex(j),'totalsz',hex(totalsz), 'end_ok',j+totalsz<=len(b))
  if 0<totalsz<0x200000 and j+totalsz<=len(b):
   Path(f'/tmp/fwdtb{j:x}.dtb').write_bytes(b[j:j+totalsz])
   print('wrote',f'/tmp/fwdtb{j:x}.dtb')
'''
enc=base64.b64encode(remote.encode()).decode()
cmd='echo '+enc+' | base64 -d | python3; for f in /tmp/fwdtb*.dtb; do echo ==== $f; if command -v dtc >/dev/null 2>&1; then dtc -I dtb -O dts "$f" 2>/dev/null | grep -A4 -B3 -E "timebase-frequency|clint@|timer"; else echo no-dtc; fi; done'
p=r.run(cmd,check=False,capture=True,timeout=35)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-400:])
r.close()

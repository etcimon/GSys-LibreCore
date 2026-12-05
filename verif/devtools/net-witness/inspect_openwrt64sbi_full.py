import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
import struct
b=Path('/opt/testharness/runs/fw1cpu-openwrt-norand64sbi/output/fw_payload.elf').read_bytes()
magic=b'\xd0\x0d\xfe\xed'
pos=[];i=0
while True:
 j=b.find(magic,i)
 if j<0: break
 pos.append(j);i=j+1
print('dtb magics',len(pos),[hex(x) for x in pos[:10]])
for n,j in enumerate(pos[:5]):
 if j+40<=len(b):
  totalsz=struct.unpack('>I',b[j+4:j+8])[0]
  print(hex(j),'totalsz',hex(totalsz),'end_ok',j+totalsz<=len(b))
  if 0<totalsz<0x200000 and j+totalsz<=len(b):
   out=Path(f'/tmp/ow64sbidtb{n}.dtb');out.write_bytes(b[j:j+totalsz]);print('wrote',out)
'''
enc=base64.b64encode(remote.encode()).decode()
cmd='echo '+enc+' | base64 -d | python3; for f in /tmp/ow64sbidtb*.dtb; do echo ==== $f; dtc -I dtb -O dts "$f" 2>/dev/null | grep -A80 -B3 -E "chosen|bootargs|stdout-path|serial|timebase-frequency" | head -220; done'
p=r.run(cmd,check=False,capture=True,timeout=30);print(p.stdout);print(p.stderr[-500:]);r.close()

import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote=r'''
from pathlib import Path
import hashlib
src=Path('/opt/testharness/runs/fw1cpu-openwrt-norand/output/fw_payload.elf')
outdir=Path('/opt/testharness/runs/fw1cpu-openwrt-norand64/output')
outdir.mkdir(parents=True,exist_ok=True)
dst=outdir/'fw_payload.elf'
b=bytearray(src.read_bytes())
off=0x1f000; size=int.from_bytes(b[off+4:off+8],'big'); d=bytes(b[off:off+size])
print('fdt',hex(off),hex(size))
memneedle=bytes.fromhex('00000000800000000000000010000000')
pos=[];i=0
while True:
 j=d.find(memneedle,i)
 if j<0: break
 pos.append(j);i=j+1
if len(pos)!=1: raise SystemExit('ambiguous memory reg '+repr(pos))
mempos=off+pos[0]+12
print('old memory size',hex(int.from_bytes(b[mempos:mempos+4],'big')))
b[mempos:mempos+4]=(0x04000000).to_bytes(4,'big')
print('new memory size',hex(int.from_bytes(b[mempos:mempos+4],'big')))
dst.write_bytes(b)
print('wrote',dst)
print('sha256',hashlib.sha256(dst.read_bytes()).hexdigest())
'''
enc=base64.b64encode(remote.encode()).decode()
p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()

import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote=r'''
from pathlib import Path
import hashlib
src=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf')
outdir=Path('/opt/testharness/runs/fw1cpu-fastsmall/output')
outdir.mkdir(parents=True,exist_ok=True)
dst=outdir/'fw_payload.elf'
b=bytearray(src.read_bytes())
off=0x1f000; size=0x843; d=bytes(b[off:off+size])
# Patch the single /cpus timebase-frequency cell from 12.5 MHz to 4 MHz.
tbneedle=(12500000).to_bytes(4,'big')
pos=[]; i=0
while True:
 j=d.find(tbneedle,i)
 if j<0: break
 pos.append(j); i=j+1
print('dtb timebase occurrences', [hex(x) for x in pos])
if len(pos)!=1:
 raise SystemExit('ambiguous timebase cell')
tbpos=off+pos[0]
b[tbpos:tbpos+4]=(4000000).to_bytes(4,'big')
# Patch the memory node size as part of the unique four-cell reg tuple:
# <0 0x80000000 0 0x10000000> -> <0 0x80000000 0 0x09000000>.
memneedle=bytes.fromhex('00000000800000000000000010000000')
pos=[]; i=0
while True:
 j=d.find(memneedle,i)
 if j<0: break
 pos.append(j); i=j+1
print('dtb memreg occurrences', [hex(x) for x in pos])
if len(pos)!=1:
 raise SystemExit('ambiguous memory reg tuple')
mempos=off+pos[0]+12
b[mempos:mempos+4]=(0x09000000).to_bytes(4,'big')
dst.write_bytes(b)
print('wrote',dst)
print('sha256',hashlib.sha256(dst.read_bytes()).hexdigest())
print('srcsha',hashlib.sha256(src.read_bytes()).hexdigest())
Path('/tmp/fw-fastsmall.dtb').write_bytes(b[off:off+size])
'''
enc=base64.b64encode(remote.encode()).decode()
p=r.run('echo '+enc+' | base64 -d | python3; if command -v dtc >/dev/null; then dtc -I dtb -O dts /tmp/fw-fastsmall.dtb 2>/dev/null | grep -E -A1 "timebase-frequency|memory@|reg = <0x00 0x80000000" | head -8; fi',check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()

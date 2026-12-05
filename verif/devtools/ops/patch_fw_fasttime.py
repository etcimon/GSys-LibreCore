import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote=r'''
from pathlib import Path
import hashlib,struct,os
src=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf')
outdir=Path('/opt/testharness/runs/fw1cpu-fasttime/output')
outdir.mkdir(parents=True,exist_ok=True)
dst=outdir/'fw_payload.elf'
b=bytearray(src.read_bytes())
# The embedded hyp8 Linux DTB was previously located at file offset 0x1f000,
# totalsize 0x843. Patch only its /cpus timebase-frequency cell, not any other
# 12.5 MHz constant that may occur elsewhere in the firmware.
off=0x1f000; size=0x843
needle=(12500000).to_bytes(4,'big')
pos=[]; i=off
while True:
 j=b.find(needle,i,off+size)
 if j<0: break
 pos.append(j); i=j+1
print('dtb timebase occurrences', [hex(x) for x in pos])
if len(pos)!=1:
 raise SystemExit('ambiguous timebase cell')
b[pos[0]:pos[0]+4]=(32768).to_bytes(4,'big')
dst.write_bytes(b)
print('wrote',dst)
print('sha256',hashlib.sha256(dst.read_bytes()).hexdigest())
print('srcsha',hashlib.sha256(src.read_bytes()).hexdigest())
# Confirm extracted DTB now reports 32768 when converted.
Path('/tmp/fw-fasttime.dtb').write_bytes(b[off:off+size])
'''
enc=base64.b64encode(remote.encode()).decode()
p=r.run('echo '+enc+' | base64 -d | python3; if command -v dtc >/dev/null; then dtc -I dtb -O dts /tmp/fw-fasttime.dtb 2>/dev/null | grep -A2 timebase-frequency | head -4; fi',check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()

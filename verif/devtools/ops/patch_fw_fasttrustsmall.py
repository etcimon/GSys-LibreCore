import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote=r'''
from pathlib import Path
import hashlib
src=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf')
outdir=Path('/opt/testharness/runs/fw1cpu-fasttrustsmall/output')
outdir.mkdir(parents=True,exist_ok=True)
dst=outdir/'fw_payload.elf'
b=bytearray(src.read_bytes())
off=0x1f000; size=0x843; d=bytes(b[off:off+size])
# Fast simulated timebase.
needle=(12500000).to_bytes(4,'big')
pos=[]; i=0
while True:
 j=d.find(needle,i)
 if j<0: break
 pos.append(j); i=j+1
if len(pos)!=1: raise SystemExit('ambiguous timebase '+repr(pos))
b[off+pos[0]:off+pos[0]+4]=(32768).to_bytes(4,'big')
# Shrink memory as in fw1cpu-fastsmall to shorten struct-page initialization.
memneedle=bytes.fromhex('00000000800000000000000010000000')
pos=[]; i=0
while True:
 j=d.find(memneedle,i)
 if j<0: break
 pos.append(j); i=j+1
print('memreg occurrences', [hex(x) for x in pos])
if len(pos)!=1: raise SystemExit('ambiguous memory reg tuple')
mempos=off+pos[0]+12
b[mempos:mempos+4]=(0x09000000).to_bytes(4,'big')
# Replace bootargs in-place with an equal/shorter NUL-terminated string that trusts CPU entropy.
old=b'console=ttyS0,115200 earlycon=sbi maxcpus=1 nokaslr rdinit=/init loglevel=7\x00'
new=b'console=ttyS0 earlycon=sbi rdinit=/init random.trust_cpu=on maxcpus=1\x00'
print('lens',len(old),len(new))
if len(new)>len(old): raise SystemExit('new bootargs too long')
new=new+b' '*(len(old)-len(new)-1)+b'\x00'
pos=[]; i=0
while True:
 j=d.find(old,i)
 if j<0: break
 pos.append(j); i=j+1
print('bootargs occurrences', [hex(x) for x in pos])
if len(pos)!=1: raise SystemExit('ambiguous bootargs')
b[off+pos[0]:off+pos[0]+len(old)]=new
dst.write_bytes(b)
print('wrote',dst)
print('sha256',hashlib.sha256(dst.read_bytes()).hexdigest())
'''
enc=base64.b64encode(remote.encode()).decode()
p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()

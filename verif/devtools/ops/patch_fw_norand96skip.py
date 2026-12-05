import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote=r'''
from pathlib import Path
import hashlib
src=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf')
outdir=Path('/opt/testharness/runs/fw1cpu-norand96skip/output')
outdir.mkdir(parents=True,exist_ok=True)
dst=outdir/'fw_payload.elf'
b=bytearray(src.read_bytes())
off=0x1f000; size=0x843; d=bytes(b[off:off+size])
# 32768 Hz diagnostic timebase and small memory, as in prior classification witnesses.
needle=(12500000).to_bytes(4,'big'); pos=[]; i=0
while True:
 j=d.find(needle,i)
 if j<0: break
 pos.append(j);i=j+1
if len(pos)!=1: raise SystemExit('ambiguous timebase '+repr(pos))
b[off+pos[0]:off+pos[0]+4]=(32768).to_bytes(4,'big')
memneedle=bytes.fromhex('00000000800000000000000010000000')
pos=[];i=0
while True:
 j=d.find(memneedle,i)
 if j<0: break
 pos.append(j);i=j+1
if len(pos)!=1: raise SystemExit('ambiguous memory reg '+repr(pos))
mempos=off+pos[0]+12
b[mempos:mempos+4]=(0x06000000).to_bytes(4,'big')
# Diagnostic-only binary patch: make __get_random_u32_below return zero immediately.
# fw .payload starts at file offset 0x27000 and virtual ffffffff80000000 maps there.
va=0xffffffff803617e0
foff=0x27000+(va-0xffffffff80000000)
print('patch offset',hex(foff),'old',b[foff:foff+16].hex())
expect=bytes.fromhex('011122e826e406ec')
if bytes(b[foff:foff+8])!=expect: raise SystemExit('unexpected prologue')
b[foff:foff+8]=bytes.fromhex('1305000067800000')  # li a0,0; ret
print("new",b[foff:foff+16].hex())
# Stronger diagnostic: make cache_random_seq_create return zero without allocating.
va2=0xffffffff801201f6
foff2=0x27000+(va2-0xffffffff80000000)
print("patch2 offset",hex(foff2),"old",b[foff2:foff2+16].hex())
b[foff2:foff2+8]=bytes.fromhex("1305000067800000")
print("new2",b[foff2:foff2+16].hex())
dst.write_bytes(b)
print('wrote',dst)
print('sha256',hashlib.sha256(dst.read_bytes()).hexdigest())
'''
enc=base64.b64encode(remote.encode()).decode()
p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()

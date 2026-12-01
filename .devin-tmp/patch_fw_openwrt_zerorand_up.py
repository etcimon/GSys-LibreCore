import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote=r'''
from pathlib import Path
import hashlib
src=Path('/opt/testharness/runs/fw1cpu-openwrt-norand64sbi1mup/output/fw_payload.elf')
outdir=Path('/opt/testharness/runs/fw1cpu-openwrt-zerorand64sbi1mup/output')
outdir.mkdir(parents=True,exist_ok=True)
dst=outdir/'fw_payload.elf'
b=bytearray(src.read_bytes())
# Diagnostic-only non-acceptance patch: force scalar kernel random integer
# producers to return zero immediately. This avoids repeated unseeded-CRNG
# Blake2s/ChaCha work in the slow simulation. It does not change the RTL or
# canonical acceptance firmware. Payload physical/virtual mapping:
# .payload file offset 0x26000 corresponds to kernel link base ffffffff80000000.
patch=bytes.fromhex('1305000067800000')  # li a0,0; c.ret; padding
expect=bytes.fromhex('397122f806fc8000')
for name,va in [('get_random_u32',0xffffffff8036138a),('get_random_u64',0xffffffff803614a0)]:
    foff=0x26000+(va-0xffffffff80000000)
    old=bytes(b[foff:foff+8])
    print(name,hex(foff),'old',old.hex())
    if old!=expect: raise SystemExit('unexpected prologue for '+name)
    b[foff:foff+8]=patch
    print(name,'new',bytes(b[foff:foff+8]).hex())
dst.write_bytes(b)
sha=hashlib.sha256(dst.read_bytes()).hexdigest()
(outdir/'firmware.sha256').write_text(sha+'  fw_payload.elf\n')
print('wrote',dst)
print('sha256',sha)
'''
enc=base64.b64encode(remote.encode()).decode()
p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()

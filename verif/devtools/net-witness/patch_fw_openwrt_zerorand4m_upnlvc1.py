import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote=r'''
from pathlib import Path
import hashlib
src=Path('/opt/testharness/runs/fw1cpu-openwrt-zerorand64sbi4mupnl/output/fw_payload.elf')
outdir=Path('/opt/testharness/runs/fw1cpu-openwrt-zerorand64sbi4mupnlvc1/output')
outdir.mkdir(parents=True,exist_ok=True)
b=bytearray(src.read_bytes())
# Diagnostic-only non-acceptance patch: reduce the VT console tty_driver line
# count in vty_init from MAX_NR_CONSOLES (63) to 1. The exact instruction is
# ffffffff8081b8f0: li a0,63 (03f00513). hvc0 is independent of VT consoles.
va=0xffffffff8081b8f0
foff=0x26000+(va-0xffffffff80000000)
old=bytes(b[foff:foff+4])
print('vty_lines_off',hex(foff),'old',old.hex())
if old!=bytes.fromhex('1305f003'): raise SystemExit('unexpected li a0,63 encoding')
b[foff:foff+4]=bytes.fromhex('13051000')  # li a0,1
print('new',bytes(b[foff:foff+4]).hex())
dst=outdir/'fw_payload.elf';dst.write_bytes(b)
sha=hashlib.sha256(b).hexdigest();(outdir/'firmware.sha256').write_text(sha+'  fw_payload.elf\n')
print('sha256',sha)
'''
enc=base64.b64encode(remote.encode()).decode()
p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()

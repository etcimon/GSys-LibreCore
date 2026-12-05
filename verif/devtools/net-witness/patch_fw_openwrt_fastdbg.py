import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote=r'''
from pathlib import Path
import hashlib
src=Path('/opt/testharness/runs/fw1cpu-openwrt-zerorand64sbi4mupnlvc1/output/fw_payload.elf')
outdir=Path('/opt/testharness/runs/fw1cpu-openwrt-fastdbg/output')
outdir.mkdir(parents=True,exist_ok=True)
b=bytearray(src.read_bytes())
old=b'console=ttyS0,115200 console=hvc0 earlycon=sbi pty.legacy_count=0 root=/dev/ram rw'
new=b'console=hvc0 earlycon=sbi pty.legacy_count=0 root=/dev/ram rw initcall_debug'
print('oldlen',len(old),'newlen',len(new),new.decode())
pos=b.find(old)
print('bootargs_pos',hex(pos))
if pos<0: raise SystemExit('bootargs not found')
if len(new)+1>91: raise SystemExit('new bootargs exceed property allocation')
b[pos:pos+91]=new+b'\x00'*(91-len(new))
dst=outdir/'fw_payload.elf';dst.write_bytes(b)
sha=hashlib.sha256(b).hexdigest();(outdir/'firmware.sha256').write_text(sha+'  fw_payload.elf\n')
print('sha256',sha)
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()

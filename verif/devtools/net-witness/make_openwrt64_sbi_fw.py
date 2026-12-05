import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
import hashlib,shutil
src=Path('/opt/testharness/runs/fw1cpu-openwrt-norand64/output/fw_payload.elf')
outdir=Path('/opt/testharness/runs/fw1cpu-openwrt-norand64sbi/output')
outdir.mkdir(parents=True,exist_ok=True)
dst=outdir/'fw_payload.elf'
b=src.read_bytes()
old=b'console=ttyS0,115200 earlycon=uart8250,mmio,0x10000000,115200n8 maxcpus=2 root=/dev/ram rw\x00'
new0=b'console=ttyS0,115200 console=hvc0 earlycon=sbi maxcpus=2 root=/dev/ram rw\x00'
print('src exists',src.exists(),'bytes',len(b),'old count',b.count(old),'newlen',len(new0),'oldlen',len(old))
assert b.count(old)==1
assert len(new0)<=len(old)
new=new0+b'\x00'*(len(old)-len(new0))
b=b.replace(old,new,1)
dst.write_bytes(b)
print('wrote',dst,'sha256',hashlib.sha256(b).hexdigest())
print('verify old',b.count(old),'newprefix',b.count(new0))
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',capture=True,check=False,timeout=30);print(p.stdout);print(p.stderr[-500:]);r.close()

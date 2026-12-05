import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
import hashlib
src=Path('/opt/testharness/runs/fw1cpu-openwrt-norand64sbi1m/output/fw_payload.elf')
outdir=Path('/opt/testharness/runs/fw1cpu-openwrt-norand64sbi1m1cpu/output');outdir.mkdir(parents=True,exist_ok=True)
b=src.read_bytes()
old=b'console=hvc0 earlycon=sbi maxcpus=2 root=/dev/ram rw'
new=b'console=hvc0 earlycon=sbi maxcpus=1 root=/dev/ram rw'
print('count',b.count(old),'len',len(old),len(new))
assert b.count(old)==1 and len(old)==len(new)
b=b.replace(old,new,1)
dst=outdir/'fw_payload.elf';dst.write_bytes(b)
sha=hashlib.sha256(b).hexdigest();(outdir/'firmware.sha256').write_text(sha+'  fw_payload.elf\n')
print('sha256',sha)
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',capture_output=True,check=False,timeout=20) if False else r.run('echo '+enc+' | base64 -d | python3',capture=True,check=False,timeout=20)
print(p.stdout);print(p.stderr[-300:]);r.close()

import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
import subprocess,tempfile
b=Path('/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/usr/initramfs_data.cpio').read_bytes()
pos=0;data=None
while pos+110<=len(b):
 h=b[pos:pos+110];vals=[int(h[6+i*8:14+i*8],16) for i in range(13)];body=vals[6];nl=vals[11]
 ns=pos+110;name=b[ns:ns+nl-1].decode(errors='replace');ds=(ns+nl+3)&~3
 if name=='sbin/init':data=b[ds:ds+body];break
 pos=(ds+body+3)&~3
 if name=='TRAILER!!!':break
if data:
 p=Path('/tmp/openwrt-sbin-init');p.write_bytes(data)
 out=subprocess.run(['strings',str(p)],capture_output=True,text=True).stdout
 print(out[:3500])
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()

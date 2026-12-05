import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
import stat
b=Path('/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/usr/initramfs_data.cpio').read_bytes()
pos=0
want={'init','sbin/init','sbin/procd','etc/init.d/boot','etc/inittab','bin/sh','bin/ash','bin/busybox','dev/console','dev/null','lib/libc.so'}
while pos+110<=len(b):
 h=b[pos:pos+110]
 if h[:6] not in (b'070701',b'070702'):break
 vals=[int(h[6+i*8:14+i*8],16) for i in range(13)];mode=vals[1];body=vals[6];nl=vals[11]
 ns=pos+110;name=b[ns:ns+nl-1].decode(errors='replace');ds=(ns+nl+3)&~3
 if name in want:
  data=b[ds:ds+min(body,300)]
  print(name,oct(mode),'len',body,'data',repr(data[:160]))
 pos=(ds+body+3)&~3
 if name=='TRAILER!!!':break
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()

import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
from pathlib import Path
for f in ['/opt/testharness/smt2pkg/Image-openwrt-patched','/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/Image-initramfs','/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux']:
    try:b=Path(f).read_bytes()
    except Exception as e:
        print(f,'ERR',e);continue
    print(f,len(b))
    for s in [b'console=ttyS0,115200n8',b'console=hvc0',b'earlycon=sbi',b'maxcpus=2',b'uio_pdrv_genirq.of_id=g6lc,ai-matrix']:
        print(s.decode(),b.find(s),b.count(s))
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()

import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
from pathlib import Path
for f in ['/opt/testharness/smt2pkg/Image-openwrt-nohvc-patched','/opt/testharness/smt2pkg/Image-openwrt-patched','/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/Image-initramfs']:
 p=Path(f)
 if not p.exists():continue
 b=p.read_bytes();print('===',f,len(b))
 for s in [b'cache_random_seq_create',b'init_cache_random_seq',b'init_freelist_randomization',b'__get_random_u32_below',b'get_random_u32']:
  print(s.decode(),b.count(s),b.find(s))
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()

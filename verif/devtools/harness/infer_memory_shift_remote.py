import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
cases=[('mini',1178074,0x76385c286000),('xrdl7',1569250,0x7b1aecb87000)]
v=Path('/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux').read_bytes()
head=v[0x1000:0x1040]
print('head',head.hex())
for name,pid,base in cases:
 with open(f'/proc/{pid}/mem','rb',buffering=0) as f:
  f.seek(base);data=f.read(32*1024*1024)
 arr=[];st=0
 while len(arr)<8:
  i=data.find(head,st)
  if i<0:break
  arr.append(i);st=i+1
 print(name,'head_hits',[hex(x) for x in arr])
 # expected physical _start load address likely 0x80200000 => dram offset 0x200000
 for i in arr[:3]:print(name,'shift_if_start80200000',hex(i-0x200000))
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|sudo -n python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()

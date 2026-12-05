from pathlib import Path
import re,bisect
syms=[]
for line in Path('/opt/testharness/v2e-min/openwrt.kallsyms.fixed2').read_text().splitlines():
 try:a,t,n=line.split(' ',2);syms.append((int(a,16),n))
 except:pass
syms.sort();addrs=[x[0] for x in syms]
def sym(pc):
 i=bisect.bisect_right(addrs,pc)-1
 return syms[i][1] if i>=0 and 0xffffffff80000000<=pc<0xffffffff80900000 else '-'
keys=['memmap_init_range','memblock_free_all','cgroup_init','proc_root_init','driver_init','device_add','platform_bus_init','cpu_dev_init','memory_dev_init','of_platform_populate','of_platform_default_populate_init','driver_probe_device','really_probe','virtio_mmio_init','virtio_mmio_probe','virtio_net_driver_init','net_dev_init','inet_init','packet_init','unpack_to_rootfs','populate_rootfs','kernel_init_freeable','kernel_init','prepare_namespace','mount_root','run_init_process','free_initmem']
for tag in ['netbootw22nozero','netbootw27ultra','netbootw26patch','netbootw28ultrarf','netbootw29maxsafe']:
 p=Path(f'/opt/testharness/runs/hyp8-netwitness-{tag}/output/run-hyp8.log')
 print('TAG',tag)
 data=p.read_bytes()[-1200000:].decode('utf-8','replace') if p.exists() else ''
 ms=re.findall(r'cyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)',data)
 for k in keys:
  hit=[(int(c),int(r),hex(int(x,16))) for c,r,x in ms if sym(int(x,16))==k]
  if hit: print(' ',k,'first',hit[0],'last',hit[-1],'n',len(hit))
 print(' latest',ms[-1] if ms else '-',sym(int(ms[-1][2],16)) if ms else '-')

from pathlib import Path
orig=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zempty-xrd64-mvmemcpy-a8cpio-skipfree').read_bytes()
new=Path('/opt/testharness/smt2pkg/netboot-netbootw26patch/Image-netboot-netbootw26patch').read_bytes()
# new truncates historical zero padding; compare only common prefix.
n=min(len(orig),len(new))
diffs=[i for i in range(n) if orig[i]!=new[i]]
# coalesce into runs
runs=[]
for i in diffs:
 if not runs or i>runs[-1][1]+1:runs.append([i,i])
 else:runs[-1][1]=i
print('lens',len(orig),len(new),'diffbytes',len(diffs),'diffruns',len(runs))
print('first-runs',[(hex(a),hex(b),b-a+1) for a,b in runs[:30]])
print('last-runs',[(hex(a),hex(b),b-a+1) for a,b in runs[-10:]])
print('outside-init-patch-region',sum(1 for a,b in runs if b<0x800000 or a>0xa1ffff))
# sanity on essential table entries by symbol addresses
syms={}
for l in Path('/opt/testharness/v2e-min/openwrt.kallsyms.fixed2').read_text().splitlines():
 p=l.split()
 if len(p)>=3: syms[p[2]]=int(p[0],16)
for name in ['virtio_mmio_init','virtio_net_driver_init','net_dev_init','inet_init','packet_init','populate_rootfs','init_ramfs_fs','sysctl_core_init','serial8250_init','univ8250_console_init']:
 a=syms[name]; needle=a.to_bytes(8,'little')
 print(name,'orig-count',orig.count(needle),'new-count',new.count(needle),hex(a))
print('noop-bytes',new[0x81db86:0x81db8e].hex())

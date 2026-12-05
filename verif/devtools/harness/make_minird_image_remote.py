from pathlib import Path
import subprocess,hashlib,gzip
base=Path('/opt/testharness/smt2pkg')
ow=Path('/opt/testharness/cache/openwrt-norand')
root=ow/'build_dir/target-riscv64_riscv64_musl/root-sifiveu'
kbuild=ow/'build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93'
work=base/'minird-work';work.mkdir(exist_ok=True)
spec=work/'minird.list'
lines=[
'dir /bin 0755 0 0','dir /lib 0755 0 0','dir /dev 0755 0 0','dir /proc 0755 0 0','dir /sys 0755 0 0','dir /tmp 0755 0 0','dir /root 0700 0 0',
'file /bin/busybox '+str(root/'bin/busybox')+' 0755 0 0',
'slink /bin/sh busybox 0777 0 0','slink /bin/ash busybox 0777 0 0',
'file /lib/libc.so '+str(root/'lib/libc.so')+' 0755 0 0',
'file /lib/libgcc_s.so.1 '+str(root/'lib/libgcc_s.so.1')+' 0755 0 0',
'slink /lib/ld-musl-riscv64.so.1 libc.so 0777 0 0',
'nod /dev/console 0600 0 0 c 5 1','nod /dev/null 0666 0 0 c 1 3']
spec.write_text('\n'.join(lines)+'\n')
cpio=work/'minird.cpio'
with cpio.open('wb') as f:
 p=subprocess.run([str(kbuild/'usr/gen_init_cpio'),str(spec)],stdout=f,stderr=subprocess.PIPE)
 if p.returncode:raise SystemExit('gen_init_cpio failed '+p.stderr.decode(errors='replace'))
raw=cpio.read_bytes();gz=gzip.compress(raw,compresslevel=9,mtime=0)
gzp=work/'minird.cpio.gz';gzp.write_bytes(gz)
src=base/'Image-openwrt-nohvc-zrone';dst=base/'Image-openwrt-nohvc-zmini'
k=bytearray(src.read_bytes());inc=(kbuild/'usr/initramfs_inc_data').read_bytes();off=bytes(k).find(inc[:4096])
if off<0 or bytes(k[off:off+len(inc)])!=inc:raise SystemExit('embedded initramfs not found')
if len(gz)>len(inc):raise SystemExit('mini gzip does not fit')
k[off:off+len(inc)]=gz+bytes(len(inc)-len(gz))
dst.write_bytes(k)
print('cpio_raw',len(raw),'gz',len(gz),'orig_inc',len(inc),'off',off,'reduction_bytes',len(inc)-len(gz))
print('dst',dst,'sha',hashlib.sha256(k).hexdigest(),'size',len(k))
print('gzsha',hashlib.sha256(gz).hexdigest(),'spec',spec)

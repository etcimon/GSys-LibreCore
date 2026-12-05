ls -l /opt/testharness/smt2pkg/*mini* /opt/testharness/smt2pkg/mini* 2>/dev/null | head -30
find /opt/testharness/smt2pkg /opt/testharness/cache/openwrt-norand -maxdepth 4 -iname '*mini*cpio*' -o -iname '*zumini*' 2>/dev/null | head -30
echo fullcpio-dev
python3 - <<'PY'
from pathlib import Path
import os,stat
p=Path('/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/usr/initramfs_data.cpio')
d=p.read_bytes();pos=0;names=[]
while pos+110<=len(d):
 h=d[pos:pos+110]
 if h[:6]!=b'070701':break
 vals=[int(h[i:i+8],16) for i in range(6,110,8)]
 size=vals[6];nsize=vals[13]
 name=d[pos+110:pos+110+nsize-1].decode(errors='ignore')
 names.append((name,size,vals[1]))
 pos += 110+nsize; pos=(pos+3)&~3; pos += size; pos=(pos+3)&~3
 if name=='TRAILER!!!':break
for x in names:
 if x[0] in ('dev','dev/console','dev/null','init','sbin/init','etc/init','bin/sh') or x[0].startswith('dev/'):
  print(x[0],oct(x[2]),x[1])
print('entries',len(names),'hasdevconsole',any(x[0]=='dev/console' for x in names),'hasinit',any(x[0]=='init' for x in names))
PY

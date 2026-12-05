echo ===minird.list
cat /opt/testharness/smt2pkg/minird-work/minird.list 2>/dev/null
echo ===cpio key entries
python3 - <<'PY'
from pathlib import Path
for path in ['/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/usr/initramfs_data.cpio','/opt/testharness/smt2pkg/minird-work/minird.cpio']:
 print('ARCH',path)
 d=Path(path).read_bytes();pos=0;names=[]
 while pos+110<=len(d):
  h=d[pos:pos+110]
  if h[:6]!=b'070701': print('badmagic',pos,h[:6]);break
  vals=[int(h[i:i+8],16) for i in range(6,110,8)]
  size=vals[6];nsize=vals[11]
  name=d[pos+110:pos+110+nsize-1].decode(errors='ignore')
  names.append((name,size,vals[1]))
  pos += 110+nsize; pos=(pos+3)&~3; pos += size; pos=(pos+3)&~3
  if name=='TRAILER!!!':break
 print('entries',len(names),'bytes',len(d),'sumfiles',sum(x[1] for x in names))
 for x in names:
  if x[0] in ('dev','dev/console','dev/null','init','sbin/init','etc/init','bin/sh') or x[0].startswith('dev/'):
   print(x[0],oct(x[2]),x[1])
 print('hasdevconsole',any(x[0]=='dev/console' for x in names),'hasinit',any(x[0]=='init' for x in names))
PY

python3 - <<'PY'
from pathlib import Path
import struct
names=['zrone','zmini','zumini','zumini-e']
bs={n:Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-'+n).read_bytes() for n in names}
inc=Path('/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/usr/initramfs_inc_data').read_bytes()
off=bs['zrone'].find(inc[:4096]);print('inc off',hex(off),'len',len(inc),hex(len(inc)))
for n,b in bs.items():
 print(n,'head@off',b[off:off+24].hex(),'u64end?',b[off+len(inc):off+len(inc)+16].hex())
# examine differing tail isolated offsets for zumini-e vs zumini
b=bs['zumini'];e=bs['zumini-e'];dif=[i for i,(x,y) in enumerate(zip(b,e)) if x!=y]
print('zumini vs e ndif',len(dif),'offsets',[hex(x) for x in dif[:100]])
for x in dif[:20]:print(hex(x),hex(b[x]),hex(e[x]),'around b',b[x-8:x+8].hex(),'e',e[x-8:x+8].hex())
# search little endian original and possible small sizes in files
for val in [len(inc),929792,931840,7303680]:
 pat=struct.pack('<Q',val)
 print('val',val,hex(val),[(n,hex(bs[n].find(pat))) for n in bs])
PY

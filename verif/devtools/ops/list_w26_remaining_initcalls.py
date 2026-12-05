from pathlib import Path
img=Path('/opt/testharness/smt2pkg/netboot-netbootw26patch/Image-netboot-netbootw26patch').read_bytes()
syms={}
for l in Path('/opt/testharness/v2e-min/openwrt.kallsyms.fixed2').read_text().splitlines():
 p=l.split()
 if len(p)>=3: syms[int(p[0],16)]=p[2]
noop=0xffffffff8081db86
print('UNPATCHED')
for off in range(0xa0c5d8,0xa0d290,8):
 a=int.from_bytes(img[off:off+8],'little')
 n=syms.get(a)
 if n and a!=noop:
  print(hex(off),n)

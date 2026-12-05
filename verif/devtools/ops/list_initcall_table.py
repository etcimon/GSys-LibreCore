from pathlib import Path
img=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zempty-xrd64-mvmemcpy-a8cpio-skipfree').read_bytes()
syms={}
for l in Path('/opt/testharness/v2e-min/openwrt.kallsyms.fixed2').read_text().splitlines():
 p=l.split()
 if len(p)>=3: syms[int(p[0],16)]=p[2]
for off in range(0xa0c000,0xa0d300,8):
 a=int.from_bytes(img[off:off+8],'little')
 n=syms.get(a)
 if n:
  print(hex(off),n)

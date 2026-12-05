python3 - <<'PY'
from pathlib import Path
b=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zempty-xrd64-mvmemcpy-a8cpio').read_bytes()
for name,off,expect in [('free_initmem',0x3d72,'0111'),('free_initrd_mem',0x802b4a,'4111')]:
 print(name,hex(off),b[off:off+16].hex(),'expect_prefix',expect,'match',b[off:off+2].hex()==expect)
PY

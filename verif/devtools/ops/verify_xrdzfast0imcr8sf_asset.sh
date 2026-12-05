sha256sum /opt/testharness/runs/fw1cpu-openwrt-initblj12xrdzfast0imcr8sf/output/fw_payload.elf | awk '{print "sha",$1}'
python3 - <<'PY'
from pathlib import Path
b=Path('/opt/testharness/runs/fw1cpu-openwrt-initblj12xrdzfast0imcr8sf/output/fw_payload.elf').read_bytes()
raw=Path('/opt/testharness/smt2pkg/initramfs_data.align8.cpio').read_bytes()
ci=b.find(raw[:65536]);padlen=0x1e00000;base=ci-padlen if ci>=0 else -1
print('cpio_at',hex(ci),'payload_base',hex(base),'aligncpio64k',ci>=0)
if base>=0:
 def off(x):return base+x
 seq=bytes.fromhex('aa8f93360608ddee93f67f0013f77500')
 print('memcpy_prefix',b[off(0x657788):off(0x657798)].hex(),'match',b[off(0x657788):off(0x657798)]==seq)
 print('memcpy_branch',b[off(0x657798):off(0x65779c)].hex(),'branch_ok',b[off(0x657798):off(0x65779c)]==bytes.fromhex('6394e60e'))
 print('freeinitmem_bytes',b[off(0x3d72):off(0x3d76)].hex(),'ret_ok',b[off(0x3d72):off(0x3d74)]==bytes.fromhex('8280'))
 print('freeinitrd_bytes',b[off(0x802b4a):off(0x802b4e)].hex(),'ret_ok',b[off(0x802b4a):off(0x802b4c)]==bytes.fromhex('8280'))
PY

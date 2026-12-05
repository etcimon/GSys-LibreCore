sha256sum /opt/testharness/runs/fw1cpu-openwrt-initblj12xrdzfast0imcr/output/fw_payload.elf | awk '{print "sha",$1}'
python3 - <<'PY'
import re,subprocess
from pathlib import Path
s=subprocess.run(['dtc','-I','dtb','-O','dts','/opt/testharness/smt2pkg/lean/g6lc-hyp8-initblj12xrdzfast0imcr.dtb'],capture_output=True,text=True).stdout
m=re.search(r'bootargs = "([^"]*)"',s)
if m:
 x=m.group(1);eff=x+' console=ttyS0,115200n8                                     uio_pdrv_genirq.of_id=g6lc,ai-matrix'
 print('dtlen',len(x),'effective',len(eff),'efftail',repr(eff[-90:]))
 print('full_matrix',eff.endswith('g6lc,ai-matrix'),'rdinit','rdinit=/sbin/init' in x,'plain_init',' init=/sbin/init' in x,'blacklists',all(z in x for z in ['inet_init','init_jffs2_fs','param_sysfs_builtin_init','slab_sysfs_init']))
print('initrdstart','0x82000000' in s,'initrdend','0x826f7200' in s,'reserved','reserved-memory' in s)
b=Path('/opt/testharness/runs/fw1cpu-openwrt-initblj12xrdzfast0imcr/output/fw_payload.elf').read_bytes()
raw=Path('/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/usr/initramfs_data.cpio').read_bytes()
seq=bytes.fromhex('aa8f93360608ddee93f67f0013f77500')
i=b.find(seq)
print('fullcpio64k',b.find(raw[:65536])>=0,'memcpy_seq',hex(i) if i>=0 else 'missing','branch_ok',i>=0 and b[i+0x10:i+0x14]==bytes.fromhex('6394e60e'))
PY

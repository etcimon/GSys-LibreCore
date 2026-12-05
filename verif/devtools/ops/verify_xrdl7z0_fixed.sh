sha256sum /opt/testharness/runs/fw1cpu-openwrt-initblj12xrdl7z0/output/fw_payload.elf | awk '{print "sha",$1}'
python3 - <<'PY'
import re,subprocess
s=subprocess.run(['dtc','-I','dtb','-O','dts','/opt/testharness/smt2pkg/lean/g6lc-hyp8-initblj12xrdl7z0.dtb'],capture_output=True,text=True).stdout
m=re.search(r'bootargs = "([^"]*)"',s)
if m:
 x=m.group(1);eff=x+' console=ttyS0,115200n8                                     uio_pdrv_genirq.of_id=g6lc,ai-matrix'
 print('dtlen',len(x),'effective',len(eff),'efftail',repr(eff[-80:]))
 print('has full matrix',eff.endswith('g6lc,ai-matrix'),'has earlycon','earlycon=uart8250' in x,'blacklist_end','bpf_sk_storage_map_iter_init' in x)
print('initrdstart','0x82000000' in s,'initrdend','0x826f7200' in s)
from pathlib import Path
b=Path('/opt/testharness/runs/fw1cpu-openwrt-initblj12xrdl7z0/output/fw_payload.elf').read_bytes()
raw=Path('/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/usr/initramfs_data.cpio').read_bytes()
print('fullcpio64k',b.find(raw[:65536])>=0,'emptyhdr',b.find(bytes.fromhex('303730373031'))>=0)
PY

import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
extra='param_sysfs_builtin_init,sched_init_debug,swiotlb_create_default_debugfs,tk_debug_sleep_time_init,bpf_ksym_iter_register,bpf_rstat_kfunc_init,bpf_syscall_sysctl_init,bpf_map_iter_init,bpf_prog_iter_init,bpf_link_iter_init,bpf_cgroup_iter_init,fault_around_debugfs,slab_sysfs_init,pci_resource_alignment_sysfs_init,pci_sysfs_init,clk_debug_init,xdp_metadata_init,bpf_sockmap_iter_init,bpf_sk_storage_map_iter_init'
r=th.Remote(th.HOST);r.start_master()
prep=f'''
from pathlib import Path
base=Path('/opt/testharness/smt2pkg')
s=(base/'lean/g6lc-hyp8-initblj12xrd.dts').read_text()
if 'clk_debug_init' not in s:
 s=s.replace('jent_mod_init loglevel=7','jent_mod_init,{extra} loglevel=7',1)
out=base/'lean/g6lc-hyp8-initblj12xrdl7.dts';out.write_text(s)
import re
m=re.search(r'bootargs = "([^"]*)"',s)
print('bootargs_len',len(m.group(1)) if m else -1,'extra_len',len('{extra}'))
print('has_extra','clk_debug_init' in s)
'''
enc=base64.b64encode(prep.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout)
build=r'''#!/bin/bash
set -euo pipefail
BASE=/opt/testharness/smt2pkg;SRC=$BASE/out/opensbi-fastmemcpy;OUT=$BASE/out-openwrt-initblj12xrdl7;BUILD=$OUT/opensbi-build;RUN=/opt/testharness/runs/fw1cpu-openwrt-initblj12xrdl7/output
mkdir -p "$OUT" "$BUILD" "$RUN"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
python3 /opt/testharness/smt2pkg/software/smt2-linux/scripts/dts_to_dtb.py -i "$BASE/lean/g6lc-hyp8-initblj12xrdl7.dts" -o "$BASE/lean/g6lc-hyp8-initblj12xrdl7.dtb" >/tmp/dts-xrdl7.log 2>&1
make -C "$SRC" O="$BUILD" PLATFORM=generic PLATFORM_DEFCONFIG=hyp8min FW_TEXT_START=0x80000000 FW_PAYLOAD_PATH="$BASE/Image-openwrt-nohvc-zumini-e-xrd64" FW_FDT_PATH="$BASE/lean/g6lc-hyp8-initblj12xrdl7.dtb" CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >/tmp/build-initblj12xrdl7.log 2>&1
cp "$BUILD/platform/generic/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1}' | tee "$RUN/firmware.sha256"
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/bxrdl7.sh;bash /tmp/bxrdl7.sh 2>&1|tail -5',capture=True,check=False,timeout=240);print(p.stdout);r.close()

import sys,base64,os,subprocess
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
prep=r'''
from pathlib import Path
import re
base=Path('/opt/testharness/smt2pkg')
src=base/'lean/g6lc-hyp8-initblj12r.dts'
s=src.read_text()
if 'reserved-memory' not in s: raise SystemExit('reserved-memory missing')
safe='initcall_blacklist=xhci_pci_init,ehci_pci_init,usb_storage_driver_init,virtio_mmio_init,virtio_pci_driver_init,virtio_blk_init,virtio_net_driver_init,virtio_gpu_driver_init,virtio_console_init,gen_pci_driver_init,fu740_pcie_driver_init,xilinx_pcie_driver_init,pcie_portdrv_init,spi_nor_module_init,sifive_spi_driver_init,mmc_spi_driver_init,mmc_blk_init,ocores_i2c_driver_init,sifive_gpio_driver_init,jent_mod_init'
s2,n=re.subn(r'initcall_blacklist=[^ ]+',safe,s,count=1)
if n!=1: raise SystemExit('blacklist replacement failed')
out=base/'lean/g6lc-hyp8-initblj12r2.dts'
out.write_text(s2)
print('prepared',out,'reserved',s2.count('reserved-memory'),'blacklist_entries',safe.count(',')+1)
'''
enc=base64.b64encode(prep.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout)
if p.returncode!=0:r.close();raise SystemExit('dts prep failed')
build=r'''#!/bin/bash
set -euo pipefail
BASE=/opt/testharness/smt2pkg;SRC=$BASE/out/opensbi-fastmemcpy;OUT=$BASE/out-openwrt-initblj12r2;BUILD=$OUT/opensbi-build;RUN=/opt/testharness/runs/fw1cpu-openwrt-initblj12r2/output
mkdir -p "$OUT" "$BUILD" "$RUN"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
python3 /opt/testharness/smt2pkg/software/smt2-linux/scripts/dts_to_dtb.py -i "$BASE/lean/g6lc-hyp8-initblj12r2.dts" -o "$BASE/lean/g6lc-hyp8-initblj12r.dtb"
make -C "$SRC" O="$BUILD" PLATFORM=generic PLATFORM_DEFCONFIG=hyp8min FW_TEXT_START=0x80000000 FW_PAYLOAD_PATH="$BASE/Image-openwrt-nohvc-zrone" FW_FDT_PATH="$BASE/lean/g6lc-hyp8-initblj12r.dtb" CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >/tmp/build-initblj12r2.log 2>&1
cp "$BUILD/platform/generic/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1}' | tee "$RUN/firmware.sha256"
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/bibl12r.sh;bash /tmp/bibl12r.sh 2>&1|tail -8',capture=True,check=False,timeout=180);print(p.stdout)
lines=p.stdout.strip().splitlines();shas=[x for x in lines if len(x)==64 and all(c in '0123456789abcdef' for c in x)]
if not shas:r.close();raise SystemExit('build failed')
sha=shas[-1];tag='hyp8-bootwitness-camref-openwrtinitblj12r2-800';maxcyc=800000000
plus=f'+time_out={maxcyc} +rvfi_notrace +core_nottrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats'
# Correct accidental-looking token kept explicit: the witness uses the same no-trace pair as prior runs.
plus=plus.replace('+core_nottrace','+core_notrace')
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag',tag,'--threads','1','--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2','--env',f'HYP8_FW_SHA256={sha}','--env','HYP8_TOHOST=0','--env',f'HYP8_MAX_CYCLES={maxcyc}','--env','HYP8_PLUSARGS='+plus,'verif/regress/remote/run_hyp8_witness.py']
env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None);print('launch',tag,sha);subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False);r.close()

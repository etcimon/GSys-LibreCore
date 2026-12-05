import sys,base64,os,subprocess
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
black='inet_init,inet6_init,packet_init,br_init,vlan_proto_init,phy_init,phylink_init,fixed_mdio_bus_init,usb_init,xhci_hcd_init,xhci_pci_init,ehci_pci_init,usb_storage_driver_init,virtio_mmio_init,virtio_pci_driver_init,virtio_blk_init,virtio_net_driver_init,virtio_gpu_driver_init,virtio_console_init,gen_pci_driver_init,fu740_pcie_driver_init,xilinx_pcie_driver_init,pcie_portdrv_init,spi_nor_module_init,sifive_spi_driver_init,mmc_spi_driver_init,mmc_blk_init,ocores_i2c_driver_init,input_init,drm_core_init,fbmem_init,leds_init,ata_init,init_scsi,init_mtd,mtdblock_tr_init,sifive_gpio_driver_init,pty_init,con_init,vtconsole_class_init'
prep=r'''
from pathlib import Path
base=Path('/opt/testharness/smt2pkg')
s=(base/'lean/g6lc-hyp8-initfastsstc12.dts').read_text()
black=BLACKREP
if 'initcall_blacklist=' in s:raise SystemExit('blacklist already present')
s=s.replace('pty.legacy_count=0 loglevel=7','pty.legacy_count=0 initcall_blacklist='+black+' loglevel=7',1)
if 'initcall_blacklist=' not in s or 'rdinit=' in s or 'initcall_debug' in s:raise SystemExit('bad bootargs')
(base/'lean/g6lc-hyp8-initblsstc12.dts').write_text(s)
print('prepared','sstc' in s,'<12500000>' in s,'black',s.count('initcall_blacklist='))
'''.replace('BLACKREP',repr(black))
enc=base64.b64encode(prep.encode()).decode();print(r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15).stdout)
build=r'''#!/bin/bash
set -euo pipefail
BASE=/opt/testharness/smt2pkg;SRC=$BASE/out/opensbi-fastmemcpy;OUT=$BASE/out-openwrt-initblsstc12;BUILD=$OUT/opensbi-build;RUN=/opt/testharness/runs/fw1cpu-openwrt-initblsstc12/output
mkdir -p "$OUT" "$BUILD" "$RUN"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
python3 /opt/testharness/smt2pkg/software/smt2-linux/scripts/dts_to_dtb.py -i "$BASE/lean/g6lc-hyp8-initblsstc12.dts" -o "$BASE/lean/g6lc-hyp8-initblsstc12.dtb"
make -C "$SRC" O="$BUILD" PLATFORM=generic PLATFORM_DEFCONFIG=hyp8min FW_TEXT_START=0x80000000 FW_PAYLOAD_PATH="$BASE/Image-openwrt-nohvc-zrone" FW_FDT_PATH="$BASE/lean/g6lc-hyp8-initblsstc12.dtb" CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >/tmp/build-initblsstc12.log 2>&1
cp "$BUILD/platform/generic/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1}' | tee "$RUN/firmware.sha256"
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/bibl12.sh;bash /tmp/bibl12.sh 2>&1|tail -5',capture=True,check=False,timeout=180);print(p.stdout)
lines=p.stdout.strip().splitlines();shas=[x for x in lines if len(x)==64 and all(c in '0123456789abcdef' for c in x)]
if not shas:r.close();raise SystemExit('build failed')
sha=shas[-1];tag='hyp8-bootwitness-camref-openwrtinitblsstc12-800';maxcyc=800000000
plus=f'+time_out={maxcyc} +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats'
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag',tag,'--threads','1','--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2','--env',f'HYP8_FW_SHA256={sha}','--env','HYP8_TOHOST=0x80041730','--env',f'HYP8_MAX_CYCLES={maxcyc}','--env','HYP8_PLUSARGS='+plus,'verif/regress/remote/run_hyp8_witness.py']
env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None);print('launch',tag,sha);subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False);r.close()

import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
base=Path('/opt/testharness/smt2pkg')
src=base/'lean/g6lc-hyp8-initblj12xrdl7z0.dts'
s=src.read_text()
# Evidence-driven fast diagnostic blacklist: start with the broad compressed-control
# hardware/subsystem exclusions, then add filesystems not needed for an initramfs boot,
# pcrypt, and the largest late leaf/sysfs cost centers identified in the compressed boot.
fast='xhci_pci_init,ehci_pci_init,usb_storage_driver_init,virtio_mmio_init,virtio_pci_driver_init,virtio_blk_init,virtio_net_driver_init,virtio_gpu_driver_init,virtio_console_init,gen_pci_driver_init,fu740_pcie_driver_init,xilinx_pcie_driver_init,pcie_portdrv_init,spi_nor_module_init,sifive_spi_driver_init,mmc_spi_driver_init,mmc_blk_init,ocores_i2c_driver_init,input_init,drm_core_init,fbmem_init,leds_init,ata_init,init_scsi,init_mtd,mtdblock_tr_init,sifive_gpio_driver_init,pty_init,con_init,vtconsole_class_init,jent_mod_init,inet_init,inet_blackhole_dev_init,inet6_init,packet_init,br_init,vlan_proto_init,phy_init,phylink_init,fixed_mdio_bus_init,usb_init,xhci_hcd_init,init_jffs2_fs,init_squashfs_fs,ext4_init_fs,pcrypt_init,param_sysfs_builtin_init,slab_sysfs_init,pci_sysfs_init,clk_debug_init'
lines=s.splitlines()
for i,line in enumerate(lines):
 if 'bootargs = ' not in line:continue
 pre=line.split('initcall_blacklist=',1)[0]+'initcall_blacklist='
 # Preserve the trailing loglevel token only. The OpenSBI/appended console and UIO tail
 # is outside this DTS property.
 if ' loglevel=7";' not in line:raise SystemExit('unexpected bootargs suffix')
 lines[i]=pre+fast+' loglevel=7";'
 break
else:raise SystemExit('bootargs not found')
out=base/'lean/g6lc-hyp8-initblj12xrdzfast0.dts';out.write_text('\n'.join(lines)+'\n')
line=next(x.strip() for x in lines if 'bootargs = ' in x)
print('bootargs_line_len',len(line),'tail',line[-100:])
# The empirical command-line budget is about 1000 bytes after the OpenSBI appended
# console/uio tail. z0 at 907 fits fully; keep this within the same envelope.
if len(line)>907:raise SystemExit('bootargs line too long for full uio tail')
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout)
if p.returncode!=0:r.close();raise SystemExit('dts prep failed')
build=r'''#!/bin/bash
set -euo pipefail
BASE=/opt/testharness/smt2pkg;SRC=$BASE/out/opensbi-fastmemcpy;OUT=$BASE/out-openwrt-initblj12xrdzfast0;BUILD=$OUT/opensbi-build;RUN=/opt/testharness/runs/fw1cpu-openwrt-initblj12xrdzfast0/output
mkdir -p "$OUT" "$BUILD" "$RUN"
python3 /opt/testharness/smt2pkg/software/smt2-linux/scripts/dts_to_dtb.py -i "$BASE/lean/g6lc-hyp8-initblj12xrdzfast0.dts" -o "$BASE/lean/g6lc-hyp8-initblj12xrdzfast0.dtb"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
test -f "$BASE/Image-openwrt-nohvc-zempty-xrd64"
make -C "$SRC" O="$BUILD" PLATFORM=generic PLATFORM_DEFCONFIG=hyp8min FW_TEXT_START=0x80000000 FW_PAYLOAD_PATH="$BASE/Image-openwrt-nohvc-zempty-xrd64" FW_FDT_PATH="$BASE/lean/g6lc-hyp8-initblj12xrdzfast0.dtb" CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >/tmp/build-initblj12xrdzfast0.log 2>&1
cp "$BUILD/platform/generic/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1}' | tee "$RUN/firmware.sha256"
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/bxrdzfast0.sh;bash /tmp/bxrdzfast0.sh 2>&1|tail -8',capture=True,check=False,timeout=240);print(p.stdout)
r.close()

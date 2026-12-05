#!/bin/bash
set -euo pipefail
BASE=/opt/testharness/runs/hyp8-net-netprobe2-fw/output
HYP=/opt/testharness/runs/hyp8-net-netboot10-pgo-build/output/source/verif/regress/remote/hyp8
SRC=/opt/testharness/runs/hyp8-net-coherent-firmware2/output/opensbi
PAYLOAD=/opt/testharness/runs/hyp8-net-coherent-firmware2/output/inputs/linux-payload.bin
mkdir -p "$BASE"
cp "$HYP/g6lc-hyp8-linux.dts" "$BASE/g6lc-hyp8-netprobe2.dts"
python3 - <<'PYEDIT'
from pathlib import Path
p=Path('/opt/testharness/runs/hyp8-net-netprobe2-fw/output/g6lc-hyp8-netprobe2.dts')
s=p.read_text()
old='console=ttyS0,115200 earlycon=sbi maxcpus=1 nokaslr rdinit=/init loglevel=7'
skip='populate_rootfs,inet_init,inet6_init,packet_init,br_init,vlan_proto_init,phy_init,phylink_init,fixed_mdio_bus_init,usb_init,xhci_hcd_init,xhci_pci_init,ehci_pci_init,usb_storage_driver_init,virtio_pci_driver_init,virtio_blk_init,virtio_gpu_driver_init,virtio_console_init,gen_pci_driver_init,fu740_pcie_driver_init,xilinx_pcie_driver_init,pcie_portdrv_init,spi_nor_module_init,sifive_spi_driver_init,mmc_spi_driver_init,mmc_blk_init,ocores_i2c_driver_init,input_init,drm_core_init,fbmem_init,leds_init,ata_init,init_scsi,init_mtd,mtdblock_tr_init,sifive_gpio_driver_init,jent_mod_init,init_jffs2_fs,init_squashfs_fs,ext4_init_fs,pcrypt_init'
new=old + ' initcall_blacklist=' + skip
if old not in s: raise SystemExit('bootargs needle missing')
p.write_text(s.replace(old,new,1))
PYEDIT
dtc -i "$HYP" -I dts -O dtb -o "$BASE/g6lc-hyp8-netprobe2.dtb" "$BASE/g6lc-hyp8-netprobe2.dts"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
make -C "$SRC" O="$BASE/build" PLATFORM=generic FW_TEXT_START=0x80000000 FW_PAYLOAD_OFFSET=0x200000 FW_PAYLOAD_FDT_ADDR=0x88000000 FW_PAYLOAD_PATH="$PAYLOAD" FW_FDT_PATH="$BASE/g6lc-hyp8-netprobe2.dtb" CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >"$BASE/build.log" 2>&1
cp "$BASE/build/platform/generic/firmware/fw_payload.elf" "$BASE/fw_payload.elf"
sha256sum "$BASE/fw_payload.elf" >"$BASE/firmware.sha256"
echo NETPROBE2_FW_READY $(date -Is) | tee "$BASE/ready"
mkdir -p /opt/testharness/runs/hyp8-net-netboot10-netprobe2/output
cd /opt/testharness/runs/hyp8-net-netboot10-netprobe2/output
if test -f run-hyp8.log; then mv run-hyp8.log run-hyp8-prev.log; fi
nohup /opt/testharness/runs/hyp8-net-netboot10-pgo-build/output/model/Variane_testharness +tohost_addr=0 +debug_disable +max-cycles=120000000 +time_out=120000000 +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 "$BASE/fw_payload.elf" >run-hyp8.log 2>&1 &
echo $! >witness.pid
echo NETPROBE2_LINUX_PID=$(cat witness.pid) $(date -Is) | tee -a "$BASE/ready"

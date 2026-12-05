#!/bin/bash
set -euo pipefail
BASE=/opt/testharness/runs/hyp8-net-netprobe4-fw/output
HYP=/opt/testharness/runs/hyp8-net-netboot31-usedctr-pgo-build/output/source/verif/regress/remote/hyp8
SRC=/opt/testharness/runs/hyp8-net-coherent-firmware2/output/opensbi
PAYLOAD=/opt/testharness/runs/hyp8-net-coherent-firmware2/output/inputs/linux-payload.bin
mkdir -p "$BASE"
cp "$HYP/g6lc-hyp8-linux.dts" "$BASE/g6lc-hyp8-netprobe4.dts"
python3 - <<'PYEDIT'
from pathlib import Path
p=Path('/opt/testharness/runs/hyp8-net-netprobe4-fw/output/g6lc-hyp8-netprobe4.dts')
s=p.read_text()
old='console=ttyS0,115200 earlycon=sbi maxcpus=1 nokaslr rdinit=/init loglevel=7'
skip='populate_rootfs,inet_init,inet6_init,packet_init,br_init,vlan_proto_init,phy_init,phylink_init,fixed_mdio_bus_init,usb_init,xhci_hcd_init,xhci_pci_init,ehci_pci_init,usb_storage_driver_init,virtio_pci_driver_init,virtio_blk_init,virtio_gpu_driver_init,virtio_console_init,gen_pci_driver_init,fu740_pcie_driver_init,xilinx_pcie_driver_init,pcie_portdrv_init,spi_nor_module_init,sifive_spi_driver_init,mmc_spi_driver_init,mmc_blk_init,ocores_i2c_driver_init,input_init,drm_core_init,fbmem_init,leds_init,ata_init,init_scsi,init_mtd,mtdblock_tr_init,sifive_gpio_driver_init,jent_mod_init,init_jffs2_fs,init_squashfs_fs,ext4_init_fs,pcrypt_init,pci_driver_init,pci_sysfs_init,pci_proc_init,pci_hotplug_init,shpcd_init,switchtec_init,serial_pci_driver_init,exar_pci_driver_init,of_platform_serial_driver_init,sifive_serial_init,macb_driver_init,cavium_ptp_driver_init,net_failover_init,failover_init,uio_init,uio_pdrv_genirq_init,ehci_hcd_init,xhci_hcd_init,goldfish_rtc_init,gpio_poweroff_driver_init,gpio_restart_driver_init,restart_poweroff_driver_init,syscon_reboot_driver_init,syscon_poweroff_driver_init,sifive_edac_init,mmc_pwrseq_simple_driver_init,mmc_pwrseq_emmc_driver_init,sdhci_drv_init,sdhci_pltfm_drv_init,sdhci_cdns_driver_init,led_pwm_driver_init,timer_led_trigger_init,ledtrig_disk_init,heartbeat_trig_init,defon_led_trigger_init,netdev_led_trigger_init,esrt_sysfs_init,init_fat_fs,init_vfat_fs,init_nls_cp437,init_nls_iso8859_1,ovl_init,init_mqueue_fs,journal_init,deadline_init,kyber_init,throtl_init,blake2s_mod_init'
new=old + ' ignore_loglevel initcall_debug initcall_blacklist=' + skip
if old not in s: raise SystemExit('bootargs needle missing')
p.write_text(s.replace(old,new,1))
PYEDIT
dtc -i "$HYP" -I dts -O dtb -o "$BASE/g6lc-hyp8-netprobe4.dtb" "$BASE/g6lc-hyp8-netprobe4.dts"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
make -C "$SRC" O="$BASE/build" PLATFORM=generic FW_TEXT_START=0x80000000 FW_PAYLOAD_OFFSET=0x200000 FW_PAYLOAD_FDT_ADDR=0x88000000 FW_PAYLOAD_PATH="$PAYLOAD" FW_FDT_PATH="$BASE/g6lc-hyp8-netprobe4.dtb" CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >"$BASE/build.log" 2>&1
cp "$BASE/build/platform/generic/firmware/fw_payload.elf" "$BASE/fw_payload.elf"
sha256sum "$BASE/fw_payload.elf" >"$BASE/firmware.sha256"
echo NETPROBE4_FW_READY $(date -Is) | tee "$BASE/ready"
mkdir -p /opt/testharness/runs/hyp8-net-netboot27-netprobe4/output
cd /opt/testharness/runs/hyp8-net-netboot27-netprobe4/output
if test -f run-hyp8.log; then mv run-hyp8.log run-hyp8-prev.log; fi
nohup /opt/testharness/runs/hyp8-net-netboot31-usedctr-pgo-build/output/model/Variane_testharness +tohost_addr=0 +debug_disable +max-cycles=300000000 +time_out=300000000 +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 "$BASE/fw_payload.elf" >run-hyp8.log 2>&1 &
echo $! >witness.pid
echo NETPROBE4_LINUX_PID=$(cat witness.pid) $(date -Is) | tee -a "$BASE/ready"

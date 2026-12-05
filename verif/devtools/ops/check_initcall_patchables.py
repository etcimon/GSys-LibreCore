from pathlib import Path
img=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zempty-xrd64-mvmemcpy-a8cpio-skipfree').read_bytes()
syms={}
for l in Path('/opt/testharness/v2e-min/openwrt.kallsyms.fixed2').read_text().splitlines():
 p=l.split()
 if len(p)>=3: syms[p[2]]=int(p[0],16)
names='''inet6_init br_init vlan_proto_init virtio_pci_driver_init virtio_blk_init virtio_gpu_driver_init virtio_console_init gen_pci_driver_init xilinx_pcie_driver_init fu740_pcie_driver_init switchtec_init macb_driver_init cavium_ptp_driver_init net_failover_init failover_init phylink_init fixed_mdio_bus_init phy_module_init ehci_hcd_init xhci_hcd_init usb_storage_driver_init init_sd spi_nor_module_init sifive_spi_driver_init mmc_blk_init sdhci_drv_init mmc_spi_driver_init sdhci_pltfm_drv_init sdhci_cdns_driver_init ext4_init_fs init_jffs2_fs jent_mod_init pcrypt_init check_unaligned_access_boot_cpu uio_init uio_pdrv_genirq_init pps_init ptp_init edac_init vga_arb_device_init pcie_portdrv_init pci_hotplug_init shpcd_init genl_init netdev_genl_init ethnl_init bpf_prog_test_run_init ovl_init init_scsi usb_init spi_init ata_init mmc_init deadline_init kyber_init init_squashfs_fs serial_pci_driver_init exar_pci_driver_init ehci_pci_init xhci_pci_init mtdsplit_squashfs_init mtdblock_tr_init init_mtd pci_sysfs_init pci_proc_init pcie_hp_init pcie_aer_init pcie_dpc_init'''.split()
bad=[]
for n in names:
 a=syms.get(n)
 if a is None:
  bad.append((n,'missing')); continue
 cnt=img.count(a.to_bytes(8,'little'))
 if cnt!=1: bad.append((n,'count'+str(cnt)))
print('names',len(names),'bad',bad)
print('all-ok' if not bad else 'not-ok')
for n in ['pci_driver_init','pci_slot_init','virtio_mmio_init','virtio_net_driver_init','net_dev_init','inet_init','packet_init','input_init','leds_init']:
 a=syms.get(n); print(n,hex(a) if a else 'missing',img.count(a.to_bytes(8,'little')) if a else '-')

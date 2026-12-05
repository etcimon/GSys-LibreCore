V=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux
TC=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
for n in xhci_pci_init ehci_pci_init usb_storage_driver_init virtio_mmio_init virtio_pci_driver_init virtio_blk_init virtio_net_driver_init virtio_gpu_driver_init virtio_console_init gen_pci_driver_init fu740_pcie_driver_init xilinx_pcie_driver_init pcie_portdrv_init spi_nor_module_init sifive_spi_driver_init mmc_spi_driver_init mmc_blk_init ocores_i2c_driver_init sifive_gpio_driver_init jent_mod_init; do
 if $TC/nm "$V" 2>/dev/null | grep -q " $n$"; then echo yes $n; else echo no $n; fi
done

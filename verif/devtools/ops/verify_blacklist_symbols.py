import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
names='inet_init,inet6_init,packet_init,br_init,vlan_proto_init,phy_init,phylink_init,fixed_mdio_bus_init,usb_init,xhci_hcd_init,xhci_pci_init,ehci_pci_init,usb_storage_driver_init,virtio_mmio_init,virtio_pci_driver_init,virtio_blk_init,virtio_net_driver_init,virtio_gpu_driver_init,virtio_console_init,gen_pci_driver_init,fu740_pcie_driver_init,xilinx_pcie_driver_init,pcie_portdrv_init,spi_nor_module_init,sifive_spi_driver_init,mmc_spi_driver_init,mmc_blk_init,ocores_i2c_driver_init,input_init,drm_core_init,fbmem_init,leds_init,ata_init,init_scsi,init_mtd,mtdblock_tr_init,sifive_gpio_driver_init,pty_init,con_init,vtconsole_class_init'.split(',')
remote='''
import subprocess,sys
base='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux'
want=open('/tmp/blnames').read().split()
out=subprocess.run(['nm',base],capture_output=True,text=True).stdout
syms={x.split()[-1] for x in out.splitlines() if len(x.split())>=3}
for n in want: print(n,'YES' if n in syms else 'NO')
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode((' '.join(names)+'\n').encode()).decode();r.run('echo '+enc+'|base64 -d >/tmp/blnames',capture=True,check=False,timeout=10);enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()

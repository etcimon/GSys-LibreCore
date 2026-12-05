python3 - <<'PY'
import struct
b=open('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zumini-e','rb').read();numpos=0xe00368
num=struct.unpack_from('<Q',b,numpos)[0];pos=numpos+8;names=[]
for i in range(num):
 n=b[pos];names.append(b[pos+1:pos+1+n].decode());pos+=1+n
ss=set(x[1:] if x and x[0] in 'tTwW' else x for x in names)
# actual names in kallsyms have leading type char stripped in prior parser logic differently; use substring exact ending too
extra="xhci_pci_init,ehci_pci_init,usb_storage_driver_init,virtio_mmio_init,virtio_pci_driver_init,virtio_blk_init,virtio_net_driver_init,virtio_gpu_driver_init,virtio_console_init,gen_pci_driver_init,fu740_pcie_driver_init,xilinx_pcie_driver_init,pcie_portdrv_init,spi_nor_module_init,sifive_spi_driver_init,mmc_spi_driver_init,mmc_blk_init,ocores_i2c_driver_init,sifive_gpio_driver_init".split(",")
for n in extra:
 found=n in ss or any(x.endswith(n) for x in ss)
 print(('yes' if found else 'no '),n)
PY

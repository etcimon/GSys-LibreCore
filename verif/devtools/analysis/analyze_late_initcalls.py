import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote=r'''
import subprocess,bisect,struct
base='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93'
vml=base+'/vmlinux';tc='/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-'
out=subprocess.run([tc+'nm','-n',vml],capture_output=True,text=True).stdout
syms={};ordered=[]
for ln in out.splitlines():
 p=ln.split()
 if len(p)>=3:
  try:a=int(p[0],16);syms[p[2]]=a;ordered.append((a,p[2]))
  except:pass
ordered.sort();addrs=[x[0] for x in ordered]
def sym(a):
 i=bisect.bisect_right(addrs,a)-1
 return ordered[i][1] if i>=0 else '?'
secv=0xffffffff80a00000;seco=0x830000;b=open(vml,'rb').read()
black=set('xhci_pci_init,ehci_pci_init,usb_storage_driver_init,virtio_mmio_init,virtio_pci_driver_init,virtio_blk_init,virtio_net_driver_init,virtio_gpu_driver_init,virtio_console_init,gen_pci_driver_init,fu740_pcie_driver_init,xilinx_pcie_driver_init,pcie_portdrv_init,spi_nor_module_init,sifive_spi_driver_init,mmc_spi_driver_init,mmc_blk_init,ocores_i2c_driver_init,sifive_gpio_driver_init,jent_mod_init'.split(','))
for level in [4,5,6,7]:
 s=syms.get('__initcall%d_start'%level);e=syms.get('__initcall%d_end'%(level+1)) if level<7 else syms.get('__initcall_end')
 ents=[]
 for a in range(s,e,8):
  off=seco+(a-secv);fp=struct.unpack_from('<Q',b,off)[0];ents.append(sym(fp))
 print('\nLEVEL',level,'count',len(ents))
 for i,n in enumerate(ents):
  mark='BLACK' if n in black else ''
  interesting=bool(mark) or any(k in n for k in ['net','inet','pci','usb','mmc','sdhci','virtio','input','led','ata','scsi','fb','sysfs','debug','bpf','crypto','clk','gpio','spi','i2c','phy','tty','console','pty','param','slab','lru'])
  if interesting: print(i,n,mark)
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>/dev/null',capture=True,check=False,timeout=30);print(p.stdout);r.close()

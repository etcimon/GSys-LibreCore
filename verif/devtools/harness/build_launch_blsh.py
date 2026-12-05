import sys,base64,os,subprocess,time
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
bootargs='console=ttyS0 earlycon=uart8250,mmio32,0x10000000 pty.legacy_count=0 rdinit=/bin/sh loglevel=7 initcall_debug initcall_blacklist=inet_init,inet6_init,packet_init,br_init,vlan_proto_init,phy_init,phylink_init,fixed_mdio_bus_init,usb_init,xhci_hcd_init,xhci_pci_init,ehci_pci_init,usb_storage_driver_init,virtio_mmio_init,virtio_pci_driver_init,virtio_blk_init,virtio_net_driver_init,virtio_gpu_driver_init,virtio_console_init,gen_pci_driver_init,fu740_pcie_driver_init,xilinx_pcie_driver_init,pcie_portdrv_init,spi_nor_module_init,sifive_spi_driver_init,mmc_spi_driver_init,mmc_blk_init,ocores_i2c_driver_init,input_init,drm_core_init,fbmem_init,leds_init,ata_init,init_scsi,init_mtd,mtdblock_tr_init,sifive_gpio_driver_init,pty_init,con_init,vtconsole_class_init'
print('bootargs_len',len(bootargs))
if len(bootargs)>950: raise SystemExit('bootargs too long')
remote=r'''
from pathlib import Path
import re,hashlib
base=Path('/opt/testharness/smt2pkg')
fw=Path('/opt/testharness/runs/fw1cpu-openwrt-leanshnohvc/output/fw_payload.elf').read_bytes()
img=fw[0x26000:0x26000+21871616]
if len(img)!=21871616: raise SystemExit('short image')
(base/'Image-openwrt-nohvc-patched').write_bytes(img)
print('image_sha',hashlib.sha256(img).hexdigest(),len(img))
dts=(base/'lean/g6lc-hyp8-leansh.dts').read_text()
newargs=open('/tmp/blsh-bootargs').read().strip()
dts2,n=re.subn(r'bootargs = "[^"]*";','bootargs = "'+newargs+'";',dts,count=1)
print('bootargs_replacements',n)
if n!=1: raise SystemExit('bootargs replacement failed')
(base/'lean/g6lc-hyp8-blsh.dts').write_text(dts2)
'''
r=th.Remote(th.HOST);r.start_master()
# copy bootargs as a remote temp file to avoid shell quoting
import tempfile
b64args=base64.b64encode((bootargs+'\n').encode()).decode();p=r.run('echo '+b64args+'|base64 -d >/tmp/blsh-bootargs',capture=True,check=False,timeout=10)
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout)
build=r'''#!/bin/bash
set -euxo pipefail
BASE=/opt/testharness/smt2pkg
OUT=$BASE/out-openwrt-blsh
RUN=/opt/testharness/runs/fw1cpu-openwrt-blsh/output
mkdir -p "$OUT" "$RUN"
python3 /opt/testharness/smt2pkg/software/smt2-linux/scripts/dts_to_dtb.py -i /opt/testharness/smt2pkg/lean/g6lc-hyp8-blsh.dts -o /opt/testharness/smt2pkg/lean/g6lc-hyp8-blsh.dtb
cd "$BASE"
export G6LC_SMT2=$BASE/software/smt2-linux
export SMT2_LINUX_OUT="$OUT"
export OPENSBI_SRC="$BASE/out/opensbi-fastmemcpy"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
export LINUX_IMAGE=$BASE/Image-openwrt-nohvc-patched
export G6LC_DTS=/opt/testharness/smt2pkg/lean/g6lc-hyp8-blsh.dts
export G6LC_DTB=/opt/testharness/smt2pkg/lean/g6lc-hyp8-blsh.dtb
bash software/smt2-linux/scripts/build-opensbi-smt2.sh --skip-fetch
cp "$OUT/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1"  fw_payload.elf"}' | tee "$RUN/firmware.sha256"
echo BLSH_PACKAGE_DONE
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/build-blsh.sh;chmod +x /tmp/build-blsh.sh;bash /tmp/build-blsh.sh 2>&1 | tail -30',capture=True,check=False,timeout=120);print(p.stdout);print(p.stderr[-500:])
p=r.run("awk '{print $1}' /opt/testharness/runs/fw1cpu-openwrt-blsh/output/firmware.sha256 2>/dev/null",capture=True,check=False,timeout=10);sha=p.stdout.strip().splitlines()[-1] if p.stdout.strip() else '';r.close()
print('sha',sha)
if len(sha)!=64: raise SystemExit('build/package failed')
tag='hyp8-bootwitness-camref-openwrtblsh300';maxcyc=300000000
plus=f'+time_out={maxcyc} +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats'
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag',tag,'--threads','1',
 '--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2','--env',f'HYP8_FW_SHA256={sha}',
 '--env','HYP8_TOHOST=0x80041730','--env',f'HYP8_MAX_CYCLES={maxcyc}','--env','HYP8_PLUSARGS='+plus,
 'verif/regress/remote/run_hyp8_witness.py']
env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None)
print('launch',tag)
subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)

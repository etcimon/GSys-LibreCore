import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
import hashlib,struct
base=Path('/opt/testharness/smt2pkg');kbuild=Path('/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93')
# Generate a trailer-only embedded initramfs. The external full OpenWrt archive already
# contains dev/console, dev/null, busybox, init, and all runtime libraries, so the mini
# fallback archive is redundant for this diagnostic and costs rootfs-copy time.
import subprocess
spec=Path('/tmp/empty-initrd.list');spec.write_text('')
cpio0=base/'emptyrd.cpio'
with cpio0.open('wb') as f:
 p=subprocess.run([str(kbuild/'usr/gen_init_cpio'),str(spec)],stdout=f,stderr=subprocess.PIPE)
if p.returncode:raise SystemExit('gen_init_cpio failed '+p.stderr.decode(errors='replace'))
raw=cpio0.read_bytes()
if len(raw)!=512 or raw.find(b'TRAILER!!!')!=110:raise SystemExit(f'unexpected empty cpio len {len(raw)}')
src=base/'Image-openwrt-nohvc-zrone';dst=base/'Image-openwrt-nohvc-zempty'
k=bytearray(src.read_bytes());inc=(kbuild/'usr/initramfs_inc_data').read_bytes();off=bytes(k).find(inc[:4096])
if off<0 or bytes(k[off:off+len(inc)])!=inc:raise SystemExit('embedded initramfs not found')
if len(raw)>len(inc):raise SystemExit('empty cpio does not fit')
k[off:off+len(inc)]=raw+bytes(len(inc)-len(raw))
size_off=0xffffffff80d10840-0xffffffff80000000
old=struct.unpack_from('<Q',k,size_off)[0]
if old!=len(inc):raise SystemExit(f'unexpected initramfs size {old} != {len(inc)}')
struct.pack_into('<Q',k,size_off,len(raw))
dst.write_bytes(k)
# Composite payload with the same external uncompressed full initrd layout as xrd/xrdl7.
full=(kbuild/'usr/initramfs_data.cpio').read_bytes()
if len(full)!=7303680 or full[:6]!=b'070701':raise SystemExit('unexpected full cpio')
start=0x82000000;end=start+len(full);payload_base=0x80200000;padlen=start-payload_base
if len(k)>padlen:raise SystemExit('kernel does not fit before initrd')
comp=bytes(k)+bytes(padlen-len(k))+full
cp=base/'Image-openwrt-nohvc-zempty-xrd64';cp.write_bytes(comp)
# Verify composite bytes at exact physical offsets.
if comp[padlen:padlen+6]!=b'070701':raise SystemExit('external cpio missing at target')
print('empty kernel',len(k),'embedded',len(raw),'composite',len(comp),'cpio_end',hex(end),'kernel_sha',hashlib.sha256(bytes(k)).hexdigest(),'composite_sha',hashlib.sha256(comp).hexdigest())
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=30);print(p.stdout)
if p.returncode!=0:r.close();raise SystemExit('prep failed')
build=r'''#!/bin/bash
set -euo pipefail
BASE=/opt/testharness/smt2pkg;SRC=$BASE/out/opensbi-fastmemcpy;OUT=$BASE/out-openwrt-initblj12xrdl7z0;BUILD=$OUT/opensbi-build;RUN=/opt/testharness/runs/fw1cpu-openwrt-initblj12xrdl7z0/output
mkdir -p "$OUT" "$BUILD" "$RUN"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
# Reuse the validated xrdl7 DTB: same memory layout, blacklist, initrd range, and reserved-memory guard.
test -f "$BASE/lean/g6lc-hyp8-initblj12xrdl7.dtb"
make -C "$SRC" O="$BUILD" PLATFORM=generic PLATFORM_DEFCONFIG=hyp8min FW_TEXT_START=0x80000000 FW_PAYLOAD_PATH="$BASE/Image-openwrt-nohvc-zempty-xrd64" FW_FDT_PATH="$BASE/lean/g6lc-hyp8-initblj12xrdl7.dtb" CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >/tmp/build-initblj12xrdl7z0.log 2>&1
cp "$BUILD/platform/generic/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1}' | tee "$RUN/firmware.sha256"
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/bixrdl7z0.sh;bash /tmp/bixrdl7z0.sh 2>&1|tail -8',capture=True,check=False,timeout=240);print(p.stdout)
r.close()

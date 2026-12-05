import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
import hashlib,struct
base=Path('/opt/testharness/smt2pkg');kbuild=Path('/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93')
raw=(base/'minird-work/minird.cpio').read_bytes();src=base/'Image-openwrt-nohvc-zrone';dst=base/'Image-openwrt-nohvc-zumini-e'
k=bytearray(src.read_bytes());inc=(kbuild/'usr/initramfs_inc_data').read_bytes();off=bytes(k).find(inc[:4096])
if off<0 or bytes(k[off:off+len(inc)])!=inc:raise SystemExit('embedded initramfs not found')
if len(raw)>len(inc):raise SystemExit('raw cpio does not fit')
k[off:off+len(inc)]=raw+bytes(len(inc)-len(raw))
size_off=0xffffffff80d10840-0xffffffff80000000
old=struct.unpack_from('<Q',k,size_off)[0]
if old!=len(inc):raise SystemExit(f'unexpected initramfs size {old} != {len(inc)}')
struct.pack_into('<Q',k,size_off,len(raw))
dst.write_bytes(k)
print('image',dst,'raw',len(raw),'size_off',hex(size_off),'oldsize',old,'sha',hashlib.sha256(k).hexdigest())
print('trailer_at',raw.find(b'TRAILER!!!'),'tail_zeroes',len(raw)-len(raw.rstrip(bytes([0]))))
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print('patch',p.stdout)
build=r'''#!/bin/bash
set -euo pipefail
BASE=/opt/testharness/smt2pkg;SRC=$BASE/out/opensbi-fastmemcpy;OUT=$BASE/out-openwrt-blshu32e;BUILD=$OUT/opensbi-build;RUN=/opt/testharness/runs/fw1cpu-openwrt-blshu32e/output
mkdir -p "$OUT" "$BUILD" "$RUN"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
make -C "$SRC" O="$BUILD" PLATFORM=generic PLATFORM_DEFCONFIG=hyp8min FW_TEXT_START=0x80000000 FW_PAYLOAD_PATH="$BASE/Image-openwrt-nohvc-zumini-e" FW_FDT_PATH="$BASE/lean/g6lc-hyp8-blshx32n.dtb" CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >/tmp/build-blshu32e.log 2>&1
cp "$BUILD/platform/generic/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1}' | tee "$RUN/firmware.sha256"
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/bblshu32e.sh;bash /tmp/bblshu32e.sh 2>&1|tail -8',capture=True,check=False,timeout=180);print('build',p.stdout,'err',p.stderr[-200:]);r.close()

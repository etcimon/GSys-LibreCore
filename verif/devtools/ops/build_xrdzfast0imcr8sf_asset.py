import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
prep=r'''
from pathlib import Path
base=Path('/opt/testharness/smt2pkg')
src=base/'Image-openwrt-nohvc-zempty-xrd64-mvmemcpy-a8cpio'
dst=base/'Image-openwrt-nohvc-zempty-xrd64-mvmemcpy-a8cpio-skipfree'
b=bytearray(src.read_bytes())
# Diagnostic-only: replace the first compressed instruction of each memory-release
# function with c.ret (0x8082, bytes 82 80). This retains a few MiB of memory instead
# of spending tens of millions of simulated cycles releasing it page by page.
patches=[('free_initmem',0x3d72,bytes.fromhex('0111')),('free_initrd_mem',0x802b4a,bytes.fromhex('4111'))]
for name,off,old in patches:
 if bytes(b[off:off+2])!=old:raise SystemExit(f'{name} bytes mismatch '+b[off:off+2].hex())
 b[off:off+2]=bytes.fromhex('8280')
dst.write_bytes(b)
print('wrote',dst,'len',len(b),'patches',[(x[0],hex(x[1])) for x in patches])
'''
enc=base64.b64encode(prep.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout)
if p.returncode!=0:r.close();raise SystemExit('patch failed')
build=r'''#!/bin/bash
set -euo pipefail
BASE=/opt/testharness/smt2pkg;SRC=$BASE/out/opensbi-fastmemcpy;OUT=$BASE/out-openwrt-initblj12xrdzfast0imcr8sf;BUILD=$OUT/opensbi-build;RUN=/opt/testharness/runs/fw1cpu-openwrt-initblj12xrdzfast0imcr8sf/output
mkdir -p "$OUT" "$BUILD" "$RUN"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
# Same validated DTB as imcr8: rdinit, conservative blacklist, aligned external initrd range.
test -f "$BASE/lean/g6lc-hyp8-initblj12xrdzfast0imcr8.dtb"
make -C "$SRC" O="$BUILD" PLATFORM=generic PLATFORM_DEFCONFIG=hyp8min FW_TEXT_START=0x80000000 FW_PAYLOAD_PATH="$BASE/Image-openwrt-nohvc-zempty-xrd64-mvmemcpy-a8cpio-skipfree" FW_FDT_PATH="$BASE/lean/g6lc-hyp8-initblj12xrdzfast0imcr8.dtb" CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >/tmp/build-initblj12xrdzfast0imcr8sf.log 2>&1
cp "$BUILD/platform/generic/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1}' | tee "$RUN/firmware.sha256"
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/bxrdzfast0imcr8sf.sh;bash /tmp/bxrdzfast0imcr8sf.sh 2>&1|tail -8',capture=True,check=False,timeout=240);print(p.stdout)
r.close()

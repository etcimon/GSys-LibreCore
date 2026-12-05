import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
prep=r'''
from pathlib import Path
base=Path('/opt/testharness/smt2pkg')
# Composite payload: keep the patched kernel prefix from the existing xrd64-mvmemcpy
# composite, replace only the external full CPIO with the validated align8 variant.
old=base/'Image-openwrt-nohvc-zempty-xrd64-mvmemcpy'
cpio=base/'initramfs_data.align8.cpio'
out=base/'Image-openwrt-nohvc-zempty-xrd64-mvmemcpy-a8cpio'
padlen=0x82000000-0x80200000
b=old.read_bytes();a=cpio.read_bytes()
if len(b)!=38760960 or len(a)!=7304704 or a[:6]!=b'070701':raise SystemExit(f'unexpected inputs old={len(b)} align={len(a)}')
if b[padlen:padlen+6]!=b'070701':raise SystemExit('old cpio not at padlen')
comp=b[:padlen]+a
out.write_bytes(comp)
# DTS: same as imcr except external initrd end covers the slightly larger aligned archive.
src=base/'lean/g6lc-hyp8-initblj12xrdzfast0imcr.dts'
s=src.read_text()
if '0x826f7200' not in s:raise SystemExit('old initrd end missing')
s=s.replace('0x826f7200','0x826f7600',1)
dts=base/'lean/g6lc-hyp8-initblj12xrdzfast0imcr8.dts';dts.write_text(s)
print('prepared',out,'len',len(comp),'dts',dts,'end',hex(0x82000000+len(a)))
'''
enc=base64.b64encode(prep.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout)
if p.returncode!=0:r.close();raise SystemExit('prep failed')
build=r'''#!/bin/bash
set -euo pipefail
BASE=/opt/testharness/smt2pkg;SRC=$BASE/out/opensbi-fastmemcpy;OUT=$BASE/out-openwrt-initblj12xrdzfast0imcr8;BUILD=$OUT/opensbi-build;RUN=/opt/testharness/runs/fw1cpu-openwrt-initblj12xrdzfast0imcr8/output
mkdir -p "$OUT" "$BUILD" "$RUN"
python3 /opt/testharness/smt2pkg/software/smt2-linux/scripts/dts_to_dtb.py -i "$BASE/lean/g6lc-hyp8-initblj12xrdzfast0imcr8.dts" -o "$BASE/lean/g6lc-hyp8-initblj12xrdzfast0imcr8.dtb"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
make -C "$SRC" O="$BUILD" PLATFORM=generic PLATFORM_DEFCONFIG=hyp8min FW_TEXT_START=0x80000000 FW_PAYLOAD_PATH="$BASE/Image-openwrt-nohvc-zempty-xrd64-mvmemcpy-a8cpio" FW_FDT_PATH="$BASE/lean/g6lc-hyp8-initblj12xrdzfast0imcr8.dtb" CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >/tmp/build-initblj12xrdzfast0imcr8.log 2>&1
cp "$BUILD/platform/generic/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1}' | tee "$RUN/firmware.sha256"
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/bxrdzfast0imcr8.sh;bash /tmp/bxrdzfast0imcr8.sh 2>&1|tail -10',capture=True,check=False,timeout=240);print(p.stdout)
r.close()

import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
prep=r'''
from pathlib import Path
base=Path('/opt/testharness/smt2pkg')
src=base/'lean/g6lc-hyp8-initblj12xrdzfast0i.dts'
s=src.read_text()
if ' init=/sbin/init' not in s:raise SystemExit('init override missing')
s=s.replace(' init=/sbin/init',' rdinit=/sbin/init',1)
out=base/'lean/g6lc-hyp8-initblj12xrdzfast0imcr.dts';out.write_text(s)
line=next(x.strip() for x in s.splitlines() if 'bootargs = ' in x)
print('prepared',out,'line_len',len(line),'rdinit','rdinit=/sbin/init' in s,'plain_init',' init=/sbin/init' in s)
'''
enc=base64.b64encode(prep.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout)
if p.returncode!=0:r.close();raise SystemExit('dts prep failed')
build=r'''#!/bin/bash
set -euo pipefail
BASE=/opt/testharness/smt2pkg;SRC=$BASE/out/opensbi-fastmemcpy;OUT=$BASE/out-openwrt-initblj12xrdzfast0imcr;BUILD=$OUT/opensbi-build;RUN=/opt/testharness/runs/fw1cpu-openwrt-initblj12xrdzfast0imcr/output
mkdir -p "$OUT" "$BUILD" "$RUN"
python3 /opt/testharness/smt2pkg/software/smt2-linux/scripts/dts_to_dtb.py -i "$BASE/lean/g6lc-hyp8-initblj12xrdzfast0imcr.dts" -o "$BASE/lean/g6lc-hyp8-initblj12xrdzfast0imcr.dtb"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
make -C "$SRC" O="$BUILD" PLATFORM=generic PLATFORM_DEFCONFIG=hyp8min FW_TEXT_START=0x80000000 FW_PAYLOAD_PATH="$BASE/Image-openwrt-nohvc-zempty-xrd64-mvmemcpy" FW_FDT_PATH="$BASE/lean/g6lc-hyp8-initblj12xrdzfast0imcr.dtb" CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >/tmp/build-initblj12xrdzfast0imcr.log 2>&1
cp "$BUILD/platform/generic/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1}' | tee "$RUN/firmware.sha256"
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/bxrdzfast0imcr.sh;bash /tmp/bxrdzfast0imcr.sh 2>&1|tail -10',capture=True,check=False,timeout=240);print(p.stdout)
r.close()

import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
src=Path('/opt/testharness/smt2pkg/lean/g6lc-hyp8-initblj12xrdl7.dts')
s=src.read_text()
old='bootargs = "console=ttyS0 earlycon=uart8250,mmio32,0x10000000 '
new='bootargs = "earlycon=uart8250,mmio32,0x10000000 '
if old not in s: raise SystemExit('expected console prefix not found')
s=s.replace(old,new,1)
out=Path('/opt/testharness/smt2pkg/lean/g6lc-hyp8-initblj12xrdl7z0.dts')
out.write_text(s)
print('wrote',out,'removed duplicate console=ttyS0 from DT bootargs')
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout)
build=r'''#!/bin/bash
set -euo pipefail
BASE=/opt/testharness/smt2pkg;SRC=$BASE/out/opensbi-fastmemcpy;OUT=$BASE/out-openwrt-initblj12xrdl7z0;BUILD=$OUT/opensbi-build;RUN=/opt/testharness/runs/fw1cpu-openwrt-initblj12xrdl7z0/output
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
python3 /opt/testharness/smt2pkg/software/smt2-linux/scripts/dts_to_dtb.py -i "$BASE/lean/g6lc-hyp8-initblj12xrdl7z0.dts" -o "$BASE/lean/g6lc-hyp8-initblj12xrdl7z0.dtb"
rm -rf "$BUILD";mkdir -p "$BUILD"
make -C "$SRC" O="$BUILD" PLATFORM=generic PLATFORM_DEFCONFIG=hyp8min FW_TEXT_START=0x80000000 FW_PAYLOAD_PATH="$BASE/Image-openwrt-nohvc-zempty-xrd64" FW_FDT_PATH="$BASE/lean/g6lc-hyp8-initblj12xrdl7z0.dtb" CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >/tmp/build-initblj12xrdl7z0.log 2>&1
cp "$BUILD/platform/generic/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1}' | tee "$RUN/firmware.sha256"
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/bxrdl7z0fix.sh;bash /tmp/bxrdl7z0fix.sh 2>&1|tail -8',capture=True,check=False,timeout=240);print(p.stdout)
r.close()

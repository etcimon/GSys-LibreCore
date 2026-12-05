import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
build=r'''#!/bin/bash
set -euo pipefail
BASE=/opt/testharness/smt2pkg;SRC=$BASE/out/opensbi-fastmemcpy;OUT=$BASE/out-openwrt-blshm32;BUILD=$OUT/opensbi-build;RUN=/opt/testharness/runs/fw1cpu-openwrt-blshm32/output
mkdir -p "$OUT" "$BUILD" "$RUN"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
python3 /opt/testharness/smt2pkg/software/smt2-linux/scripts/dts_to_dtb.py -i "$BASE/lean/g6lc-hyp8-blshx32n.dts" -o "$BASE/lean/g6lc-hyp8-blshx32n.dtb"
make -C "$SRC" O="$BUILD" PLATFORM=generic PLATFORM_DEFCONFIG=hyp8min FW_TEXT_START=0x80000000 FW_PAYLOAD_PATH="$BASE/Image-openwrt-nohvc-zmini" FW_FDT_PATH="$BASE/lean/g6lc-hyp8-blshx32n.dtb" CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >/tmp/build-blshm32.log 2>&1
cp "$BUILD/platform/generic/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1}' | tee "$RUN/firmware.sha256"
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/bblshm32.sh;bash /tmp/bblshm32.sh 2>&1|tail -8',capture=True,check=False,timeout=180);print('OUT',p.stdout,'ERR',p.stderr[-300:],'RC',p.returncode);r.close()

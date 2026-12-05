import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
cfg='''CONFIG_FDT_IPI=y
CONFIG_FDT_IPI_MSWI=y
CONFIG_FDT_IRQCHIP=y
CONFIG_FDT_IRQCHIP_PLIC=y
CONFIG_FDT_SERIAL=y
CONFIG_FDT_SERIAL_UART8250=y
CONFIG_FDT_TIMER=y
CONFIG_FDT_TIMER_MTIMER=y
'''
script=r'''#!/bin/bash
set -euxo pipefail
BASE=/opt/testharness/smt2pkg
SRC=$BASE/out/opensbi-fastmemcpy
OUT=$BASE/out-openwrt-minscan
BUILD=$OUT/opensbi-build
RUN=/opt/testharness/runs/fw1cpu-openwrt-minscan/output
mkdir -p "$OUT" "$BUILD" "$RUN"
cp /tmp/hyp8min-defconfig "$SRC/platform/generic/configs/hyp8min"
python3 /opt/testharness/smt2pkg/software/smt2-linux/scripts/patch_opensbi_nopie.py "$SRC/Makefile" || true
python3 /opt/testharness/smt2pkg/software/smt2-linux/scripts/wrap_pie_flags.py "$SRC/Makefile" || true
python3 /opt/testharness/smt2pkg/software/smt2-linux/scripts/patch_opensbi_g6lc_clint.py "$SRC"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
make -C "$SRC" O="$BUILD" PLATFORM=generic distclean || true
make -C "$SRC" O="$BUILD" PLATFORM=generic PLATFORM_DEFCONFIG=hyp8min \
  FW_TEXT_START=0x80000000 \
  FW_PAYLOAD_PATH="$BASE/Image-openwrt-nohvc-patched" \
  FW_FDT_PATH="$BASE/lean/g6lc-hyp8-leaninit.dtb" \
  CROSS_COMPILE="$CROSS_COMPILE" \
  OPENSBI_ALLOW_NO_PIE=y \
  PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei \
  -j2
cp "$BUILD/platform/generic/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1"  fw_payload.elf"}' | tee "$RUN/firmware.sha256"
echo MIN_SCAN_PACKAGE_DONE
'''
r=th.Remote(th.HOST);r.start_master();encc=base64.b64encode(cfg.encode()).decode();r.run('echo '+encc+'|base64 -d >/tmp/hyp8min-defconfig',capture=True,check=False,timeout=10);enc=base64.b64encode(script.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/build-minscan.sh;chmod +x /tmp/build-minscan.sh;bash /tmp/build-minscan.sh 2>&1 | tail -40',capture=True,check=False,timeout=180);print(p.stdout);print(p.stderr[-600:]);r.close()

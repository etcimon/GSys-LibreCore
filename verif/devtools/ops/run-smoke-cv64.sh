#!/usr/bin/env bash
set -u
cd /opt/testharness/sim-isolated/net-speedcfg1
export RISCV=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3
export VERILATOR_INSTALL_DIR=/opt/testharness/toolchains/verilator-v5.008-g6lc
export SPIKE_INSTALL_DIR=/opt/testharness/toolchains/spike
export DV_SIMULATORS=veri-testharness,spike
export NUM_JOBS=2
export ISS_TIMEOUT=1800
export PATH="$RISCV/bin:$VERILATOR_INSTALL_DIR/bin:$SPIKE_INSTALL_DIR/bin:$PATH"
bash verif/regress/smoke-tests-cv64a6_imafdc_sv39.sh
rc=$?
echo "$rc" > smoke-cv64.rc
exit "$rc"

#!/usr/bin/env bash
set -euo pipefail
OUT=/opt/testharness/runs/hyp8-usbpcie-witness-build-v5/output
SRC="$OUT/source"
export CVA6_REPO_DIR="$SRC"
export SOFT_LADDER_BUILD_TARGET=g6lc64_hyp8_netboot
export HYP8_BUILD_TARGET=g6lc64_hyp8_netboot
export SOFT_LADDER_VERLIB="$OUT/model"
export SOFT_LADDER_BUILD_JOBS=8
export SOFT_LADDER_VERILATOR_THREADS=2
export VERILATOR_FLAVOUR=g6lc
export VERILATOR_INSTALL_DIR=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
export VERILATOR_ROOT="$VERILATOR_INSTALL_DIR/runtime"
export VLT_HOME="$VERILATOR_INSTALL_DIR"
export SPIKE_INSTALL_DIR=/opt/testharness/toolchains/spike
export RISCV=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3
VLT_G="-GNetDataWidth=64 -GNetCacheInvalEn=1 -GNetNumPorts=4 -GNetPortSpeedMbps=256'h000000000000000000000000000000000000271000001388000009c4000003e8"
export BUILD_VLT_ARGS="$VLT_G"
export SOFT_LADDER_BUILD_VLT_ARGS="$VLT_G"
mkdir -p "$SOFT_LADDER_VERLIB"
cd "$SRC"
bash verif/regress/remote/hyp8/hyp8-build-harness.sh hyp8 > "$OUT/build-harness.log" 2>&1
rc=$?
echo "MODEL_BUILD_DONE rc=$rc" >> "$OUT/build-harness.log"
ls -la "$SOFT_LADDER_VERLIB/Variane_testharness" >> "$OUT/build-harness.log" 2>&1 || true

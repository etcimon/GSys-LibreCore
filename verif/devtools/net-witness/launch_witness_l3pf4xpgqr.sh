#!/usr/bin/env bash
set -euo pipefail
RUN_DIR=/opt/testharness/runs/hyp8-witness-hitmaxbmpf-l2pfevict-l3d8q0
SRC_DIR=/opt/testharness/src/closure-mc-hitmaxbmpf-l2pfevict-l3d8q0
MODEL_DIR="$RUN_DIR/output/model"
mkdir -p "$MODEL_DIR"
exec >"$RUN_DIR/output/build_driver.log" 2>&1
echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] start hyp8-witness-hitmaxbmpf-l2pfevict-l3d8q0 build (run704 fixes + W FIFO + L3 PF dist4/maxout4/quiet2 + telemetry + cross-page continuation + quiet separation + transient-MSHR retry + L2PrefetchEn+L2MshrDepth4+warm-evict L2 prefetch + bitmask unique stream-window + pure watermark refill + frontier-first emission + L3 distance8/maxout8/quiet0 + bypass R arbitration fix)"
cd "$SRC_DIR"
export CVA6_REPO_DIR="$SRC_DIR"
export RISCV=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3
export SPIKE_INSTALL_DIR=/opt/testharness/toolchains/spike
export VLT_HOME=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
export VERILATOR_INSTALL_DIR="$VLT_HOME"
export VERILATOR_ROOT="$VLT_HOME/runtime"
export SOFT_LADDER_VERLIB="$MODEL_DIR"
export SOFT_LADDER_BUILD_TARGET=g6lc64_hyp8_mc
export SOFT_LADDER_BUILD_VLT_FLAVOUR=g6lc
export SOFT_LADDER_BUILD_THREADS=2
export SOFT_LADDER_BUILD_JOBS=4
export HYP8_BUILD_PGO=0
export HYP8_BUILD_ALLOW_NOPGO=1
export HYP8_BUILD_TUNING=auto
export HYP8_BUILD_OPT=-O2
export HYP8_BUILD_OPT_SLOW=-O1
export HYP8_BUILD_MARCH=native
export HYP8_BUILD_CLOCK_SKIP=auto
bash verif/regress/remote/hyp8/hyp8-build-harness.sh hyp8
echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] BUILD COMPLETE sha=$(sha256sum "$MODEL_DIR/Variane_testharness" | awk '{print $1}')"
echo "BUILD_COMPLETE" > "$RUN_DIR/results.json"

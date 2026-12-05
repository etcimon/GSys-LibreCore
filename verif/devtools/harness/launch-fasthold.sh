#!/bin/bash
# Fast-hold hyp8 multicore build: BootHoldCyc=5000 via -G override, non-PGO
# (directed tests are correctness checks; PGO train+rebuild not worth it here).
set -a
. /opt/testharness/env.sh 2>/dev/null || true
set +a
cd /opt/testharness/repo || exit 1

export SOFT_LADDER_VERLIB=/opt/testharness/work/work-ver-hyp8-mc-fasthold
export SOFT_LADDER_BUILD_TARGET=g6lc64_hyp8_mc
export SOFT_LADDER_BUILD_JOBS="${HYP8_FH_JOBS:-4}"
export SOFT_LADDER_BUILD_CLEAN=0
export SOFT_LADDER_VERILATOR_THREADS="${HYP8_FH_VTHREADS:-2}"
export SOFT_LADDER_BUILD_VLT_ARGS="-GBootHoldCyc=5000"
export HYP8_BUILD_PGO=0
export HYP8_BUILD_ALLOW_NOPGO=1
export VLT_HOME=/opt/testharness/toolchains/verilator-v5.008-g6lc-dev-simd
export VERILATOR_ROOT=/opt/testharness/toolchains/verilator-v5.008-g6lc-dev-simd/share/verilator
export VERILATOR_FLAVOUR=g6lc
export SOFT_LADDER_BUILD_OBJCACHE=ccache
export SOFT_LADDER_BUILD_CCACHE_DIR=/opt/testharness/cache/ccache
export CCACHE_DIR=/opt/testharness/cache/ccache
export CCACHE_MAXSIZE=5G

echo "[launch-fasthold] START $(date -u +%FT%TZ) verlib=$SOFT_LADDER_VERLIB vltargs=$SOFT_LADDER_BUILD_VLT_ARGS pgo=$HYP8_BUILD_PGO"
exec bash verif/regress/remote/hyp8/hyp8-build-harness.sh hyp8

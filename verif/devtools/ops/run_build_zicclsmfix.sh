#!/usr/bin/env bash
set -euo pipefail
SRC=/opt/testharness/src/closure-mc-zicclsmfix2
OUT=/opt/testharness/runs/hyp8-zicclsmfix-t2/output
MOD=$OUT/model
mkdir -p "$OUT"
exec >"$OUT/build_driver.log" 2>&1
echo "[$(date -u +%FT%TZ)] start hyp8-zicclsmfix-t2 build"

rm -rf "$SRC"
cp -al /opt/testharness/src/closure-mc-clkskip "$SRC"
rm -f "$SRC/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/g6lc_zicclsm.sv"
cp /opt/testharness/repo/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/g6lc_zicclsm.sv \
   "$SRC/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/g6lc_zicclsm.sv"
rm -f "$SRC/core/g6lc_zicclsm.sv"
cp /opt/testharness/repo/core/g6lc_zicclsm.sv "$SRC/core/g6lc_zicclsm.sv"
md5sum "$SRC/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/g6lc_zicclsm.sv" \
       "$SRC/core/g6lc_zicclsm.sv"

cd "$SRC"
export SOFT_LADDER_BUILD_TARGET=g6lc64_hyp8_mc
export SOFT_LADDER_VERLIB="$MOD"
export SOFT_LADDER_VERILATOR_THREADS=2
export SOFT_LADDER_BUILD_JOBS=4
export VLT_HOME=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
export CC=/usr/bin/gcc
export CXX=/usr/bin/g++
export HYP8_BUILD_TUNING=lua
export HYP8_BUILD_TUNING_PLUGIN=hyp8_mc_fast.lua
export HYP8_BUILD_PGO=0
export HYP8_BUILD_ALLOW_NOPGO=1

bash verif/regress/remote/hyp8/hyp8-build-harness.sh hyp8

SHA=$(sha256sum "$MOD/Variane_testharness" | awk '{print $1}')
cat >"$OUT/results.json" <<EOF
{
  "build": {
    "modelSha256": "$SHA",
    "nativeTuning": "lua-fast-gcc13-nopgo",
    "flavour": "hyp8-zicclsmfix-t2",
    "rc": 0
  },
  "status": "build_complete"
}
EOF
echo "[$(date -u +%FT%TZ)] BUILD COMPLETE sha=$SHA"

GCC=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-gcc
NM=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm
LD=/opt/testharness/repo/verif/tests/custom/common/link_verilator.ld

run_dir() {
  local name="$1" src="$2" maxc="$3"
  local elf="/tmp/${name}_fix.elf"
  local log="$OUT/${name}.log"
  "$GCC" -march=rv64gc -mabi=lp64d -mcmodel=medany -nostdlib -nostartfiles -static -T "$LD" "$src" -o "$elf"
  local th
  th=$("$NM" "$elf" | awk '/ tohost$/{print "0x"$1}')
  echo "[$(date -u +%FT%TZ)] running directed $name tohost=$th"
  set +e
  "$MOD/Variane_testharness" "+tohost_addr=$th" "+max-cycles=$maxc" "+time_out=$maxc" \
    +rvfi_notrace +core_notrace +debug_disable +stall_census +hang_dump=2000 "$elf" >"$log" 2>&1
  local rc=$?
  set -e
  echo "[$(date -u +%FT%TZ)] directed $name rc=$rc"
  grep -E 'SUCCESS|FAIL|mc_verdict|hang.*cyc=' "$log" | head -8 || true
}

run_dir mc_zicclsm_ooo_overlap /opt/testharness/repo/verif/tests/custom/multicore/mc_zicclsm_ooo_overlap.S 100000
run_dir hyp8_zicclsm /opt/testharness/repo/verif/tests/custom/hyp8_zicclsm.S 50000

# Launch OpenWrt boot witness (20M cycles, +stall_census +hang_dump=2000 +smt_stats)
WOUT=/opt/testharness/runs/hyp8-witness-zicclsmfix/output
mkdir -p "$WOUT"
cat >"$WOUT/witness.json" <<EOF
{
  "intTag": "hyp8-zicclsmfix-t2",
  "modelSha256": "$SHA",
  "elf": "/opt/testharness/runs/localmc-stage/output/fw_payload.elf",
  "elfSha256": "04f3b24b2320987a783bafaad9cd276b121362a815b37fd633552c9fe081631b",
  "budget": "20000000"
}
EOF
echo "[$(date -u +%FT%TZ)] launching OpenWrt witness hyp8-witness-zicclsmfix (20M cycles)"
cd "$WOUT"
nohup "$MOD/Variane_testharness" \
  +tohost_addr=0x80041730 +max-cycles=20000000 +time_out=20000000 \
  +rvfi_notrace +core_notrace +debug_disable +stall_census +hang_dump=2000 +smt_stats \
  /opt/testharness/runs/localmc-stage/output/fw_payload.elf >"$WOUT/run-hyp8.log" 2>&1 </dev/null &
WPID=$!
echo "[$(date -u +%FT%TZ)] witness launched pid=$WPID"

#!/usr/bin/env bash
set -euo pipefail
SRC=/opt/testharness/src/closure-mc-zicclsm-all
OUT=/opt/testharness/runs/hyp8-zicclsm-all-t2/output
MOD=$OUT/model
mkdir -p "$OUT"
exec >"$OUT/build_driver.log" 2>&1
echo "[$(date -u +%FT%TZ)] start hyp8-zicclsm-all-t2 build (RC4+RC5+RC6)"

rm -rf "$SRC"
cp -al /opt/testharness/src/closure-mc-clkskip "$SRC"
for rel in \
  build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/g6lc_zicclsm.sv \
  build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/load_store_unit.sv \
  build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/stb_insert.sv \
  build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/stb_commit.sv \
  build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/store_buffer.sv \
  core/g6lc_zicclsm.sv \
  core/load_store_unit.sv \
  core/store_buffer.sv
do
  rm -f "$SRC/$rel"
  cp "/opt/testharness/repo/$rel" "$SRC/$rel"
done
md5sum "$SRC/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/g6lc_zicclsm.sv" \
       "$SRC/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/load_store_unit.sv" \
       "$SRC/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/stb_insert.sv" \
       "$SRC/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/stb_commit.sv" \
       "$SRC/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/store_buffer.sv"

cd "$SRC"
export SOFT_LADDER_BUILD_TARGET=g6lc64_hyp8_mc
export SOFT_LADDER_VERLIB="$MOD"
export SOFT_LADDER_VERILATOR_THREADS=2
export SOFT_LADDER_BUILD_JOBS=4
export VLT_HOME=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
export VERILATOR_ROOT="$VLT_HOME/runtime"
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
    "flavour": "hyp8-zicclsm-all-t2",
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
  local elf="/tmp/${name}_rc456.elf"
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

run_dir mc_zicclsm_ooo_overlap /opt/testharness/repo/verif/tests/custom/multicore/mc_zicclsm_ooo_overlap.S 150000
run_dir hyp8_zicclsm /opt/testharness/repo/verif/tests/custom/hyp8_zicclsm.S 80000
run_dir mc_store_load_new_line /opt/testharness/repo/verif/tests/custom/multicore/mc_store_load_new_line.S 600000

# Launch OpenWrt boot witness (50M cycles — covers 14.5M printc + ~20M UART + ~23M Linux banner!)
WOUT=/opt/testharness/runs/hyp8-witness-zicclsm-all/output
mkdir -p "$WOUT"
cat >"$WOUT/witness.json" <<EOF
{
  "intTag": "hyp8-zicclsm-all-t2",
  "modelSha256": "$SHA",
  "elf": "/opt/testharness/runs/localmc-stage/output/fw_payload.elf",
  "elfSha256": "04f3b24b2320987a783bafaad9cd276b121362a815b37fd633552c9fe081631b",
  "budget": "50000000"
}
EOF
echo "[$(date -u +%FT%TZ)] launching OpenWrt witness hyp8-witness-zicclsm-all (50M cycles)"
cd "$WOUT"
nohup "$MOD/Variane_testharness" \
  +tohost_addr=0x80041730 +max-cycles=50000000 +time_out=50000000 \
  +rvfi_notrace +core_notrace +debug_disable +stall_census +hang_dump=2000 +smt_stats +smt_cyc_progress=1000000 \
  /opt/testharness/runs/localmc-stage/output/fw_payload.elf >"$WOUT/run-hyp8.log" 2>&1 </dev/null &
WPID=$!
echo "[$(date -u +%FT%TZ)] witness launched pid=$WPID"

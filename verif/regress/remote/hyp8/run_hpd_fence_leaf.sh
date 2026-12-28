#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# hyp8 commit_stage FENCE/FENCE.I drain-gate leaf (HPD fence):
# the fence must not retire while a store is still parked in a location
# wbuffer_empty_o cannot see — the HPDCACHE_WT replay table (RTAB) or the
# uncached store path.
#
#   positive (fixed RTL):
#     PASS tb_g6lc_hpd_fence_hyp8 rtab      (default: store linked behind
#                                          a parked read, two RTAB slots)
#     PASS tb_g6lc_hpd_fence_hyp8 direct    (+direct: store parked on the
#                                          single miss, one RTAB slot)
#     PASS tb_g6lc_hpd_fence_hyp8 uncached  (+uncached: IO store, FENCE.I)
#   +oracle_negative: fails HPD_FENCE_ORACLE_NEGATIVE on the first %Error
#     line (proves the final AW/W count gate is live)
#   pre-fix mutant (wrapper wbuffer_empty_o without the pending-store
#   terms, built from a sed'ed copy + flist swap): each cached/uncached
#   leg must fail independently with HPD_RTAB_EARLY_FENCE /
#   HPD_UC_EARLY_FENCE on the FIRST %Error line — a timeout or unrelated
#   failure does not qualify.
set -euo pipefail
ulimit -c 0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
HYP="${HYP_CORE_DIR:-$ROOT/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core}"
OUT="${OUT_DIR:?set OUT_DIR to a fresh output path}"
OUT="$(mkdir -p "$OUT" && cd "$OUT" && pwd)"
export CVA6_REPO_DIR="$ROOT"

# Fresh-output guard: never overwrite a previous build.
if [[ -e "$OUT/pos" || -e "$OUT/mut" || -e "$OUT/canary" ]]; then
  echo "OUT_DIR not fresh: $OUT"; exit 1
fi

VERILATOR="${VERILATOR:-verilator}"
FLIST="$ROOT/verif/regress/remote/hyp8/Flist.hyp8_mc_sim"
TB="$ROOT/verif/tb/core/tb_g6lc_hpd_fence_hyp8.sv"

# Private runtime copy + wide-constant canary before any model compile.
cp -a /opt/testharness/toolchains/verilator-v5.008-g6lc-clkskip/runtime "$OUT/runtime"
export VERILATOR_ROOT="$OUT/runtime"
export VPATH="$VERILATOR_ROOT/include:$ROOT"
export PATH=/opt/testharness/toolchains/gcc-16.2.0-znver4/bin:$PATH
if [[ ! -f "$OUT/canary.cpp" ]]; then
  if [[ -f "$ROOT/verif/regress/remote/run_runtime_repair.py" ]]; then
    python3 -B - "$ROOT/verif/regress/remote/run_runtime_repair.py" "$OUT/canary.cpp" <<'PY'
import ast, pathlib, sys
tree = ast.parse(pathlib.Path(sys.argv[1]).read_text())
canary = next(
    ast.literal_eval(n.value) for n in tree.body
    if isinstance(n, ast.Assign) and any(getattr(t, 'id', '') == 'CANARY' for t in n.targets)
)
pathlib.Path(sys.argv[2]).write_text(canary)
PY
  else
    cat > "$OUT/canary.cpp" <<'CPP'
// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
#include "verilated.h"
#include <vector>
#include <cstdio>
int check(int bits, int lsb, int n) {
    const unsigned sentinel = 0xa5a5a5a5U;
    std::vector<WData> values(1400, sentinel);
    WData* p = values.data();
    switch (n) {
      case 1: VL_CONSTHI_W_1X(bits, lsb, p, 1); break;
      case 2: VL_CONSTHI_W_2X(bits, lsb, p, 2, 1); break;
      case 3: VL_CONSTHI_W_3X(bits, lsb, p, 3, 2, 1); break;
      case 4: VL_CONSTHI_W_4X(bits, lsb, p, 4, 3, 2, 1); break;
      case 5: VL_CONSTHI_W_5X(bits, lsb, p, 5, 4, 3, 2, 1); break;
      case 6: VL_CONSTHI_W_6X(bits, lsb, p, 6, 5, 4, 3, 2, 1); break;
      case 7: VL_CONSTHI_W_7X(bits, lsb, p, 7, 6, 5, 4, 3, 2, 1); break;
      case 8: VL_CONSTHI_W_8X(bits, lsb, p, 8, 7, 6, 5, 4, 3, 2, 1); break;
    }
    const int start = (lsb + 31) / 32;
    const int words = (bits + 31) / 32;
    int failures = 0;
    for (int i = 0; i < int(values.size()); ++i) {
        unsigned expected = sentinel;
        if (i >= start && i < start + n) expected = i - start + 1;
        else if (i >= start + n && i < words) expected = 0;
        if (values[i] != expected) ++failures;
    }
    return failures;
}
int main() {
    int failures = check(18958, 18688, 8);
    for (int n = 1; n <= 8; ++n) {
        failures += check((24 + n + 1) * 32 - 3, 24 * 32, n);
        failures += check((24 + n) * 32 - 3, 24 * 32, n);
    }
    std::printf("wide-constant canary failures=%d\n", failures);
    return failures ? 1 : 0;
}
CPP
  fi
fi
g++ -std=c++17 -O2 -I"$VERILATOR_ROOT/include" "$OUT/canary.cpp" -o "$OUT/canary"
"$OUT/canary" > "$OUT/canary.log" 2>&1 \
  || { cat "$OUT/canary.log"; echo "CANARY FAILED"; exit 1; }

compile() {
  local tag="$1" flist="$2"
  "$VERILATOR" --binary --timing --assert --threads 1 -j 1 \
    --unroll-count 256 --unroll-stmts 131072 \
    -Wno-fatal -Werror-LATCH --x-initial-edge \
    -DG6LC_HYP8_MC -DG6LC_SIM_NO_HIER_TRACE \
    -I"$HYP/include" \
    -I"$HYP/cache_subsystem/hpdcache/rtl/include" \
    "$ROOT/verilator_config.vlt" \
    -f "$flist" \
    "$TB" \
    --top-module tb_g6lc_hpd_fence_hyp8 \
    -Mdir "$OUT/$tag" -o tb > "$OUT/$tag.build.log" 2>&1 \
    || { grep -m10 '%Error' "$OUT/$tag.build.log" || tail -20 "$OUT/$tag.build.log"; exit 1; }
}

expect_pass() {
  local tag="$1" want="$2"; shift 2
  timeout 300 "$@" > "$OUT/$tag.log" 2>&1 \
    || { tail -12 "$OUT/$tag.log"; exit 1; }
  grep -Fx "$want" "$OUT/$tag.log" \
    || { echo "FAIL $tag missing '$want'"; tail -12 "$OUT/$tag.log"; exit 1; }
}

expect_failure() {
  local tag="$1" marker="$2"; shift 2
  local rc=0
  timeout 300 "$@" > "$OUT/$tag.log" 2>&1 || rc=$?
  if (( rc == 0 || rc == 124 )); then
    echo "FAIL $tag rc=$rc (want nonzero, non-timeout)"; tail -8 "$OUT/$tag.log"; exit 1
  fi
  local first
  first="$(grep -m1 '%Error' "$OUT/$tag.log" || true)"
  if [[ "$first" != *"$marker"* ]]; then
    echo "FAIL $tag first %Error lacks '$marker': $first"; tail -8 "$OUT/$tag.log"; exit 1
  fi
}

# Pre-fix mutant: wrapper with the pending-store drain terms removed,
# substituted for the wrapper file inside a copied flist.
wrapper="$HYP/cache_subsystem/g6lc_hpdcache_wrapper.sv"
mut="$OUT/g6lc_hpdcache_wrapper.sv"
sed 's/ \& ~rtab_store_pending \& ~uc_store_pending;/;/' "$wrapper" > "$mut"
grep -Fq 'assign wbuffer_empty_o = wbuf_empty & ~st_skid_q;' "$mut" \
  || { echo "mutant sed did not apply"; exit 1; }
awk -v mut="$mut" \
  '/^[^#]*\/g6lc_hpdcache_wrapper\.sv[[:space:]]*$/ { print mut; n++; next } {print} END {if(n!=1) exit 1}' \
  "$FLIST" > "$OUT/mut.f"

compile pos "$FLIST"

# positive legs on the fixed RTL
expect_pass pos_rtab   'PASS tb_g6lc_hpd_fence_hyp8 rtab'     "$OUT/pos/tb"
expect_pass pos_direct 'PASS tb_g6lc_hpd_fence_hyp8 direct'   "$OUT/pos/tb" +direct
expect_pass pos_uc     'PASS tb_g6lc_hpd_fence_hyp8 uncached' "$OUT/pos/tb" +uncached
expect_failure neg     'HPD_FENCE_ORACLE_NEGATIVE'            "$OUT/pos/tb" +oracle_negative

compile mut "$OUT/mut.f"

# pre-fix mutant legs — each must fail with its own named marker
expect_failure mut_rtab   'HPD_RTAB_EARLY_FENCE' "$OUT/mut/tb"
expect_failure mut_direct 'HPD_RTAB_EARLY_FENCE' "$OUT/mut/tb" +direct
expect_failure mut_uc     'HPD_UC_EARLY_FENCE'   "$OUT/mut/tb" +uncached

echo 'PASS run_hpd_fence_leaf (rtab+direct+uncached positive, oracle negative + mutant early-fence markers caught)'

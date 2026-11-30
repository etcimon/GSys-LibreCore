#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# hyp8 IQ dead-owner leaf. Positive token PASS tb_g6lc_iq_dead_owner. The
# mutant build removes the ~sb_live fold from iq_kill_mask and must fail the
# held scenario, proving that the bench covers the persistent-owner lifetime
# rather than merely the transient cancellation mask.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
HYP="${HYP_CORE_DIR:-$ROOT/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core}"
OUT="${OUT_DIR:-${TMPDIR:-/tmp}/hyp8-iqdeadowner}"
mkdir -p "$OUT"
COMMON=(
  "$HYP/include/config_pkg.sv"
  "$HYP/include/build_config_pkg.sv"
  "$HYP/include/g6lc_hyp_pkg.sv"
  "$HYP/include/g6lc64_hyp8_config_pkg.sv"
  "$HYP/include/riscv_pkg.sv"
  "$HYP/include/g6lc_core_pkg.sv"
  "$HYP/ooo/g6lc_ooo_pkg.sv"
  "$HYP/ooo/g6lc_iq_payload.sv"
  "$HYP/ooo/g6lc_iq_xbar.sv"
  "$HYP/ooo/g6lc_iq_bank.sv"
  "$HYP/ooo/g6lc_iq_legal.sv"
  "$HYP/ooo/g6lc_iq_arb.sv"
)
TB="$ROOT/verif/tb/core/tb_g6lc_iq_dead_owner.sv"
build() {
  local name="$1" iqsrc="$2"
  verilator --binary --timing --assert -Wno-fatal -Wno-TIMESCALEMOD -Wno-UNUSED \
    -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-PINCONNECTEMPTY -Wno-CASEINCOMPLETE \
    -Wno-UNOPTFLAT -Werror-LATCH -DG6LC_FETCH_B \
    -I"$HYP/include" -I"$HYP/ooo" -I"$HYP/include/fetch_B" \
    --top-module tb_g6lc_iq_dead_owner --Mdir "$OUT/$name" -o tb \
    "${COMMON[@]}" "$iqsrc" "$TB" > "$OUT/$name.build.log" 2>&1
}
build pos "$HYP/ooo/g6lc_iq.sv"
set +e
"$OUT/pos/tb" > "$OUT/pos.log" 2>&1
rc=$?
set -e
grep -q 'PASS tb_g6lc_iq_dead_owner' "$OUT/pos.log" || {
  echo "FAIL positive (rc=$rc)"; cat "$OUT/pos.log"; tail -30 "$OUT/pos.build.log"; exit 1; }
echo "PASS positive"
# Negative control: same bench, but iq_kill_mask is the pre-fix transient mask.
mkdir -p "$OUT/mutsrc"
python3 - "$HYP/ooo/g6lc_iq.sv" "$OUT/mutsrc/g6lc_iq.sv" <<'PY'
import sys
src=open(sys.argv[1]).read()
old='assign iq_kill_mask = cancelled_mask_i | ~sb_live_i;'
new='assign iq_kill_mask = cancelled_mask_i;'
if old not in src: raise SystemExit('iq_kill_mask mutation site missing')
open(sys.argv[2],'w').write(src.replace(old,new,1))
PY
build mut "$OUT/mutsrc/g6lc_iq.sv"
set +e
"$OUT/mut/tb" > "$OUT/mut.log" 2>&1
set -e
if grep -q 'PASS tb_g6lc_iq_dead_owner' "$OUT/mut.log"; then
  echo "FAIL mutation reached PASS"; cat "$OUT/mut.log"; exit 1
fi
grep -qE 'IQ_DEAD_OWNER_HELD|Assertion failed|\$fatal' "$OUT/mut.log" \
  || { echo "FAIL mutation not caught"; cat "$OUT/mut.log"; exit 1; }
echo "PASS mutation caught"
echo "PASS run-iq-deadowner-leaf (positive, no-deadowner mutation caught)"

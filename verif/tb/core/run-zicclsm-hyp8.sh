#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
# hyp8 zicclsm leaf: OoO completion pass-through, split-beat ordering, cancel
# propagation, and flush-time completion visibility. The mask mutant restores
# the pre-fix flush suppression and must be rejected by S0.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
cd "$ROOT"
if ! command -v verilator >/dev/null 2>&1; then echo "SKIP no verilator"; exit 0; fi
HYP="$ROOT/build-platform/workspace/hyp/hyp_redesign_core_8fo4"
DUT="$HYP/core/g6lc_zicclsm.sv"
[ -f "$DUT" ] || { echo "SKIP no hyp8 zicclsm DUT"; exit 0; }
OUT="${ZICCLSM_HYP8_OUT:-/tmp/g6lc-zicclsm-hyp8}"
mkdir -p "$OUT"
COMMON=(
  --binary --timing --assert -Wno-fatal -Wno-TIMESCALEMOD -Wno-UNUSED
  -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-PINCONNECTEMPTY -Wno-CASEINCOMPLETE
  -Wno-UNOPTFLAT -Wno-DECLFILENAME -Wno-LITENDIAN -Wno-VARHIDDEN -Wno-BLKSEQ
  -I"$HYP/core/include"
  "$HYP/core/include/config_pkg.sv"
  "$HYP/core/include/g6lc_hyp_pkg.sv"
  "$HYP/core/include/g6lc64_hyp8_config_pkg.sv"
  "$HYP/core/include/riscv_pkg.sv"
  "$HYP/core/include/g6lc_core_pkg.sv"
  "$HYP/core/ooo/g6lc_ooo_pkg.sv"
  "$HYP/core/include/build_config_pkg.sv"
)
build() {
  # $1 output name, $2 zicclsm source, rest extra defines
  local name="$1" dut="$2"; shift 2
  verilator "${COMMON[@]}" "$dut" "$ROOT/verif/tb/core/tb_g6lc_zicclsm_hyp8.sv" \
    "$@" --top-module tb_g6lc_zicclsm_hyp8 -Mdir "$OUT/$name" -o tb \
    > "$OUT/$name.build.log" 2>&1
}
build pos "$DUT"
"$OUT/pos/tb" | tee "$OUT/pos.log"
grep -q "^PASS tb_g6lc_zicclsm_hyp8" "$OUT/pos.log" || { echo "FAIL positive"; exit 1; }
! grep -q "ZICCLSM_FLUSH_COMPLETION_MASKED\|ZICCLSM_OOO_TID_SWALLOW" "$OUT/pos.log" || { echo "FAIL positive marker"; exit 1; }

# Existing TID-swallow mutation must remain fatal.
build muttid "$DUT" "+define+G6LC_MUT_ZICCLSM_TID_SWALLOW"
set +e
"$OUT/muttid/tb" > "$OUT/muttid.log" 2>&1
set -e
grep -q "ZICCLSM_OOO_TID_SWALLOW" "$OUT/muttid.log" || { echo "FAIL TID mutation not caught"; cat "$OUT/muttid.log"; exit 1; }

# Deterministic pre-fix reconstruction: flush once again masks ld/st completion.
MASK_DUT="$OUT/g6lc_zicclsm_flushmask.sv"
python3 - "$DUT" "$MASK_DUT" <<'PYEOF'
import sys
src,dst=sys.argv[1:]
text=open(src,encoding='utf-8').read()
needle='        pop_ld_byp_o = 1\'b0;\n        pop_st_byp_o = 1\'b0;\n        ld_replay_o  = 1\'b0;\n      end\n'
repl='        ld_valid_o   = 1\'b0;\n        st_valid_o   = 1\'b0;\n        pop_ld_byp_o = 1\'b0;\n        pop_st_byp_o = 1\'b0;\n        ld_replay_o  = 1\'b0;\n      end\n'
if text.count(needle)!=1:
    raise SystemExit('INCOMPLETE: flush block needle count '+str(text.count(needle)))
open(dst,'w',encoding='utf-8').write(text.replace(needle,repl))
PYEOF
build maskmut "$MASK_DUT"
set +e
"$OUT/maskmut/tb" > "$OUT/maskmut.log" 2>&1
set -e
grep -q "ZICCLSM_FLUSH_COMPLETION_MASKED" "$OUT/maskmut.log" || { echo "FAIL flush-mask mutation not caught"; cat "$OUT/maskmut.log"; exit 1; }

echo "PASS run-zicclsm-hyp8 (positive, TID mutant killed, flush-mask mutant killed)"

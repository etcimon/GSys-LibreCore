#!/usr/bin/env bash
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# run-apu-cts — isolated CTS-0..CTS-5 architectural suite (verif/apu) as a
# self-contained Verilator gate. Builds tb_g6lc_apu_cts_runner once and checks
# the 1,290-case run/match/live-RTL verdict; the aggregate FNV-1a-64 digest is
# reported for cross-checking against the Rust reference (verif/apu/README.md).
#
#   run-apu-cts.sh            (needs APU_CTS_OUT; VERILATOR overrides `verilator`)
#
# This is the local/CI form of verif/apu/tools/run_cts_remote.py: same sources
# and waiver, stock Verilator only (the g6lc-clkskip + Lua policy is a remote
# performance A/B, not a correctness requirement — both produce the same digest).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
export CVA6_REPO_DIR="$ROOT"
TB="$ROOT/verif/apu"
OUT="${APU_CTS_OUT:?set APU_CTS_OUT to a fresh output directory}"
VLT="${VERILATOR:-verilator}"
REPEAT="${APU_CTS_REPEAT:-1}"
EXPECT_RUN="${APU_CTS_EXPECT_RUN:-1290}"

command -v "$VLT" >/dev/null 2>&1 || { echo "BLOCKED: Verilator missing ($VLT)" >&2; exit 3; }
command -v python3 >/dev/null 2>&1 || { echo "BLOCKED: python3 missing" >&2; exit 3; }
mkdir -p "$OUT"
cd "$OUT"

JOBS="${APU_CTS_JOBS:-$(nproc 2>/dev/null || echo 4)}"
echo "CTS-ISOLATED build: $VLT --cc --exe --build -j $JOBS (repeat=$REPEAT)"
"$VLT" --cc --exe --build -j "$JOBS" \
  -Mdir obj_cts \
  "$TB/verilator/apu_cts_isolated.vlt" \
  -f "$TB/sv/Flist.apu_cts_isolated" \
  "$TB/sv/cts_runner_main.cpp" \
  --top-module tb_g6lc_apu_cts_runner

./obj_cts/Vtb_g6lc_apu_cts_runner --repeat "$REPEAT" --dump-json cts.json | tee cts.log

python3 - "$OUT/cts.json" "$EXPECT_RUN" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
expect_run = int(sys.argv[2])
run, match, mis = d['run'], d['match'], d['mismatch']
lp, lc = d['live_rtl_pass'], d['live_rtl_checks']
digest = d.get('suite_fnv1a64', '?')
print(f"CTS-ISOLATED run={run} match={match} mismatch={mis} "
      f"live_rtl={lp}/{lc} digest={digest}")
ok = (run == expect_run and match == run and mis == 0
      and lc > 0 and lp == lc)
if not ok:
    print("CTS-ISOLATED FAIL", file=sys.stderr)
    sys.exit(1)
print("CTS-ISOLATED PASS")
PY

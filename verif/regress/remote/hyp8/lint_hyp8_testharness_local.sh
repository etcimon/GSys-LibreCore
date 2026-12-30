#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# Full-testharness Verilator lint gate across Flist.hyp8_sim (scalar, smt2) and
# Flist.hyp8_mc_sim (4-core cluster + g6lc_axi_write_combiner + L2/L3 + Storamic).
#
#   bash verif/regress/remote/hyp8/lint_hyp8_testharness_local.sh [--scalar|--smt2|--mc|--all]
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
OUT="${OUT_DIR:-${TMPDIR:-/tmp}/hyp8-th-lint}"
MODE="${1:---all}"
if [[ -z "${VERILATOR:-}" && -x "$ROOT/build-platform/workspace/tooling/verilator-v5.008-wsl/bin/verilator_bin" ]]; then
  export VERILATOR_ROOT="$ROOT/build-platform/workspace/tooling/verilator-v5.008-wsl/share/verilator"
  VERILATOR="$ROOT/build-platform/workspace/tooling/verilator-v5.008-wsl/bin/verilator_bin"
else
  VERILATOR="${VERILATOR:-verilator}"
fi
if ! command -v "$VERILATOR" >/dev/null 2>&1 && [[ ! -x "$VERILATOR" ]]; then
  echo "SKIP no verilator"
  exit 4
fi
mkdir -p "$OUT"

run_th_lint() {
  local name="$1" flist="$2" cfg="$3"; shift 3
  local fmat="$OUT/${name}.f" log="$OUT/${name}.lint.log" fat="$OUT/${name}.fatal.log"
  local rc=0
  sed "s|\${CVA6_REPO_DIR}|$ROOT|g; s|\${HPDCACHE_DIR}|$ROOT/core/cache_subsystem/hpdcache|g; s|\${TARGET_CFG}|$cfg|g" \
    "$ROOT/verif/regress/remote/hyp8/$flist" > "$fmat" || return 1
  "$VERILATOR" --lint-only --no-timing --assert -Wno-fatal \
    -Werror-PINMISSING -Werror-IMPLICIT -Werror-LATCH \
    -Wno-UNUSED -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY -Wwarn-UNOPTFLAT \
    -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-WIDTHCONCAT -Wno-CASEINCOMPLETE \
    -Wno-UNSIGNED -Wno-VARHIDDEN -Wno-SYMRSVDWORD -Wno-TIMESCALEMOD \
    -Wno-SELRANGE -Wno-LITENDIAN -Wno-ASSIGNDLY -Wno-BLKANDNBLK -Wno-style \
    "$@" --top-module g6lc_testharness -f "$fmat" "$ROOT/verilator_config.vlt" > "$log" 2>&1 || rc=$?
  if grep -E '%Error|%Warning-(WIDTH|IMPLICIT|MULTIDRIVEN|LATCH|USERERROR|PINMISSING):|%Warning-UNOPTFLAT:.*ai_island/' "$log" > "$fat"; then
    echo "hyp8 testharness lint ($name): fatal diagnostics ($(wc -l < "$fat")):"
    head -40 "$fat"
    return 1
  fi
  if (( rc )); then
    echo "hyp8 testharness lint ($name): tool exited $rc" >&2
    return "$rc"
  fi
  echo "hyp8 testharness lint ($name): clean of fatal classes; $(grep -c '%Warning-UNOPTFLAT:' "$log" || true) UNOPTFLAT; $(grep -c '%Warning' "$log" || true) warnings"
}

case "$MODE" in
  --scalar)   run_th_lint scalar   Flist.hyp8_sim    g6lc64_hyp8 ;;
  --smt2)     run_th_lint smt2     Flist.hyp8_sim    g6lc64_hyp8 -DG6LC_HYP8_SMT2 ;;
  --storamic) run_th_lint storamic Flist.hyp8_sim    g6lc64_hyp8 -DG6LC_STORAMIC_MODEL -DG6LC_STORAMIC_CKPT -DG6LC_STORAMIC_CKPT_NO_BOOT_CLEAR -DG6LC_STORAMIC_CKPT_WORDS=33554432 ;;
  --mc)       run_th_lint mc       Flist.hyp8_mc_sim g6lc64_hyp8_mc -DG6LC_HYP8_MC ;;
  --all)
    status=0
    run_th_lint scalar   Flist.hyp8_sim    g6lc64_hyp8 || status=1
    run_th_lint smt2     Flist.hyp8_sim    g6lc64_hyp8 -DG6LC_HYP8_SMT2 || status=1
    run_th_lint storamic Flist.hyp8_sim    g6lc64_hyp8 -DG6LC_STORAMIC_MODEL -DG6LC_STORAMIC_CKPT -DG6LC_STORAMIC_CKPT_NO_BOOT_CLEAR -DG6LC_STORAMIC_CKPT_WORDS=33554432 || status=1
    run_th_lint mc       Flist.hyp8_mc_sim g6lc64_hyp8_mc -DG6LC_HYP8_MC || status=1
    exit "$status"
    ;;
  *) echo "Usage: $0 [--scalar|--smt2|--storamic|--mc|--all]" >&2; exit 2 ;;
esac

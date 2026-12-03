#!/usr/bin/env bash
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# Run pinned-toolchain Verilator lint for the production network/SoC RTL.
# Execute on a host with the pinned testharness Verilator installation.
#
# Environment:
#   SRC             source closure/root containing verif/regress/remote/hyp8/Flist.hyp8_sim
#   LOG             lint log path
#   TOP             lint top module (default g6lc_soc_top)
#   NET_DATA_WIDTH  default 64
#   NET_PHY_MODE    default 4 (wide PMA16 production seam); empty disables override
#   EXTRA_ARGS      additional Verilator arguments
set -euo pipefail

SRC=${SRC:-$PWD}
VLT=${HYP8_VERILATOR_DIR:-/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo}
LOG=${LOG:-/tmp/g6lc-soc-net-lint.log}
TOP=${TOP:-g6lc_soc_top}
NET_DATA_WIDTH=${NET_DATA_WIDTH:-64}
NET_PHY_MODE=${NET_PHY_MODE-4}
EXTRA_ARGS=${EXTRA_ARGS:-}

cd "$SRC"
export CVA6_REPO_DIR="$SRC"
export VERILATOR_ROOT="$VLT/runtime"
export VPATH="$VLT/runtime/include:$SRC"

args=(--lint-only --no-timing --assert)
if [[ -n $NET_DATA_WIDTH ]]; then args+=("-GNetDataWidth=$NET_DATA_WIDTH"); fi
if [[ -n $NET_PHY_MODE ]]; then args+=("-GNetPhyMode=$NET_PHY_MODE"); fi
args+=(
  -Wall -Werror-PINMISSING -Werror-IMPLICIT -Wno-fatal
  -Wno-PINCONNECTEMPTY -Wno-ASSIGNDLY -Wno-DECLFILENAME
  -Wno-UNUSED -Wno-UNOPTFLAT -Wno-BLKANDNBLK -Wno-style
  --top-module "$TOP"
  -f verif/regress/remote/hyp8/Flist.hyp8_sim verilator_config.vlt
)
if [[ -n $EXTRA_ARGS ]]; then
  # shellcheck disable=SC2206 # deliberate word splitting for Verilator arguments
  args+=( $EXTRA_ARGS )
fi

echo SOC_NET_LINT_START $(date -Is) src="$SRC" top="$TOP" width="$NET_DATA_WIDTH" phy_mode="$NET_PHY_MODE" | tee "$LOG"
set +e
"$VLT/bin/verilator" "${args[@]}" >>"$LOG" 2>&1
rc=$?
set -e
errors=$(grep -c '%Error' "$LOG" 2>/dev/null || true)
warnings=$(grep -c '%Warning' "$LOG" 2>/dev/null || true)
echo SOC_NET_LINT_RC=$rc errors="$errors" warnings="$warnings" $(date -Is) | tee -a "$LOG"
exit "$rc"

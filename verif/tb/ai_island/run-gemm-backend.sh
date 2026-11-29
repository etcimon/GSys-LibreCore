#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# GEMM golden C vs class-0 striped DRAM slave (not LiteDRAM, not Variane).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
AI_RTL="${G6LC_AI_RTL_DIR:-$ROOT/corev_apu/ai_island}"
. "$ROOT/verif/tb/ai_island/gemm-extra-sources.inc.sh"
AI_INC="${G6LC_AI_INC_DIR:-$ROOT/corev_apu/include}"
AI_SRC="${G6LC_AI_SRC_DIR:-$ROOT/corev_apu/src}"
AI_CVXIF="${G6LC_AI_CVXIF_DIR:-$ROOT/core/cvxif_g6lc_ai}"
cd "$ROOT"
OUT="${AI_GEMM_BACKEND_OUT:-/tmp/g6lc-ai-gemm-backend}"
if ! command -v verilator >/dev/null 2>&1; then
  echo "SKIP no verilator"
  exit 0
fi
CCELLS="$ROOT/vendor/pulp-platform/common_cells"
AXI="$ROOT/vendor/pulp-platform/axi"
# Opt-in RTL measurement sweeps. Unset / not "1" => byte-identical default run.
PLUSARGS=()
if [[ "${AI_GEMM_BACKEND_MEASURE:-0}" == "1" ]]; then
  PLUSARGS+=(+measure)
fi
# `+measure_k` sweeps k = 16/32/64 against the lane width to test whether the
# lane optimum tracks `row_bytes` rather than the element width. It needs
# MaxDim >= 64 to reach k=64, which is why MAX_DIM is exposed below: the sweep
# existed in the testbench but nothing could drive it past the default MaxDim.
if [[ "${AI_GEMM_BACKEND_MEASURE_K:-0}" == "1" ]]; then
  PLUSARGS+=(+measure_k)
fi
if [[ "${AI_GEMM_PANEL_REUSE:-0}" == "1" ]]; then
  PLUSARGS+=(+panel_reuse)
fi
# Provisioning overrides for the measurement sweeps only. 0 keeps the shipped
# value, so an unset build is byte-identical to the directed configuration.
PE_LANES="${PE_LANES:-0}"
MAX_DIM="${MAX_DIM:-0}"
case "$PE_LANES" in 0|8|16|32|64|128|256|512|1024) ;; *) echo "FAIL invalid PE_LANES" >&2; exit 2;; esac
if [[ ! "$MAX_DIM" =~ ^(0|[1-9][0-9]*)$ ]] || (( MAX_DIM != 0 && (MAX_DIM < 16 || MAX_DIM > 1024) )); then
  echo "FAIL MAX_DIM must be 0 or 16..1024" >&2
  exit 2
fi
build_nch() {
  local nch="$1"
  local dpf="$2"
  local mdir="$3"
  # dpf: 0 both combinational, 1 pipelined float, 2 pipelined float + int
  mkdir -p "$mdir"
  verilator --binary --timing -Wno-fatal -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-UNOPTFLAT \
    -GDOT_PIPE_FLOAT="$(( dpf >= 1 ? 1 : 0 ))" \
    -GDOT_PIPE_INT="$(( dpf >= 2 ? 1 : 0 ))" \
    -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-PINCONNECTEMPTY -Wno-CASEINCOMPLETE \
    -GNCH="$nch" \
    -GPE_LANES="$PE_LANES" \
    -GMAX_DIM="$MAX_DIM" \
    -GMAX_M="${MAX_M:-0}" \
    -GMAX_N="${MAX_N:-0}" \
    -GMAX_K="${MAX_K:-0}" \
    -GREUSE_EN="${REUSE_EN:-0}" \
  -I"$AXI/include" \
  -I"$CCELLS/include" \
  -I"$ROOT/core/include" \
  -I"$AI_INC" \
  -I"$AI_RTL/include" \
  "$CCELLS/src/cf_math_pkg.sv" \
  "$CCELLS/src/lzc.sv" \
  "$CCELLS/src/counter.sv" \
  "$CCELLS/src/delta_counter.sv" \
  "$CCELLS/src/fifo_v3.sv" \
  "$CCELLS/src/spill_register_flushable.sv" \
  "$CCELLS/src/spill_register.sv" \
  "$CCELLS/src/rr_arb_tree.sv" \
  "$AXI/src/axi_pkg.sv" \
  "$AXI/src/axi_intf.sv" \
  "$AXI/src/axi_id_prepend.sv" \
  "$AXI/src/axi_mux.sv" \
  "$AXI/src/axi_demux.sv" \
  "$AXI/src/axi_cut.sv" \
  "$ROOT/core/include/config_pkg.sv" \
  "$ROOT/vendor/pulp-platform/tech_cells_generic/src/rtl/tc_sram.sv" \
  "$ROOT/common/local/util/tc_sram_wrapper.sv" \
  "$ROOT/corev_apu/axi_mem_if/src/axi2mem.sv" \
  "$ROOT/common/local/util/sram.sv" \
  "$AI_INC/g6lc_ai_island_cfg_pkg.sv" \
  "$AI_RTL/g6lc_ai_cap_window.sv" \
  "${G6LC_STORAMIC_PKG:-$ROOT/g6lc_storamic/rtl/include/g6lc_storamic_pkg.sv}" \
  "$AI_SRC/g6lc_ai_dram_backend.sv" \
  "$AI_RTL/include/g6lc_ai_fp_pkg.sv" \
  "$AI_RTL/g6lc_ai_pe_dot.sv" \
  "$AI_RTL/g6lc_ai_pe_dot_pipe.sv" \
  "$AI_RTL/g6lc_ai_pe_dot_float.sv" \
  "$AI_RTL/g6lc_ai_pe_dot_float_pipe.sv" \
  "$AI_RTL/g6lc_ai_tile_sram.sv" \
  "$AI_RTL/g6lc_ai_gemm_seq.sv" \
  "${GEMM_EXTRA_SOURCES[@]}" \
  "$AI_RTL/g6lc_ai_mul_seq.sv" \
  "$AI_RTL/g6lc_ai_gemm_arplan.sv" \
  "$ROOT/verif/tb/ai_island/tb_g6lc_ai_gemm_backend.sv" \
    --top-module tb_g6lc_ai_gemm_backend \
    -Mdir "$mdir" -o tb_g6lc_ai_gemm_backend
  "$mdir/tb_g6lc_ai_gemm_backend" ${PLUSARGS[@]+"${PLUSARGS[@]}"}
}
DEFAULT_NCHS=(1 2 4 8)
# shellcheck source=nch-from-env.inc.sh
. "$(dirname "$0")/nch-from-env.inc.sh"
DPF_LIST=(0 1 2)
# Opt-in subset, e.g. AI_GEMM_DPF_LIST="2" for the pipelined-int build alone.
if [[ -n "${AI_GEMM_DPF_LIST:-}" ]]; then read -r -a DPF_LIST <<< "$AI_GEMM_DPF_LIST"; fi
if [[ "${AI_GEMM_PANEL_REUSE:-0}" == "1" ]]; then
  DPF_LIST=(0)
fi
for nch in "${NCH_LIST[@]}"; do
  for dpf in "${DPF_LIST[@]}"; do
    build_nch "$nch" "$dpf" "${OUT}-n${nch}-dpf${dpf}"
  done
done
if [[ "${AI_GEMM_PANEL_REUSE:-0}" == "1" ]]; then
  echo "PASS tb_g6lc_ai_gemm_backend panel_reuse nch=${NCH_LIST[*]} dpf=0"
else
  echo "PASS tb_g6lc_ai_gemm_backend nch=${NCH_LIST[*]} dpf=${DPF_LIST[*]}"
fi

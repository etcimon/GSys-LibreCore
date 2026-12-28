#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# Batch driver for the hyp8 ai_island suite.  Each manifest line is
#   NAME | TOP | MODE(sv|cpp) | ALL(0|1) | SRCS
# SRCS is a space-separated list of island modules (bare filename ->
# ai_island/, dram:<f> -> corev_apu/src/, cvxif:<f> -> core/cvxif_g6lc_ai/)
# plus an optional trailing @cpp:<file> for C++-harness benches.  ALL=1 adds
# --all-island (every ai_island module + dram/cvxif cone) for integration
# benches; ALL=0 uses only the listed targeted sources.
#
#   bash verif/tb/ai_island/run-hyp-suite.sh [filter-substring]
#
# Per-bench logs land in $HYP_SUITE_OUT/<name>/{build.log,run.log,console}.
# Resume requires HYP_INPUT_ID from a pinned source/toolchain bundle. Without
# one, preserve previous attempts and run again rather than reuse stale logs.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
RUN="$HERE/run-hyp-island.sh"
OUTROOT="${HYP_SUITE_OUT:-/tmp/hyp-ai-suite}"
FILTER="${1:-}"
mkdir -p "$OUTROOT" || exit 2

pass=0; xerr=0; fail=0; bfail=0; skip=0; bench_idx=0
RESULTS=()
SHARDS="${HYP_SHARDS:-1}"
SHARD_ID="${HYP_SHARD_ID:-0}"
if [[ ! $SHARDS =~ ^[1-9][0-9]*$ || ! $SHARD_ID =~ ^(0|[1-9][0-9]*)$ ]] || (( SHARD_ID >= SHARDS )); then
  echo "Invalid shard $SHARD_ID/$SHARDS" >&2
  exit 2
fi
if [[ ${HYP_LINT_ONLY:-0} == 1 ]]; then
  echo "The suite requires simulation. Use run-hyp-island.sh for lint only." >&2
  exit 2
fi

grade_run() {
  local name="$1" out="$2" rc="$3" expect="$4" log="$2/run.log"
  if [[ ${HYP_SIM_PGO:-0} == 1 ]]; then
    log="$out/run-final.log"
  fi
  if [[ ! -f "$log" ]]; then
    echo BUILD-FAIL
  elif [[ -n "$expect" ]]; then
    # A refusal must be the actual runtime error, not a mention in the log.
    if (( rc != 0 && rc != 124 )) &&
       grep -F -m1 '%Error' "$log" | grep -F '%Error:' | grep -Fq -- "$expect" &&
       ! grep -Eq '(^|[[:space:]])(FAIL|PASS|SUCCESS|SKIP)([[:space:]:]|$)' "$log"; then
      echo PASS-XERR
    else
      echo FAIL
    fi
  elif (( rc != 0 )) || grep -Eq '%Error|(^|[[:space:]])(FAIL|FAILED|FATAL|ERROR)([[:space:]:]|$)' "$log"; then
    echo FAIL
  elif grep -Eq '^SKIP([[:space:]:]|$)' "$log"; then
    echo SKIP
  elif [[ "$name" == pe_dot ]]; then
    if grep -qx 'PASS tb_g6lc_ai_pe_dot checks=1523' "$log"; then echo PASS; else echo FAIL; fi
  elif [[ "$name" == desc_island ]]; then
    if grep -qx 'PASS RATE_MATH checks=272' "$log" && grep -q '^PASS tb_g6lc_ai_desc_island' "$log"; then echo PASS; else echo FAIL; fi
  elif [[ "$name" == gemm_concurrent ]]; then
    if grep -q '^PASS g6lc_ai_gemm_concurrent ' "$log" && [[ $(grep -c 'CONC_PMU fmt=' "$log") == 18 ]]; then echo PASS; else echo FAIL; fi
  elif [[ "$name" == policy_steer_cpp ]]; then
    if grep -qx 'AI_POLICY_STEER PASS' "$log"; then echo PASS; else echo FAIL; fi
  elif grep -Eq '(^|[[:space:]_])(PASS|SUCCESS)([[:space:]]|$)' "$log"; then
    echo PASS
  else
    echo FAIL
  fi
}

run_one() {
  local name="$1" top="$2" mode="$3" all="$4" srcs="$5" defs="${6:-}" simargs="${7:-}" expect="${8:-}"
  bench_idx=$((bench_idx+1))
  # Shard partition: bench_idx is 1-based manifest order.
  if [[ "$SHARDS" -gt 1 ]] && (( (bench_idx-1) % SHARDS != SHARD_ID )); then return 0; fi
  [[ -n "$FILTER" && "$name" != *"$FILTER"* ]] && return 0
  local out="$OUTROOT/$name"
  local id="${HYP_INPUT_ID:-}" verdict rc prior archive
  if [[ "${HYP_RESUME:-0}" == 1 && -n "$id" && -f "$out/receipt" ]] &&
     read -r prior rc < "$out/receipt" && [[ $prior == "$id" && $rc =~ ^[0-9]+$ ]]; then
    verdict=$(grade_run "$name" "$out" "$rc" "$expect")
    if [[ $verdict == PASS || $verdict == PASS-XERR ]]; then
      RESULTS+=("$verdict $name (resumed)")
      if [[ $verdict == PASS ]]; then ((pass++)); else ((xerr++)); fi
      echo "  -> $verdict(resume)  $name"; return 0
    fi
  fi
  if [[ -e "$out" ]]; then
    archive=$(mktemp -d "$OUTROOT/.previous-$name.XXXXXX") || exit 2
    mv -- "$out" "$archive/attempt" || exit 2
  fi
  mkdir "$out" || exit 2
  local -a args=(--top "$top")
  [[ "$all" == "1" ]] && args+=(--all-island)
  if [[ "$srcs" == *"@storamic"* ]]; then
    args+=(--storamic)
    srcs="${srcs//@storamic/}"
  fi
  local cppfile=""
  if [[ "$mode" == "cpp" ]]; then
    cppfile="${srcs##*@cpp:}"
    args+=(--cpp "$HERE/$cppfile")
    srcs="${srcs%%@cpp:*}"
  fi
  # shellcheck disable=SC2086
  args+=($srcs)
  echo "===== $name  (top=$top mode=$mode all=$all) ====="
  # The 5.008 fork otherwise loses packed stimulus changes at the unpacked
  # PE ports. Keep the more expensive signal visibility local to this bench.
  local vlt_args="${HYP_VLT_ARGS:-}"
  [[ "$name" != pe_dot ]] || vlt_args+=" --public-flat-rw"
  HYP_VLT_ARGS="$vlt_args" HYP_OUT="$out" HYP_DEFINE="$defs" HYP_SIM_ARGS="$simargs" bash "$RUN" "${args[@]}" >"$out/console" 2>&1
  rc=$?
  verdict=$(grade_run "$name" "$out" "$rc" "$expect")
  [[ -z "$id" ]] || printf '%s %s\n' "$id" "$rc" >"$out/receipt" || exit 2
  RESULTS+=("$verdict $name")
  case "$verdict" in
    PASS) ((pass++));;
    PASS-XERR) ((xerr++));;
    FAIL) ((fail++));;
    SKIP) ((skip++));;
    *) ((bfail++));;
  esac
  echo "  -> $verdict  (rc=$rc)  log=$out"
}

# ---- manifest -------------------------------------------------------------
# Leaf / module benches (targeted sources, ALL=0)
run_one cmd_fifo            tb_g6lc_ai_cmd_fifo            sv 0 "g6lc_ai_cmd_fifo.sv"
run_one cpl_fifo            tb_g6lc_ai_cpl_fifo            sv 0 "g6lc_ai_cpl_fifo.sv"
run_one enq_arb             tb_g6lc_ai_enq_arb             sv 0 "g6lc_ai_enq_arb.sv"
run_one inval_queue         tb_g6lc_ai_inval_queue         sv 0 "g6lc_ai_inval_queue.sv"
run_one mul_seq             tb_g6lc_ai_mul_seq             sv 0 "g6lc_ai_mul_seq.sv"
run_one store_align         tb_g6lc_ai_store_align         sv 0 "g6lc_ai_mem_store.sv"
run_one pe_dot              tb_g6lc_ai_pe_dot              sv 0 "g6lc_ai_pe_dot.sv"
run_one pe_dot_pipe         tb_g6lc_ai_pe_dot_pipe         sv 0 "g6lc_ai_pe_dot.sv g6lc_ai_pe_dot_pipe.sv" "LAT_BIAS=1"
run_one dram_timing         tb_g6lc_ai_dram_timing         sv 0 "g6lc_ai_dram_timing.sv"
run_one scale_ladder        tb_g6lc_ai_scale_ladder        sv 0 ""
run_one dram_stripe         tb_g6lc_ai_dram_stripe         sv 0 ""
# tb_g6lc_ai_policy_steer is a PORT-BASED module (driven by policy_efficiency.cpp);
# the self-contained sim top in the same file is tb_g6lc_ai_policy_pipeline
# (drives 3x topology + steer + publish with real checks + timeout watchdog).
run_one policy_steer        tb_g6lc_ai_policy_pipeline     sv 0 "tb_g6lc_ai_policy_steer.sv g6lc_ai_policy_steer.sv g6lc_ai_policy_subcode.sv g6lc_ai_policy_topology.sv g6lc_ai_policy_publish.sv g6lc_ai_policy_codec.sv g6lc_ai_mul_seq.sv" "+define+G6LC_HYP8_POLICY_PIPELINE_TEST"
run_one policy_publish      tb_g6lc_ai_policy_publish      sv 0 "g6lc_ai_policy_publish.sv"
# tb_g6lc_ai_policy_subcode is PORT-BASED; covered by policy_subcode_cpp below.
# (sv-mode run of the bare module hangs on undriven clk/inputs.)
run_one cap_occupancy       tb_g6lc_ai_cap_occupancy       sv 0 "g6lc_ai_cap_window.sv"
run_one addr_check          tb_g6lc_ai_addr_check          sv 0 "g6lc_ai_addr_check.sv"
run_one enq_ready           tb_g6lc_ai_enq_ready           sv 0 "cvxif:g6lc_ai_exec.sv cvxif:g6lc_ai_coprocessor.sv cvxif:g6lc_ai_acc_bank.sv"
run_one exec_dot            tb_g6lc_ai_exec_dot            sv 0 "cvxif:g6lc_ai_exec.sv cvxif:g6lc_ai_coprocessor.sv cvxif:g6lc_ai_acc_bank.sv"
run_one atomics_aw          tb_g6lc_ai_atomics_aw          sv 0 "dram:g6lc_axi_atomics_wrap.sv dram:g6lc_axi_lrsc.sv riscvaxi:axi_riscv_atomics_wrap.sv riscvaxi:axi_riscv_atomics.sv riscvaxi:axi_riscv_lrsc.sv riscvaxi:axi_riscv_lrsc_wrap.sv riscvaxi:axi_riscv_amos.sv riscvaxi:axi_riscv_amos_alu.sv riscvaxi:axi_res_tbl.sv"
run_one lrsc                tb_g6lc_axi_lrsc               sv 0 "dram:g6lc_axi_lrsc.sv dram:g6lc_axi_atomics_wrap.sv"
run_one lrsc_za64rs         tb_g6lc_axi_lrsc_za64rs        sv 0 "dram:g6lc_axi_lrsc.sv"

# GEMM / DRAM cone benches (targeted but wide; ALL=0 with explicit cone)
run_one gemm_stripe         tb_g6lc_ai_gemm_stripe         sv 0 "g6lc_ai_gemm_arplan.sv g6lc_ai_gemm_seq.sv g6lc_ai_mul_seq.sv g6lc_ai_pe_dot.sv g6lc_ai_pe_dot_float.sv g6lc_ai_pe_dot_float_pipe.sv g6lc_ai_pe_dot_pipe.sv g6lc_ai_tile_sram.sv g6lc_ai_gemm_fp32_add.sv g6lc_ai_gemm_span.sv g6lc_ai_gemm_store_plan.sv"
run_one gemm_wide           tb_g6lc_ai_gemm_wide           sv 0 "g6lc_ai_gemm_arplan.sv g6lc_ai_gemm_seq.sv g6lc_ai_mul_seq.sv g6lc_ai_pe_dot.sv g6lc_ai_pe_dot_float.sv g6lc_ai_pe_dot_float_pipe.sv g6lc_ai_pe_dot_pipe.sv g6lc_ai_tile_sram.sv g6lc_ai_gemm_fp32_add.sv g6lc_ai_gemm_span.sv g6lc_ai_gemm_store_plan.sv dram:g6lc_ai_dram_backend.sv dram:g6lc_ai_dram_join.sv dram:g6lc_ai_dram_channels.sv dram:g6lc_ai_litedram_wrap.sv"
run_one gemm_backend        tb_g6lc_ai_gemm_backend        sv 0 "g6lc_ai_cap_window.sv g6lc_ai_gemm_arplan.sv g6lc_ai_gemm_seq.sv g6lc_ai_mul_seq.sv g6lc_ai_pe_dot.sv g6lc_ai_pe_dot_float.sv g6lc_ai_pe_dot_float_pipe.sv g6lc_ai_pe_dot_pipe.sv g6lc_ai_tile_sram.sv g6lc_ai_gemm_fp32_add.sv g6lc_ai_gemm_span.sv g6lc_ai_gemm_store_plan.sv dram:g6lc_ai_dram_backend.sv dram:g6lc_ai_dram_channels.sv dram:g6lc_ai_litedram_wrap.sv"
run_one cluster_dispatch    tb_g6lc_ai_cluster_dispatch    sv 0 "g6lc_ai_cluster_dispatch.sv g6lc_ai_gemm_arplan.sv g6lc_ai_gemm_seq.sv g6lc_ai_mul_seq.sv g6lc_ai_pe_dot.sv g6lc_ai_pe_dot_float.sv g6lc_ai_pe_dot_float_pipe.sv g6lc_ai_pe_dot_pipe.sv g6lc_ai_tile_sram.sv g6lc_ai_gemm_fp32_add.sv g6lc_ai_gemm_span.sv g6lc_ai_gemm_store_plan.sv dram:g6lc_ai_dram_backend.sv dram:g6lc_ai_dram_join.sv dram:g6lc_ai_dram_channels.sv dram:g6lc_ai_litedram_wrap.sv"
run_one dram_backend_stripe tb_g6lc_ai_dram_backend_stripe sv 0 "dram:g6lc_ai_dram_backend.sv"
run_one dram_bw             tb_g6lc_ai_dram_bw             sv 0 "dram:g6lc_ai_litedram_wrap.sv litcore:litedram_core.v" "+define+G6LC_HAVE_LITEDRAM"
run_one litedram_wrap       tb_g6lc_ai_litedram_wrap       sv 0 "dram:g6lc_ai_litedram_wrap.sv litcore:litedram_core.v" "+define+G6LC_HAVE_LITEDRAM"
run_one dram_channels       tb_g6lc_ai_dram_channels       sv 0 "dram:g6lc_ai_dram_channels.sv dram:g6lc_ai_litedram_wrap.sv litcore:litedram_core.v" "+define+G6LC_HAVE_LITEDRAM"
run_one dram_join           tb_g6lc_ai_dram_join           sv 0 "dram:g6lc_ai_dram_backend.sv dram:g6lc_ai_dram_join.sv dram:g6lc_ai_dram_channels.sv dram:g6lc_ai_litedram_wrap.sv"
run_one dram_join_wide      tb_g6lc_ai_dram_join_wide      sv 0 "dram:g6lc_ai_dram_backend.sv dram:g6lc_ai_dram_join.sv dram:g6lc_ai_dram_channels.sv dram:g6lc_ai_litedram_wrap.sv"
run_one dram_class2         tb_g6lc_ai_dram_class2         sv 0 "dram:g6lc_ai_dram_backend.sv dram:g6lc_ai_dram_channels.sv dram:g6lc_ai_litedram_wrap.sv" "" "" "has no PHY"
run_one gemm_channels       tb_g6lc_ai_gemm_channels       sv 0 "g6lc_ai_cap_window.sv g6lc_ai_gemm_seq.sv g6lc_ai_mul_seq.sv g6lc_ai_pe_dot.sv g6lc_ai_pe_dot_float.sv g6lc_ai_pe_dot_float_pipe.sv g6lc_ai_pe_dot_pipe.sv g6lc_ai_tile_sram.sv g6lc_ai_gemm_fp32_add.sv g6lc_ai_gemm_span.sv g6lc_ai_gemm_store_plan.sv dram:g6lc_ai_dram_channels.sv dram:g6lc_ai_litedram_wrap.sv litcore:litedram_core.v" "+define+G6LC_HAVE_LITEDRAM"
run_one gemm_concurrent     tb_g6lc_ai_gemm_concurrent     sv 0 "g6lc_ai_gemm_seq.sv g6lc_ai_mul_seq.sv g6lc_ai_pe_dot.sv g6lc_ai_pe_dot_float.sv g6lc_ai_pe_dot_float_pipe.sv g6lc_ai_pe_dot_pipe.sv g6lc_ai_tile_sram.sv g6lc_ai_gemm_fp32_add.sv g6lc_ai_gemm_span.sv g6lc_ai_gemm_store_plan.sv dram:g6lc_ai_dram_backend.sv dram:g6lc_ai_dram_channels.sv dram:g6lc_ai_litedram_wrap.sv"
run_one arplan_eq           tb_g6lc_ai_arplan_eq          sv 0 "g6lc_ai_gemm_arplan.sv g6lc_ai_gemm_seq.sv g6lc_ai_mul_seq.sv g6lc_ai_pe_dot.sv g6lc_ai_pe_dot_float.sv g6lc_ai_tile_sram.sv"
run_one gemm_span           tb_g6lc_ai_gemm_span          sv 0 "g6lc_ai_gemm_span.sv g6lc_ai_mul_seq.sv"

# Whole-island integration benches (ALL=1 pulls the full cone)
run_one island              tb_g6lc_ai_island              sv 1 ""
# tb_g6lc_ai_island_dma is PORT-BASED (clk/rst/req/we/addr in, rdata/rvalid/irq
# out); driven by ai_island_dma_main.cpp -> island_dma_cpp below. sv-mode hangs.
run_one island_wide         tb_g6lc_ai_island_wide        sv 1 ""
run_one desc_island         tb_g6lc_ai_desc_island        sv 1 "" "" "+review_rate_math"
run_one desc_reuse          tb_g6lc_ai_desc_reuse         sv 1 ""
run_one desc_stripe         tb_g6lc_ai_desc_stripe        sv 1 ""
run_one throughput          tb_g6lc_ai_throughput         sv 1 ""

# C++ harness benches
# fp_mac: hyp fpnew_fma is a fixed 10-stage CSA pipeline (FP_LAT=10), so the
# effective pipe depth is 10, not the FpPipeRegs=3 default.  fp_mac_main models
# latency as 2*pipe+2; pipe=10 -> 22 == measured hyp latency.  Verified
# bit-exact values/flags across all 8 formats (141k patterns, 40k txns).
run_one fp_mac              tb_g6lc_ai_fp_mac             cpp 0 "g6lc_ai_fp_mac.sv @cpp:fp_mac_main.cpp" "" "0x676c636670 10"
run_one policy              tb_g6lc_ai_policy             cpp 0 "g6lc_ai_policy_codec.sv g6lc_ai_policy_subcode.sv g6lc_ai_policy_steer.sv g6lc_ai_policy_topology.sv g6lc_ai_policy_publish.sv @cpp:policy_main.cpp"
run_one policy_subcode_cpp  tb_g6lc_ai_policy_subcode     cpp 0 "g6lc_ai_policy_subcode.sv g6lc_ai_policy_steer.sv g6lc_ai_policy_topology.sv g6lc_ai_policy_codec.sv g6lc_ai_mul_seq.sv @cpp:policy_subcode_main.cpp"
# policy_efficiency.cpp drives tb_g6lc_ai_policy_steer directly: directed codec
# probes + timed resource validation + a seeded efficiency sweep (returns 0/1).
run_one policy_steer_cpp    tb_g6lc_ai_policy_steer       cpp 0 "tb_g6lc_ai_policy_resource.sv g6lc_ai_policy_steer.sv g6lc_ai_policy_subcode.sv g6lc_ai_policy_topology.sv g6lc_ai_policy_publish.sv g6lc_ai_policy_codec.sv g6lc_ai_mul_seq.sv @cpp:policy_efficiency.cpp"
run_one desc_formats        tb_g6lc_ai_desc_formats       cpp 0 "g6lc_ai_desc_engine.sv g6lc_ai_desc_fetch.sv g6lc_ai_mul_seq.sv @cpp:desc_formats_main.cpp"
run_one island_sim          g6lc_ai_island_top            cpp 1 "@cpp:sim_main.cpp"
run_one island_dma_cpp      tb_g6lc_ai_island_dma         cpp 1 "@cpp:ai_island_dma_main.cpp"
run_one pe_dot_int_cpp      g6lc_ai_pe_dot_pipe           cpp 0 "g6lc_ai_pe_dot.sv g6lc_ai_pe_dot_pipe.sv @cpp:pe_dot_int_main.cpp" "-DPE_DOT_PIPE"
run_one pe_dot_float_cpp    g6lc_ai_pe_dot_float          cpp 0 "g6lc_ai_pe_dot_float.sv @cpp:pe_dot_float_main.cpp"
run_one pe_dot_float_pipe_cpp g6lc_ai_pe_dot_float_pipe   cpp 0 "g6lc_ai_pe_dot_float_pipe.sv @cpp:pe_dot_float_pipe_main.cpp"

# Gated Storamic DRAM-backend benches (LiteDRAM excluded when @storamic active)
run_one storamic_litedram_excl tb_g6lc_ai_storamic_excl   sv  0 "@storamic dram:g6lc_ai_dram_backend.sv" "+define+G6LC_HAVE_LITEDRAM" "" "STORAMIC_BACKEND_CONFLICT"
run_one storamic_backend    tb_g6lc_ai_storamic_backend   cpp 0 "@storamic g6lc_ai_gemm_seq.sv g6lc_ai_mul_seq.sv g6lc_ai_pe_dot.sv g6lc_ai_pe_dot_pipe.sv g6lc_ai_pe_dot_float.sv g6lc_ai_pe_dot_float_pipe.sv g6lc_ai_tile_sram.sv g6lc_ai_gemm_fp32_add.sv g6lc_ai_gemm_span.sv g6lc_ai_gemm_store_plan.sv dram:g6lc_ai_dram_backend.sv @cpp:storamic_backend_main.cpp"
run_one storamic_island_cpp tb_g6lc_ai_storamic_island    cpp 1 "@storamic @cpp:storamic_island_main.cpp" "PE_LANES=8 ACC_TILE_M=1024 ACC_TILE_N=512 ACC_TILE_K=16 ISLAND_FP_EN=1"

echo
echo "================ SUITE SUMMARY ================"
printf '%-12s %s\n' VERDICT NAME
for r in "${RESULTS[@]}"; do printf '%-12s %s\n' "${r%% *}" "${r#* }"; done
echo "---------------------------------------------"
echo "PASS=$pass FAIL=$fail SKIP=$skip BUILD-FAIL=$bfail PASS-XERR=$xerr"
(( ${#RESULTS[@]} > 0 )) || { echo "No matching benches" >&2; exit 2; }
(( fail == 0 && bfail == 0 )) || exit 1
(( skip == 0 )) || exit 4
exit 0

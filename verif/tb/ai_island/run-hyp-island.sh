#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# hyp-aware ai_island unit/regression runner.
#
# The shipped verif/tb/ai_island/run-*.sh scripts hardcode the PRODUCTION tree
# ($ROOT/corev_apu/ai_island, $ROOT/core/include, $ROOT/vendor/...).  The hyp8
# redesign keeps the same module/package names but lives in a different tree
# with its own vendored deps, so those scripts cannot be pointed at hyp with a
# single env var.  This runner assembles the hyp dependency closure directly
# (mirroring build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/
# Flist.hyp8_apu) and compiles any ai_island testbench against it.
#
# Verilator parses every file it is given, so only the DUT's transitive cone
# should be listed: pass the island .sv files the bench actually needs (bare
# filenames resolve under the hyp ai_island dir; "dram:<name>" resolves under
# corev_apu/src; "cvxif:<name>" under core/cvxif_g6lc_ai).  Use --all-island
# for the whole-island integration benches.
#
# Usage:
#   bash verif/tb/ai_island/run-hyp-island.sh <tb.sv> <top_module> [sources...]
#
#   sources...   island module files (bare name | dram:name | cvxif:name |
#                absolute/relative path).  Omit for package-only benches.
#   --all-island  add every ai_island/*.sv + dram backend + cvxif exec cone
#
# Env:
#   HYP_OUT        build/run dir            (default /tmp/g6lc-hyp-ai-<top>)
#   HYP_VLT        verilator `verilator` wrapper on PATH (default verilator)
#   HYP_VLT_ARGS   extra verilator flags    (e.g. "-GDramLatency=80")
#   HYP_PLUSARGS   extra +plusargs          (appended to the sim run)
#   HYP_SIM_ARGS   extra positional argv    (appended after the binary name;
#                  e.g. fp_mac_main takes <seed> <pipe_regs>)
#   HYP_DEFINE     -G<name>=<val> defines   (space separated)
#   HYP_VLT_ROOT   VERILATOR_ROOT override  (default: auto-detect toolchain)
set -euo pipefail

ALL_ISLAND=0
TOP="" TB="" CPP=""
STORAMIC_EN="${HYP_STORAMIC_EN:-0}"
EXTRA=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --all-island) ALL_ISLAND=1; shift ;;
    --storamic)   STORAMIC_EN=1; shift ;;
    --top)  TOP="$2"; shift 2 ;;
    --sv)   TB="$2";  shift 2 ;;
    --cpp)  CPP="$2"; shift 2 ;;
    --top=*|--sv=*|--cpp=*)
      case "$1" in --top=*) TOP="${1#*=}";; --sv=*) TB="${1#*=}";; --cpp=*) CPP="${1#*=}";; esac
      shift ;;
    -*) echo "unknown option: $1" >&2; exit 2 ;;
    *) EXTRA+=("$1"); shift ;;
  esac
done
# Back-compat positional form: <tb.sv> <top_module> [sources...]
if [[ -z "$TOP" && ${#EXTRA[@]} -ge 2 ]]; then
  TB="${EXTRA[0]}"; TOP="${EXTRA[1]}"
  EXTRA=("${EXTRA[@]:2}")
fi
[[ -n "$TOP" ]] || { echo "usage: run-hyp-island.sh --top <top> [--sv <tb.sv>] [--cpp <main.cpp>] [--all-island] [sources...]   (or positional: <tb.sv> <top> [sources...])" >&2; exit 2; }

REPO="$(cd "$(dirname "$0")/../../.." && pwd)"
REPO_TBDIR="$REPO/verif/tb/ai_island"
HYP_CORE="${HYP_CORE:-$REPO/build-platform/workspace/hyp/hyp_redesign_core_8fo4}"
HYP_APU="${HYP_APU:-$REPO/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4}"
HYP_STORAMIC="${HYP_STORAMIC:-$REPO/build-platform/workspace/hyp/hyp_redesign_storamic_8fo4}"

AI_RTL="$HYP_APU/corev_apu/ai_island"
AI_INC="$AI_RTL/include"
APU_INC="$HYP_APU/corev_apu/include"
APU_SRC="$HYP_APU/corev_apu/src"
AXIMEM="$HYP_APU/corev_apu/axi_mem_if/src"
APU_TB="$HYP_APU/corev_apu/tb"
CVXIF="$HYP_CORE/core/cvxif_g6lc_ai"
CVXIF_INC="$CVXIF/include"
CVXFU="$HYP_CORE/core/cvfpu/src"
CORE_INC="$HYP_CORE/core/include"
STORAMIC_INC="$HYP_STORAMIC/rtl/include"
V_PULP_CORE="$HYP_CORE/third_party/vendor/pulp-platform"
V_PULP_APU="$HYP_APU/third_party/vendor/pulp-platform"
UTIL="$HYP_CORE/third_party/common/local/util"
# Generated LiteDRAM --sim core (vendor Migen output; shared by prod+ hyp — it
# is a memory model, not RTL under test).  Produced once by litedram_gen --sim.
LITCORE="${HYP_LITCORE:-$REPO/corev_apu/ai_island/generated/gateware/litedram_core.v}"
# Pulp axi_riscv_atomics package (vendor LR/SC + AMO atoms used by the DRAM
# coherence path and the g6lc_axi_* wrappers).
RISCV_AXI="$HYP_APU/third_party/vendor/pulp-platform/axi_riscv_atomics/src"

OUT="${HYP_OUT:-/tmp/g6lc-hyp-ai-${TOP}}"
mkdir -p "$OUT"

# Resolve a source arg to a real path.
#   dram:<f>  -> corev_apu/src/<f>          (DRAM backend / channels / join)
#   cvxif:<f> -> core/cvxif_g6lc_ai/<f>     (exec / coprocessor / acc_bank)
#   abs/rel   -> as given when it exists (repo-relative TB paths land here)
#   bare name -> ai_island/<f>             (island RTL modules)
resolve_src() {
  local s="$1" p
  case "$s" in
    dram:*) echo "$APU_SRC/${s#dram:}" ;;
    cvxif:*) echo "$CVXIF/${s#cvxif:}" ;;
    riscvaxi:*) echo "$RISCV_AXI/${s#riscvaxi:}" ;;
    storamic:*) echo "$HYP_STORAMIC/${s#storamic:}" ;;
    stosoc:*) echo "$HYP_APU/storamic/${s#stosoc:}" ;;
    litcore:*) echo "$LITCORE" ;;
    /*) echo "$s" ;;
    *)
      # Always emit an absolute path: the Verilator makefile runs inside -Mdir
      # and cannot resolve repo-relative .cpp/.sv references.
      if   [[ -f "$s" ]];          then p="$PWD/$s"
      elif [[ -f "$AI_RTL/$s" ]];  then p="$AI_RTL/$s"
      elif [[ -f "$REPO_TBDIR/$s" ]]; then p="$REPO_TBDIR/$s"
      elif [[ -f "$REPO/$s" ]];    then p="$REPO/$s"
      else p="$AI_RTL/$s"; fi
      echo "$p" ;;
  esac
}

INC=(
  -I"$CORE_INC" -I"$AI_INC" -I"$APU_INC" -I"$CVXIF_INC" -I"$CVXFU" -I"$STORAMIC_INC"
  -I"$V_PULP_CORE/common_cells/include" -I"$V_PULP_CORE/axi/include"
  -I"$UTIL" -I"$APU_TB"
)

# Shared dep closure: ai packages + axi_pkg/axi_intf + the common_cells,
# tech_cells and util modules the island/dram actually instantiate.  All of
# these parse standalone; unused ones are pruned by --top-module elaboration.
SHARED=(
  "$CORE_INC/config_pkg.sv"
  "$CORE_INC/g6lc_hyp_pkg.sv"
  "$CORE_INC/g6lc64_hyp8_config_pkg.sv"
  "$CORE_INC/build_config_pkg.sv"
  "$CORE_INC/cva6_config_pkg.sv"
  "$STORAMIC_INC/g6lc_storamic_cfg_pkg.sv"
  "$STORAMIC_INC/g6lc_storamic_pkg.sv"
  "$APU_INC/g6lc_ai_island_cfg_pkg.sv"
  "$AI_INC/g6lc_ai_desc_pkg.sv"
  "$AI_INC/g6lc_ai_fp_pkg.sv"
  "$AI_INC/g6lc_ai_policy_pkg.sv"
  "$CVXFU/fpnew_pkg.sv"
  "$CVXIF_INC/g6lc_ai_instr_pkg.sv"
  "$V_PULP_CORE/axi/src/axi_pkg.sv"
  "$APU_TB/axi_intf.sv"
  "$APU_TB/g6lc_axi_pkg.sv"
  "$V_PULP_APU/axi/src/axi_mux.sv"
  "$V_PULP_APU/axi/src/axi_demux.sv"
  "$V_PULP_APU/axi/src/axi_cut.sv"
  "$V_PULP_APU/axi/src/axi_id_prepend.sv"
  "$V_PULP_APU/axi/src/axi_join.sv"
  "$V_PULP_APU/axi/src/axi_delayer.sv"
  "$V_PULP_CORE/common_cells/src/cf_math_pkg.sv"
  "$V_PULP_CORE/common_cells/src/lzc.sv"
  "$V_PULP_CORE/common_cells/src/counter.sv"
  "$V_PULP_CORE/common_cells/src/delta_counter.sv"
  "$V_PULP_CORE/common_cells/src/fifo_v3.sv"
  "$V_PULP_CORE/common_cells/src/spill_register.sv"
  "$V_PULP_CORE/common_cells/src/spill_register_flushable.sv"
  "$V_PULP_CORE/common_cells/src/stream_register.sv"
  "$V_PULP_CORE/common_cells/src/rr_arb_tree.sv"
  "$V_PULP_CORE/common_cells/src/popcount.sv"
  "$V_PULP_CORE/common_cells/src/unread.sv"
  "$V_PULP_CORE/common_cells/src/shift_reg.sv"
  "$V_PULP_CORE/common_cells/src/onehot_to_bin.sv"
  "$V_PULP_CORE/common_cells/src/id_queue.sv"
  "$V_PULP_CORE/common_cells/src/deprecated/fifo_v2.sv"
  "$V_PULP_CORE/common_cells/src/stream_arbiter.sv"
  "$V_PULP_CORE/common_cells/src/stream_arbiter_flushable.sv"
  "$V_PULP_CORE/common_cells/src/cdc_fifo_gray.sv"
  "$V_PULP_CORE/common_cells/src/gray_to_binary.sv"
  "$V_PULP_CORE/common_cells/src/binary_to_gray.sv"
  "$V_PULP_CORE/common_cells/src/rstgen.sv"
  "$V_PULP_CORE/common_cells/src/stream_delay.sv"
  "$V_PULP_APU/axi/src/axi_dw_converter.sv"
  "$V_PULP_APU/axi/src/axi_dw_upsizer.sv"
  "$V_PULP_APU/axi/src/axi_dw_downsizer.sv"
  "$V_PULP_APU/axi/src/axi_err_slv.sv"
  "$V_PULP_APU/axi/src/axi_atop_filter.sv"
  "$V_PULP_CORE/tech_cells_generic/src/rtl/tc_sram.sv"
  "$UTIL/tc_sram_wrapper.sv"
  "$UTIL/tc_sram_wrapper_cache_techno.sv"
  "$UTIL/sram.sv"
  "$UTIL/sram_cache.sv"
  "$AXIMEM/axi2mem.sv"
)

ISLAND_EXTRA=()
if [[ "$ALL_ISLAND" == "1" ]]; then
  for f in "$AI_RTL"/*.sv; do ISLAND_EXTRA+=("$f"); done
  ISLAND_EXTRA+=("dram:g6lc_ai_dram_backend.sv" "dram:g6lc_ai_dram_join.sv")
  if [[ "$STORAMIC_EN" != "1" ]]; then
    ISLAND_EXTRA+=("dram:g6lc_ai_litedram_wrap.sv" "dram:g6lc_ai_dram_channels.sv")
  fi
  ISLAND_EXTRA+=(
    "cvxif:g6lc_ai_exec.sv" "cvxif:g6lc_ai_coprocessor.sv" "cvxif:g6lc_ai_acc_bank.sv"
  )
fi

STORAMIC_SRCS=()
if [[ "$STORAMIC_EN" == "1" ]]; then
  STORAMIC_SRCS+=("$HYP_APU/corev_apu/riscv-dbg/src/dm_pkg.sv")
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line//$'\r'/}"
    line="${line%%#*}"
    line="$(echo "$line" | xargs || true)"
    [[ -z "$line" || "$line" == -f* ]] && continue
    line="${line//\$\{HYP_STORAMIC_DIR\}/$HYP_STORAMIC}"
    line="${line//\$\{HYP_APU_DIR\}/$HYP_APU}"
    STORAMIC_SRCS+=("$line")
  done < <(cat "$HYP_STORAMIC/Flist.storamic_hyp8" "$HYP_APU/storamic/Flist.storamic_soc_hyp8")
fi

# Default the bench/wrapper file: when TOP is a tb_* module, its companion
# tb_<top>.sv (self-checking bench in SV mode, port wrapper in CPP mode) is
# auto-included.  DUT tops (g6lc_ai_*) get no wrapper.
if [[ -z "$TB" && "$TOP" == tb_* && -f "$REPO_TBDIR/${TOP}.sv" ]]; then
  TB="$REPO_TBDIR/${TOP}.sv"
fi

# Resolve caller-supplied island sources + sv bench wrapper.
CALLER=()
for s in "${EXTRA[@]}"; do CALLER+=("$(resolve_src "$s")"); done
[[ -n "$TB" ]] && CALLER+=("$(resolve_src "$TB")")
# --all-island sources also go through resolve_src (dram:/cvxif: prefixes).
if [[ "$ALL_ISLAND" == "1" ]]; then
  for s in "${ISLAND_EXTRA[@]}"; do CALLER+=("$(resolve_src "$s")"); done
fi

# C++ harness main (if any) is passed via --exe, not in the SV source list.
CPP_SRC=""
if [[ -n "$CPP" ]]; then CPP_SRC="$(resolve_src "$CPP")"; fi

dedup() { awk '!seen[$0]++'; }
if [[ "$STORAMIC_EN" == "1" ]]; then
  # When Storamic is enabled, explicitly exclude LiteDRAM wrappers/cores.
  SRCS=$(printf '%s\n' "${SHARED[@]}" "${STORAMIC_SRCS[@]}" "${CALLER[@]}" | dedup | \
    grep -vE '(g6lc_ai_litedram_wrap\.sv|g6lc_ai_dram_channels\.sv|litedram_core\.v)$')
else
  SRCS=$(printf '%s\n' "${SHARED[@]}" "${CALLER[@]}" | dedup)
fi

DEFS=()
CXX_DEFS=()
if [[ "$STORAMIC_EN" == "1" ]]; then
  DEFS+=("+define+G6LC_STORAMIC")
  case "${HYP_STORAMIC_PROFILE:-model}" in
    model)    DEFS+=("+define+G6LC_STORAMIC_MODEL") ;;
    skeleton) DEFS+=("+define+G6LC_STORAMIC_SKELETON") ;;
    off)      ;;
    *) echo "unknown HYP_STORAMIC_PROFILE: ${HYP_STORAMIC_PROFILE}" >&2; exit 2 ;;
  esac
fi
if [[ -n "${HYP_DEFINE:-}" ]]; then
  for d in $HYP_DEFINE; do
    # +define+FOO is a Verilator preprocessor macro (e.g. G6LC_HAVE_LITEDRAM
    # gating `ifdef in the DRAM wrap); -DNAME is a C++ harness macro forwarded
    # to the model compile via -CFLAGS (e.g. PE_DOT_PIPE selecting the pipelined
    # pe_dot include); anything else is a -G<param>=<val>.
    case "$d" in
      +define+*) DEFS+=("$d");;
      -D*)       CXX_DEFS+=("${d#-D}");;
      *)         DEFS+=("-G$d");;
    esac
  done
fi
EXTRA_VLT=()
if [[ -n "${HYP_VLT_ARGS:-}" ]]; then EXTRA_VLT=($HYP_VLT_ARGS); fi

# Resolve the verilator driver + VERILATOR_ROOT.  The managed toolchain splits
# the kit: bin/verilator_bin lives in <tool>/bin while the runtime include/ tree
# lives in <tool>/share/verilator.  verilator_bin needs VERILATOR_ROOT to point
# at a dir that has BOTH bin/verilator_bin and include/, so synthesize a kit
# dir of symlinks under /tmp (or $HYP_VLT_KIT) once per toolchain.
if [[ -z "${VERILATOR_ROOT:-}" ]]; then
  for cand in \
    "$REPO/build-platform/workspace/tooling/verilator-v5.008-wsl" \
    "$REPO/build-platform/workspace/tooling/verilator-v5.008"; do
    if [[ -x "$cand/bin/verilator_bin" && -d "$cand/share/verilator/include" ]]; then
      KIT="${HYP_VLT_KIT:-/tmp/vltkit-$(basename "$cand")}"
      if [[ ! -e "$KIT/bin/verilator_bin" ]]; then
        mkdir -p "$KIT/bin"
        ln -sfn "$cand/bin/verilator_bin" "$KIT/bin/verilator_bin"
        ln -sfn "$cand/bin/verilator_bin_dbg" "$KIT/bin/verilator_bin_dbg" 2>/dev/null || true
        for h in "$cand"/share/verilator/bin/*; do
          [[ -e "$h" ]] && ln -sfn "$h" "$KIT/bin/$(basename "$h")"
        done
        ln -sfn "$cand/share/verilator/include" "$KIT/include"
      fi
      export VERILATOR_ROOT="$KIT"
      export PATH="$cand/bin:$PATH"
      break
    fi
  done
fi
VLT="${HYP_VLT:-verilator}"

log() { echo "[run-hyp-island] $*"; }
log "top=$TOP tb=$TB  all_island=$ALL_ISLAND"
log "out=$OUT  vlt=$($VLT --version 2>/dev/null | head -1)"

# ---------------------------------------------------------------------------
# Optimized build profile (g6lc fork recipe; see verif/tb/apu/apu_vlt_policy.py
# perf_flags()/unroll_flags() and tools/verilator/AGENTS.md).  Codegen flags
# only -- no RTL, timing, or ABI change.
#
#   HYP_VLT_OPT=1 (default)
#       --unroll-count 256 --unroll-stmts 131072   (required to retire
#         BLKLOOPINIT; AGENTS-verilator §6.4)
#       --x-initial fast --inline-mult 500 --output-split-cfuncs 2000
#         (proven codegen flags, apu_vlt_policy.VLT_CODEGEN_FLAGS)
#       -CFLAGS "-march=native -DVL_SIMD_PREFER_512 -fno-semantic-interposition"
#       -MAKEFLAGS "OPT_FAST=-O3 OPT_SLOW=-O1 OPT_GLOBAL=-O2"
#         (opt-level split + host SIMD tier)
#   HYP_VLT_OPT=0   stock verilator flags (debug baseline).
#   HYP_FORK_EPOCH=1   add -fclock-skip-epoch (the measured 2.3-4.2x wall /
#       ~49% insn lever; valid on single-thread --timing models).
#   HYP_SIM_PGO=1   generated-simulator PGO (mirrors apu_sim_pgo.py +
#       verilator-pgo-cxx.sh): verilate once, make with -fprofile-generate,
#       run the bench once (each bench is its own bounded self-check training
#       stimulus), then make with -fprofile-use + LTO and re-run.  Because it
#       needs two make passes it uses explicit --cc --exe + manual make rather
#       than the single-shot --binary/--build path.
# ---------------------------------------------------------------------------
VLT_OPT="${HYP_VLT_OPT:-1}"
FORK_EPOCH="${HYP_FORK_EPOCH:-0}"
SIM_PGO="${HYP_SIM_PGO:-0}"

# Verilator-level codegen args shared by both build paths.  -CFLAGS carries a
# single combined string (last -CFLAGS would clobber earlier ones), so the
# host-SIMD/march set and the per-mode -std are merged below.
VLT_CXXFLAGS=""
[[ -n "$CPP" ]] && VLT_CXXFLAGS="-std=c++17"
fast_opt=-O3
if [[ "$TOP" == tb_g6lc_ai_gemm_concurrent ]]; then
  # Large timed stimulus: avoid GCC spending most of the build optimizing
  # the coroutine. The bank-layout and phase checks require assertions.
  fast_opt=-O1
  OPT_VLT+=(--assert)
fi
if [[ "$VLT_OPT" == "1" ]]; then
  OPT_VLT+=(--unroll-count 256 --unroll-stmts 131072
            --x-initial fast --inline-mult 500 --output-split-cfuncs 2000
            -MAKEFLAGS "OPT_FAST=$fast_opt OPT_SLOW=-O1 OPT_GLOBAL=-O2")
  VLT_CXXFLAGS="${VLT_CXXFLAGS} -march=native -DVL_SIMD_PREFER_512 -fno-semantic-interposition"
fi
for cd in ${CXX_DEFS[@]+"${CXX_DEFS[@]}"}; do VLT_CXXFLAGS="${VLT_CXXFLAGS} -D$cd"; done
if [[ -n "$VLT_CXXFLAGS" ]]; then OPT_VLT+=(-CFLAGS "${VLT_CXXFLAGS# }"); fi
if [[ "$FORK_EPOCH" == "1" ]]; then
  OPT_VLT+=(-fclock-skip-epoch)
fi

# shellcheck disable=SC2086
COMMON_VLT=(
  -Wno-fatal -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-UNOPTFLAT
  -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-PINCONNECTEMPTY
  -Wno-CASEINCOMPLETE -Wno-BLKANDNBLK -Wno-DECLFILENAME
  --top-module "$TOP"
  "${INC[@]}"
  ${DEFS[@]+"${DEFS[@]}"}
  ${EXTRA_VLT[@]+"${EXTRA_VLT[@]}"}
  ${OPT_VLT[@]+"${OPT_VLT[@]}"}
  $SRCS
)

set +e
if [[ "${HYP_LINT_ONLY:-0}" == "1" ]]; then
  log "mode=lint-only"
  "$VLT" --lint-only "${COMMON_VLT[@]}" >"$OUT/lint.log" 2>&1
  rc=$?
  [[ $rc -ne 0 ]] && tail -40 "$OUT/lint.log"
  log "sim rc=$rc"
  exit "$rc"
elif [[ "$SIM_PGO" == "1" ]]; then
  # ---- generated-simulator PGO: explicit --cc --exe + two manual make passes
  command -v g++ >/dev/null || { log "SIM_PGO requires g++ (gcov)"; exit 2; }
  PGO_DIR="$OUT/.sim-pgo"; mkdir -p "$PGO_DIR/profile"
  command -v g++ >"$PGO_DIR/compiler"
  cat >"$PGO_DIR/cxx.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
cxx="$(cat "$here/compiler")"
flags=()
extra=()
probe=0
is_link=0; has_c=0
for argument in "$@"; do
  [[ "$argument" != *conftest* ]] || probe=1
  [[ "$argument" == "-c" ]] && has_c=1
  [[ "$argument" == "-o" ]] && is_link=1
done
if (( ! probe )); then
  case "$(cat "$here/phase")" in
    generate) flags+=("-fprofile-generate=$here/profile" -fprofile-update=atomic) ;;
    use)      flags+=("-fprofile-use=$here/profile" -fprofile-correction
                       -Werror=coverage-mismatch -Wno-error=missing-profile)
              [[ "${HYP_PGO_LTO:-1}" != 0 ]] && flags+=(-flto=auto) ;;
    *) echo "Invalid PGO compiler phase" >&2; exit 2 ;;
  esac
  # g++ does not auto-pull libgcov when a link has only .o/.a inputs, leaving
  # instrumented/profile-use objects with undefined __gcov_* refs.  Append
  # -lgcov at the END (after the objects) on link lines only.
  if (( is_link && ! has_c )); then extra+=(-lgcov); fi
fi
exec "$cxx" "${flags[@]}" "$@" "${extra[@]}"
EOF
  chmod +x "$PGO_DIR/cxx.sh"

  if [[ -n "$CPP" ]]; then
    $VLT --cc --exe --no-timing "${COMMON_VLT[@]}" "$CPP_SRC" \
      -Mdir "$OUT" >"$OUT/verilate.log" 2>&1 || { log "VERILATE FAIL"; tail -45 "$OUT/verilate.log"; exit 1; }
  else
    $VLT --cc --exe --main --timing "${COMMON_VLT[@]}" \
      -Mdir "$OUT" >"$OUT/verilate.log" 2>&1 || { log "VERILATE FAIL"; tail -45 "$OUT/verilate.log"; exit 1; }
  fi

  BIN="$OUT/V$TOP"
  [[ -f "$OUT/V$TOP.mk" ]] || { log "no makefile V$TOP.mk in $OUT"; exit 1; }

  pgo_make() {  # <phase>
    printf '%s' "$1" >"$PGO_DIR/phase"
    make -C "$OUT" -f "V$TOP.mk" -j "${HYP_BUILD_JOBS:-$(nproc)}" -B \
      CXX="$PGO_DIR/cxx.sh" LINK="$PGO_DIR/cxx.sh" CC="${HYP_CC:-gcc}" \
      OPT_FAST=-O3 OPT_SLOW=-O1 OPT_GLOBAL=-O2 \
      >"$OUT/make-$1.log" 2>&1 || { log "MAKE FAIL ($1)"; tail -45 "$OUT/make-$1.log"; return 1; }
  }
  run_sim() {  # <tag>
    "$BIN" ${HYP_SIM_ARGS:-} ${HYP_PLUSARGS:-} >"$OUT/run-$1.log" 2>&1; return $?
  }

  printf 'generate' >"$PGO_DIR/phase"
  pgo_make generate || exit 1
  run_sim generate; gen_rc=$?
  printf 'use' >"$PGO_DIR/phase"
  pgo_make use || exit 1
  sha256sum "$BIN" >"$OUT/model.sha256" || exit 1
  log "sim-pgo gcda profiles: $(find "$PGO_DIR/profile" -name '*.gcda' 2>/dev/null | wc -l)"
  run_sim final >"$OUT/run-final.log" 2>&1; rc=$?
  cat "$OUT/run-final.log"
  log "sim rc=$rc (generate-pass rc=$gen_rc)"
else
  # ---- single-shot optimized path: --binary / --build with opt flags baked in
  if [[ -n "$CPP" ]]; then
    log "mode=cpp  main=$CPP"
    $VLT --cc --exe --build --no-timing -j "${HYP_BUILD_JOBS:-$(nproc)}" \
      "${COMMON_VLT[@]}" "$CPP_SRC" \
      -Mdir "$OUT" >"$OUT/build.log" 2>&1 || { log "BUILD FAIL"; tail -45 "$OUT/build.log"; exit 1; }
    BIN="$OUT/V$TOP"
  else
    log "mode=sv"
    $VLT --binary --timing -j "${HYP_BUILD_JOBS:-$(nproc)}" \
      "${COMMON_VLT[@]}" \
      -Mdir "$OUT" -o "$TOP" >"$OUT/build.log" 2>&1 || { log "BUILD FAIL"; tail -45 "$OUT/build.log"; exit 1; }
    BIN="$OUT/$TOP"
  fi
  sha256sum "$BIN" >"$OUT/model.sha256" || exit 1
  # Wall-clock cap so a hung DUT cannot burn unbounded sim time (island_dma
  # once spun >1h on a completion that never arrived).  HYP_SIM_TIMEOUT=0
  # disables the cap.  rc=124 marks a timeout distinctly from a $fatal.
  sim_timeout="${HYP_SIM_TIMEOUT:-1800}"
  if [[ "$sim_timeout" -gt 0 ]]; then
    timeout "$sim_timeout" "$BIN" ${HYP_SIM_ARGS:-} ${HYP_PLUSARGS:-} >"$OUT/run.log" 2>&1; rc=$?
    [[ $rc -eq 124 ]] && echo "[run-hyp-island] SIM TIMEOUT after ${sim_timeout}s" >>"$OUT/run.log"
  else
    "$BIN" ${HYP_SIM_ARGS:-} ${HYP_PLUSARGS:-} >"$OUT/run.log" 2>&1; rc=$?
  fi
  cat "$OUT/run.log"
  log "sim rc=$rc"
fi
exit $rc

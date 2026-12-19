#!/usr/bin/env bash
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# Venus transport session test (g6lc_apu_vgtop: vgctl + vnpump +
# vnfront + objtab + cmdrec + cmdexec) — Verilator sim replaying the
# generated guest-script tape; VGTOP_SYNTH=1 adds the yosys
# Enable=0/1 screens.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
export CVA6_REPO_DIR="$ROOT"
source "$ROOT/verif/tb/apu/local-verilator.sh"
OUT="${APU_VGTOP_OUT:-$APU_BUILD_CACHE/vgtop}"
apu_select_verilator
YOSYS="${YOSYS:-yosys}"
if ! command -v "$YOSYS" >/dev/null 2>&1; then
  if [ -x /opt/testharness/toolchains/yosys-g6lc/bin/yosys ]; then
    YOSYS=/opt/testharness/toolchains/yosys-g6lc/bin/yosys
  elif [ -x /opt/testharness/toolchains/formal/bin/yosys ]; then
    YOSYS=/opt/testharness/toolchains/formal/bin/yosys
  fi
fi
if ! command -v "$YOSYS" >/dev/null 2>&1 && [ -x /usr/local/bin/yosys ]; then
  YOSYS=/usr/local/bin/yosys
fi
mkdir -p "$OUT"
apu_record_verilator
# GENUNNAMED does not exist before Verilator 5.016; gate the waiver.
# apu_exec.vlt waives the vendored FPnew lint noise (ShaderCore is in
# the flist since §7b/5a-ii).
VLTS=("$ROOT/verif/tb/apu/apu_axi.vlt"
      "$ROOT/verif/tb/apu/apu_exec.vlt")
vver="$("$VERILATOR" --version | grep -o '[0-9][0-9.]*' | head -1)"
if awk -v v="$vver" 'BEGIN{split(v,a,"."); exit !(a[1]>5||(a[1]==5&&a[2]>=16))}'; then
  VLTS+=("$ROOT/verif/tb/apu/apu_vn.vlt")
fi
if ! "$VERILATOR" --binary --timing --assert -Wall -j "$APU_BUILD_JOBS" \
  "${APU_VERILATOR_FLAGS[@]}" \
  -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
  -Wno-BLKSEQ \
  -Wno-SYNCASYNCNET -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY \
  "${VLTS[@]}" \
  -f "$ROOT/corev_apu/apu/Flist.apu_vgtop" \
  "$ROOT/verif/tb/apu/tb_apu_mp_mem.sv" \
  "$ROOT/verif/tb/apu/tb_g6lc_apu_vgtop.sv" \
  --top-module tb_g6lc_apu_vgtop \
  -Mdir "$OUT/sim" -o tb_g6lc_apu_vgtop \
  > "$OUT/build.log" 2>&1; then
  echo "VERILATOR BUILD FAILED"
  tail -n 80 "$OUT/build.log"
  exit 1
fi
echo "VERILATOR BUILD OK"

# §6c-i mp gate: step 1 is the zero-jitter reference (lat 1, ready
# 100% — the old 1-cycle-port shape); step 2 randomizes request-grant
# and response latency (+mp_lat_min=1 +mp_lat_max=20
# +mp_ready_pct=60) and must produce identical result words.  Both
# steps run the transport session plus the 35-session compute arm.
# VGTOP_STEP=1|2 runs a single step; VGTOP_NOCOMPUTE=1 skips the arm.
SESSIONS="ue_cpos_arrlen_1 ue_cpos_bufcopy_1 ue_cpos_bufscale_1 \
ue_cpos_builtin_gid_1 ue_cpos_builtin_lid_1 \
ue_cpos_builtin_lindex_1 ue_cpos_compare_1 \
ue_cpos_composite_1 ue_cpos_intmix_1 ue_cpos_localsize32_1 \
ue_cpos_localsize64_1 ue_cpos_localsize128_1 ue_cpos_localsize256_1 ue_cpos_localsize256y_1 ue_cpos_localsize16x16_1 ue_cpos_localsize100_1 ue_cpos_math450_1 ue_cpos_math450_2 \
ue_cpos_math450_3 ue_cpos_oob_1 ue_cpos_pushscale_1 \
ue_cpos_vec4arith_1 \
ue_cpos_loopfor_1 ue_cpos_barrier_reduce_1 ue_cpos_barrier_reduce128_1 ue_cpos_barrier_reduce256_1 \
ue_cpos_loopfor_opt_1 ue_cpos_barrier_reduce_opt_1 \
ue_cpos_descarr_1 ue_cpos_multiset_1 ue_cpos_arroob_1 \
ue_cneg_badmod_1 ue_cneg_modgone_1 ue_cneg_lostbuf_1 \
ue_cneg_spec_1 ue_cneg_baddesc_1 ue_cneg_nopipe_1 \
ue_cneg_pgfull_1 ue_cneg_badmem_1 ue_cneg_bindoob_1 \
ue_cneg_descoob_1 ue_cneg_updoob_1 ue_cneg_layoutmix_1 \
ue_cneg_deadpool_1 ue_cneg_poolfull_1 \
ue_cpos_xfer_copy_1 ue_cpos_xfer_copy2_1 ue_cpos_xfer_copymix_1 \
ue_cpos_xfer_update_1 \
ue_cneg_xfer_oob_1 ue_cneg_xfer_oob2_1 ue_cneg_xfer_overlap_1 \
ue_cpos_poolreset_1 ue_cpos_dslcompat_1 \
ue_cpos_emptylayout_1 \
ue_cpos_memsplit_1 ue_cneg_unbacked_1 \
ue_cpos_texfetch_1 ue_cpos_texfetch_mip_1 ue_cpos_texarr_1 \
ue_cpos_texlod_lin_1 ue_cpos_texlod_mip_1 ue_cpos_texquery_1 \
ue_cpos_imm_texlod_1 ue_cpos_imm_copy_1 ue_cpos_imm_array_1 \
ue_cpos_texsrgb_1 ue_cpos_imgloadstore_1 ue_cpos_imgatom_1 \
ue_cpos_imgarr_1 ue_cpos_imgarr_smp_1 ue_cpos_imgarr_st_1 \
ue_cneg_texfetch_bad_1 ue_cneg_texlod_lin_bad_1 \
ue_cneg_imgloadstore_bad_1 ue_cneg_texquery_bad_1 \
ue_cneg_badfmt_1 ue_cneg_viewoob_1 ue_cneg_kindmix_1 \
ue_cneg_xfer_img_oob_1 ue_cneg_unnorm_1 \
ue_cpos_blit_id_1 ue_cneg_blit_scaled_1 ue_cpos_xfer_big_1 \
ue_cpos_i2i_copy_1 ue_cpos_i2i_copy2_1 \
ue_cpos_i2i_blit_1 ue_cpos_i2i_blit2_1 \
ue_cpos_dcopy_bufcopy_1 ue_cpos_dcopy_descarr_1 ue_cpos_dcopy_imgarr_1 \
ue_cpos_dcopy_imgarr_smp_1 ue_cpos_dcopy_imgloadstore_1 \
ue_cpos_dcopy_multiset_1 ue_cpos_dcopy_texarr_1 ue_cpos_dcopy_texfetch_1 \
ue_gpos_fsubo_1 ue_gpos_fsubocopy_1 ue_gpos_fsubopush_1 ue_gpos_inst_1 ue_gpos_vtex_1 ue_gpos_ftex_1 ue_gpos_ftexpush_1 ue_gpos_ftexb_1 ue_gpos_ftexa_1 ue_gpos_ftexg_1 ue_gpos_ftexn_1 ue_gpos_ftexl_1 ue_gpos_ftexr_1 ue_gpos_ftexmir_1 ue_gpos_ftexc_1 ue_gpos_ftexc2_1 ue_gpos_ftexcb_1 ue_gpos_ftexct_1 ue_gpos_ftexs_1 ue_gpos_ftexls_1 ue_gpos_ftex_gath_1 ue_gpos_ftexh_1 ue_gpos_ftex_lod_1 ue_gpos_ftexi_1 ue_gpos_ftexq_1 ue_gpos_ftexpj_1 ue_gpos_ftexpi_1 ue_gpos_ftex_ary_1 ue_gpos_ftex_dref_1 ue_gpos_ftex_dri_1 ue_gpos_ftex_dpi_1 ue_gpos_ftex_dg_1 ue_gpos_ftex_dpe_1 ue_gpos_ftexfetch_1 ue_gpos_ftex_u32_1 ue_gpos_ftex_rgba32_1 ue_gpos_ftex_bias_1 ue_gpos_mrt_1 ue_gpos_mrtb_1 ue_gpos_mrt3_1 ue_gpos_mrt4_1 ue_gpos_mrt8_1 ue_gpos_mrt4depth_1 ue_gpos_mrtlop_1 ue_gpos_mrt3lop_1 ue_gpos_mrt4lop_1 ue_gpos_mrt8lop_1 ue_gpos_stencil_1 ue_gpos_stencil_df_1 ue_gpos_stencil_f_1 ue_gpos_stencil_inv_1 ue_gpos_stencil_clr_1 ue_gpos_stencil_msk_1 ue_gpos_secnd_1 ue_gpos_secndftexpush_1 ue_gpos_msub_1 ue_gpos_kill_1 ue_gpos_killfn_1 ue_gpos_fncall_1 ue_gpos_line_1 ue_gpos_lstrip_1 ue_gpos_polyln_1 ue_gpos_polypnt_1 ue_gpos_wline_1 ue_gpos_sline_1 ue_gpos_depth_1 ue_gpos_dtest_1 ue_gpos_d16lt_1 ue_gpos_dtoff_1 ue_gpos_dgreat_1 ue_gpos_dgtoff_1 ue_gpos_deq_1 ue_gpos_deqoff_1 ue_gpos_dne_1 ue_gpos_dneoff_1 ue_gpos_dleq_1 ue_gpos_dleqoff_1 ue_gpos_dgeq_1 ue_gpos_dgeqoff_1 ue_gpos_dalw_1 ue_gpos_dalwoff_1 ue_gpos_dnever_1 ue_gpos_dneveroff_1 ue_gpos_scis_1 ue_gpos_scio_1 ue_gpos_rdiscard_1 ue_gpos_dbnd_1 ue_gpos_dbndoff_1 ue_gpos_dbias_1 ue_gpos_dw0_1 ue_gpos_grad_1 ue_gpos_fcolor_1 ue_gpos_deriv_1 ue_gpos_deriv2_1 ue_gpos_demdrv_1 ue_gpos_persp_1 ue_gpos_lopx_1 ue_gpos_lopor_1 ue_gpos_lopset_1 ue_gpos_lopand_1 ue_gpos_lopinvert_1 ue_gpos_srgblopinvert_1 ue_gpos_lopnor_1 ue_gpos_lopnand_1 ue_gpos_lopandrev_1 ue_gpos_lopcopy_1 ue_gpos_lopandinv_1 ue_gpos_lopnoop_1 ue_gpos_lopequiv_1 ue_gpos_loporrev_1 ue_gpos_lopinv2_1 ue_gpos_loporinv_1 ue_gpos_lopclear_1 ue_gpos_dclamp_1 ue_gpos_dclampoff_1 ue_gpos_bopadd_1 ue_gpos_srgbbopadd_1 ue_gpos_bgrasrgbbopadd_1 ue_gpos_bopsub_1 ue_gpos_boprsub_1 ue_gpos_bopmin_1 ue_gpos_bopmax_1 ue_gpos_bfacdst_1 ue_gpos_bfacsrc_1 ue_gpos_bfacdc_1 ue_gpos_bfacsc_1 ue_gpos_bfomsc_1 ue_gpos_bfacal_1 ue_gpos_bfomdc_1 ue_gpos_bfomsa_1 ue_gpos_bfomda_1 ue_gpos_bfzero_1 ue_gpos_bfacsat_1 ue_gpos_bfaccc_1 ue_gpos_bfac1mcc_1 ue_gpos_cwm_1 ue_gpos_bgracwmr_1 ue_gpos_bgracwmb_1 ue_gpos_bloff_1 ue_gpos_a2obloff_1 ue_gpos_r32fbloff_1 ue_gpos_r32ubloff_1 ue_gpos_r8unbloff_1 ue_gpos_rg8unbloff_1 ue_gpos_rgba16fbloff_1 ue_gpos_rgba8ubloff_1 ue_gpos_vattr8ubloff_1 ue_gpos_vattr16ubloff_1 ue_gpos_vattr8snbloff_1 ue_gpos_vattr16snbloff_1 ue_gpos_vattr16fbloff_1 ue_gpos_vattrrgb8ubloff_1 ue_gpos_vattrrg8ubloff_1 ue_gpos_vattr8u1bloff_1 ue_gpos_vattr8uintbloff_1 ue_gpos_vattr8sintbloff_1 ue_gpos_vattr16uintbloff_1 ue_gpos_vattr16sintbloff_1 ue_gpos_vattr32uintbloff_1 ue_gpos_vattr32sintbloff_1 ue_gpos_gpushbloff_1 \
ue_cpos_clear_rgba8_1 ue_cpos_clear_rgba8_c2_1 \
ue_cpos_clear_r32f_1 ue_cpos_clear_r32u_1 \
ue_cpos_clear_srgb_1 ue_cpos_clear_rgba16f_1 \
ue_cpos_clear_r8un_1 ue_cpos_clear_rg8un_1 ue_cpos_clear_bgra_1 \
ue_cpos_clear_rgba8u_1 ue_cpos_clear_bgrasrgb_1 \
ue_cpos_clear_rgba8_lyr512_1 \
ue_cpos_clear_d32_1 ue_cpos_clear_d16_1 ue_cneg_clear_ds_asp_1 \
ue_cneg_clear_oob_1 ue_cpos_ctxkill_reuse_1 \
ue_cpos_rb_mapafter_1 ue_cpos_ubo_bindfirst_1 \
ue_cpos_evict_1 ue_cpos_reloc_hold_1 \
ue_cneg_stale_mem_1 ue_donecol_1 ue_cpos_maxconc_1
ue_cpos_modres_1 ue_cpos_rerec_1 \
ue_cpos_dispind_1 ue_cpos_dispbase_1 ue_cpos_exec2nd_1 \
ue_cpos_events_1"
# G3b-i: the *full* negatives run on a small-geometry build of the
# same RTL (ObjEntries=256, 256 KiB PayMem) so the FULL paths stay
# covered while the default geometry is the big one.
SMALL_SESSIONS="ue_cneg_bind_full_1 ue_cneg_evict_full_1"
SMALL_OBJ=256
SMALL_PAY=262144

run_step() {
  local step="$1"; shift
  local mpa=("$@")
  echo "=== GATE STEP $step (${mpa[*]:-lat=1 ready=100%}) ==="
  set +e
  # transport run stays on the cold objmem boot (+objmem_cold); the
  # per-session compute arm below runs warm (magic pre-seeded)
  (cd "$ROOT/verif/tb/apu" && \
   stdbuf -o0 -e0 "$OUT/sim/tb_g6lc_apu_vgtop" +objmem_cold "${mpa[@]}") \
    > "$OUT/sim-step$step.log" 2>&1
  rc=$?
  set -e
  echo "SIM step$step rc=$rc"
  cat "$OUT/sim-step$step.log"
  if ! grep -q '^PASS tb_g6lc_apu_vgtop ' "$OUT/sim-step$step.log"; then
    echo "SIM FAILED (step $step)"
    exit 1
  fi
  if [ "$rc" -ne 0 ]; then
    echo "SIM rc=$rc despite PASS (step $step)"
    exit 1
  fi
  if [ "${VGTOP_NOCOMPUTE:-0}" = 1 ]; then return 0; fi
  : > "$OUT/compute-step$step.log"
  local cfail=0
  for v in $SESSIONS; do
    # positive sessions: any non-OK xfer completion is a failure (the
    # golden only predicts lost submissions, see tb +xf_ok)
    local xok=()
    case "$v" in ue_cpos_*) xok=(+xf_ok) ;; esac
    set +e
    (cd "$ROOT/verif/tb/apu" && \
     stdbuf -o0 -e0 "$OUT/sim/tb_g6lc_apu_vgtop" +vec="$v" \
       "${mpa[@]}" "${xok[@]}") \
      > "$OUT/compute-s$step-$v.log" 2>&1
    vrc=$?
    set -e
    grep -E '^(PASS-COMPUTE|PASS|FAIL)' "$OUT/compute-s$step-$v.log" \
      | sed "s/^/[s$step $v] /" | tee -a "$OUT/compute-step$step.log"
    if ! grep -q '^PASS tb_g6lc_apu_vgtop ' "$OUT/compute-s$step-$v.log" \
       || [ "$vrc" -ne 0 ]; then
      cfail=1
    fi
  done
  if [ "$cfail" -ne 0 ]; then
    echo "COMPUTE ARM FAILED (step $step)"
    exit 1
  fi
  echo "COMPUTE ARM OK step$step ($(wc -w <<<"$SESSIONS") sessions)"
}

# gate step 1: defaults (lat 1/1, ready 100%)
if [ "${VGTOP_STEP:-0}" != "2" ]; then
  run_step 1
fi
# gate step 2: randomized grant/latency, identical results
if [ "${VGTOP_STEP:-0}" != "1" ]; then
  run_step 2 +mp_lat_min=1 +mp_lat_max=20 +mp_ready_pct=60
fi

# ---- G3b-i small-geometry arm -------------------------------------------
# Same RTL at ObjEntries=256 / 256 KiB PayMem so the *full* negatives
# exercise the FULL paths on a small table while the default stays big.
if [ "${VGTOP_SMALL:-1}" = 1 ]; then
  if ! "$VERILATOR" --binary --timing --assert -Wall -j "$(nproc)" \
    -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
    -Wno-BLKSEQ \
    -Wno-SYNCASYNCNET -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY \
    "${VLTS[@]}" \
    -f "$ROOT/corev_apu/apu/Flist.apu_vgtop" \
    "$ROOT/verif/tb/apu/tb_apu_mp_mem.sv" \
    "$ROOT/verif/tb/apu/tb_g6lc_apu_vgtop.sv" \
    --top-module tb_g6lc_apu_vgtop \
    -GObjEntries="$SMALL_OBJ" -GPayMemBytes="$SMALL_PAY" \
    -Mdir "$OUT/sim-small" -o tb_g6lc_apu_vgtop \
    > "$OUT/build-small.log" 2>&1; then
    echo "VERILATOR BUILD FAILED (small)"
    tail -n 80 "$OUT/build-small.log"
    exit 1
  fi
  echo "VERILATOR BUILD OK (small ObjEntries=$SMALL_OBJ PayMemBytes=$SMALL_PAY)"
  sfail=0
  for v in $SMALL_SESSIONS; do
    set +e
    (cd "$ROOT/verif/tb/apu" && \
     stdbuf -o0 -e0 "$OUT/sim-small/tb_g6lc_apu_vgtop" +vec="$v") \
      > "$OUT/small-$v.log" 2>&1
    vrc=$?
    set -e
    grep -E '^(PASS-COMPUTE|PASS|FAIL)' "$OUT/small-$v.log" \
      | sed "s/^/[small $v] /"
    if ! grep -q '^PASS tb_g6lc_apu_vgtop ' "$OUT/small-$v.log" \
       || [ "$vrc" -ne 0 ]; then
      sfail=1
    fi
  done
  if [ "$sfail" -ne 0 ]; then
    echo "SMALL-GEOMETRY ARMS FAILED"
    exit 1
  fi
  echo "SMALL-GEOMETRY ARMS OK"
fi

if [ "${VGTOP_SYNTH:-0}" != 1 ]; then
  exit 0
fi
for en in 0; do
  cat > "$OUT/vgtop-synth$en.ys" <<EOF
read_slang --unroll-limit 32768 -f $ROOT/corev_apu/apu/Flist.apu_vgtop --top g6lc_apu_vgtop_fixture -GEnable=$en
hierarchy -top g6lc_apu_vgtop_fixture
flatten
proc
opt
memory_collect
check -assert
stat
synth -top g6lc_apu_vgtop_fixture -noabc
check -assert
stat
select -assert-none t:\$dlatch t:\$_DLATCH_*
EOF
  if ! "$YOSYS" -Q -T "$OUT/vgtop-synth$en.ys" > "$OUT/synth-$en.log" 2>&1; then
    echo "SYNTH FAILED Enable=$en"
    tail -n 40 "$OUT/synth-$en.log"
    exit 1
  fi
  echo "SYNTH OK Enable=$en"
done
# §7b/5a-ii: vgtop at Enable=1 default geometry now includes the
# full-geometry ShaderCore (32 FPnew lanes + tables); the screen is
# skipped — the small screen below covers the logic.  Enable it via
# VGTOP_SYNTH_FULL=1 when needed.
if [ "${VGTOP_SYNTH_FULL:-0}" = 1 ]; then
  cat > "$OUT/vgtop-synth1.ys" <<EOF
read_slang --unroll-limit 32768 -f $ROOT/corev_apu/apu/Flist.apu_vgtop --top g6lc_apu_vgtop_fixture -GEnable=1
hierarchy -top g6lc_apu_vgtop_fixture
flatten
proc
opt
memory_collect
check -assert
stat
synth -top g6lc_apu_vgtop_fixture -noabc
check -assert
stat
select -assert-none t:\$dlatch t:\$_DLATCH_*
EOF
  if ! "$YOSYS" -Q -T "$OUT/vgtop-synth1.ys" > "$OUT/synth-1.log" 2>&1; then
    echo "SYNTH FAILED Enable=1"
    tail -n 40 "$OUT/synth-1.log"
    exit 1
  fi
  echo "SYNTH OK Enable=1"
else
  echo "SYNTH SKIPPED Enable=1 default geometry (ShaderCore; VGTOP_SYNTH_FULL=1 to run)"
fi
# §7b small screen: exposes logic apart from the ObjPay/CS/shader SRAMs
cat > "$OUT/vgtop-synth-small.ys" <<EOF
read_slang --unroll-limit 8192 -f $ROOT/corev_apu/apu/Flist.apu_vgtop --top g6lc_apu_vgtop_fixture -GEnable=1 -GRings=1 -GFences=4 -GPayWords=512 -GShaderRegs=16 -GMaxWaves=1 -GSlabBytes=1024 -GScratchBytes=64 -GShaderSlots=2 -GShaderIds=64 -GShaderWords=64 -GShaderMembers=16 -GShaderInit=8 -GObjEntries=256 -GPayMemBytes=16384
hierarchy -top g6lc_apu_vgtop_fixture
flatten
proc
opt
memory_collect
check -assert
stat
synth -top g6lc_apu_vgtop_fixture -noabc
check -assert
stat
select -assert-none t:\$dlatch t:\$_DLATCH_*
EOF
if ! "$YOSYS" -Q -T "$OUT/vgtop-synth-small.ys" > "$OUT/synth-small.log" 2>&1; then
  echo "SYNTH FAILED Enable=1 Rings=1 Fences=4 PayWords=512"
  tail -n 40 "$OUT/synth-small.log"
  exit 1
fi
echo "SYNTH OK Enable=1 Rings=1 Fences=4 PayWords=512"
python3 - "$OUT" <<'PY'
import re, sys, pathlib
out = pathlib.Path(sys.argv[1])
ens = [0] + ([1] if (out / "synth-1.log").exists() else [])
for en in ens:
    text = pathlib.Path(f"{out}/synth-{en}.log").read_text(errors="replace")
    stats = re.split(r"\d+\. Printing statistics\.", text)
    gate = stats[-1]
    cells = re.search(r"Number of cells:\s+(\d+)", gate) or \
            re.search(r"^\s+(\d+) cells\b", gate, re.M)
    ffs = sum(int(n) for n, _ in
              re.findall(r"^\s+(\d+)\s+(\$_DFF\w*)", gate, re.M))
    print(f"Enable={en}: cells={cells.group(1) if cells else '?'} "
          f"ffs={ffs}")
text = pathlib.Path(f"{out}/synth-small.log").read_text(errors="replace")
gate = re.split(r"\d+\. Printing statistics\.", text)[-1]
cells = re.search(r"Number of cells:\s+(\d+)", gate) or \
        re.search(r"^\s+(\d+) cells\b", gate, re.M)
ffs = sum(int(n) for n, _ in
          re.findall(r"^\s+(\d+)\s+(\$_DFF\w*)", gate, re.M))
print(f"Enable=1 small: cells={cells.group(1) if cells else '?'} "
      f"ffs={ffs}")
PY

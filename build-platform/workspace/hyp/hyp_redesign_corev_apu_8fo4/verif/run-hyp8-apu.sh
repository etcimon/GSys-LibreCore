#!/usr/bin/env bash
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
set -euo pipefail
export HYP_APU_DIR="$(cd "$(dirname "$0")/.." && pwd -P)"
export HYP_CORE_DIR="$(cd "$HYP_APU_DIR/../hyp_redesign_core_8fo4" && pwd -P)"
export CVA6_REPO_DIR="$HYP_APU_DIR" PYTHONDONTWRITEBYTECODE=1
cd "$HYP_APU_DIR"
export APU_BUILD_CACHE="${APU_BUILD_CACHE:-$HYP_APU_DIR/verif/.build}"
mkdir -p "$APU_BUILD_CACHE"
export TMPDIR="$APU_BUILD_CACHE"
export DP_OUT="${DP_OUT:-$TMPDIR/dp}"
export APU_APMEM_OUT="${APU_APMEM_OUT:-$TMPDIR/apmem}"
export APU_APMEM_CLUSTER_OUT="${APU_APMEM_CLUSTER_OUT:-$TMPDIR/apmem-cluster}"
export APU_CMDEXEC_OUT="${APU_CMDEXEC_OUT:-$TMPDIR/cmdexec}"
export APU_XFER_OUT="${APU_XFER_OUT:-$TMPDIR/xfer}"
tools=corev_apu/apu/tools
export VERILATOR="${VERILATOR:-verilator}"
case "${1:-check}" in
  check)
    python3 "$tools/stage_hyp8_apu.py" --check
    python3 "$tools/shader/gen_sh_opcodes.py" --check
    python3 -m unittest discover -s "$tools" -p 'test_vn_graphics_raster.py'
    python3 -m unittest discover -s "$tools" -p 'test_vn_vulkan14_pass.py'
    ;;
  ci)
    bash verif/run-hyp8-apu.sh check
    case "${G6LC_COVERAGE:-quick}" in
      quick) exit 0 ;;
      standard|full) ;;
      *) echo 'expected quick, standard or full' >&2; exit 2 ;;
    esac
    for test in cfg ports rcache axi-ownership storamic tdma tdma-tree dp vn-geometry; do bash verif/run-hyp8-apu.sh "$test"; done
    bash verif/run-hyp8-apu.sh rast-lint 4 2
    if [[ $G6LC_COVERAGE == full ]]; then
      for test in apmem cmdexec xfer rop-wc tex tex-shared shwave rast; do
        bash verif/run-hyp8-apu.sh "$test"
      done
      bash verif/run-hyp8-apu.sh vertex-window
      APU_RAST_OUT="$APU_BUILD_CACHE/rast-vertex" APU_RAST_GFLAGS=-GVtxCacheEntries=64 \
        bash verif/tb/apu/run-apu-rast.sh
      bash verif/run-hyp8-apu.sh sh-residency 4 8
      bash verif/run-hyp8-apu.sh sh-residency 4 64
      bash verif/run-hyp8-apu.sh sh-residency 8 64
      bash verif/run-hyp8-apu.sh fps 8 4
      bash verif/run-hyp8-apu.sh fps 8 8
    fi
    ;;
  model) shift; exec python3 "$tools/apu_fps_model.py" "$@" ;;
  dp) exec bash verif/tb/dp/run-dp-tx.sh ;;
  rcache)
    out="$TMPDIR/hyp8-tile-rcache"
    mkdir -p "$out"
    "$VERILATOR" --binary --timing --assert -j "${APU_BUILD_JOBS:-4}" --Mdir "$out" \
      corev_apu/apu/g6lc_apu_tile_rcache.sv verif/tb/apu/tb_g6lc_apu_tile_rcache.sv \
      --top-module tb_g6lc_apu_tile_rcache
    exec "$out/Vtb_g6lc_apu_tile_rcache"
    ;;
  ports)
    out="${TMPDIR:-/tmp}/hyp8-rast-ports"
    mkdir -p "$out"
    "$VERILATOR" --binary --timing --assert -j "${APU_BUILD_JOBS:-4}" --Mdir "$out" \
      corev_apu/apu/include/g6lc_apu_mp_pkg.sv corev_apu/apu/g6lc_apu_rast_ports.sv \
      verif/tb/apu/tb_g6lc_apu_rast_ports.sv --top-module tb_g6lc_apu_rast_ports
    exec "$out/Vtb_g6lc_apu_rast_ports"
    ;;
  axi-ownership|storamic|tdma|tdma-tree)
    top="tb_g6lc_apu_${1//-/_}"
    out="$APU_BUILD_CACHE/$1"
    mkdir -p "$out"
    extra=()
    if [[ $1 == storamic ]]; then
      s="$HYP_APU_DIR/../hyp_redesign_storamic_8fo4/rtl"
      extra=(corev_apu/apu/include/g6lc_apu_sku_pkg.sv storamic/g6lc_storamic_axi_gate.sv corev_apu/apu/g6lc_apu_storamic_mem.sv
        "$s/include/g6lc_storamic_cfg_pkg.sv" "$s/include/g6lc_storamic_pkg.sv" "$s/fabric/g6lc_storamic_region_pkg.sv"
        "$s/frontend/g6lc_storamic_axi_decode.sv" "$s/frontend/g6lc_storamic_axi_memory.sv")
    fi
    sources=(-f corev_apu/apu/Flist.apu_apmem corev_apu/apu/g6lc_apu_tdma.sv)
    if [[ $1 == tdma* ]]; then sources=(-f corev_apu/apu/Flist.apu_tdma); fi
    "$VERILATOR" --binary --timing --assert -j "${APU_BUILD_JOBS:-4}" --Mdir "$out/sim" \
      -Wno-TIMESCALEMOD -Wno-WIDTHEXPAND verif/tb/apu/apu_axi.vlt "${sources[@]}" "${extra[@]}" "verif/tb/apu/$top.sv" --top-module "$top"
    "$out/sim/V$top" | tee "$out/sim.log"
    grep -qx "PASS $top" "$out/sim.log"
    ;;
  lint)
    inc="$HYP_CORE_DIR/core/include"
    cfg=g6lc64_hyp8_config_pkg.sv
    defines=()
    case "${2:-scalar}" in
      scalar) ;;
      smt2) defines+=(-DG6LC_HYP8_SMT2) ;;
      mc) cfg=g6lc64_hyp8_mc_config_pkg.sv ;;
      *) echo 'expected scalar, smt2 or mc' >&2; exit 2 ;;
    esac
    case "${3:-default}" in
      default) ;;
      1|2|4) defines+=("-GPorts=$3") ;;
      *) echo 'expected external DMA ports 1, 2 or 4' >&2; exit 2 ;;
    esac
    exec "$VERILATOR" --lint-only --no-timing -Wno-fatal -Werror-PINMISSING -Werror-IMPLICIT \
      "${defines[@]}" verif/tb/apu/apu_exec.vlt -f Flist.hyp8_venus_dp "$inc/g6lc_hyp_pkg.sv" "$inc/$cfg" \
      "$inc/build_config_pkg.sv" verif/tb/apu/hyp8_venus_dp_lint.sv --top-module hyp8_venus_dp_lint
    ;;
  cfg)
    out="${TMPDIR:-/tmp}/hyp8-apu-cfg"
    mkdir -p "$out"
    "$VERILATOR" --binary --timing --assert -Wno-fatal --Mdir "$out" \
      "$HYP_CORE_DIR/core/include/config_pkg.sv" corev_apu/include/g6lc_apu_cfg_pkg.sv \
      verif/tb/apu/tb_apu_cfg_throughput.sv --top-module tb_apu_cfg_throughput
    "$out/Vtb_apu_cfg_throughput" | tee "$out/sim.log"
    grep -q '^PASS tb_apu_cfg_throughput ' "$out/sim.log"
    ;;
  scale) export APU_RAST_SCALE=1 APU_RAST_STREAM=2; exec bash verif/tb/apu/run-apu-rast.sh ;;
  fps|rast-lint)
    # One build per topology. Vary shared MP bandwidth independently of pipe count.
    pipes=${2:-8}
    ports=${3:-$pipes}
    case "$pipes:$ports" in 1:1|2:[12]|4:[124]|8:[1248]) ;; *) echo 'invalid pipes:ports' >&2; exit 2 ;; esac
    export APU_RAST_OUT="${APU_RAST_OUT:-${TMPDIR:-/tmp}/hyp8-rast-${pipes}p${ports}m}"
    export APU_RAST_PIPES=$pipes APU_RAST_PORTS=$ports APU_RAST_STREAM=2 APU_RAST_SCALE=0 APU_RAST_PLUSARGS=""
    if [[ $1 == rast-lint ]]; then
      export APU_RAST_LINT=1
      exec bash verif/tb/apu/run-apu-rast.sh
    fi
    export APU_RAST_LINT=0
    bash verif/tb/apu/run-apu-rast.sh
    grep -q '^PASS tb_g6lc_apu_rast cases=97 ' "$APU_RAST_OUT/sim.log"
    grep -q '^QSTAT ia_vtx=1350 ia_prim=576 occ=41627 fs_inv=49582' "$APU_RAST_OUT/sim.log"
    for workload in opaque blend depth fault; do
      args=(+scale_width=64)
      case $workload in
        blend|depth) args+=("+scale_$workload=1") ;;
        fault)
          if (( pipes < 2 )); then continue; fi
          args+=(+scale_batches=1 +scale_fault=1) ;;
      esac
      log="$APU_RAST_OUT/$workload.log"
      "$APU_RAST_OUT/sim/tb_g6lc_apu_rast" "${args[@]}" | tee "$log"
      grep -q '^PASS tb_g6lc_apu_rast ' "$log"
      if [[ $workload == fault ]]; then grep -q 'BATCHES_FAULT_RECOVERY PASS' "$log"; fi
      log="$APU_RAST_OUT/$workload-skip-coord.log"
      "$APU_RAST_OUT/sim/tb_g6lc_apu_rast" "${args[@]}" +scale_skip_coord | tee "$log"
      grep -q '^PASS tb_g6lc_apu_rast ' "$log"
      if [[ $workload == fault ]]; then grep -q 'BATCHES_FAULT_RECOVERY PASS' "$log"; fi
    done
    for mode in keep skip; do
      args=(+scale_width=64 +scale_constant)
      if [[ $mode == skip ]]; then args+=(+scale_skip_coord); fi
      log="$APU_RAST_OUT/constant-$mode.log"
      "$APU_RAST_OUT/sim/tb_g6lc_apu_rast" "${args[@]}" | tee "$log"
      grep -q '^PASS tb_g6lc_apu_rast ' "$log"
    done
    ;;
  sh-residency)
    lanes=${2:-4}; waves=${3:-8}
    case "$lanes:$waves" in [48]:8|[48]:16|[48]:32|[48]:64) ;; *) echo 'expected lanes 4|8 and waves 8|16|32|64' >&2; exit 2 ;; esac
    only=vs_passthru,fs_color,fs_ordered,fs_interlock,atomic_frag,barrier_prefix,builtin_lid,sg_i8_add,sg_i8_rot_n,isnan_isinf,localsize32
    if ((lanes*waves >= 64)); then only+=,fs_helper_quad,barrier_reduce,localsize64; fi
    if ((lanes*waves >= 128)); then only+=,localsize100,localsize128,barrier_reduce128; fi
    if ((lanes*waves >= 256)); then only+=,localsize256y,localsize16x16,barrier_reduce256; fi
    export APU_SHWAVE_GFLAGS="-GShaderLanes=$lanes -GMaxWaves=$waves"
    export APU_SHWAVE_PLUSARGS="+residency +n_seeds=1 +only=$only"
    export APU_SHWAVE_OUT="$APU_BUILD_CACHE/sh-residency-${lanes}x${waves}"
    export APU_BUILD_JOBS="${APU_BUILD_JOBS:-4}"
    exec bash verif/tb/apu/run-apu-shwave.sh ;;
  vn-geometry)
    for lanes in 4 8; do
      out="$APU_BUILD_CACHE/vn-geometry-$lanes"
      mkdir -p "$out"
      "$VERILATOR" --binary --timing --assert -j "${APU_BUILD_JOBS:-4}" --Mdir "$out" \
        -Wno-TIMESCALEMOD -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-WIDTHCONCAT -GLanes="$lanes" \
        -f corev_apu/apu/Flist.apu_vnrep verif/tb/apu/tb_g6lc_apu_vn_geometry.sv --top-module tb_g6lc_apu_vn_geometry
      "$out/Vtb_g6lc_apu_vn_geometry" | tee "$out/sim.log"
      grep -qx "PASS tb_g6lc_apu_vn_geometry lanes=$lanes" "$out/sim.log"
    done ;;
  vertex-window)
    case ${2:-all} in all) entries=(0 16 32 64) ;; 0|16|32|64) entries=("$2") ;; *) exit 2 ;; esac
    for n in "${entries[@]}"; do
      APU_APMEM_CLUSTER_OUT="$APU_BUILD_CACHE/vertex-$n" APU_APMEM_CLUSTER_VLFLAGS="-j ${APU_BUILD_JOBS:-4} -GVTC=$n" \
        bash verif/tb/apu/run-apu-apmem-cluster.sh
    done ;;
  rast|shwave|apmem|apmem-cluster|tex|tex-shared|rop-wc|xfer|cmdexec)
    export APU_RAST_OUT="${APU_RAST_OUT:-$TMPDIR/legacy-rast}"
    exec bash "verif/tb/apu/run-apu-$1.sh" ;;
  *) echo "usage: $0 check|ci|model [args]|lint [scalar|smt2|mc [1|2|4]]|cfg|dp|ports|rcache|fps|rast-lint [pipes [ports]]|scale|rast|shwave|apmem|apmem-cluster|tex|tex-shared|rop-wc|xfer|cmdexec|axi-ownership|storamic|tdma|tdma-tree|sh-residency [lanes [waves]]|vn-geometry|vertex-window [0|16|32|64]" >&2; exit 2 ;;
esac

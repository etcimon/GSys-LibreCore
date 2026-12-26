#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Materialize and adapt the GSys LibreCore Venus 1.4 APU + DisplayPort 1.4 SST
subsystem into `build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4`.

Produces:
  1. Byte-synchronized, UTF-8-clean copies of all live Venus APU, DisplayPort,
     HDMI scanout, and SoC-attach RTL/packages under
     `hyp_redesign_corev_apu_8fo4/corev_apu/{include,apu,dp,hdmi,tb,register_interface}/`.
  2. `Flist.hyp8_venus_dp` — self-contained `${HYP_CORE_DIR}` + `${HYP_APU_DIR}`
     flist (zero upstream `core/` or `corev_apu/` references) for standalone
     Verilator lint and `sv-timing` 8.0-FO4 screening.
  3. `Flist.hyp8_apu_venus_overlay` — deduplicated additive flist for inclusion
     atop `verif/regress/remote/hyp8/Flist.hyp8_sim` (`Flist.hyp8_mc_sim`),
     omitting cells/packages already supplied by the hyp8 core/uncore flist.
  4. UTF-8 hygiene + `G6LC_APU_VENUS` (`ApuHyp8Venus` hartless profile) +
     optional `G6LC_DP` scanout hook adaptation on `g6lc_testharness.sv`.
"""

from __future__ import annotations

import argparse
import hashlib
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
HYP_ROOT = REPO_ROOT / "build-platform" / "workspace" / "hyp"
HYP_CORE = HYP_ROOT / "hyp_redesign_core_8fo4"
HYP_APU = HYP_ROOT / "hyp_redesign_corev_apu_8fo4"

# Ordered production -> hyp_redesign_corev_apu_8fo4 relative paths
APU_CLOSURE_REL: list[str] = [
    # Top-level APU configuration package
    "corev_apu/include/g6lc_apu_cfg_pkg.sv",
    # Register-interface helper required by g6lc_apu_axi_lite
    "corev_apu/register_interface/src/axi_lite_to_reg.sv",
    # Base APU transport/DMA/mailbox packages & leaves
    "corev_apu/apu/include/g6lc_apu_pkg.sv",
    "corev_apu/apu/include/g6lc_apu_bus_pkg.sv",
    "corev_apu/apu/g6lc_apu_virtio_mmio.sv",
    "corev_apu/apu/g6lc_apu_top.sv",
    "corev_apu/apu/g6lc_apu_control.sv",
    "corev_apu/apu/g6lc_apu_axi_lite.sv",
    "corev_apu/apu/g6lc_apu_dma_read.sv",
    "corev_apu/apu/g6lc_apu_dma_write.sv",
    "corev_apu/apu/g6lc_apu_sg.sv",
    "corev_apu/apu/g6lc_apu_storage.sv",
    "corev_apu/apu/g6lc_apu_queue.sv",
    "corev_apu/apu/g6lc_apu_mem.sv",
    "corev_apu/apu/g6lc_apu_mbox.sv",
    "corev_apu/apu/g6lc_apu_sched.sv",
    # Venus 1.4 packages & compute/shader/raster/ROP/memory stack
    "corev_apu/apu/include/g6lc_apu_vn_pkg.sv",
    "corev_apu/apu/include/g6lc_apu_srgb_pkg.sv",
    "corev_apu/apu/include/g6lc_apu_sfu_pkg.sv",
    "corev_apu/apu/include/g6lc_apu_objtab_pkg.sv",
    "corev_apu/apu/include/g6lc_apu_bitops_pkg.sv",
    "corev_apu/apu/include/g6lc_apu_sh_pkg.sv",
    "corev_apu/apu/include/g6lc_apu_sh_op_lut_pkg.sv",
    "corev_apu/apu/include/g6lc_apu_sku_pkg.sv",
    "corev_apu/apu/include/g6lc_apu_objpay_pkg.sv",
    "corev_apu/apu/g6lc_apu_shmod.sv",
    "corev_apu/apu/g6lc_apu_alu64.sv",
    "corev_apu/apu/g6lc_apu_shwave_cf.sv",
    "corev_apu/apu/g6lc_apu_mathelper.sv",
    "corev_apu/apu/g6lc_apu_shwave.sv",
    "corev_apu/apu/g6lc_apu_shcore.sv",
    "corev_apu/apu/g6lc_apu_shcluster.sv",
    "corev_apu/apu/g6lc_apu_tess_unit.sv",
    "corev_apu/apu/g6lc_apu_gs_asm.sv",
    "corev_apu/apu/g6lc_apu_bc_dec.sv",
    "corev_apu/apu/g6lc_apu_tex_unit.sv",
    "corev_apu/apu/g6lc_apu_tex_shared.sv",
    "corev_apu/apu/g6lc_apu_tile_buf.sv",
    "corev_apu/apu/include/g6lc_apu_vg_pkg.sv",
    "corev_apu/apu/include/g6lc_apu_cmdrec_pkg.sv",
    "corev_apu/apu/include/g6lc_apu_cmdexec_pkg.sv",
    "corev_apu/apu/include/g6lc_apu_vnfront_pkg.sv",
    "corev_apu/apu/include/g6lc_apu_vgpages_pkg.sv",
    "corev_apu/apu/include/g6lc_apu_mp_pkg.sv",
    "corev_apu/apu/include/g6lc_apu_rast_pkg.sv",
    "corev_apu/apu/g6lc_apu_rop_wc.sv",
    "corev_apu/apu/g6lc_apu_vndec.sv",
    "corev_apu/apu/g6lc_apu_vnrep.sv",
    "corev_apu/apu/g6lc_apu_objmem.sv",
    "corev_apu/apu/g6lc_apu_objtab.sv",
    "corev_apu/apu/g6lc_apu_objpay.sv",
    "corev_apu/apu/g6lc_apu_cmdrec.sv",
    "corev_apu/apu/g6lc_apu_cmdexec.sv",
    "corev_apu/apu/g6lc_apu_vnfront.sv",
    "corev_apu/apu/g6lc_apu_vgpages.sv",
    "corev_apu/apu/g6lc_apu_vgctl.sv",
    "corev_apu/apu/g6lc_apu_vnpump.sv",
    "corev_apu/apu/g6lc_apu_xfer.sv",
    "corev_apu/apu/g6lc_apu_tile_rcache.sv",
    "corev_apu/apu/g6lc_apu_depth_pipe.sv",
    "corev_apu/apu/g6lc_apu_xy_scoreboard.sv",
    "corev_apu/apu/g6lc_apu_rop_blend.sv",
    "corev_apu/apu/g6lc_apu_rop_pipe.sv",
    "corev_apu/apu/g6lc_apu_rast.sv",
    "corev_apu/apu/g6lc_apu_rast_cluster.sv",
    "corev_apu/apu/g6lc_apu_doneq.sv",
    "corev_apu/apu/g6lc_apu_drawq.sv",
    "corev_apu/apu/g6lc_apu_vgtop.sv",
    "corev_apu/apu/g6lc_apu_apmem.sv",
    "corev_apu/apu/g6lc_apu_apmem_cluster.sv",
    "corev_apu/apu/g6lc_apu_storamic_mem.sv",
    "corev_apu/apu/g6lc_apu_vqwalk.sv",
    "corev_apu/apu/g6lc_apu_vgsys.sv",
    # SoC & testharness attach wrappers
    "corev_apu/apu/g6lc_apu_exec.sv",
    "corev_apu/apu/g6lc_apu_exec_bind.sv",
    "corev_apu/apu/g6lc_apu_sys.sv",
    "corev_apu/apu/g6lc_apu_grant.sv",
    "corev_apu/apu/g6lc_apu_soc.sv",
    "corev_apu/apu/g6lc_apu_attach.sv",
    "corev_apu/apu/g6lc_apu_axi4_lite.sv",
    "corev_apu/apu/g6lc_apu_th.sv",
    "corev_apu/apu/g6lc_apu_xbar.sv",
    "corev_apu/apu/g6lc_apu_fw.sv",
    "corev_apu/apu/g6lc_apu_fwram.sv",
    "corev_apu/apu/g6lc_apu_th_load.sv",
    "corev_apu/apu/g6lc_apu_tdma.sv",
    "corev_apu/apu/g6lc_apu_fault_sup.sv",
    # HDMI scanout/linebuf + DisplayPort 1.4 SST + SoC DP attach
    "corev_apu/hdmi/g6lc_hdmi_linebuf.sv",
    "corev_apu/hdmi/g6lc_hdmi_scanout.sv",
    "corev_apu/hdmi/g6lc_hdmi_tmds.sv",
    "corev_apu/hdmi/g6lc_hdmi_ser.sv",
    "corev_apu/hdmi/g6lc_hdmi_display_top.sv",
    "corev_apu/dp/g6lc_dp_pkg.sv",
    "corev_apu/dp/g6lc_dp_scrambler.sv",
    "corev_apu/dp/g6lc_dp_8b10b.sv",
    "corev_apu/dp/g6lc_dp_aux.sv",
    "corev_apu/dp/g6lc_dp_link_train.sv",
    "corev_apu/dp/g6lc_dp_stream.sv",
    "corev_apu/dp/g6lc_dp_display_top.sv",
    "corev_apu/apu/g6lc_apu_dp_attach.sv",
]

EXTRA_TB_REL: list[str] = [
    "corev_apu/apu/include/g6lc_apu_dmprog.svh",
    "corev_apu/tb/g6lc_apu_xbar_hart.sv",
]

# Prerequisite cells/packages supplied from hyp_redesign_core_8fo4 & hyp_redesign_corev_apu_8fo4
# when linting/screening `Flist.hyp8_venus_dp` standalone:
STANDALONE_PREREQS: list[str] = [
    "+incdir+${HYP_CORE_DIR}/core/include/",
    "+incdir+${HYP_CORE_DIR}/third_party/vendor/pulp-platform/common_cells/include/",
    "+incdir+${HYP_CORE_DIR}/third_party/vendor/pulp-platform/common_cells/src/",
    "+incdir+${HYP_CORE_DIR}/third_party/vendor/pulp-platform/axi/include/",
    "+incdir+${HYP_APU_DIR}/corev_apu/register_interface/include/",
    "+incdir+${HYP_APU_DIR}/corev_apu/include/",
    "+incdir+${HYP_APU_DIR}/corev_apu/apu/include/",
    "${HYP_CORE_DIR}/core/include/config_pkg.sv",
    "${HYP_CORE_DIR}/third_party/vendor/pulp-platform/common_cells/src/cf_math_pkg.sv",
    "${HYP_CORE_DIR}/core/instr_tracing_lzc_shim_NOT_USED",  # replaced dynamically below
]


def build_standalone_flist() -> str:
    lines = [
        "// Copyright 2026 Etienne Cimon",
        "// SPDX-License-Identifier: MIT",
        "//",
        "// Self-contained hyp8 Venus 1.4 APU + DisplayPort 1.4 SST flist.",
        "// Generated by corev_apu/apu/tools/stage_hyp8_apu.py.",
        "// Uses strictly ${HYP_CORE_DIR} and ${HYP_APU_DIR} (zero upstream refs).",
        "",
        "+incdir+${HYP_CORE_DIR}/core/include/",
        "+incdir+${HYP_CORE_DIR}/third_party/vendor/pulp-platform/common_cells/include/",
        "+incdir+${HYP_CORE_DIR}/third_party/vendor/pulp-platform/common_cells/src/",
        "+incdir+${HYP_CORE_DIR}/third_party/vendor/pulp-platform/axi/include/",
        "+incdir+${HYP_APU_DIR}/corev_apu/register_interface/include/",
        "+incdir+${HYP_APU_DIR}/corev_apu/include/",
        "+incdir+${HYP_APU_DIR}/corev_apu/apu/include/",
        "",
        "${HYP_CORE_DIR}/core/include/config_pkg.sv",
        "${HYP_CORE_DIR}/third_party/vendor/pulp-platform/common_cells/src/cf_math_pkg.sv",
        "${HYP_APU_DIR}/corev_apu/instr_tracing/rv_tracer-main/rtl/lzc.sv",
        "${HYP_CORE_DIR}/third_party/vendor/pulp-platform/common_cells/src/fifo_v3.sv",
        "${HYP_CORE_DIR}/third_party/vendor/pulp-platform/common_cells/src/rr_arb_tree.sv",
        "${HYP_CORE_DIR}/third_party/vendor/pulp-platform/common_cells/src/stream_arbiter_flushable.sv",
        "${HYP_CORE_DIR}/third_party/vendor/pulp-platform/common_cells/src/stream_arbiter.sv",
        "${HYP_CORE_DIR}/third_party/vendor/pulp-platform/axi/src/axi_pkg.sv",
        "${HYP_APU_DIR}/corev_apu/tb/axi_intf.sv",
        "${HYP_APU_DIR}/corev_apu/register_interface/src/reg_intf.sv",
        "${HYP_CORE_DIR}/third_party/vendor/pulp-platform/tech_cells_generic/src/rtl/tc_sram.sv",
        "${HYP_APU_DIR}/third_party/vendor/pulp-platform/tech_cells_generic/src/rtl/tc_clk.sv",
    ]
    fpu_lines = [
        "${HYP_CORE_DIR}/core/cvfpu/src/fpnew_pkg.sv",
        "${HYP_CORE_DIR}/core/cvfpu/src/fpnew_classifier.sv",
        "${HYP_CORE_DIR}/core/cvfpu/src/fpnew_rounding.sv",
        "${HYP_CORE_DIR}/core/cvfpu/src/fpnew_fma.sv",
        "${HYP_CORE_DIR}/third_party/core/cvfpu/vendor/opene906/E906_RTL_FACTORY/gen_rtl/clk/rtl/gated_clk_cell.v",
        "${HYP_CORE_DIR}/third_party/core/cvfpu/vendor/opene906/E906_RTL_FACTORY/gen_rtl/fdsu/rtl/pa_fdsu_ctrl.v",
        "${HYP_CORE_DIR}/third_party/core/cvfpu/vendor/opene906/E906_RTL_FACTORY/gen_rtl/fdsu/rtl/pa_fdsu_ff1.v",
        "${HYP_CORE_DIR}/third_party/core/cvfpu/vendor/opene906/E906_RTL_FACTORY/gen_rtl/fdsu/rtl/pa_fdsu_pack_single.v",
        "${HYP_CORE_DIR}/third_party/core/cvfpu/vendor/opene906/E906_RTL_FACTORY/gen_rtl/fdsu/rtl/pa_fdsu_prepare.v",
        "${HYP_CORE_DIR}/third_party/core/cvfpu/vendor/opene906/E906_RTL_FACTORY/gen_rtl/fdsu/rtl/pa_fdsu_round_single.v",
        "${HYP_CORE_DIR}/third_party/core/cvfpu/vendor/opene906/E906_RTL_FACTORY/gen_rtl/fdsu/rtl/pa_fdsu_special.v",
        "${HYP_CORE_DIR}/third_party/core/cvfpu/vendor/opene906/E906_RTL_FACTORY/gen_rtl/fdsu/rtl/pa_fdsu_srt_single.v",
        "${HYP_CORE_DIR}/third_party/core/cvfpu/vendor/opene906/E906_RTL_FACTORY/gen_rtl/fdsu/rtl/pa_fdsu_top.v",
        "${HYP_CORE_DIR}/third_party/core/cvfpu/vendor/opene906/E906_RTL_FACTORY/gen_rtl/fpu/rtl/pa_fpu_dp.v",
        "${HYP_CORE_DIR}/third_party/core/cvfpu/vendor/opene906/E906_RTL_FACTORY/gen_rtl/fpu/rtl/pa_fpu_frbus.v",
        "${HYP_CORE_DIR}/third_party/core/cvfpu/vendor/opene906/E906_RTL_FACTORY/gen_rtl/fpu/rtl/pa_fpu_src_type.v",
        "${HYP_CORE_DIR}/core/cvfpu/src/fpnew_divsqrt_th_32.sv",
        "${HYP_CORE_DIR}/core/cvfpu/src/fpnew_cast_multi.sv",
        "${HYP_CORE_DIR}/core/cvfpu/src/fpnew_noncomp.sv",
        "${HYP_CORE_DIR}/core/cvfpu/src/fpu_div_sqrt_mvp/hdl/defs_div_sqrt_mvp.sv",
        "${HYP_CORE_DIR}/core/cvfpu/src/fpu_div_sqrt_mvp/hdl/control_mvp.sv",
        "${HYP_CORE_DIR}/core/cvfpu/src/fpu_div_sqrt_mvp/hdl/div_sqrt_top_mvp.sv",
        "${HYP_CORE_DIR}/core/cvfpu/src/fpu_div_sqrt_mvp/hdl/iteration_div_sqrt_mvp.sv",
        "${HYP_CORE_DIR}/core/cvfpu/src/fpu_div_sqrt_mvp/hdl/norm_div_sqrt_mvp.sv",
        "${HYP_CORE_DIR}/core/cvfpu/src/fpu_div_sqrt_mvp/hdl/nrbd_nrsc_mvp.sv",
        "${HYP_CORE_DIR}/core/cvfpu/src/fpu_div_sqrt_mvp/hdl/preprocess_mvp.sv",
        "${HYP_CORE_DIR}/core/cvfpu/src/fpnew_divsqrt_multi.sv",
        "${HYP_APU_DIR}/storamic/g6lc_storamic_axi_gate.sv",
    ]
    lines.extend(fpu_lines)
    lines.append("")
    for rel in APU_CLOSURE_REL:
        lines.append(f"${{HYP_APU_DIR}}/{rel}")
    return "\n".join(lines) + "\n"


def build_overlay_flist() -> str:
    lines = [
        "// Copyright 2026 Etienne Cimon",
        "// SPDX-License-Identifier: MIT",
        "//",
        "// Deduplicated hyp8 Venus 1.4 APU + DisplayPort 1.4 SST overlay flist",
        "// for inclusion alongside Flist.hyp8_sim / Flist.hyp8_mc_sim.",
        "// Generated by corev_apu/apu/tools/stage_hyp8_apu.py.",
        "",
        "+incdir+${CVA6_REPO_DIR}/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/apu/include/",
        "",
    ]
    # Note: g6lc_testharness.sv already `includes ../apu/g6lc_apu_fault_sup.sv
    # at EOF, so omit g6lc_apu_fault_sup.sv here to avoid double-defining module g6lc_apu_fault_sup!
    for rel in APU_CLOSURE_REL:
        if rel.endswith("g6lc_apu_fault_sup.sv"):
            continue
        lines.append(
            f"${{CVA6_REPO_DIR}}/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/{rel}"
        )
    return "\n".join(lines) + "\n"


def build_sim_venus_flist() -> str:
    """Build `Flist.hyp8_sim_venus_dp` by splicing the deduplicated Venus APU +
    DisplayPort closure into `verif/regress/remote/hyp8/Flist.hyp8_sim` right
    before `g6lc_testharness.sv`, so packages and modules elaborate in exact
    dependency order under `+define+G6LC_APU +define+G6LC_APU_VENUS +define+G6LC_DP`.
    """
    base_fl = (REPO_ROOT / "verif/regress/remote/hyp8/Flist.hyp8_sim").read_text(encoding="utf-8").splitlines()
    out_lines: list[str] = [
        "# Flist.hyp8_sim_venus_dp -- hyp8 full SoC + Venus 1.4 APU + DisplayPort 1.4 SST sim flist",
        "# Generated by corev_apu/apu/tools/stage_hyp8_apu.py",
        "+incdir+${CVA6_REPO_DIR}/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/apu/include/",
    ]
    overlay_rows = [
        f"${{CVA6_REPO_DIR}}/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/{rel}"
        for rel in APU_CLOSURE_REL
        if not rel.endswith("g6lc_apu_fault_sup.sv")
    ]
    inserted = False
    for line in base_fl:
        if (not inserted) and line.strip().endswith("/corev_apu/tb/g6lc_testharness.sv"):
            out_lines.append("# ---- Venus 1.4 APU + DisplayPort 1.4 SST closure ----")
            out_lines.extend(overlay_rows)
            inserted = True
        out_lines.append(line)
    if not inserted:
        out_lines.extend(overlay_rows)
    return "\n".join(out_lines) + "\n"


def sanitize_utf8_file(path: Path) -> bool:
    if not path.is_file():
        return False
    raw = path.read_bytes()
    try:
        raw.decode("utf-8")
        return False
    except UnicodeDecodeError:
        # Windows-1252 em-dash / en-dash bytes introduced by legacy PowerShell edits
        fixed = (
            raw.replace(b"\x97", b"--")
            .replace(b"\x96", b"-")
            .decode("latin-1")
            .encode("utf-8")
        )
        path.write_bytes(fixed.replace(b"\r\n", b"\n"))
        return True


def adapt_hyp8_testharness(th_path: Path) -> bool:
    if not th_path.is_file():
        return False
    sanitize_utf8_file(th_path)
    txt = th_path.read_text(encoding="utf-8")
    changed = False

    old_block = """  g6lc_apu_xbar_hart #(
      .IdxW($clog2(g6lc_soc::NrSlaves)),
      .IdW(g6lc_axi_soc::IdWidthSlave),
      .FwHart(32'(g6lc_apu_cfg_pkg::ApuHarness.FirmwareHart)),
      .ClusterPort(0)
  ) i_ram_hart (
      .aw_id_i(apu_ram_req.aw.id),
      .ar_id_i(apu_ram_req.ar.id),
      .aw_hart_o(apu_ram_aw_hart),
      .ar_hart_o(apu_ram_ar_hart)
  );
  g6lc_apu_xbar_hart #(
      .IdxW($clog2(g6lc_soc::NrSlaves)),
      .IdW(g6lc_axi_soc::IdWidthSlave),
      .FwHart(32'(g6lc_apu_cfg_pkg::ApuHarness.FirmwareHart)),
      .ClusterPort(0)
  ) i_ctrl_hart (
      .aw_id_i(apu_ctrl_req.aw.id),
      .ar_id_i(apu_ctrl_req.ar.id),
      .aw_hart_o(apu_ctrl_aw_hart),
      .ar_hart_o(apu_ctrl_ar_hart)
  );
  g6lc_apu_th_load #(
    .ApuCfg(g6lc_apu_cfg_pkg::ApuHarness),"""

    new_block = """`ifdef G6LC_APU_VENUS
  localparam g6lc_apu_cfg_pkg::apu_cfg_t ThApuCfg = g6lc_apu_cfg_pkg::ApuHyp8Venus;
`else
  localparam g6lc_apu_cfg_pkg::apu_cfg_t ThApuCfg = g6lc_apu_cfg_pkg::ApuHarness;
`endif
`ifdef G6LC_DP
  localparam bit ThDpEn = 1'b1;
`else
  localparam bit ThDpEn = 1'b0;
`endif
  logic        apu_sc_en, apu_sc_flush, apu_dp_event;
  logic [31:0] apu_sc_res_id, apu_sc_stride;
  logic [63:0] apu_sc_base;
  logic [15:0] apu_sc_w, apu_sc_h, apu_sc_seq;
  logic [7:0]  apu_sc_fmt;
  g6lc_axi::req_t  apu_dp_dma_req_unused;
  g6lc_axi::resp_t apu_dp_dma_rsp_tie;
  assign apu_dp_dma_rsp_tie = '0;
  logic [3:0][9:0] apu_dp_lanes_unused;

  g6lc_apu_xbar_hart #(
      .IdxW($clog2(g6lc_soc::NrSlaves)),
      .IdW(g6lc_axi_soc::IdWidthSlave),
      .FwHart(32'(ThApuCfg.FirmwareHart)),
      .ClusterPort(0)
  ) i_ram_hart (
      .aw_id_i(apu_ram_req.aw.id),
      .ar_id_i(apu_ram_req.ar.id),
      .aw_hart_o(apu_ram_aw_hart),
      .ar_hart_o(apu_ram_ar_hart)
  );
  g6lc_apu_xbar_hart #(
      .IdxW($clog2(g6lc_soc::NrSlaves)),
      .IdW(g6lc_axi_soc::IdWidthSlave),
      .FwHart(32'(ThApuCfg.FirmwareHart)),
      .ClusterPort(0)
  ) i_ctrl_hart (
      .aw_id_i(apu_ctrl_req.aw.id),
      .ar_id_i(apu_ctrl_req.ar.id),
      .aw_hart_o(apu_ctrl_aw_hart),
      .ar_hart_o(apu_ctrl_ar_hart)
  );
  g6lc_apu_th_load #(
    .ApuCfg(ThApuCfg),"""

    if old_block in txt:
        txt = txt.replace(old_block, new_block, 1)
        changed = True

    old_tail = """    .dma_req_o(apu_dma_req), .dma_rsp_i(apu_dma_rsp),
    .ram_fault_o(apu_ram_fault)
  );"""
    new_tail = """    .dma_req_o(apu_dma_req), .dma_rsp_i(apu_dma_rsp),
    .ram_fault_o(apu_ram_fault),
    .scanout_enabled_o(apu_sc_en),
    .scanout_res_id_o(apu_sc_res_id),
    .scanout_base_addr_o(apu_sc_base),
    .scanout_stride_o(apu_sc_stride),
    .scanout_width_o(apu_sc_w),
    .scanout_height_o(apu_sc_h),
    .scanout_format_o(apu_sc_fmt),
    .scanout_flush_seq_o(apu_sc_seq),
    .scanout_flush_o(apu_sc_flush)
  );
  g6lc_apu_dp_attach #(
    .DpEn(ThDpEn),
    .NumLanes(4),
    .dma_req_t(g6lc_axi::req_t),
    .dma_rsp_t(g6lc_axi::resp_t)
  ) i_apu_dp_attach (
    .clk_i(clk_i),
    .rst_ni(ndmreset_n),
    .scanout_enabled_i(apu_sc_en),
    .scanout_res_id_i(apu_sc_res_id),
    .scanout_base_addr_i(apu_sc_base),
    .scanout_stride_i(apu_sc_stride),
    .scanout_width_i(apu_sc_w),
    .scanout_height_i(apu_sc_h),
    .scanout_format_i(apu_sc_fmt),
    .scanout_flush_seq_i(apu_sc_seq),
    .scanout_flush_i(apu_sc_flush),
    .display_event_o(apu_dp_event),
    .dma_req_o(apu_dp_dma_req_unused),
    .dma_rsp_i(apu_dp_dma_rsp_tie),
    .hpd_i(1'b0),
    .aux_tx_valid_o(), .aux_tx_data_o(), .aux_tx_last_o(),
    .aux_tx_ready_i(1'b1),
    .aux_rx_valid_i(1'b0), .aux_rx_data_i(8'h00), .aux_rx_last_i(1'b0),
    .dp_sym_o(apu_dp_lanes_unused),
    .dp_link_up_o(), .dp_hpd_connected_o(),
    .dp_hpd_irq_o(), .dp_msa_sent_o()
  );"""

    if old_tail in txt and "i_apu_dp_attach" not in txt:
        txt = txt.replace(old_tail, new_tail, 1)
        changed = True

    old_clust = """    .FwHart          ( 32'(g6lc_apu_cfg_pkg::ApuHarness.FirmwareHart) ),
    .GuardRamBase    ( g6lc_apu_cfg_pkg::ApuHarness.FirmwareRamBase ),
    .GuardRamBytes   ( g6lc_apu_cfg_pkg::ApuHarness.FirmwareRamBytes ),
    .GuardCtrlBase   ( g6lc_apu_cfg_pkg::ApuHarness.ControlBase ),
    .GuardCtrlBytes  ( g6lc_apu_cfg_pkg::ApuHarness.ControlLength ),"""
    new_clust = """    .FwHart          ( 32'(ThApuCfg.FirmwareHart) ),
    .GuardRamBase    ( ThApuCfg.FirmwareRamBase ),
    .GuardRamBytes   ( ThApuCfg.FirmwareRamBytes ),
    .GuardCtrlBase   ( ThApuCfg.ControlBase ),
    .GuardCtrlBytes  ( ThApuCfg.ControlLength ),"""
    if old_clust in txt:
        txt = txt.replace(old_clust, new_clust, 1)
        changed = True

    if changed:
        th_path.write_bytes(txt.encode("utf-8").replace(b"\r\n", b"\n"))
    return changed


def sha256_lf(p: Path) -> str:
    return hashlib.sha256(p.read_bytes().replace(b"\r\n", b"\n")).hexdigest()


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true", help="verify parity without writing")
    ap.add_argument("--sync", action="store_true", help="materialize into hyp_redesign_corev_apu_8fo4")
    args = ap.parse_args()
    if not args.check and not args.sync:
        args.sync = True

    if not HYP_APU.is_dir():
        if args.check:
            print(f"SKIP: {HYP_APU} not populated in this workspace")
            return 0
        HYP_APU.mkdir(parents=True, exist_ok=True)

    all_rels = APU_CLOSURE_REL + EXTRA_TB_REL
    drifted: list[str] = []
    copied = 0

    for rel in all_rels:
        src = REPO_ROOT / rel
        dst = HYP_APU / rel
        if not src.is_file():
            print(f"ERROR: missing source {src}", file=sys.stderr)
            return 1
        src_bytes = src.read_bytes().replace(b"\r\n", b"\n")
        if args.check:
            if not dst.is_file() or sha256_lf(dst) != hashlib.sha256(src_bytes).hexdigest():
                drifted.append(rel)
        else:
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.write_bytes(src_bytes)
            copied += 1

    fl_standalone = HYP_APU / "Flist.hyp8_venus_dp"
    fl_overlay = HYP_APU / "Flist.hyp8_apu_venus_overlay"
    fl_sim = HYP_APU / "Flist.hyp8_sim_venus_dp"
    st_txt = build_standalone_flist().encode("utf-8")
    ov_txt = build_overlay_flist().encode("utf-8")
    sim_txt = build_sim_venus_flist().encode("utf-8")

    if args.check:
        if not fl_standalone.is_file() or fl_standalone.read_bytes() != st_txt:
            drifted.append("Flist.hyp8_venus_dp")
        if not fl_overlay.is_file() or fl_overlay.read_bytes() != ov_txt:
            drifted.append("Flist.hyp8_apu_venus_overlay")
        if not fl_sim.is_file() or fl_sim.read_bytes() != sim_txt:
            drifted.append("Flist.hyp8_sim_venus_dp")
        if drifted:
            print(f"DRIFT ({len(drifted)} files): {drifted[:10]}", file=sys.stderr)
            return 1
        print(f"OK: {len(all_rels)} files + 3 hyp8 flists in sync under {HYP_APU}")
        return 0

    fl_standalone.write_bytes(st_txt)
    fl_overlay.write_bytes(ov_txt)
    fl_sim.write_bytes(sim_txt)

    # Ensure UTF-8 cleanliness on existing hyp8 SoC/TB files and adapt g6lc_testharness.sv
    for p in [
        HYP_APU / "corev_apu/src/g6lc_soc.sv",
        HYP_APU / "corev_apu/tb/g6lc_soc_pkg.sv",
        HYP_APU / "corev_apu/tb/g6lc_axi_soc_pkg.sv",
    ]:
        sanitize_utf8_file(p)
    th_adapted = adapt_hyp8_testharness(HYP_APU / "corev_apu/tb/g6lc_testharness.sv")

    print(
        f"SYNCED: {copied} RTL/pkg files + Flist.hyp8_venus_dp + "
        f"Flist.hyp8_apu_venus_overlay -> {HYP_APU} (th_adapted={th_adapted})"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())

// hyp8 provenance: REWRITTEN (rename stage R3 -- publish)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// g6lc_rename_publish -- R3 of the staged rename (analysis/g6lc_rename.md).
// Applies the resolved group to the state core's update port:
//   * destination map writes (integer and FP, last lane wins per
//     (hart, rd) -- the unbanked sequential map_d order),
//   * busy-set masks for the picked physicals,
//   * ownership writes for the shared pool's per-hart reclaim,
//   * branch checkpoint capture: each branch lane snapshots the map AS OF
//     its own position in the group (post-rename for every lane up to and
//     including itself), so a later mispredict unwinds to exactly that
//     point,
//   * checkpoint alloc marks: a pick marks every live checkpoint slot of
//     its own hart except a same-group branch's new slot, which starts
//     empty and collects only younger lanes' picks -- the unbanked order
//     (alloc marks before branch slots reset, per lane, in lane order).
//
// The write VALUES are produced combinationally; the state core applies
// them in one always_comb alongside WB clears, commit frees and recovery,
// in the same priority order as the unbanked single-cycle form.

module g6lc_rename_publish
  import g6lc_ooo_pkg::*;
#(
    parameter int unsigned PRF_ENTRIES  = 72,
    parameter int unsigned PRF_W        = 7,
    parameter int unsigned NR_PORTS     = 2,
    parameter int unsigned NR_HARTS     = 1,
    parameter int unsigned CKPT_DEPTH   = 8,
    parameter int unsigned FPRF_ENTRIES = 0,
    parameter int unsigned FPRF_W       = 1
) (
    input  ooo_ren_lane_t [NR_PORTS-1:0] lane_i,
    input  logic [(NR_HARTS<1?1:NR_HARTS)-1:0][31:0][PRF_W-1:0]  map_q_i,
    input  logic [(NR_HARTS<1?1:NR_HARTS)-1:0][31:0][FPRF_W-1:0] fmap_q_i,
    // Group map writes (per lane; recover applies them in lane order).
    output logic [NR_PORTS-1:0]       pub_map_wr_v_o,
    output logic [NR_PORTS-1:0][1:0]  pub_map_h_o,
    output logic [NR_PORTS-1:0][4:0]  pub_map_rd_o,
    output logic [NR_PORTS-1:0][7:0]  pub_map_prd_o,
    output logic [NR_PORTS-1:0]       pub_fmap_wr_v_o,
    output logic [NR_PORTS-1:0][7:0]  pub_fmap_prd_o,
    // Busy-set masks for the picks.
    output logic [PRF_ENTRIES-1:0]    pub_busy_set_o,
    output logic [(FPRF_ENTRIES<1?1:FPRF_ENTRIES)-1:0] pub_fbusy_set_o,
    // Ownership writes (picked phys -> owning hart).
    output logic [NR_PORTS-1:0]       pub_own_v_o,
    output logic [NR_PORTS-1:0][7:0]  pub_own_idx_o,
    output logic [NR_PORTS-1:0][1:0]  pub_own_h_o,
    output logic [NR_PORTS-1:0]       pub_fown_v_o,
    output logic [NR_PORTS-1:0][7:0]  pub_fown_idx_o,
    // Branch checkpoint payloads (one per branch lane).
    output logic [NR_PORTS-1:0]       pub_ck_v_o,
    output logic [NR_PORTS-1:0][7:0]  pub_ck_slot_o,
    output logic [NR_PORTS-1:0][1:0]  pub_ck_h_o,
    output logic [NR_PORTS-1:0][31:0][PRF_W-1:0]  pub_ck_map_o,
    output logic [NR_PORTS-1:0][31:0][FPRF_W-1:0] pub_ck_fmap_o,
    output logic [NR_PORTS-1:0][PRF_ENTRIES-1:0] pub_ck_aval_o,
    output logic [NR_PORTS-1:0][(FPRF_ENTRIES<1?1:FPRF_ENTRIES)-1:0] pub_ck_faval_o,
    // Alloc marks OR-ed into pre-existing live slots, per hart.
    output logic [(NR_HARTS<1?1:NR_HARTS)-1:0][PRF_ENTRIES-1:0] pub_mark_o,
    output logic [(NR_HARTS<1?1:NR_HARTS)-1:0][(FPRF_ENTRIES<1?1:FPRF_ENTRIES)-1:0] pub_fmark_o
);

  localparam int unsigned NH    = (NR_HARTS < 1) ? 1 : NR_HARTS;
  localparam int unsigned FPN   = (FPRF_ENTRIES < 1) ? 1 : FPRF_ENTRIES;
  localparam bit          FP_EN = (FPRF_ENTRIES >= 32);

  // Static parallel genvar per-port / per-(hart,reg) / per-PRF-bit publish owners (<14 FO4 vs 22.1 FO4!)
  localparam int unsigned PI_W  = $clog2(PRF_ENTRIES > 1 ? PRF_ENTRIES : 2);
  localparam int unsigned FPI_W = $clog2(FPN > 1 ? FPN : 2);

  wire [NR_PORTS-1:0]                ia_p, fa_p, ck_p;
  wire [NR_PORTS-1:0][PRF_ENTRIES-1:0] pmask_p;
  wire [NR_PORTS-1:0][FPN-1:0]         fpmask_p;

  for (genvar p = 0; p < NR_PORTS; p++) begin : gen_pub_port
    wire v_p   = lane_i[p].v;
    wire ia_w  = v_p & lane_i[p].do_alloc;
    wire fa_w  = v_p & lane_i[p].do_falloc;
    wire ck_w  = v_p & lane_i[p].do_ckpt;
    assign ia_p[p] = ia_w;
    assign fa_p[p] = fa_w;
    assign ck_p[p] = ck_w;

    for (genvar b = 0; b < PRF_ENTRIES; b++) begin : gen_pm_b
      assign pmask_p[p][b] = ia_w & (lane_i[p].prd[PI_W-1:0] == PI_W'(b));
    end
    for (genvar b = 0; b < FPN; b++) begin : gen_fpm_b
      assign fpmask_p[p][b] = fa_w & (lane_i[p].fprd[FPI_W-1:0] == FPI_W'(b));
    end

    assign pub_map_h_o[p]    = v_p  ? lane_i[p].hart : '0;
    assign pub_map_rd_o[p]   = v_p  ? lane_i[p].rd   : '0;
    assign pub_map_wr_v_o[p] = ia_w;
    assign pub_map_prd_o[p]  = ia_w ? lane_i[p].prd  : '0;
    assign pub_fmap_wr_v_o[p]= fa_w;
    assign pub_fmap_prd_o[p] = fa_w ? lane_i[p].fprd : '0;
    assign pub_own_v_o[p]    = ia_w;
    assign pub_own_idx_o[p]  = ia_w ? lane_i[p].prd  : '0;
    assign pub_own_h_o[p]    = ia_w ? lane_i[p].hart : '0;
    assign pub_fown_v_o[p]   = fa_w;
    assign pub_fown_idx_o[p] = fa_w ? lane_i[p].fprd : '0;
    assign pub_ck_v_o[p]     = ck_w;
    assign pub_ck_slot_o[p]  = ck_w ? lane_i[p].ckpt_slot : '0;
    assign pub_ck_h_o[p]     = ck_w ? lane_i[p].hart      : '0;

    // Branch checkpoint younger-speculation aval masks
    for (genvar b = 0; b < PRF_ENTRIES; b++) begin : gen_ck_av_b
      if (p + 1 >= NR_PORTS) begin : gen_none
        assign pub_ck_aval_o[p][b] = 1'b0;
      end else begin : gen_yng
        wire [NR_PORTS-1:p+1] ycol;
        for (genvar q = p + 1; q < NR_PORTS; q++) begin : gen_q
          assign ycol[q] = ck_w & (lane_i[q].hart == lane_i[p].hart) & pmask_p[q][b];
        end
        assign pub_ck_aval_o[p][b] = |ycol;
      end
    end
    for (genvar b = 0; b < FPN; b++) begin : gen_ck_fav_b
      if (p + 1 >= NR_PORTS) begin : gen_none
        assign pub_ck_faval_o[p][b] = 1'b0;
      end else begin : gen_yng
        wire [NR_PORTS-1:p+1] fycol;
        for (genvar q = p + 1; q < NR_PORTS; q++) begin : gen_q
          assign fycol[q] = ck_w & (lane_i[q].hart == lane_i[p].hart) & fpmask_p[q][b];
        end
        assign pub_ck_faval_o[p][b] = |fycol;
      end
    end

    // Branch checkpoint architectural map snapshot at lane p (highest writer <= p per reg, else map_q_i)
    for (genvar gr = 0; gr < 32; gr++) begin : gen_ck_map_r
      wire [p:0] ihit_r, iwin_r, fhit_r, fwin_r;
      for (genvar q = 0; q <= p; q++) begin : gen_q_hit
        assign ihit_r[q] = ia_p[q] & (lane_i[q].hart == lane_i[p].hart) & (lane_i[q].rd == 5'(gr));
        assign fhit_r[q] = fa_p[q] & (lane_i[q].hart == lane_i[p].hart) & (lane_i[q].rd == 5'(gr));
      end
      for (genvar q = 0; q <= p; q++) begin : gen_q_win
        if (q == p) begin : gen_t
          assign iwin_r[q] = ihit_r[q];
          assign fwin_r[q] = fhit_r[q];
        end else begin : gen_m
          assign iwin_r[q] = ihit_r[q] & ~(|ihit_r[p:q+1]);
          assign fwin_r[q] = fhit_r[q] & ~(|fhit_r[p:q+1]);
        end
      end
      wire [PRF_W-1:0]  base_ir = map_q_i[lane_i[p].hart][gr];
      wire [FPRF_W-1:0] base_fr = fmap_q_i[lane_i[p].hart][gr];
      for (genvar bb = 0; bb < PRF_W; bb++) begin : gen_ib
        wire [p:0] ic;
        for (genvar q = 0; q <= p; q++) begin : gen_iq
          assign ic[q] = iwin_r[q] & lane_i[q].prd[bb];
        end
        assign pub_ck_map_o[p][gr][bb] = ck_w ? ((|ihit_r) ? (|ic) : base_ir[bb]) : 1'b0;
      end
      for (genvar bb = 0; bb < FPRF_W; bb++) begin : gen_fb
        wire [p:0] fc;
        for (genvar q = 0; q <= p; q++) begin : gen_fq
          assign fc[q] = fwin_r[q] & lane_i[q].fprd[bb];
        end
        assign pub_ck_fmap_o[p][gr][bb] = ck_w ? ((|fhit_r) ? (|fc) : base_fr[bb]) : 1'b0;
      end
    end
  end

  for (genvar b = 0; b < PRF_ENTRIES; b++) begin : gen_busy_b
    wire [NR_PORTS-1:0] bcol;
    for (genvar p = 0; p < NR_PORTS; p++) begin : gen_p
      assign bcol[p] = pmask_p[p][b];
    end
    assign pub_busy_set_o[b] = |bcol;
    for (genvar gh = 0; gh < NH; gh++) begin : gen_mh
      wire [NR_PORTS-1:0] mcol;
      for (genvar p = 0; p < NR_PORTS; p++) begin : gen_p2
        assign mcol[p] = (lane_i[p].hart == $bits(lane_i[0].hart)'(gh)) & pmask_p[p][b];
      end
      assign pub_mark_o[gh][b] = |mcol;
    end
  end

  for (genvar b = 0; b < FPN; b++) begin : gen_fbusy_b
    wire [NR_PORTS-1:0] fbcol;
    for (genvar p = 0; p < NR_PORTS; p++) begin : gen_p
      assign fbcol[p] = fpmask_p[p][b];
    end
    assign pub_fbusy_set_o[b] = |fbcol;
    for (genvar gh = 0; gh < NH; gh++) begin : gen_fmh
      wire [NR_PORTS-1:0] fmcol;
      for (genvar p = 0; p < NR_PORTS; p++) begin : gen_p2
        assign fmcol[p] = (lane_i[p].hart == $bits(lane_i[0].hart)'(gh)) & fpmask_p[p][b];
      end
      assign pub_fmark_o[gh][b] = |fmcol;
    end
  end

endmodule

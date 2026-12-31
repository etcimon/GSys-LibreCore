// hyp8 provenance: NEW (actual-acceptance FLU writeback reservation)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// g6lc_flu_reserve -- IRO-acceptance FLU completion reservation
// (analysis/continuation-design.md). The shared FLU writeback port in
// ex_stage can publish one record per cycle; every accepted fixed-latency
// FLU op therefore claims the window slot at offset 1+ooo_flu_cycles(fu,op)
// so no two admitted ops complete on the same edge. This is NOT an output
// FIFO: the window only declines the acknowledgement of a lane whose
// arrival would collide or land while the variable-latency divider owns
// the port -- the held lane is re-offered next cycle.
//
// Authority boundary: offers are the IRO scoreboard's pre-ack result with
// exceptions and flush already excluded by the caller; reservations are
// consumed only by the FINAL accept vector (post casq/CVXIF/lr_sc/prefix
// post-processing), never by the tentative offer. The divider claim is
// released only by its matching writeback, by scoreboard reclamation of
// its trans_id, or by reset -- never by a pre-acceptance mult_ready and
// never by the partial unissued flush (admission is already prevented by
// the zeroed offer/accept under flush; older bits expire with time).
//
// With HypCfg.WbReserve==0 the module admits every lane and tracks
// nothing.

module g6lc_flu_reserve #(
    parameter config_pkg::g6lc_cfg_t        G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter g6lc_hyp_pkg::g6lc_hyp_cfg_t  HypCfg  = g6lc_hyp_pkg::HypDefault
) (
    input  logic clk_i,
    input  logic rst_ni,
    // Offered lanes (IRO pre-ack, valid, non-exception, non-flush).
    input  logic [G6LCCfg.NrIssuePorts-1:0]                     offer_i,
    // Actually accepted lanes (final issue_ack_o, same qualifications).
    input  logic [G6LCCfg.NrIssuePorts-1:0]                     accept_i,
    input  g6lc_core_pkg::fu_t  [G6LCCfg.NrIssuePorts-1:0]      fu_i,
    input  g6lc_core_pkg::fu_op [G6LCCfg.NrIssuePorts-1:0]      op_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0]
           [G6LCCfg.TRANS_ID_BITS-1:0]                          tid_i,
    // Scoreboard liveness (fwd_i.still_issued) for divider reclamation.
    input  logic [G6LCCfg.NR_SB_ENTRIES-1:0]                    sb_live_i,
    // Actual writeback observations for divider release.
    input  logic [G6LCCfg.NrWbPorts-1:0]                        wb_valid_i,
    input  logic [G6LCCfg.NrWbPorts-1:0][G6LCCfg.TRANS_ID_BITS-1:0] wb_tid_i,
    // Admission of each offered lane (1 for non-FLU / non-offered lanes).
    output logic [G6LCCfg.NrIssuePorts-1:0]                     admit_o,
    // An offered lane was declined this cycle (PMU seam).
    output logic                                                stall_o
);

  if (!HypCfg.WbReserve) begin : gen_passthrough
    assign admit_o = '1;
    assign stall_o = 1'b0;
    // No state is tracked: the reservation model only exists for the
    // repaired stalled-IRO profile.
  end else begin : gen_reserve

    localparam int unsigned NIP = G6LCCfg.NrIssuePorts;
    localparam int unsigned RES_WIN =
        g6lc_ooo_pkg::ooo_flu_res_win(G6LCCfg, HypCfg);
    // r97: per-lane static offset masks replace the serial greedy
    // admission loop - eligibility and earlier-offer conflicts are
    // parallel, and the final-accept reservation write is per-slot.
    localparam int unsigned WBC = int'(HypCfg.WbCaptureStages);
    localparam bit STAGGER = HypCfg.AluStages >= 2 && HypCfg.AluStaggered;
    localparam int unsigned LOW_CYC = (STAGGER ? 2 : 1) + WBC;
    localparam int unsigned FULL_CYC = (STAGGER ? int'(HypCfg.AluStages) : 1) + WBC;
    localparam int unsigned MUL_CYC = g6lc_hyp_pkg::hyp_mult_stages(HypCfg, int'(G6LCCfg.MultStages)) + WBC;
    localparam logic [RES_WIN-1:0] LOW_MASK = RES_WIN'(1) << (1 + LOW_CYC);
    localparam logic [RES_WIN-1:0] FULL_MASK = RES_WIN'(1) << (1 + FULL_CYC);
    localparam logic [RES_WIN-1:0] MUL_MASK = RES_WIN'(1) << (1 + MUL_CYC);
    localparam logic [RES_WIN-1:0] BR_MASK = RES_WIN'(1) << (3 + WBC);
    localparam logic [RES_WIN-1:0] ONE_MASK = RES_WIN'(1) << (2 + WBC);
    // hyp8 r127 AesStages==3: aes AesPipe3 adds one pipeline stage, moving the
    // AES writeback offset from 2+WBC to 3+WBC -- it can no longer share CSR's
    // ONE_MASK slot or the reservation would free the writeback port a cycle
    // early and a younger fixed-latency op would collide on it.
    localparam int unsigned AES_CYC = ((HypCfg.AesStages == 3) ? 2 : 1) + WBC;
    localparam logic [RES_WIN-1:0] AES_MASK = RES_WIN'(1) << (1 + AES_CYC);
    // Shifted occupancy window: bit k means "an accepted op's result is
    // due k cycles from now". One ownership bit for the divider.
    logic [RES_WIN-1:0]                      reserved_q;
    logic                                    div_live_q;
    logic [G6LCCfg.TRANS_ID_BITS-1:0]        div_tid_q;
    logic [NIP-1:0][RES_WIN-1:0] lane_mask;
    logic [NIP-1:0] lane_div, fixed_eligible, div_eligible, resource_eligible, div_winner;
    logic window_empty;
    // 1-bit WB-offset class compare replaces 160-load 20b lane_mask broadcast (<12 FO4 vs 24.3 FO4!)
    wire window_empty_w = !(|reserved_q);
    assign window_empty = window_empty_w;
    wire [NIP-1:0][RES_WIN-1:0] lm_w;
    wire [NIP-1:0][5:0]         wb_cls_p;
    wire [NIP-1:0] ldiv_w, felig_w, delig_w, relig_w, dwin_w, adm_w;
    localparam int unsigned OFF_LOW  = 1 + LOW_CYC;
    localparam int unsigned OFF_FULL = 1 + FULL_CYC;
    localparam int unsigned OFF_BR   = 3 + WBC;
    localparam int unsigned OFF_ONE  = 2 + WBC;
    localparam int unsigned OFF_AES  = 1 + AES_CYC;
    localparam int unsigned OFF_MUL  = 1 + MUL_CYC;
    for (genvar p = 0; p < NIP; p++) begin : gen_classify
      logic alu_low, mul_fixed;
      always_comb begin : p_alow
        unique case (op_i[p])
          g6lc_core_pkg::ADD, g6lc_core_pkg::SUB, g6lc_core_pkg::ADDW, g6lc_core_pkg::SUBW,
          g6lc_core_pkg::XORL, g6lc_core_pkg::ORL, g6lc_core_pkg::ANDL, g6lc_core_pkg::ANDN,
          g6lc_core_pkg::ORN, g6lc_core_pkg::XNOR, g6lc_core_pkg::SH1ADD, g6lc_core_pkg::SH2ADD,
          g6lc_core_pkg::SH3ADD, g6lc_core_pkg::SH1ADDUW, g6lc_core_pkg::SH2ADDUW,
          g6lc_core_pkg::SH3ADDUW, g6lc_core_pkg::ADDUW: alu_low = 1'b1;
          default: alu_low = 1'b0;
        endcase
      end
      always_comb begin : p_mfix
        unique case (op_i[p])
          g6lc_core_pkg::MUL, g6lc_core_pkg::MULH, g6lc_core_pkg::MULHU,
          g6lc_core_pkg::MULHSU, g6lc_core_pkg::MULW,
          g6lc_core_pkg::CLMUL, g6lc_core_pkg::CLMULH, g6lc_core_pkg::CLMULR: mul_fixed = 1'b1;
          default: mul_fixed = 1'b0;
        endcase
      end
      wire c_alow  = ((p == 0) && !G6LCCfg.MultiAluWbEn) && (fu_i[p] == g6lc_core_pkg::ALU) && alu_low;
      wire c_afull = (fu_i[p] == g6lc_core_pkg::ALU) && !alu_low;
      wire c_br    = (fu_i[p] == g6lc_core_pkg::CTRL_FLOW);
      wire c_csr   = (fu_i[p] == g6lc_core_pkg::CSR);
      wire c_aes   = (fu_i[p] == g6lc_core_pkg::AES);
      wire c_mul   = (fu_i[p] == g6lc_core_pkg::MULT) && mul_fixed && (MUL_CYC != 0);
      assign wb_cls_p[p] = {c_mul, c_aes, c_csr, c_br, c_afull, c_alow};
      wire has_fixed = |wb_cls_p[p];
      wire res_hit   = (c_alow  & reserved_q[OFF_LOW])  |
                       (c_afull & reserved_q[OFF_FULL]) |
                       (c_br    & reserved_q[OFF_BR])   |
                       (c_csr   & reserved_q[OFF_ONE])  |
                       (c_aes   & reserved_q[OFF_AES])  |
                       (c_mul   & reserved_q[OFF_MUL]);

      wire [RES_WIN-1:0] alu_mask = ((p == 0) && !G6LCCfg.MultiAluWbEn)
          ? (alu_low ? LOW_MASK : FULL_MASK)
          : ({RES_WIN{!alu_low}} & FULL_MASK);
      assign lm_w[p] =
          ({RES_WIN{fu_i[p] == g6lc_core_pkg::ALU}} & alu_mask) |
          ({RES_WIN{c_br}}  & BR_MASK)  |
          ({RES_WIN{c_csr}} & ONE_MASK) |
          ({RES_WIN{c_aes}} & AES_MASK) |
          ({RES_WIN{c_mul}} & MUL_MASK);
      assign ldiv_w[p]  = (fu_i[p] == g6lc_core_pkg::MULT) && (!mul_fixed || (MUL_CYC == 0));
      assign felig_w[p] = offer_i[p] & has_fixed & ~div_live_q & ~res_hit;
      assign delig_w[p] = offer_i[p] & ldiv_w[p] & ~div_live_q & window_empty_w;
      assign relig_w[p] = felig_w[p] | delig_w[p];
      assign lane_mask[p]         = lm_w[p];
      assign lane_div[p]          = ldiv_w[p];
      assign fixed_eligible[p]    = felig_w[p];
      assign div_eligible[p]      = delig_w[p];
      assign resource_eligible[p] = relig_w[p];
    end

    localparam int unsigned OFFS [6] = '{OFF_LOW, OFF_FULL, OFF_BR, OFF_ONE, OFF_AES, OFF_MUL};
    for (genvar p = 0; p < NIP; p++) begin : gen_admit
      wire [NIP-1:0] earlier_resource, earlier_same, earlier_div;
      for (genvar q = 0; q < NIP; q++) begin : gen_prior
        if (q < p) begin : gen_earlier
          wire [5:0] pair_col;
          for (genvar ci = 0; ci < 6; ci++) begin : gen_ci
            wire [5:0] cj_hit;
            for (genvar cj = 0; cj < 6; cj++) begin : gen_cj
              assign cj_hit[cj] = (OFFS[ci] == OFFS[cj]) ? (wb_cls_p[q][ci] & wb_cls_p[p][cj]) : 1'b0;
            end
            assign pair_col[ci] = |cj_hit;
          end
          localparam int unsigned Q_PREV = (q > 0) ? (q - 1) : 0;
          assign earlier_resource[q] = relig_w[q];
          assign earlier_same[q]     = felig_w[q] & (|pair_col);
          assign earlier_div[q]      = delig_w[q] & ((q == 0) ? 1'b1 : ~(|relig_w[Q_PREV:0]));
        end else begin : gen_not_earlier
          assign earlier_resource[q] = 1'b0;
          assign earlier_same[q]     = 1'b0;
          assign earlier_div[q]      = 1'b0;
        end
      end
      assign dwin_w[p]     = delig_w[p] & ~(|earlier_resource);
      assign div_winner[p] = dwin_w[p];
      assign adm_w[p]      = !offer_i[p] || (!(|wb_cls_p[p]) && !ldiv_w[p]) ||
                             (felig_w[p] && !(|earlier_same) && !(|earlier_div)) || dwin_w[p];
      assign admit_o[p]    = adm_w[p];
    end
    assign stall_o = |(offer_i & ~adm_w);

    // Sequential consumption on ACTUAL accepts only. The window shifts
    // once per edge after OR-ing this cycle's accepted offsets in.
    logic [RES_WIN-1:0] reserved_next;
    logic               div_accept, wb_div_match, div_release;

    for (genvar s = 0; s < RES_WIN; s++) begin : gen_accept_slot
      logic [NIP-1:0] accepted_here;
      for (genvar p = 0; p < NIP; p++) begin : gen_lane
        assign accepted_here[p] = accept_i[p] && lane_mask[p][s];
      end
      assign reserved_next[s] = reserved_q[s] || (|accepted_here);
    end
    assign div_accept = |(accept_i & lane_div);

    // Parallel genvar WB match + one-hot divider tid gather + partitioned
    // `reserved_q` vs `div_live_q`/`div_tid_q` flops eliminate procedural loops.
    logic [G6LCCfg.NrWbPorts-1:0] wb_div_hit_v;
    for (genvar gw = 0; gw < G6LCCfg.NrWbPorts; gw++) begin : gen_wb_div_hit
      assign wb_div_hit_v[gw] = wb_valid_i[gw] && (wb_tid_i[gw] == div_tid_q);
    end
    assign wb_div_match = |wb_div_hit_v;
    assign div_release  = wb_div_match || !sb_live_i[div_tid_q];

    logic [G6LCCfg.TRANS_ID_BITS-1:0] div_tid_pick;
    for (genvar gb = 0; gb < G6LCCfg.TRANS_ID_BITS; gb++) begin : gen_div_tid_b
      logic [NIP-1:0] dt_col;
      for (genvar gp = 0; gp < NIP; gp++) begin : gen_dt_p
        assign dt_col[gp] = accept_i[gp] && lane_div[gp] && tid_i[gp][gb];
      end
      assign div_tid_pick[gb] = |dt_col;
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_res_win_ff
      if (!rst_ni) reserved_q <= '0;
      else         reserved_q <= RES_WIN'(reserved_next >> 1);
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_div_own_ff
      if (!rst_ni) begin
        div_live_q <= 1'b0;
        div_tid_q  <= '0;
      end else if (div_accept) begin
        div_live_q <= 1'b1;
        div_tid_q  <= div_tid_pick;
      end else if (div_live_q && div_release) begin
        div_live_q <= 1'b0;
      end
    end

//pragma translate_off
    // Window reachability: every supported fixed offset fits.
    initial begin
      assert (RES_WIN > 1 + g6lc_hyp_pkg::hyp_mult_stages(
                  HypCfg, int'(G6LCCfg.MultStages)) &&
              RES_WIN > 1 + int'(HypCfg.AluStages) && RES_WIN > 3)
        else $fatal(1, "g6lc_flu_reserve: RES_WIN=%0d cannot cover offsets",
                    RES_WIN);
    end

    for (genvar p = 0; p < NIP; p++) begin : gen_res_chk
      // An accepted offer implies it was admitted -- the final ack must
      // never resurrect a lane this unit declined.
      property p_accept_implies_admit;
        @(posedge clk_i) disable iff (!rst_ni)
          (accept_i[p] && offer_i[p]) |-> admit_o[p];
      endproperty
      a_accept_implies_admit: assert property (p_accept_implies_admit)
        else $error("g6lc_flu_reserve: accept on port %0d without admit", p);

    end

    // At most one divider owner: a divider accept can only happen against
    // a clear (or this-edge-releasing) claim.
    property p_div_single;
      @(posedge clk_i) disable iff (!rst_ni)
        div_accept |-> (!div_live_q || div_release);
    endproperty
    a_div_single: assert property (p_div_single)
      else $error("g6lc_flu_reserve: second divider admitted while owned");

    // Ownership persists until the release condition -- in particular a
    // high mult_ready before acceptance cannot release it (there is no
    // ready term in div_release).
    property p_div_hold;
      @(posedge clk_i) disable iff (!rst_ni)
        (div_live_q && !div_release && !div_accept) |=> div_live_q;
    endproperty
    a_div_hold: assert property (p_div_hold)
      else $error("g6lc_flu_reserve: divider ownership dropped without release");

    // Retained greedy oracle: replays the serial admission with the old
    // helper calls against the live registered state. Parallel admits
    // must agree bit-for-bit; synthesis excludes the whole block.
    always_ff @(posedge clk_i) begin : flu_oracle
      if (rst_ni) begin
        logic [RES_WIN-1:0] ref_used;
        logic               ref_claim;
        logic [NIP-1:0]     ref_admit, ref_div;
        int unsigned        ref_cyc [NIP];
        ref_used = reserved_q; ref_claim = div_live_q; ref_admit = '0;
        for (int unsigned p = 0; p < NIP; p++) begin
          ref_cyc[p] = ((G6LCCfg.MultiAluWbEn || p != 0) &&
              fu_i[p] == g6lc_core_pkg::ALU &&
              g6lc_ooo_pkg::ooo_lat_class(fu_i[p], op_i[p]) ==
              g6lc_hyp_pkg::LAT_ALU_LOW) ? 0 :
              g6lc_ooo_pkg::ooo_flu_cycles(G6LCCfg, HypCfg, fu_i[p], op_i[p]);
          ref_div[p] = fu_i[p] == g6lc_core_pkg::MULT && ref_cyc[p] == 0;
          a_off_in_win: assert (ref_cyc[p] == 0 || (1 + ref_cyc[p]) < RES_WIN)
            else $error("g6lc_flu_reserve: offset %0d outside RES_WIN=%0d",
                        1 + ref_cyc[p], RES_WIN);
          if (!offer_i[p]) ref_admit[p] = 1'b1;
          else if (ref_div[p]) begin
            ref_admit[p] = !ref_claim && ref_used == '0;
            if (ref_admit[p]) ref_claim = 1'b1;
          end else if (ref_cyc[p] != 0) begin
            ref_admit[p] = !ref_claim && !ref_used[1 + ref_cyc[p]];
            if (ref_admit[p]) ref_used[1 + ref_cyc[p]] = 1'b1;
          end else ref_admit[p] = 1'b1;
          assert (admit_o[p] === ref_admit[p])
            else $error("flu_reserve admit[%0d] parallel != greedy", p);
          assert (lane_mask[p] == ((ref_cyc[p] == 0) ? '0
                  : RES_WIN'(1) << (1 + ref_cyc[p])))
            else $error("flu_reserve mask[%0d] != offset", p);
          assert (lane_div[p] === ref_div[p])
            else $error("flu_reserve div[%0d] identity", p);
        end
      end
    end
//pragma translate_on

  end

endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// C4 CPU producer pause/drain provider, part 1: the AXI4 boundary gate.
//
// Sits on the CPU's single AXI request/response boundary (up_* toward the
// core, dn_* toward the interconnect/memory). When close_i is asserted the
// gate stops accepting NEW AW/AR requests, lets every already-forwarded or
// in-flight transaction run to completion, and then reports closed_o. While
// closed_o is high no downstream AW/AR/W valid may be present and no new
// upstream request can be accepted, so the CPU is physically cut off from the
// bus until close_i falls. B/R responses are owed data and always pass.
//
// Contract (qualified by the axi-gate-formal stage):
//   * AW/AR use a registered commit (aw_commit_q/ar_commit_q + captured
//     header). A downstream valid that has been forwarded is held, payload
//     stable, until the downstream ready handshake — it is never withdrawn,
//     even if close_i asserts mid-handshake. A NEW upstream AW/AR handshake is
//     accepted only while !close_i && !commit_q && !overflow_q.
//   * W beats pass only while w_cnt_q (w_owed = accepted AW - accepted
//     W-last) is nonzero, so W-before-AW is back-pressured. W is owed data for
//     an already-accepted AW and is NOT gated by close_i.
//   * B/R are a pure combinational pass-through in both directions.
//   * wr_cnt/rd_cnt/w_cnt are CntWidth saturating counters (outstanding
//     writes = AW-B, reads = AR-Rlast, w_owed = AW-Wlast). A counter that
//     would exceed its maximum sets sticky overflow_q, which makes closed_o
//     permanently unreachable (fail-closed) and blocks further new AW/AR.
//   * closed_o = close_i && !aw_commit_q && !ar_commit_q && all counters==0
//     && !overflow_q   (combinational; the boundary invariant holds at the
//     same cycle). inflight_o = any counter!=0 || commit_q.
//
// Timing impact: AW/AR gain one capture pipeline stage (registered commit).
// W valid/ready and the B/R pass-through add a single AND (counter-nonzero /
// overflow term) on the ordinary valid/ready path; there is no combinational
// path from a downstream ready to any upstream/downstream valid beyond that
// pass-through AND. No new clock, no latch, async-active-low reset only.
module g6lc_storamic_axi_gate #(
  parameter type req_t = logic,
  parameter type resp_t = logic,
  parameter int unsigned CntWidth = 8
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic close_i,
  output logic closed_o,
  output logic inflight_o,
  input  req_t up_req_i,     // request bundle from the core (AW/W/AR + B/R ready)
  output resp_t up_resp_o,   // response bundle to the core (ready + B/R)
  output req_t dn_req_o,     // request bundle to memory (AW/W/AR + B/R ready)
  input  resp_t dn_resp_i    // response bundle from memory (ready + B/R)
);
  localparam logic [CntWidth-1:0] CNT_MAX = {CntWidth{1'b1}};

  // Registered commit: an accepted upstream AW/AR is captured here and must be
  // presented downstream until the downstream ready accepts it.
  logic aw_commit_q, ar_commit_q;
  req_t aw_hold_q, ar_hold_q;   // captured headers; only .aw / .ar are consumed
  logic [CntWidth-1:0] wr_cnt_q, rd_cnt_q, w_cnt_q;
  // A134 zero/max companion flags so W gating, closed_o, inflight_o, and
  // overflow detection start directly at 0-FO4 flops.
  logic wr_zero_q, wr_max_q, rd_zero_q, rd_max_q, w_zero_q, w_max_q;
  logic overflow_q;

  localparam logic [CntWidth-1:0] CNT_ONE   = {{(CntWidth-1){1'b0}}, 1'b1};
  localparam logic [CntWidth-1:0] CNT_MAXM1 = CNT_MAX - CNT_ONE;

  // ---- channel handshake fires (bypass output struct readback) ----
  logic dn_aw_fire, dn_ar_fire, dn_b_fire, dn_rlast_fire, dn_wlast_fire;
  logic up_aw_rdy_w, up_ar_rdy_w, up_aw_accept, up_ar_accept;

  assign up_aw_rdy_w   = !close_i && !aw_commit_q && !overflow_q;
  assign up_ar_rdy_w   = !close_i && !ar_commit_q && !overflow_q;
  assign dn_aw_fire    = aw_commit_q && dn_resp_i.aw_ready;
  assign dn_ar_fire    = ar_commit_q && dn_resp_i.ar_ready;
  assign dn_b_fire     = dn_resp_i.b_valid && up_req_i.b_ready;
  assign dn_rlast_fire = dn_resp_i.r_valid && up_req_i.r_ready && dn_resp_i.r.last;
  assign dn_wlast_fire = up_req_i.w_valid && !w_zero_q && dn_resp_i.w_ready && up_req_i.w.last;
  assign up_aw_accept  = up_req_i.aw_valid && up_aw_rdy_w;
  assign up_ar_accept  = up_req_i.ar_valid && up_ar_rdy_w;

  wire wr_ovf = dn_aw_fire && wr_max_q;
  wire rd_ovf = dn_ar_fire && rd_max_q;
  wire w_ovf  = dn_aw_fire && w_max_q;

  // ---- separate dn_req_o and up_resp_o pass-through comb blocks ----
  always_comb begin : p_dn_req
    dn_req_o = '0;
    dn_req_o.aw       = aw_hold_q.aw;
    dn_req_o.aw_valid = aw_commit_q;
    dn_req_o.w        = up_req_i.w;
    dn_req_o.w_valid  = up_req_i.w_valid && !w_zero_q;
    dn_req_o.b_ready  = up_req_i.b_ready;
    dn_req_o.ar       = ar_hold_q.ar;
    dn_req_o.ar_valid = ar_commit_q;
    dn_req_o.r_ready  = up_req_i.r_ready;
  end

  always_comb begin : p_up_resp
    up_resp_o = '0;
    up_resp_o.aw_ready = up_aw_rdy_w;
    up_resp_o.ar_ready = up_ar_rdy_w;
    up_resp_o.w_ready  = dn_resp_i.w_ready && !w_zero_q;
    up_resp_o.b_valid  = dn_resp_i.b_valid;
    up_resp_o.b        = dn_resp_i.b;
    up_resp_o.r_valid  = dn_resp_i.r_valid;
    up_resp_o.r        = dn_resp_i.r;
  end

  wire cnts_zero  = wr_zero_q && rd_zero_q && w_zero_q;
  wire gate_clear = !aw_commit_q && !ar_commit_q && !overflow_q;
  assign closed_o   = close_i && gate_clear && cnts_zero;
  assign inflight_o = aw_commit_q || ar_commit_q || !cnts_zero;

  // pragma translate_off
  initial begin
    if (CntWidth < 2) $fatal(1, "STORAMIC_AXI_GATE_CONFIG CntWidth");
  end
  // pragma translate_on

  // H-PT1 isolated domains: AW/AR commit capture, 3 independent counters, overflow.
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_commit
    if (!rst_ni) begin
      aw_commit_q <= 1'b0; ar_commit_q <= 1'b0;
      aw_hold_q   <= '0;   ar_hold_q   <= '0;
    end else begin
      if (up_aw_accept) begin
        aw_commit_q <= 1'b1;
        aw_hold_q   <= up_req_i;
      end else if (dn_aw_fire) begin
        aw_commit_q <= 1'b0;
      end
      if (up_ar_accept) begin
        ar_commit_q <= 1'b1;
        ar_hold_q   <= up_req_i;
      end else if (dn_ar_fire) begin
        ar_commit_q <= 1'b0;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_wr_cnt
    if (!rst_ni) begin
      wr_cnt_q <= '0; wr_zero_q <= 1'b1; wr_max_q <= 1'b0;
    end else unique case ({dn_aw_fire, dn_b_fire})
      2'b10: if (!wr_max_q) begin
        wr_cnt_q <= wr_cnt_q + CNT_ONE;
        wr_zero_q <= 1'b0;
        wr_max_q <= (wr_cnt_q == CNT_MAXM1);
      end
      2'b01: if (!wr_zero_q) begin
        wr_cnt_q <= wr_cnt_q - CNT_ONE;
        wr_zero_q <= (wr_cnt_q == CNT_ONE);
        wr_max_q <= 1'b0;
      end
      2'b11: if (wr_max_q) begin
        wr_cnt_q <= CNT_MAXM1;
        wr_max_q <= 1'b0;
      end
      default: ;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rd_cnt
    if (!rst_ni) begin
      rd_cnt_q <= '0; rd_zero_q <= 1'b1; rd_max_q <= 1'b0;
    end else unique case ({dn_ar_fire, dn_rlast_fire})
      2'b10: if (!rd_max_q) begin
        rd_cnt_q <= rd_cnt_q + CNT_ONE;
        rd_zero_q <= 1'b0;
        rd_max_q <= (rd_cnt_q == CNT_MAXM1);
      end
      2'b01: if (!rd_zero_q) begin
        rd_cnt_q <= rd_cnt_q - CNT_ONE;
        rd_zero_q <= (rd_cnt_q == CNT_ONE);
        rd_max_q <= 1'b0;
      end
      2'b11: if (rd_max_q) begin
        rd_cnt_q <= CNT_MAXM1;
        rd_max_q <= 1'b0;
      end
      default: ;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_w_cnt
    if (!rst_ni) begin
      w_cnt_q <= '0; w_zero_q <= 1'b1; w_max_q <= 1'b0;
    end else unique case ({dn_aw_fire, dn_wlast_fire})
      2'b10: if (!w_max_q) begin
        w_cnt_q <= w_cnt_q + CNT_ONE;
        w_zero_q <= 1'b0;
        w_max_q <= (w_cnt_q == CNT_MAXM1);
      end
      2'b01: if (!w_zero_q) begin
        w_cnt_q <= w_cnt_q - CNT_ONE;
        w_zero_q <= (w_cnt_q == CNT_ONE);
        w_max_q <= 1'b0;
      end
      2'b11: if (w_max_q) begin
        w_cnt_q <= CNT_MAXM1;
        w_max_q <= 1'b0;
      end
      default: ;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ovf
    if (!rst_ni) overflow_q <= 1'b0;
    else if (wr_ovf || rd_ovf || w_ovf) overflow_q <= 1'b1;
  end
endmodule

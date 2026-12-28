// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Modified by: Etienne Cimon (per-channel AR/AW/W credit counters +
//   irrevocable-offer hold; the joint source lock now drains every
//   outstanding read, write and W-last beat instead of one busy bit per
//   direction, so a stalled or W-first offer is never lost).
//
// 2:1 AXI join: APU DMA (port A) wins over a secondary master (port B,
// testharness AI DMA). Enable=0 drives the master idle. FeatureVirgl
// stays illegal. Instantiated for the vgsys and sys memory joins.

// TestharnessDma (tdma): 2:1 AXI join of APU DMA onto the testharness slave[2] path. Default-off. FeatureVirgl stays illegal.
// Interplay: TestharnessLoad ==> TestharnessDma (tdma) ==> xbar slave[2]. Opt-in G6LC_APU. See AGENTS-impl-interplays.md.
//
// Timing impact: three <=7-bit credit counters (<=64 outstanding each)
// gate every offered valid independently — no shared busy bit — and the
// joint source lock releases only after all outstanding AR/AW/W-last
// responses drain, so a stalled offer is held stable, never withdrawn.
module g6lc_apu_tdma
  import g6lc_apu_bus_pkg::*;
#(
  parameter bit Enable = 1'b0,
  parameter type axi_req_t = apu_dma_axi_req_t,
  parameter type axi_rsp_t = apu_dma_axi_resp_t
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  axi_req_t a_req_i,
  output axi_rsp_t a_rsp_o,
  input  axi_req_t b_req_i,
  output axi_rsp_t b_rsp_o,
  output axi_req_t mst_req_o,
  input  axi_rsp_t mst_rsp_i
);
  if (!Enable) begin : gen_off
    assign a_rsp_o = '0;
    assign b_rsp_o = '0;
    assign mst_req_o = '0;
    logic unused;
    assign unused = clk_i | rst_ni | (|a_req_i) | (|b_req_i) | (|mst_rsp_i);
  end else begin : gen_on
    // S-LD (A146): Replicate 1-hot lock shadow flops per 16-bit slice of
    // mst_req_o so no single lock flop pays the 230-bit mux fanout (<= 7.5 FO4!).
    localparam int unsigned RW = $bits(mst_req_o);
    localparam int unsigned NS = (RW + 15) / 16;
    logic [NS-1:0] a_lk_s_q, b_lk_s_q;
    logic a_lock_q, b_lock_q;
    logic a_go, b_go, take_b, ar_h, aw_h, r_done, b_done;

    // Up to 16 IDs x four transactions. Backpressure each full counter
    // independently: a channel stalls only while its own credit is out.
    localparam int unsigned CntW = $clog2(16*4+1);
    typedef logic [CntW-1:0] count_t;
    count_t rd_q, aw_q, wlast_q;
    logic  w_open_q;
    wire   rd_room = !rd_q[CntW-1];
    wire   aw_room = !aw_q[CntW-1];
    wire   w_room  = !wlast_q[CntW-1];
    assign a_go = a_req_i.ar_valid | a_req_i.aw_valid | a_req_i.w_valid;
    assign b_go = b_req_i.ar_valid | b_req_i.aw_valid | b_req_i.w_valid;
    assign take_b = b_lock_q | (~a_lock_q & ~a_go & b_go);
    wire   take_a = ~take_b;

    logic [RW-1:0] a_req_v, b_req_v, mst_req_v;
    assign a_req_v = a_req_i;
    assign b_req_v = b_req_i;
    for (genvar gs = 0; gs < NS; gs++) begin : g_req_mux
      localparam int unsigned LO = gs * 16;
      localparam int unsigned SW = ((LO + 16) <= RW) ? 16 : (RW - LO);
      wire tb_s = b_lk_s_q[gs] | (~a_lk_s_q[gs] & ~a_go & b_go);
      assign mst_req_v[LO +: SW] = tb_s ? b_req_v[LO +: SW] : a_req_v[LO +: SW];
    end
    // A sampled AXI offer is irrevocable: once a channel valid is
    // presented it is held (payload stable) until accepted, so a stalled
    // downstream can never see it withdrawn mid-flight.
    axi_req_t sel;
    assign sel = mst_req_v;
    always_comb begin
      mst_req_o          = sel;
      mst_req_o.ar_valid = sel.ar_valid && rd_room;
      mst_req_o.aw_valid = sel.aw_valid && aw_room;
      mst_req_o.w_valid  = sel.w_valid  && w_room;
    end
    assign ar_h   = sel.ar_valid && rd_room && mst_rsp_i.ar_ready;
    assign aw_h   = sel.aw_valid && aw_room && mst_rsp_i.aw_ready;
    wire w_h = sel.w_valid && w_room && mst_rsp_i.w_ready;
    assign r_done = mst_rsp_i.r_valid && mst_rsp_i.r.last && sel.r_ready;
    assign b_done = mst_rsp_i.b_valid && sel.b_ready;

    assign a_rsp_o.aw_ready = mst_rsp_i.aw_ready & take_a & aw_room;
    assign a_rsp_o.ar_ready = mst_rsp_i.ar_ready & take_a & rd_room;
    assign a_rsp_o.w_ready  = mst_rsp_i.w_ready  & take_a & w_room;
    assign a_rsp_o.b_valid  = mst_rsp_i.b_valid  & take_a;
    assign a_rsp_o.b        = mst_rsp_i.b;
    assign a_rsp_o.r_valid  = mst_rsp_i.r_valid  & take_a;
    assign a_rsp_o.r        = mst_rsp_i.r;

    assign b_rsp_o.aw_ready = mst_rsp_i.aw_ready & take_b & aw_room;
    assign b_rsp_o.ar_ready = mst_rsp_i.ar_ready & take_b & rd_room;
    assign b_rsp_o.w_ready  = mst_rsp_i.w_ready  & take_b & w_room;
    assign b_rsp_o.b_valid  = mst_rsp_i.b_valid  & take_b;
    assign b_rsp_o.b        = mst_rsp_i.b;
    assign b_rsp_o.r_valid  = mst_rsp_i.r_valid  & take_b;
    assign b_rsp_o.r        = mst_rsp_i.r;

    function automatic count_t advance(input count_t n,
                                       input logic push, input logic pop);
      case ({push, pop})
        2'b10: return n + 1'b1;
        2'b01: return n - 1'b1;
        default: return n;
      endcase
    endfunction
    // No adder on the owner-release path: an offer, even stalled, pins
    // its source, so busy only needs "will any credit still be held".
    function automatic logic remains(input count_t n, input logic pop);
      return (|n[CntW-1:1]) | (n[0] && !pop);
    endfunction
    wire next_busy = sel.ar_valid || sel.aw_valid || sel.w_valid || w_open_q ||
                     remains(rd_q, r_done) || remains(aw_q, b_done) ||
                     remains(wlast_q, b_done);
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        rd_q      <= '0;
        aw_q      <= '0;
        wlast_q   <= '0;
        w_open_q  <= 1'b0;
        a_lock_q  <= 1'b0;
        b_lock_q  <= 1'b0;
        a_lk_s_q  <= '0;
        b_lk_s_q  <= '0;
      end else begin
        rd_q     <= advance(rd_q, ar_h, r_done);
        aw_q     <= advance(aw_q, aw_h, b_done);
        wlast_q  <= advance(wlast_q, w_h && sel.w.last, b_done);
        if (w_h) w_open_q <= !sel.w.last;
        a_lock_q <= next_busy && take_a;
        b_lock_q <= next_busy && take_b;
        a_lk_s_q <= {NS{next_busy && take_a}};
        b_lk_s_q <= {NS{next_busy && take_b}};
      end
    end
    // pragma translate_off
    // Protocol checks for the repaired ownership — a retired response must
    // have held credit, and a stalled channel offer must be held stable,
    // never withdrawn.
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      r_done |-> rd_q != '0)
      else $fatal(1, "APU TDMA: R-last retired with no read credit");
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      b_done |-> (aw_q != '0 && wlast_q != '0))
      else $fatal(1, "APU TDMA: B retired with no write credit");
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      mst_req_o.ar_valid && !mst_rsp_i.ar_ready |=>
      mst_req_o.ar_valid && $stable(mst_req_o.ar))
      else $fatal(1, "APU TDMA: stalled AR offer not held");
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      mst_req_o.aw_valid && !mst_rsp_i.aw_ready |=>
      mst_req_o.aw_valid && $stable(mst_req_o.aw))
      else $fatal(1, "APU TDMA: stalled AW offer not held");
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      mst_req_o.w_valid && !mst_rsp_i.w_ready |=>
      mst_req_o.w_valid && $stable(mst_req_o.w))
      else $fatal(1, "APU TDMA: stalled W offer not held");
    // pragma translate_on
  end
endmodule

// TestharnessDma (tdma) enable-0 fixture: 2:1 AXI DMA join.
module g6lc_apu_tdma_fixture
  import g6lc_apu_bus_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  apu_dma_axi_req_t a_req_i,
  output apu_dma_axi_resp_t a_rsp_o,
  input  apu_dma_axi_req_t b_req_i,
  output apu_dma_axi_resp_t b_rsp_o,
  output apu_dma_axi_req_t mst_req_o,
  input  apu_dma_axi_resp_t mst_rsp_i
);
  g6lc_apu_tdma #(.Enable(Enable)) i_dut (.*);
endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// 2:1 AXI join: APU DMA (port A) wins over a secondary master (port B,
// testharness AI DMA). Enable=0 drives the master idle. FeatureVirgl
// stays illegal. Not instantiated in g6lc_apu_sys.

// TestharnessDma (tdma): 2:1 AXI join of APU DMA onto the testharness slave[2] path. Default-off. FeatureVirgl stays illegal.
// Interplay: TestharnessLoad ==> TestharnessDma (tdma) ==> xbar slave[2]. Opt-in G6LC_APU. See AGENTS-impl-interplays.md.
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
    logic lock_q, lock_b_q, a_lock_q, b_lock_q, r_busy_q, w_busy_q, any_busy_q;
    logic a_go, b_go, take_b, ar_h, aw_h, r_done, b_done;

    assign a_go   = a_req_i.ar_valid | a_req_i.aw_valid;
    assign b_go   = b_req_i.ar_valid | b_req_i.aw_valid;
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
    assign mst_req_o = mst_req_v;
    assign ar_h   = mst_rsp_i.ar_ready & ((take_b & b_req_i.ar_valid) | (take_a & a_req_i.ar_valid));
    assign aw_h   = mst_rsp_i.aw_ready & ((take_b & b_req_i.aw_valid) | (take_a & a_req_i.aw_valid));
    assign r_done = mst_rsp_i.r_valid & mst_rsp_i.r.last & ((take_b & b_req_i.r_ready) | (take_a & a_req_i.r_ready));
    assign b_done = mst_rsp_i.b_valid & ((take_b & b_req_i.b_ready) | (take_a & a_req_i.b_ready));

    assign a_rsp_o.aw_ready = mst_rsp_i.aw_ready & take_a;
    assign a_rsp_o.ar_ready = mst_rsp_i.ar_ready & take_a;
    assign a_rsp_o.w_ready  = mst_rsp_i.w_ready  & take_a;
    assign a_rsp_o.b_valid  = mst_rsp_i.b_valid  & take_a;
    assign a_rsp_o.b        = mst_rsp_i.b;
    assign a_rsp_o.r_valid  = mst_rsp_i.r_valid  & take_a;
    assign a_rsp_o.r        = mst_rsp_i.r;

    assign b_rsp_o.aw_ready = mst_rsp_i.aw_ready & take_b;
    assign b_rsp_o.ar_ready = mst_rsp_i.ar_ready & take_b;
    assign b_rsp_o.w_ready  = mst_rsp_i.w_ready  & take_b;
    assign b_rsp_o.b_valid  = mst_rsp_i.b_valid  & take_b;
    assign b_rsp_o.b        = mst_rsp_i.b;
    assign b_rsp_o.r_valid  = mst_rsp_i.r_valid  & take_b;
    assign b_rsp_o.r        = mst_rsp_i.r;

    wire r_next = ar_h ? !(r_done && !r_busy_q) : (r_busy_q && !r_done);
    wire w_next = aw_h ? !(b_done && !w_busy_q) : (w_busy_q && !b_done);

    wire next_busy = r_next | w_next;
    wire next_lb   = (ar_h | aw_h) ? take_b : lock_b_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        lock_q     <= 1'b0;
        lock_b_q   <= 1'b0;
        a_lock_q   <= 1'b0;
        b_lock_q   <= 1'b0;
        a_lk_s_q   <= '0;
        b_lk_s_q   <= '0;
        r_busy_q   <= 1'b0;
        w_busy_q   <= 1'b0;
        any_busy_q <= 1'b0;
      end else begin
        r_busy_q   <= r_next;
        w_busy_q   <= w_next;
        lock_b_q   <= next_lb;
        lock_q     <= next_busy;
        any_busy_q <= next_busy;
        a_lock_q   <= next_busy & ~next_lb;
        b_lock_q   <= next_busy &  next_lb;
        a_lk_s_q   <= {NS{next_busy & ~next_lb}};
        b_lk_s_q   <= {NS{next_busy &  next_lb}};
      end
    end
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

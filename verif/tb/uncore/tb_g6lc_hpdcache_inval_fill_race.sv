// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Isolated Verilator --assert test for the HPDCACHE_WT per-ID in-flight nline
// fill-vs-inval hazard guard (g6lc_hpdcache_subsystem / cva6_hpdcache_subsystem):
//   1. In-flight cacheable read miss for nline X holds off inval_ready_o for
//      nline X until axi_rresp_last completes into HPDCACHE's refill FIFO,
//      guaranteeing REFILL_INVAL is injected strictly AFTER the stale fill.
//   2. In-flight cacheable read miss for nline Y != X does NOT stall inval for X
//      (zero false backpressure / deadlock-free under inclusive L3 victims).
//   3. In-flight uncached read for nline X is not tracked and does not stall.

module tb_g6lc_hpdcache_inval_fill_race;
  localparam int unsigned NLINE_W     = 28;
  localparam int unsigned ID_W        = 4;
  localparam int unsigned RD_ID_SLOTS = 1 << ID_W;
  typedef logic [NLINE_W-1:0] nline_t;
  typedef logic [ID_W-1:0]    id_t;

  logic clk = 1'b0, rst_n = 1'b0;
  always #5 clk = ~clk;

  logic   rd_req_v = 1'b0, rd_req_rdy = 1'b1, rd_req_cacheable = 1'b1;
  id_t    rd_req_id = '0;
  nline_t rd_req_nline = '0;

  logic   axi_r_v = 1'b0, dcache_r_rdy = 1'b1, axi_r_last = 1'b0;
  id_t    axi_r_id = '0;

  logic   inval_v = 1'b0, inval_rdy;
  nline_t inval_nline = '0;

  logic   inv_inject, inv_evt_inj, inv_evt_bp, inval_retain_rdy;
  nline_t ext_inv_nline_q;
  wire    axi_r_rdy = dcache_r_rdy & ~inv_inject;

  // Exact per-ID in-flight tracker mirror from cva6/g6lc_hpdcache_subsystem.sv
  logic [RD_ID_SLOTS-1:0] rd_trk_v_q, rd_trk_hit;
  nline_t                 rd_trk_nline_q [RD_ID_SLOTS];
  wire rd_trk_alloc = rd_req_v && rd_req_rdy && rd_req_cacheable;
  wire rd_trk_free  = axi_r_v && axi_r_rdy && axi_r_last;

  for (genvar gi = 0; gi < RD_ID_SLOTS; gi++) begin : gen_rd_inval_trk
    wire alloc_hit = rd_trk_alloc && (rd_req_id == id_t'(gi));
    wire free_hit  = rd_trk_free  && (axi_r_id  == id_t'(gi));
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        rd_trk_v_q[gi]     <= 1'b0;
        rd_trk_nline_q[gi] <= '0;
      end else if (alloc_hit) begin
        rd_trk_v_q[gi]     <= 1'b1;
        rd_trk_nline_q[gi] <= rd_req_nline;
      end else if (free_hit) begin
        rd_trk_v_q[gi] <= 1'b0;
      end
    end
    assign rd_trk_hit[gi] = rd_trk_v_q[gi] && (rd_trk_nline_q[gi] == inval_nline);
  end

  wire inval_rd_hazard = |rd_trk_hit;
  assign inval_rdy = inval_retain_rdy & ~inval_rd_hazard;

  g6lc_inval_retain #(
      .nline_t(nline_t),
      .DEPTH  (1)
  ) u_retain (
      .clk_i              (clk),
      .rst_ni             (rst_n),
      .inval_valid_i      (inval_v & ~inval_rd_hazard),
      .inval_nline_i      (inval_nline),
      .inval_ready_o      (inval_retain_rdy),
      .resp_valid_i       (axi_r_v),
      .resp_ready_i       (dcache_r_rdy),
      .inject_o           (inv_inject),
      .inject_nline_o     (ext_inv_nline_q),
      .evt_injected_o     (inv_evt_inj),
      .evt_backpressured_o(inv_evt_bp)
  );

  // Record exact order of refill completion vs REFILL_INVAL injection into HPDCACHE
  int refill_seq = 0, inval_seq = 0, seq = 0;
  always_ff @(posedge clk) if (rst_n) begin
    seq <= seq + 1;
    if (axi_r_v && axi_r_rdy && axi_r_last && axi_r_id == 4'd3) refill_seq <= seq;
    if (inv_inject && dcache_r_rdy && ext_inv_nline_q == 28'h0802_010) inval_seq <= seq;
  end

  initial begin
    repeat (3) @(posedge clk);
    rst_n = 1'b1;

    // Case 1: Cacheable miss on id=3 for nline X=0x0802010
    @(negedge clk);
    rd_req_v = 1'b1; rd_req_cacheable = 1'b1; rd_req_id = 4'd3; rd_req_nline = 28'h0802_010;
    @(posedge clk);
    @(negedge clk);
    rd_req_v = 1'b0;

    // DMA inval arrives for DIFFERENT nline Y=0x0802099 -> must NOT stall (Case 2)
    inval_v = 1'b1; inval_nline = 28'h0802_099;
    #1;
    assert (inval_rdy === 1'b1) else $fatal(1, "CASE 2 FAIL: unrelated nline stalled!");
    @(posedge clk);
    @(negedge clk);
    inval_v = 1'b0;
    @(posedge clk); // drains Y injection

    // Now DMA inval arrives for MATCHING nline X=0x0802010 -> MUST stall until AXI R last!
    @(negedge clk);
    inval_v = 1'b1; inval_nline = 28'h0802_010;
    #1;
    assert (inval_rdy === 1'b0) else $fatal(1, "CASE 1 FAIL: accepted inval while stale fill in flight!");
    @(posedge clk);
    #1;
    assert (inval_rdy === 1'b0) else $fatal(1, "CASE 1 FAIL: accepted inval before R last!");

    // Beat 0 (last=0) of id=3 arrives -> still in flight, must STILL stall!
    @(negedge clk);
    axi_r_v = 1'b1; axi_r_id = 4'd3; axi_r_last = 1'b0;
    #1;
    assert (inval_rdy === 1'b0) else $fatal(1, "CASE 1 FAIL: released on non-last beat!");
    @(posedge clk);

    // Beat 1 (last=1) of id=3 enters HPDCACHE refill FIFO
    @(negedge clk);
    axi_r_v = 1'b1; axi_r_id = 4'd3; axi_r_last = 1'b1;
    @(posedge clk);

    // Next cycle: rd_trk_v_q[3] is clear -> inval accepted!
    @(negedge clk);
    axi_r_v = 1'b0; axi_r_last = 1'b0;
    #1;
    assert (inval_rdy === 1'b1) else $fatal(1, "CASE 1 FAIL: inval not released after R last!");
    @(posedge clk);
    @(negedge clk);
    inval_v = 1'b0;
    repeat (3) @(posedge clk);

    assert (refill_seq > 0 && inval_seq > refill_seq)
      else $fatal(1, "ORDER FAIL: refill_seq=%0d inval_seq=%0d", refill_seq, inval_seq);

    // Case 3: Uncached read for nline Z=0x0802055 must NOT stall inval for Z
    @(negedge clk);
    rd_req_v = 1'b1; rd_req_cacheable = 1'b0; rd_req_id = 4'd5; rd_req_nline = 28'h0802_055;
    @(posedge clk);
    @(negedge clk);
    rd_req_v = 1'b0; inval_v = 1'b1; inval_nline = 28'h0802_055;
    #1;
    assert (inval_rdy === 1'b1) else $fatal(1, "CASE 3 FAIL: uncached read stalled inval!");
    @(posedge clk);
    $display("PASS tb_g6lc_hpdcache_inval_fill_race refill_seq=%0d inval_seq=%0d (Cases 1-3 exact!)",
             refill_seq, inval_seq);
    $finish;
  end
endmodule

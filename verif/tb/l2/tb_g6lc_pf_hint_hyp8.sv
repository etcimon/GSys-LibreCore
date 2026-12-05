// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Isolated cache-prefetch provenance-hint leaf. AXI user bit 0 is the
// hop-by-hop prefetch hint inside the cache hierarchy:
//   * hinted demand misses must not train the local stream prefetcher;
//   * a locally generated prefetch fill must emit the hint downstream;
//   * ordinary demand fills must not emit the hint.
//
// PASS token: PASS tb_g6lc_pf_hint_hyp8
module tb_g6lc_pf_hint_hyp8;
  import g6lc_l3_pkg::*;

  localparam int unsigned AW = 64;
  localparam int unsigned DW = 64;
  localparam int unsigned IDW = 4;
  localparam int unsigned SET_ASSOC = 16;
  localparam int unsigned NUM_SETS  = 8;
  localparam int unsigned BYTE_SIZE = NUM_SETS * SET_ASSOC * 64;

  typedef struct packed {
    logic [IDW-1:0] id; logic [AW-1:0] addr; logic [7:0] len; logic [2:0] size;
    axi_pkg::burst_t burst; logic lock; axi_pkg::cache_t cache; axi_pkg::prot_t prot;
    axi_pkg::qos_t qos; axi_pkg::region_t region; axi_pkg::atop_t atop; logic user;
  } aw_t;
  typedef struct packed {
    logic [DW-1:0] data; logic [DW/8-1:0] strb; logic last; logic user;
  } w_t;
  typedef struct packed {
    logic [IDW-1:0] id; axi_pkg::resp_t resp; logic user;
  } b_t;
  typedef struct packed {
    logic [IDW-1:0] id; logic [AW-1:0] addr; logic [7:0] len; logic [2:0] size;
    axi_pkg::burst_t burst; logic lock; axi_pkg::cache_t cache; axi_pkg::prot_t prot;
    axi_pkg::qos_t qos; axi_pkg::region_t region; logic user;
  } ar_t;
  typedef struct packed {
    logic [IDW-1:0] id; logic [DW-1:0] data; axi_pkg::resp_t resp; logic last; logic user;
  } r_t;
  typedef struct packed {
    aw_t aw; logic aw_valid; w_t w; logic w_valid; logic b_ready;
    ar_t ar; logic ar_valid; logic r_ready;
  } req_t;
  typedef struct packed {
    logic aw_ready; logic w_ready; b_t b; logic b_valid;
    logic ar_ready; r_t r; logic r_valid;
  } resp_t;

  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;
  task tick(); @(posedge clk); #1; endtask

  req_t  slv_req = '0, mst_req;
  resp_t slv_resp, mst_resp = '0;
  logic  l3_hit, l3_miss, pf_iss, pf_use, pf_drp;

  g6lc_l3_top #(
      .Enable(1'b1), .RR_EN(1'b1), .TAG_SRAM(1'b1),
      .WRITE_UPDATE(1'b1), .POSTED_WRITES(1'b1),
      .WTRK_DEPTH(4), .RDTRK_DEPTH(4),
      .PF_EN(1'b1), .PF_STREAMS(4), .PF_DISTANCE(4), .PF_STRIDE(1'b1),
      .PF_MSHR_RESERVE(1), .PF_MAX_OUT(4), .PF_QUIET(2),
      .PF_EVICT_OK(1'b1), .BYTE_SIZE(BYTE_SIZE), .SET_ASSOC(SET_ASSOC),
      .LINE_WIDTH(512), .MSHR_DEPTH(4), .DATA_BANKS(4),
      .AXI_ADDR_WIDTH(AW), .AXI_DATA_WIDTH(DW), .AXI_ID_WIDTH(IDW),
      .axi_req_t(req_t), .axi_resp_t(resp_t)
  ) dut (
      .clk_i(clk), .rst_ni(rst_n),
      .slv_req_i(slv_req), .slv_resp_o(slv_resp),
      .mst_req_o(mst_req), .mst_resp_i(mst_resp),
      .l3_hit_o(l3_hit), .l3_miss_o(l3_miss), .l3_bypass_o(),
      .l3_selfinv_hit_o(), .l3_wupdate_o(), .l3_wtrk_full_o(),
      .l3_wtrk_line_hold_o(), .l3_pf_issue_o(pf_iss),
      .l3_pf_useful_o(pf_use), .l3_pf_drop_o(pf_drp),
      .l3_hold_r1_o(), .l3_hold_r1_wu_o(), .l3_hold_r2_o(),
      .l3_posted_o(), .l3_rdtrk_o(), .l3_posted_hold_o(),
      .l3_evict_valid_o(), .l3_evict_addr_o(), .l3_evict_ready_i(1'b1),
      .l3_write_idle_o(), .l3_back_inval_valid_i(1'b0),
      .l3_back_inval_addr_i('0), .l3_back_inval_ready_o(),
      .l3_quiesce_i(1'b0), .l3_block_slv_i(1'b0), .l3_idle_o(),
      .l3_inval_all_i(1'b0), .l3_inval_all_done_o()
  );

  logic r_act = 0;
  logic [IDW-1:0] r_id = '0;
  logic [AW-1:0]  r_addr = '0;
  logic [7:0]     r_cnt = '0, r_len = '0;

  always_comb begin
    mst_resp          = '0;
    mst_resp.ar_ready = !r_act;
    mst_resp.aw_ready = 1'b1;
    mst_resp.w_ready  = 1'b1;
    mst_resp.r_valid  = r_act;
    mst_resp.r.id     = r_id;
    mst_resp.r.resp   = axi_pkg::RESP_OKAY;
    mst_resp.r.last   = (r_cnt == r_len);
    mst_resp.r.data   = 64'hD500_0000_0000_0000 | (r_addr + {53'd0, r_cnt, 3'd0});
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      r_act <= 0;
      r_cnt <= '0;
    end else if (!r_act && mst_req.ar_valid) begin
      r_act <= 1; r_id <= mst_req.ar.id; r_addr <= mst_req.ar.addr;
      r_len <= mst_req.ar.len; r_cnt <= '0;
    end else if (r_act && mst_req.r_ready) begin
      if (r_cnt == r_len) r_act <= 0;
      else r_cnt <= r_cnt + 1;
    end
  end

  int unsigned ar_fire_n = 0, r_fire_n = 0;
  logic [63:0] last_rdata = '0;
  int unsigned iss_n = 0;
  bit phase_b = 0;
  logic [63:0] phase_base = '0;
  int unsigned b_demand_hinted = 0, b_pf_hinted = 0, b_pf_unhinted = 0;

  always @(posedge clk) if (rst_n) begin
    if (pf_iss) iss_n <= iss_n + 1;
    if (slv_req.ar_valid && slv_resp.ar_ready) ar_fire_n <= ar_fire_n + 1;
    if (slv_resp.r_valid && slv_req.r_ready) begin
      r_fire_n <= r_fire_n + 1;
      last_rdata <= slv_resp.r.data;
    end
    if (mst_req.ar_valid && mst_resp.ar_ready && phase_b) begin
      if (mst_req.ar.addr < phase_base + 64'd256) begin
        if (mst_req.ar.user) b_demand_hinted <= b_demand_hinted + 1;
      end else begin
        if (mst_req.ar.user) b_pf_hinted <= b_pf_hinted + 1;
        else b_pf_unhinted <= b_pf_unhinted + 1;
      end
    end
  end

  task automatic do_read(input logic [63:0] addr, input logic hint);
    slv_req = '0;
    slv_req.ar_valid = 1'b1;
    slv_req.ar.id    = 4'd1;
    slv_req.ar.addr  = addr;
    slv_req.ar.len   = 8'd0;
    slv_req.ar.size  = 3'd3;
    slv_req.ar.burst = axi_pkg::BURST_INCR;
    slv_req.ar.cache = 4'b1111;
    slv_req.ar.user  = hint;
    slv_req.r_ready  = 1'b1;
    slv_req.b_ready  = 1'b1;
    begin
      int unsigned af0, rf0;
      af0 = ar_fire_n; rf0 = r_fire_n;
      while (ar_fire_n == af0) tick();
      slv_req.ar_valid = 1'b0;
      while (r_fire_n == rf0) tick();
      tick();
    end
  endtask

  task automatic reset_dut();
    rst_n = 1'b0;
    slv_req = '0;
    slv_req.r_ready = 1'b1;
    slv_req.b_ready = 1'b1;
    repeat (4) tick();
    rst_n = 1'b1;
    repeat (2) tick();
  endtask

  initial begin
    slv_req.r_ready = 1'b1;
    slv_req.b_ready = 1'b1;
    reset_dut();

    // A hinted sequence that would train the stream engine as ordinary
    // demand must produce no prefetch issue at all.
    phase_base = 64'h0000_0000_8010_1000;
    for (int i = 0; i < 6; i++)
      do_read(phase_base + 64'(i * 64), 1'b1);
    repeat (160) tick();
    if (iss_n != 0)
      $fatal(1, "PF_HINT_TRAIN_ISS iss=%0d", iss_n);

    // Reset stream/MSHR state. Ordinary demand must train and prefetch;
    // generated lookahead fills carry the hint while demand fills do not.
    reset_dut();
    iss_n = 0;
    phase_b = 1'b1;
    phase_base = 64'h0000_0000_8010_2000;
    for (int i = 0; i < 4; i++)
      do_read(phase_base + 64'(i * 64), 1'b0);
    repeat (220) tick();
    if (iss_n == 0)
      $fatal(1, "PF_HINT_CONTROL_NOISS");
    if (b_demand_hinted != 0)
      $fatal(1, "PF_HINT_DEMAND_MARKED n=%0d", b_demand_hinted);
    if (b_pf_hinted == 0)
      $fatal(1, "PF_HINT_NO_PF_MARK iss=%0d", iss_n);
    if (b_pf_unhinted != 0)
      $fatal(1, "PF_HINT_PF_UNMARKED n=%0d", b_pf_unhinted);

    $display("PF_HINT_RES iss=%0d demand_hinted=%0d pf_hinted=%0d pf_unhinted=%0d",
             iss_n, b_demand_hinted, b_pf_hinted, b_pf_unhinted);
    $display("PASS tb_g6lc_pf_hint_hyp8");
    $finish;
  end
endmodule

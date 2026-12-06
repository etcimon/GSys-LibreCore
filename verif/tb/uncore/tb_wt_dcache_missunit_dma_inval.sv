// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Isolated Verilator --assert test verifying that wt_dcache_missunit enables
// COH_VALIDATE on single-core (NrCores==1) systems with external DMA/CMO/LLC
// invalidation producers (L2CmoEn, L3InclusiveEn, StoramicIoEn, AiCfg.DmaInvalEn,
// or G6LC_NET):
//   Case 1 (Fill-vs-Inval): a DMA DCACHE_INV_REQ arriving while a cacheable
//     read miss is in flight MUST kill cache installation (wr_vld_bits_o == 0)
//     when the pre-DMA DCACHE_LOAD_ACK returns.
//   Case 2 (Flush-vs-Inval): a DMA DCACHE_INV_REQ arriving during FLUSH MUST
//     win wr_cl_idx_o rather than being dropped behind flush_en.

module tb_wt_dcache_missunit_dma_inval;
  import config_pkg::*;
  import g6lc_core_pkg::*;
  import wt_cache_pkg::*;

  function automatic g6lc_cfg_t make_cfg();
    g6lc_cfg_t c = build_config_pkg::build_config(g6lc_config_pkg::g6lc_cfg);
    c.NrCores   = 1;
    c.CohPolicy = COH_WRITE_INVAL;
    c.L2En      = 1'b1;
    c.L2CmoEn   = 1'b1;
    return c;
  endfunction

  localparam g6lc_cfg_t Cfg = make_cfg();
  localparam int unsigned CL_IDX_W = Cfg.DCACHE_INDEX_WIDTH - Cfg.DCACHE_OFFSET_WIDTH;
  localparam int unsigned NP = 4;

  typedef struct packed {
    wt_cache_pkg::dcache_out_t rtype;
    logic [2:0] size;
    logic [2:0] data_prot;
    logic [Cfg.DCACHE_SET_ASSOC-1:0] way;
    logic [Cfg.PLEN-1:0] paddr;
    logic [Cfg.XLEN-1:0] data;
    logic [Cfg.DCACHE_USER_WIDTH-1:0] user;
    logic nc;
    logic [Cfg.MEM_TID_WIDTH-1:0] tid;
    g6lc_core_pkg::amo_t amo_op;
  } dcache_req_t;

  typedef struct packed {
    logic vld;
    logic all;
    logic [Cfg.DCACHE_INDEX_WIDTH-1:0] idx;
    logic [Cfg.DCACHE_SET_ASSOC-1:0] way;
  } dcache_inval_t;

  typedef struct packed {
    wt_cache_pkg::dcache_in_t rtype;
    logic [Cfg.DCACHE_LINE_WIDTH-1:0] data;
    logic [Cfg.DCACHE_USER_LINE_WIDTH-1:0] user;
    dcache_inval_t inv;
    logic [Cfg.MEM_TID_WIDTH-1:0] tid;
  } dcache_rtrn_t;

  logic clk = 1'b0, rst_n = 1'b0;
  always #5 clk = ~clk;

  logic enable_i = 1'b1, flush_i = 1'b0, flush_ack_o, miss_o, cache_en_o;
  amo_req_t amo_req_i = '0;
  amo_resp_t amo_resp_o;
  logic [NP-1:0] miss_req_i = '0, miss_ack_o, miss_nc_i = '0, miss_we_i = '0;
  logic [NP-1:0] miss_replay_o, miss_rtrn_vld_o;
  logic [NP-1:0][2:0] miss_prot_i = '0, miss_size_i = '0;
  logic [NP-1:0][Cfg.XLEN-1:0] miss_wdata_i = '0;
  logic [NP-1:0][Cfg.DCACHE_USER_WIDTH-1:0] miss_wuser_i = '0;
  logic [NP-1:0][Cfg.PLEN-1:0] miss_paddr_i = '0;
  logic [NP-1:0][Cfg.DCACHE_SET_ASSOC-1:0] miss_vld_bits_i = '0;
  logic [NP-1:0][Cfg.MEM_TID_WIDTH-1:0] miss_id_i = '0;
  logic [Cfg.MEM_TID_WIDTH-1:0] miss_rtrn_id_o;
  logic [Cfg.DCACHE_MAX_TX-1:0][Cfg.PLEN-1:0] tx_paddr_i = '0;
  logic [Cfg.DCACHE_MAX_TX-1:0] tx_vld_i = '0;

  logic wr_cl_vld_o, wr_cl_nc_o;
  logic [Cfg.DCACHE_SET_ASSOC-1:0] wr_cl_we_o, wr_vld_bits_o;
  logic [Cfg.DCACHE_TAG_WIDTH-1:0] wr_cl_tag_o;
  logic [CL_IDX_W-1:0] wr_cl_idx_o;
  logic [Cfg.DCACHE_OFFSET_WIDTH-1:0] wr_cl_off_o;
  logic [Cfg.DCACHE_LINE_WIDTH-1:0] wr_cl_data_o;
  logic [Cfg.DCACHE_USER_LINE_WIDTH-1:0] wr_cl_user_o;
  logic [Cfg.DCACHE_LINE_WIDTH/8-1:0] wr_cl_data_be_o;

  logic mem_rtrn_vld_i = 1'b0, mem_data_req_o, mem_data_ack_i = 1'b1;
  dcache_rtrn_t mem_rtrn_i = '0;
  dcache_req_t mem_data_o;

  wt_dcache_missunit #(
      .G6LCCfg(Cfg),
      .DCACHE_CL_IDX_WIDTH(CL_IDX_W),
      .dcache_req_t(dcache_req_t),
      .dcache_rtrn_t(dcache_rtrn_t),
      .NumPorts(NP)
  ) dut (
      .clk_i(clk), .rst_ni(rst_n),
      .enable_i(enable_i), .flush_i(flush_i), .flush_ack_o(flush_ack_o),
      .miss_o(miss_o), .wbuffer_empty_i(1'b1), .cache_en_o(cache_en_o),
      .amo_req_i(amo_req_i), .amo_resp_o(amo_resp_o), .mbe_i(1'b0),
      .miss_req_i(miss_req_i), .miss_ack_o(miss_ack_o), .miss_nc_i(miss_nc_i),
      .miss_prot_i(miss_prot_i), .miss_we_i(miss_we_i), .miss_wdata_i(miss_wdata_i),
      .miss_wuser_i(miss_wuser_i), .miss_paddr_i(miss_paddr_i),
      .miss_vld_bits_i(miss_vld_bits_i), .miss_size_i(miss_size_i), .miss_id_i(miss_id_i),
      .miss_replay_o(miss_replay_o), .miss_rtrn_vld_o(miss_rtrn_vld_o),
      .miss_rtrn_id_o(miss_rtrn_id_o),
      .tx_paddr_i(tx_paddr_i), .tx_vld_i(tx_vld_i),
      .wr_cl_vld_o(wr_cl_vld_o), .wr_cl_nc_o(wr_cl_nc_o),
      .wr_cl_we_o(wr_cl_we_o), .wr_cl_tag_o(wr_cl_tag_o), .wr_cl_idx_o(wr_cl_idx_o),
      .wr_cl_off_o(wr_cl_off_o), .wr_cl_data_o(wr_cl_data_o), .wr_cl_user_o(wr_cl_user_o),
      .wr_cl_data_be_o(wr_cl_data_be_o), .wr_vld_bits_o(wr_vld_bits_o),
      .mem_rtrn_vld_i(mem_rtrn_vld_i), .mem_rtrn_i(mem_rtrn_i),
      .mem_data_req_o(mem_data_req_o), .mem_data_ack_i(mem_data_ack_i), .mem_data_o(mem_data_o)
  );

  initial begin
    repeat (3) @(posedge clk);
    rst_n = 1'b1;
    for (int i = 0; i < 600; i++) begin
      @(posedge clk); #1;
      if (cache_en_o) break;
    end
    assert (cache_en_o) else $fatal(1, "CACHE NEVER ENABLED");

    // Case 1: Fill-vs-Inval race on 1-core G6LC_NET / L2CmoEn
    @(negedge clk);
    miss_req_i[0]   = 1'b1;
    miss_nc_i[0]    = 1'b0;
    miss_paddr_i[0] = Cfg.PLEN'(64'h8020_0050);
    miss_size_i[0]  = 3'd3;
    @(posedge clk); #1;
    assert (miss_ack_o[0]) else $fatal(1, "MISS NOT ACCEPTED");
    @(negedge clk);
    miss_req_i[0] = 1'b0;

    @(posedge clk);
    @(negedge clk);
    mem_rtrn_vld_i     = 1'b1;
    mem_rtrn_i         = '0;
    mem_rtrn_i.rtype   = DCACHE_INV_REQ;
    mem_rtrn_i.inv.all = 1'b1;
    mem_rtrn_i.inv.idx = Cfg.DCACHE_INDEX_WIDTH'(64'h50);
    @(posedge clk);
    @(negedge clk);
    mem_rtrn_vld_i = 1'b0;

    @(posedge clk);
    @(negedge clk);
    mem_rtrn_vld_i   = 1'b1;
    mem_rtrn_i       = '0;
    mem_rtrn_i.rtype = DCACHE_LOAD_ACK;
    mem_rtrn_i.data  = {4{32'hDEAD_BEEF}};
    #1;
    assert (miss_rtrn_vld_o[0]) else $fatal(1, "LOAD ACK NOT FORWARDED");
    assert (wr_vld_bits_o == '0 && wr_cl_data_be_o == '0)
      else $fatal(1, "STALE PRE-DMA LINE INSTALLED INTO 1-CORE L1 D$! wr_vld=%b be=%h",
                  wr_vld_bits_o, wr_cl_data_be_o);
    @(posedge clk);
    @(negedge clk);
    mem_rtrn_vld_i = 1'b0;

    // Case 2: Flush-vs-Inval race
    flush_i = 1'b1;
    @(posedge clk);
    @(negedge clk);
    flush_i = 1'b0;
    @(posedge clk);
    @(negedge clk);
    mem_rtrn_vld_i     = 1'b1;
    mem_rtrn_i         = '0;
    mem_rtrn_i.rtype   = DCACHE_INV_REQ;
    mem_rtrn_i.inv.all = 1'b1;
    mem_rtrn_i.inv.idx = Cfg.DCACHE_INDEX_WIDTH'(64'h70);
    #1;
    assert (wr_cl_idx_o == CL_IDX_W'(7))
      else $fatal(1, "DMA INVAL DROPPED DURING FLUSH! wr_cl_idx_o=%0d expected=7", wr_cl_idx_o);
    @(posedge clk);
    $display("PASS tb_wt_dcache_missunit_dma_inval (Case 1 fill-kill + Case 2 flush-inval exact on 1-core G6LC_NET!)");
    $finish;
  end
endmodule

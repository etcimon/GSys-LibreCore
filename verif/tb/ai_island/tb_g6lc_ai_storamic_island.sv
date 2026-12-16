// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Whole-island + gated Storamic integration wrapper for C++ standalone &
// ai-tensor RPC cosim/benchmark execution.
//
// Connects hyp8 g6lc_ai_island_top (EnableDmaFetch=1, PolicyCodec/Benefit/
// Subcode/Cache=1, VaTurboEn=1, ReuseBSlots=2, AccumulateEn=1) with a host
// AXI4 burst master port through axi_mux_intf into g6lc_ai_dram_backend
// (#(.StoramicEn(STORAMIC_EN))). When compiled with --storamic, LiteDRAM is
// completely excluded.

`timescale 1ns/1ps
`include "axi/typedef.svh"
`include "axi/assign.svh"

module tb_g6lc_ai_storamic_island #(
    parameter bit          STORAMIC_EN  = 1'b1,
    parameter bit          ISLAND_FP_EN = 1'b1,
    parameter bit          DMA_INVAL_EN = 1'b0,
    parameter int unsigned PE_LANES     = 8,
    parameter int unsigned ACC_TILE_M   = 1024,
    parameter int unsigned ACC_TILE_N   = 512,
    parameter int unsigned ACC_TILE_K   = 16,
    parameter int unsigned MEM_WORDS    = 262144  // 2 MiB default window @ 0x8000_0000
) (
    input  logic        clk,
    input  logic        rst_ni,
    // Island MMIO register port
    input  logic        mmio_req,
    input  logic        mmio_we,
    input  logic [15:0] mmio_addr,
    input  logic [31:0] mmio_wdata,
    output logic [31:0] mmio_rdata,
    output logic        mmio_rvalid,
    output logic        mmio_rerror,
    output logic        mmio_irq,
    // Host AXI4 single-beat / burst loader port (port 0 of axi_mux_intf)
    input  logic        host_aw_valid,
    output logic        host_aw_ready,
    input  logic [63:0] host_aw_addr,
    input  logic [7:0]  host_aw_len,
    input  logic        host_w_valid,
    output logic        host_w_ready,
    input  logic [63:0] host_w_data,
    input  logic [7:0]  host_w_strb,
    input  logic        host_w_last,
    output logic        host_b_valid,
    input  logic        host_b_ready,
    output logic [1:0]  host_b_resp,
    input  logic        host_ar_valid,
    output logic        host_ar_ready,
    input  logic [63:0] host_ar_addr,
    input  logic [7:0]  host_ar_len,
    output logic        host_r_valid,
    input  logic        host_r_ready,
    output logic [63:0] host_r_data,
    output logic [1:0]  host_r_resp,
    output logic        host_r_last,
    // Storamic AXI-Lite control & ST-025 save/cut/restore signals
    input  logic        sto_ctrl_ar_valid,
    output logic        sto_ctrl_ar_ready,
    input  logic [63:0] sto_ctrl_ar_addr,
    output logic        sto_ctrl_r_valid,
    input  logic        sto_ctrl_r_ready,
    output logic [31:0] sto_ctrl_r_data,
    output logic [1:0]  sto_ctrl_r_resp,
    input  logic        sto_power_cut,
    input  logic        sto_save,
    input  logic        sto_restore,
    output logic        sto_save_busy,
    output logic        sto_restore_done,
    output logic        sto_init_done,
    output logic        sto_service_ready
);
  import g6lc_ai_desc_pkg::*;
  import g6lc_ai_island_cfg_pkg::*;
  import config_pkg::*;

  localparam int unsigned ADDR_W = 64;
  localparam int unsigned DATA_W = 64;
  localparam int unsigned ID_W   = 4;
  localparam int unsigned MST_ID = ID_W + 1;
  localparam logic [63:0] DRAM_BASE = 64'h8000_0000;

  typedef logic [ADDR_W-1:0]   addr_t;
  typedef logic [ID_W-1:0]     id_t;
  typedef logic [DATA_W-1:0]   data_t;
  typedef logic [DATA_W/8-1:0] strb_t;
  typedef logic [0:0]          user_t;
  `AXI_TYPEDEF_ALL(gbus, addr_t, id_t, data_t, strb_t, user_t)

  localparam ai_cfg_t AiCfgBench = '{
    MatrixEn:             1'b1,
    AccelEn:              1'b0,
    TileLdEn:             1'b0,
    RequantEn:            1'b1,
    SparseEn:             1'b1,
    UmodeEn:              1'b1,
    PolicyCodecEn:        1'b1,
    PolicyBenefitEn:      1'b1,
    PolicySubcodeEn:      1'b1,
    PolicySubcodeCacheEn: 1'b1,
    VaTurboEn:            1'b1,
    IslandFpEn:           ISLAND_FP_EN,
    DmaInvalEn:           DMA_INVAL_EN,
    Int4En:               1'b1,
    Sparse24En:           1'b0,
    FormatMask:           ISLAND_FP_EN ? 32'h0000_00FB : 32'h0000_0003,
    TileM:                32'd8,
    TileN:                32'd8,
    TileK:                32'd8,
    TileCount:            32'd8,
    AccBanks:             32'd1,
    AccDepth:             32'd8,
    Queues:               32'd2,
    QueueDepth:           32'd16,
    QosClasses:           32'd2
  };

  function automatic ai_island_cfg_t make_island_cfg();
    ai_island_cfg_t c = AiIslandLatencyDefault;
    c.MacsPerCycle = PE_LANES;
    c.AccTileM     = ACC_TILE_M;
    c.AccTileN     = ACC_TILE_N;
    c.AccTileK     = ACC_TILE_K;
    return c;
  endfunction

  localparam ai_island_cfg_t BenchIslandCfg = make_island_cfg();

  gbus_req_t  host_req, isl_req;
  gbus_resp_t host_resp, isl_resp;

  always_comb begin
    host_req          = '0;
    host_req.aw.addr  = host_aw_addr;
    host_req.aw.len   = host_aw_len;
    host_req.aw.size  = 3'd3;
    host_req.aw.burst = 2'b01;
    host_req.aw_valid = host_aw_valid;
    host_req.w.data   = host_w_data;
    host_req.w.strb   = host_w_strb;
    host_req.w.last   = host_w_last;
    host_req.w_valid  = host_w_valid;
    host_req.b_ready  = host_b_ready;
    host_req.ar.addr  = host_ar_addr;
    host_req.ar.len   = host_ar_len;
    host_req.ar.size  = 3'd3;
    host_req.ar.burst = 2'b01;
    host_req.ar_valid = host_ar_valid;
    host_req.r_ready  = host_r_ready;
  end

  assign host_aw_ready = host_resp.aw_ready;
  assign host_w_ready  = host_resp.w_ready;
  assign host_b_valid  = host_resp.b_valid;
  assign host_b_resp   = host_resp.b.resp;
  assign host_ar_ready = host_resp.ar_ready;
  assign host_r_valid  = host_resp.r_valid;
  assign host_r_data   = host_resp.r.data;
  assign host_r_resp   = host_resp.r.resp;
  assign host_r_last   = host_resp.r.last;

  // CMO writer invalidation responder (when DMA_INVAL_EN=1)
  logic inval_valid, inval_ready, inval_done_q, inval_busy_q;
  logic [63:0] inval_addr;
  logic [1:0] inval_cnt_q;
  assign inval_ready = !inval_busy_q;
  always_ff @(posedge clk or negedge rst_ni) begin
    if (!rst_ni) begin
      inval_busy_q <= 1'b0;
      inval_done_q <= 1'b0;
      inval_cnt_q  <= '0;
    end else begin
      inval_done_q <= 1'b0;
      if (inval_busy_q) begin
        if (inval_cnt_q == 0) begin
          inval_busy_q <= 1'b0;
          inval_done_q <= 1'b1;
        end else inval_cnt_q <= inval_cnt_q - 1'b1;
      end else if (inval_valid && inval_ready) begin
        inval_busy_q <= 1'b1;
        inval_cnt_q  <= 2'd2;
      end
    end
  end

  logic [AI_DRAM_MAX_CHANNELS-1:0][31:0] ch_r_beats, ch_w_beats;

  g6lc_ai_island_top #(
      .AiCfg         (AiCfgBench),
      .ReuseBSlots   (2),
      .IslandCfg     (BenchIslandCfg),
      .EnableDmaFetch(1'b1),
      .AxiDataWidth  (DATA_W),
      .AxiIdWidth    (ID_W),
      .axi_req_t     (gbus_req_t),
      .axi_resp_t    (gbus_resp_t),
      .AccumulateEn  (1'b1)
  ) i_island (
      .clk_i              (clk),
      .rst_ni             (rst_ni),
      .testmode_i         (1'b0),
      .req_i              (mmio_req),
      .we_i               (mmio_we),
      .addr_i             (mmio_addr),
      .wdata_i            (mmio_wdata),
      .rdata_o            (mmio_rdata),
      .rvalid_o           (mmio_rvalid),
      .rerror_o           (mmio_rerror),
      .irq_o              (mmio_irq),
      .sb_enq_valid_i     (1'b0),
      .sb_enq_ready_o     (),
      .sb_qid_i           (8'd0),
      .sb_ticket_i        (32'd0),
      .sb_enq_ticket_o    (),
      .sb_desc_ptr_i      (64'd0),
      .sb_last_ticket_o   (),
      .sb_last_status_o   (),
      .sb_has_completion_o(),
      .sb_retired_valid_o (),
      .sb_retired_ticket_o(),
      .dma_inval_valid_o  (inval_valid),
      .dma_inval_addr_o   (inval_addr),
      .dma_inval_ready_i  (inval_ready),
      .dma_inval_done_i   (inval_done_q),
      .axi_dma_req_o      (isl_req),
      .axi_dma_resp_i     (isl_resp),
      .dram_init_done_i   (sto_service_ready),
      .ch_r_beats_i       (ch_r_beats),
      .ch_w_beats_i       (ch_w_beats)
  );

  AXI_BUS #(.AXI_ADDR_WIDTH(ADDR_W), .AXI_DATA_WIDTH(DATA_W),
            .AXI_ID_WIDTH(ID_W), .AXI_USER_WIDTH(1)) mux_slv[1:0]();
  AXI_BUS #(.AXI_ADDR_WIDTH(ADDR_W), .AXI_DATA_WIDTH(DATA_W),
            .AXI_ID_WIDTH(MST_ID), .AXI_USER_WIDTH(1)) dram();

  `AXI_ASSIGN_FROM_REQ(mux_slv[0], host_req)
  `AXI_ASSIGN_TO_RESP(host_resp, mux_slv[0])
  `AXI_ASSIGN_FROM_REQ(mux_slv[1], isl_req)
  `AXI_ASSIGN_TO_RESP(isl_resp, mux_slv[1])

  axi_mux_intf #(
      .SLV_AXI_ID_WIDTH(ID_W),
      .MST_AXI_ID_WIDTH(MST_ID),
      .AXI_ADDR_WIDTH  (ADDR_W),
      .AXI_DATA_WIDTH  (DATA_W),
      .AXI_USER_WIDTH  (1),
      .NO_SLV_PORTS    (2)
  ) i_mux (
      .clk_i (clk),
      .rst_ni(rst_ni),
      .test_i(1'b0),
      .slv   (mux_slv),
      .mst   (dram)
  );

  g6lc_storamic_pkg::axil_req_t  creq;
  g6lc_storamic_pkg::axil_resp_t cresp;
  always_comb begin
    creq          = '0;
    creq.ar.addr  = sto_ctrl_ar_addr;
    creq.ar_valid = sto_ctrl_ar_valid && STORAMIC_EN;
    creq.r_ready  = sto_ctrl_r_ready && STORAMIC_EN;
  end
  assign sto_ctrl_ar_ready = cresp.ar_ready;
  assign sto_ctrl_r_valid  = cresp.r_valid;
  assign sto_ctrl_r_data   = cresp.r.data;
  assign sto_ctrl_r_resp   = cresp.r.resp;

  g6lc_ai_dram_backend #(
      .DramClass        (AI_DRAM_SIM_AXI),
      .StoramicEn       (STORAMIC_EN),
      .StoramicModelBase(DRAM_BASE),
      .AXI_ID_WIDTH     (MST_ID),
      .AXI_ADDR_WIDTH   (ADDR_W),
      .AXI_DATA_WIDTH   (DATA_W),
      .AXI_USER_WIDTH   (1),
      .NUM_WORDS        (MEM_WORDS),
      .NrChannels       (1),
      .MaxAROut         (AI_MAX_AR_OUT_LIVE)
  ) i_backend (
      .clk_i                  (clk),
      .rst_ni                 (rst_ni),
      .rst_sram_ni            (rst_ni),
      .testmode_i             (1'b0),
      .slave                  (dram),
      .storamic_ctrl_req_i    (creq),
      .storamic_ctrl_resp_o   (cresp),
      .storamic_irq_o         (),
      .init_done_o            (sto_init_done),
      .service_ready_o        (sto_service_ready),
      .storamic_power_cut_i   (STORAMIC_EN && sto_power_cut),
      .storamic_save_i        (STORAMIC_EN && sto_save),
      .storamic_restore_i     (STORAMIC_EN && sto_restore),
      .storamic_save_busy_o   (sto_save_busy),
      .storamic_restore_done_o(sto_restore_done),
      .ch_r_beats_o           (ch_r_beats),
      .ch_w_beats_o           (ch_w_beats)
  );
endmodule

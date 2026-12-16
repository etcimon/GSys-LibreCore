// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Port-based dual-leg Verilator wrapper for g6lc_ai_gemm_seq + g6lc_ai_dram_backend:
//   Leg 0: StoramicEn=0 (gate-off reference SRAM)
//   Leg 1: StoramicEn=1 (Storamic ProfileModel, LiteDRAM excluded)
// Driven by storamic_backend_main.cpp (--no-timing, avoids Verilator 5.008
// coroutine/unpacked-array sensitivity limitations).

`timescale 1ns/1ps
`include "axi/typedef.svh"
`include "axi/assign.svh"

module tb_g6lc_ai_storamic_backend (
    input  logic        clk,
    input  logic        rst_ni,
    // Shared GEMM control parameters
    input  logic        start_0,
    input  logic        start_1,
    input  logic [31:0] gemm_m,
    input  logic [31:0] gemm_n,
    input  logic [31:0] gemm_k,
    input  logic [15:0] gemm_lda,
    input  logic [15:0] gemm_ldb,
    input  logic [2:0]  gemm_fmt,
    input  logic        gemm_acc,
    input  logic [63:0] gemm_pa,
    input  logic [63:0] gemm_pb,
    input  logic [63:0] gemm_pc,
    input  logic        reuse_a_req,
    input  logic        reuse_b_req,
    input  logic [31:0] reuse_epoch,
    output logic        ready_0,
    output logic        ready_1,
    output logic        done_0,
    output logic        done_1,
    output logic        err_0,
    output logic        err_1,
    output logic [31:0] pmu_r_0,
    output logic [31:0] pmu_r_1,
    output logic [31:0] pmu_cy_0,
    output logic [31:0] pmu_cy_1,
    output logic        reuse_a_hit_1,
    output logic        reuse_b_hit_1,
    // Host AXI4 single-beat loader port for Leg 0 (gate-off)
    input  logic        h0_aw_valid,
    output logic        h0_aw_ready,
    input  logic [63:0] h0_aw_addr,
    input  logic        h0_w_valid,
    output logic        h0_w_ready,
    input  logic [63:0] h0_w_data,
    output logic        h0_b_valid,
    input  logic        h0_b_ready,
    output logic [1:0]  h0_b_resp,
    input  logic        h0_ar_valid,
    output logic        h0_ar_ready,
    input  logic [63:0] h0_ar_addr,
    output logic        h0_r_valid,
    input  logic        h0_r_ready,
    output logic [63:0] h0_r_data,
    output logic [1:0]  h0_r_resp,
    // Host AXI4 single-beat loader port for Leg 1 (StoramicEn=1)
    input  logic        h1_aw_valid,
    output logic        h1_aw_ready,
    input  logic [63:0] h1_aw_addr,
    input  logic        h1_w_valid,
    output logic        h1_w_ready,
    input  logic [63:0] h1_w_data,
    output logic        h1_b_valid,
    input  logic        h1_b_ready,
    output logic [1:0]  h1_b_resp,
    input  logic        h1_ar_valid,
    output logic        h1_ar_ready,
    input  logic [63:0] h1_ar_addr,
    output logic        h1_r_valid,
    input  logic        h1_r_ready,
    output logic [63:0] h1_r_data,
    output logic [1:0]  h1_r_resp,
    // Storamic AXI-Lite & ST-025 save/cut/restore + status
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
    output logic        init_done_0,
    output logic        init_done_1,
    output logic        service_ready_0,
    output logic        service_ready_1,
    output logic        leg0_ctrl_nonzero,
    output logic        leg1_ch_beats_nonzero,
    output logic [31:0] leg0_ch0_r_beats,
    output logic [31:0] leg0_ch0_w_beats
);
  import g6lc_ai_island_cfg_pkg::*;

  localparam int unsigned ADDR_W = 64;
  localparam int unsigned DATA_W = 64;
  localparam int unsigned ID_W   = 4;
  localparam int unsigned MST_ID = ID_W + 1;
  localparam int unsigned NWORDS = 4096;  // 32 KiB @ 0x8000_0000
  localparam logic [63:0] BASE   = 64'h8000_0000;

  typedef logic [ADDR_W-1:0]   addr_t;
  typedef logic [ID_W-1:0]     id_t;
  typedef logic [DATA_W-1:0]   data_t;
  typedef logic [DATA_W/8-1:0] strb_t;
  typedef logic [0:0]          user_t;
  `AXI_TYPEDEF_ALL(gbus, addr_t, id_t, data_t, strb_t, user_t)

  gbus_req_t  h0_req, h1_req, gemm0_req, gemm1_req;
  gbus_resp_t h0_resp, h1_resp, gemm0_resp, gemm1_resp;

  always_comb begin
    h0_req          = '0;
    h0_req.aw.addr  = h0_aw_addr;
    h0_req.aw.size  = 3'd3;
    h0_req.aw.burst = 2'b01;
    h0_req.aw_valid = h0_aw_valid;
    h0_req.w.data   = h0_w_data;
    h0_req.w.strb   = 8'hFF;
    h0_req.w.last   = 1'b1;
    h0_req.w_valid  = h0_w_valid;
    h0_req.b_ready  = h0_b_ready;
    h0_req.ar.addr  = h0_ar_addr;
    h0_req.ar.size  = 3'd3;
    h0_req.ar.burst = 2'b01;
    h0_req.ar_valid = h0_ar_valid;
    h0_req.r_ready  = h0_r_ready;

    h1_req          = '0;
    h1_req.aw.addr  = h1_aw_addr;
    h1_req.aw.size  = 3'd3;
    h1_req.aw.burst = 2'b01;
    h1_req.aw_valid = h1_aw_valid;
    h1_req.w.data   = h1_w_data;
    h1_req.w.strb   = 8'hFF;
    h1_req.w.last   = 1'b1;
    h1_req.w_valid  = h1_w_valid;
    h1_req.b_ready  = h1_b_ready;
    h1_req.ar.addr  = h1_ar_addr;
    h1_req.ar.size  = 3'd3;
    h1_req.ar.burst = 2'b01;
    h1_req.ar_valid = h1_ar_valid;
    h1_req.r_ready  = h1_r_ready;
  end

  assign h0_aw_ready = h0_resp.aw_ready;
  assign h0_w_ready  = h0_resp.w_ready;
  assign h0_b_valid  = h0_resp.b_valid;
  assign h0_b_resp   = h0_resp.b.resp;
  assign h0_ar_ready = h0_resp.ar_ready;
  assign h0_r_valid  = h0_resp.r_valid;
  assign h0_r_data   = h0_resp.r.data;
  assign h0_r_resp   = h0_resp.r.resp;

  assign h1_aw_ready = h1_resp.aw_ready;
  assign h1_w_ready  = h1_resp.w_ready;
  assign h1_b_valid  = h1_resp.b_valid;
  assign h1_b_resp   = h1_resp.b.resp;
  assign h1_ar_ready = h1_resp.ar_ready;
  assign h1_r_valid  = h1_resp.r_valid;
  assign h1_r_data   = h1_resp.r.data;
  assign h1_r_resp   = h1_resp.r.resp;

  // ---- Leg 0: Gate-off StoramicEn=0 ----
  AXI_BUS #(.AXI_ADDR_WIDTH(ADDR_W), .AXI_DATA_WIDTH(DATA_W),
            .AXI_ID_WIDTH(ID_W), .AXI_USER_WIDTH(1)) mux0_slv[1:0]();
  AXI_BUS #(.AXI_ADDR_WIDTH(ADDR_W), .AXI_DATA_WIDTH(DATA_W),
            .AXI_ID_WIDTH(MST_ID), .AXI_USER_WIDTH(1)) dram0();
  `AXI_ASSIGN_FROM_REQ(mux0_slv[0], h0_req)
  `AXI_ASSIGN_TO_RESP(h0_resp, mux0_slv[0])
  `AXI_ASSIGN_FROM_REQ(mux0_slv[1], gemm0_req)
  `AXI_ASSIGN_TO_RESP(gemm0_resp, mux0_slv[1])

  axi_mux_intf #(
      .SLV_AXI_ID_WIDTH(ID_W), .MST_AXI_ID_WIDTH(MST_ID),
      .AXI_ADDR_WIDTH(ADDR_W), .AXI_DATA_WIDTH(DATA_W),
      .AXI_USER_WIDTH(1), .NO_SLV_PORTS(2)
  ) i_mux0 (.clk_i(clk), .rst_ni, .test_i(1'b0), .slv(mux0_slv), .mst(dram0));

  g6lc_storamic_pkg::axil_resp_t cresp0;
  logic irq0, sb0, rd0;
  logic [AI_DRAM_MAX_CHANNELS-1:0][31:0] chr0, chw0;

  g6lc_ai_dram_backend #(
      .DramClass(AI_DRAM_SIM_AXI), .StoramicEn(1'b0), .StoramicModelBase(BASE),
      .AXI_ID_WIDTH(MST_ID), .AXI_ADDR_WIDTH(ADDR_W), .AXI_DATA_WIDTH(DATA_W),
      .AXI_USER_WIDTH(1), .NUM_WORDS(NWORDS), .NrChannels(1), .MaxAROut(AI_MAX_AR_OUT_LIVE)
  ) i_mem0 (
      .clk_i(clk), .rst_ni, .rst_sram_ni(rst_ni), .testmode_i(1'b0), .slave(dram0),
      .storamic_ctrl_req_i('0), .storamic_ctrl_resp_o(cresp0), .storamic_irq_o(irq0),
      .init_done_o(init_done_0), .service_ready_o(service_ready_0),
      .storamic_power_cut_i(1'b0), .storamic_save_i(1'b0), .storamic_restore_i(1'b0),
      .storamic_save_busy_o(sb0), .storamic_restore_done_o(rd0),
      .ch_r_beats_o(chr0), .ch_w_beats_o(chw0)
  );
  assign leg0_ctrl_nonzero = |{cresp0, irq0, sb0, rd0};
  assign leg0_ch0_r_beats  = chr0[0];
  assign leg0_ch0_w_beats  = chw0[0];

  g6lc_ai_gemm_seq #(
      .AddrWidth(ADDR_W), .DataWidth(DATA_W), .IdWidth(ID_W),
      .MaxDim(16), .MaxM(64), .MaxN(64), .MaxK(16), .PeLanes(8), .OutCols(1),
      .DotPipeFloat(1'b1), .DotPipeInt(1'b1), .MaxAROut(AI_MAX_AR_OUT_LIVE),
      .ReuseBEn(1'b1), .ReuseAEn(1'b1), .NrChannels(1),
      .ChanShift(AI_DRAM_CHAN_SHIFT_DEFAULT), .axi_req_t(gbus_req_t), .axi_resp_t(gbus_resp_t)
  ) i_gemm0 (
      .clk_i(clk), .rst_ni, .testmode_i(1'b0), .start_i(start_0),
      .m_i(gemm_m), .n_i(gemm_n), .k_i(gemm_k), .lda_i(gemm_lda), .ldb_i(gemm_ldb), .ldc_i(16'd0),
      .numfmt_i(gemm_fmt), .accumulate_i(gemm_acc), .ar_max_i(4'd0),
      .ptr_a_i(gemm_pa), .ptr_b_i(gemm_pb), .ptr_c_i(gemm_pc),
      .ready_o(ready_0), .done_o(done_0), .err_o(err_0),
      .pmu_r_beats_o(pmu_r_0), .pmu_w_beats_o(), .pmu_cycles_o(pmu_cy_0),
      .pmu_phase_o(), .pmu_stall_o(),
      .reuse_b_i(reuse_b_req), .reuse_b_epoch_i(reuse_epoch), .reuse_b_invalidate_i(1'b0),
      .pmu_reuse_b_hit_o(),
      .reuse_a_i(reuse_a_req), .reuse_a_epoch_i(reuse_epoch), .reuse_a_invalidate_i(1'b0),
      .pmu_reuse_a_hit_o(),
      .axi_req_o(gemm0_req), .axi_resp_i(gemm0_resp)
  );

  // ---- Leg 1: StoramicEn=1 (LiteDRAM excluded) ----
  AXI_BUS #(.AXI_ADDR_WIDTH(ADDR_W), .AXI_DATA_WIDTH(DATA_W),
            .AXI_ID_WIDTH(ID_W), .AXI_USER_WIDTH(1)) mux1_slv[1:0]();
  AXI_BUS #(.AXI_ADDR_WIDTH(ADDR_W), .AXI_DATA_WIDTH(DATA_W),
            .AXI_ID_WIDTH(MST_ID), .AXI_USER_WIDTH(1)) dram1();
  `AXI_ASSIGN_FROM_REQ(mux1_slv[0], h1_req)
  `AXI_ASSIGN_TO_RESP(h1_resp, mux1_slv[0])
  `AXI_ASSIGN_FROM_REQ(mux1_slv[1], gemm1_req)
  `AXI_ASSIGN_TO_RESP(gemm1_resp, mux1_slv[1])

  axi_mux_intf #(
      .SLV_AXI_ID_WIDTH(ID_W), .MST_AXI_ID_WIDTH(MST_ID),
      .AXI_ADDR_WIDTH(ADDR_W), .AXI_DATA_WIDTH(DATA_W),
      .AXI_USER_WIDTH(1), .NO_SLV_PORTS(2)
  ) i_mux1 (.clk_i(clk), .rst_ni, .test_i(1'b0), .slv(mux1_slv), .mst(dram1));

  g6lc_storamic_pkg::axil_req_t  creq1;
  g6lc_storamic_pkg::axil_resp_t cresp1;
  always_comb begin
    creq1          = '0;
    creq1.ar.addr  = sto_ctrl_ar_addr;
    creq1.ar_valid = sto_ctrl_ar_valid;
    creq1.r_ready  = sto_ctrl_r_ready;
  end
  assign sto_ctrl_ar_ready = cresp1.ar_ready;
  assign sto_ctrl_r_valid  = cresp1.r_valid;
  assign sto_ctrl_r_data   = cresp1.r.data;
  assign sto_ctrl_r_resp   = cresp1.r.resp;

  logic [AI_DRAM_MAX_CHANNELS-1:0][31:0] chr1, chw1;
  assign leg1_ch_beats_nonzero = (|chr1) || (|chw1);

  g6lc_ai_dram_backend #(
      .DramClass(AI_DRAM_SIM_AXI), .StoramicEn(1'b1), .StoramicModelBase(BASE),
      .AXI_ID_WIDTH(MST_ID), .AXI_ADDR_WIDTH(ADDR_W), .AXI_DATA_WIDTH(DATA_W),
      .AXI_USER_WIDTH(1), .NUM_WORDS(NWORDS), .NrChannels(1), .MaxAROut(AI_MAX_AR_OUT_LIVE)
  ) i_mem1 (
      .clk_i(clk), .rst_ni, .rst_sram_ni(rst_ni), .testmode_i(1'b0), .slave(dram1),
      .storamic_ctrl_req_i(creq1), .storamic_ctrl_resp_o(cresp1), .storamic_irq_o(),
      .init_done_o(init_done_1), .service_ready_o(service_ready_1),
      .storamic_power_cut_i(sto_power_cut), .storamic_save_i(sto_save), .storamic_restore_i(sto_restore),
      .storamic_save_busy_o(sto_save_busy), .storamic_restore_done_o(sto_restore_done),
      .ch_r_beats_o(chr1), .ch_w_beats_o(chw1)
  );

  g6lc_ai_gemm_seq #(
      .AddrWidth(ADDR_W), .DataWidth(DATA_W), .IdWidth(ID_W),
      .MaxDim(16), .MaxM(64), .MaxN(64), .MaxK(16), .PeLanes(8), .OutCols(1),
      .DotPipeFloat(1'b1), .DotPipeInt(1'b1), .MaxAROut(AI_MAX_AR_OUT_LIVE),
      .ReuseBEn(1'b1), .ReuseAEn(1'b1), .NrChannels(1),
      .ChanShift(AI_DRAM_CHAN_SHIFT_DEFAULT), .axi_req_t(gbus_req_t), .axi_resp_t(gbus_resp_t)
  ) i_gemm1 (
      .clk_i(clk), .rst_ni, .testmode_i(1'b0), .start_i(start_1),
      .m_i(gemm_m), .n_i(gemm_n), .k_i(gemm_k), .lda_i(gemm_lda), .ldb_i(gemm_ldb), .ldc_i(16'd0),
      .numfmt_i(gemm_fmt), .accumulate_i(gemm_acc), .ar_max_i(4'd0),
      .ptr_a_i(gemm_pa), .ptr_b_i(gemm_pb), .ptr_c_i(gemm_pc),
      .ready_o(ready_1), .done_o(done_1), .err_o(err_1),
      .pmu_r_beats_o(pmu_r_1), .pmu_w_beats_o(), .pmu_cycles_o(pmu_cy_1),
      .pmu_phase_o(), .pmu_stall_o(),
      .reuse_b_i(reuse_b_req), .reuse_b_epoch_i(reuse_epoch), .reuse_b_invalidate_i(1'b0),
      .pmu_reuse_b_hit_o(reuse_b_hit_1),
      .reuse_a_i(reuse_a_req), .reuse_a_epoch_i(reuse_epoch), .reuse_a_invalidate_i(1'b0),
      .pmu_reuse_a_hit_o(reuse_a_hit_1),
      .axi_req_o(gemm1_req), .axi_resp_i(gemm1_resp)
  );
endmodule

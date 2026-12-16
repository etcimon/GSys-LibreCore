// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Negative-control elaboration/init bench: enabling Storamic alongside
// G6LC_HAVE_LITEDRAM (or DramClass != 0) must fail closed with
// STORAMIC_BACKEND_CONFLICT rather than co-elaborating LiteDRAM.

`timescale 1ns/1ps
`include "axi/typedef.svh"

module tb_g6lc_ai_storamic_excl;
  import g6lc_ai_island_cfg_pkg::*;

  logic clk = 1'b0;
  logic rst_ni = 1'b0;
  always #5 clk = ~clk;

  AXI_BUS #(
      .AXI_ADDR_WIDTH(64),
      .AXI_DATA_WIDTH(64),
      .AXI_ID_WIDTH  (4),
      .AXI_USER_WIDTH(1)
  ) dram ();

  assign dram.aw_valid = 1'b0;
  assign dram.w_valid  = 1'b0;
  assign dram.b_ready  = 1'b0;
  assign dram.ar_valid = 1'b0;
  assign dram.r_ready  = 1'b0;

  logic init_done, service_ready;
  logic [AI_DRAM_MAX_CHANNELS-1:0][31:0] ch_r, ch_w;

  g6lc_ai_dram_backend #(
      .DramClass        (AI_DRAM_SIM_AXI),
      .StoramicEn       (1'b1),
      .StoramicModelBase(64'h8000_0000),
      .AXI_ID_WIDTH     (4),
      .AXI_ADDR_WIDTH   (64),
      .AXI_DATA_WIDTH   (64),
      .AXI_USER_WIDTH   (1),
      .NUM_WORDS        (1024),
      .NrChannels       (1)
  ) i_dut (
      .clk_i               (clk),
      .rst_ni              (rst_ni),
      .rst_sram_ni         (rst_ni),
      .testmode_i          (1'b0),
      .slave               (dram),
      .storamic_ctrl_req_i ('0),
      .storamic_ctrl_resp_o(),
      .storamic_irq_o      (),
      .init_done_o         (init_done),
      .service_ready_o     (service_ready),
      .storamic_power_cut_i(1'b0),
      .storamic_save_i     (1'b0),
      .storamic_restore_i  (1'b0),
      .storamic_save_busy_o(),
      .storamic_restore_done_o(),
      .ch_r_beats_o        (ch_r),
      .ch_w_beats_o        (ch_w)
  );

  initial begin
    #20 rst_ni = 1'b1;
    #50;
    $display("FAIL tb_g6lc_ai_storamic_excl: expected STORAMIC_BACKEND_CONFLICT abort");
    $finish;
  end
endmodule

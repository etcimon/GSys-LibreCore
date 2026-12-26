// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// SoC / hyp8 DisplayPort 1.4 SST scanout bridge (<= 8.0 FO4):
// Adapts flat scanout_* signals from g6lc_apu_sys / g6lc_apu_th_load into
// g6lc_dp_display_top and converts its read-only AXI4 line-buffer port onto
// a parameterized dma_req_t / dma_rsp_t master (or ties all outputs off at
// zero gates when DpEn=0).

module g6lc_apu_dp_attach
  import g6lc_apu_vg_pkg::*;
  import g6lc_apu_bus_pkg::*;
#(
  parameter bit          DpEn            = 1'b0,
  parameter int unsigned NumLanes        = 4,
  parameter logic [31:0] SimpleFbBase    = 32'h8020_0000,
  parameter int unsigned HAct            = 640,
  parameter int unsigned VAct            = 480,
  parameter int unsigned TrainWaitCycles = 16,
  parameter type         dma_req_t       = apu_dma_axi_req_t,
  parameter type         dma_rsp_t       = apu_dma_axi_resp_t
) (
  input  logic                        clk_i,
  input  logic                        rst_ni,
  // Flat scanout descriptor + flush from g6lc_apu_sys / g6lc_apu_th_load
  input  logic                        scanout_enabled_i,
  input  logic [31:0]                 scanout_res_id_i,
  input  logic [63:0]                 scanout_base_addr_i,
  input  logic [31:0]                 scanout_stride_i,
  input  logic [15:0]                 scanout_width_i,
  input  logic [15:0]                 scanout_height_i,
  input  logic [7:0]                  scanout_format_i,
  input  logic [15:0]                 scanout_flush_seq_i,
  input  logic                        scanout_flush_i,
  output logic                        display_event_o,
  // Read-only AXI4 framebuffer scanout DMA master
  output dma_req_t                    dma_req_o,
  input  dma_rsp_t                    dma_rsp_i,
  // DisplayPort AUX + HPD + Main-Link 10b symbol lanes
  input  logic                        hpd_i,
  output logic                        aux_tx_valid_o,
  output logic [7:0]                  aux_tx_data_o,
  output logic                        aux_tx_last_o,
  input  logic                        aux_tx_ready_i,
  input  logic                        aux_rx_valid_i,
  input  logic [7:0]                  aux_rx_data_i,
  input  logic                        aux_rx_last_i,
  output logic [NumLanes-1:0][9:0]    dp_sym_o,
  output logic                        dp_link_up_o,
  output logic                        dp_hpd_connected_o,
  output logic                        dp_hpd_irq_o,
  output logic                        dp_msa_sent_o
);

  if (!DpEn) begin : gen_dp_off
    assign display_event_o    = 1'b0;
    assign dma_req_o          = '0;
    assign aux_tx_valid_o     = 1'b0;
    assign aux_tx_data_o      = 8'h00;
    assign aux_tx_last_o      = 1'b0;
    assign dp_sym_o           = '0;
    assign dp_link_up_o       = 1'b0;
    assign dp_hpd_connected_o = 1'b0;
    assign dp_hpd_irq_o       = 1'b0;
    assign dp_msa_sent_o      = 1'b0;
    logic unused_off;
    assign unused_off = clk_i | rst_ni | scanout_enabled_i | (|scanout_res_id_i) |
                        (|scanout_base_addr_i) | (|scanout_stride_i) |
                        (|scanout_width_i) | (|scanout_height_i) |
                        (|scanout_format_i) | (|scanout_flush_seq_i) |
                        scanout_flush_i | (|dma_rsp_i) | hpd_i | aux_tx_ready_i |
                        aux_rx_valid_i | (|aux_rx_data_i) | aux_rx_last_i;
  end else begin : gen_dp_on
    apu_vg_scanout_t sc_desc;
    assign sc_desc = '{
      enabled:   scanout_enabled_i,
      res_id:    scanout_res_id_i,
      base_addr: scanout_base_addr_i,
      stride:    scanout_stride_i,
      width:     scanout_width_i,
      height:    scanout_height_i,
      rect_x:    16'd0,
      rect_y:    16'd0,
      format:    scanout_format_i,
      flush_seq: scanout_flush_seq_i
    };

    logic        ar_valid_w;
    logic [31:0] ar_addr_w;
    logic [7:0]  ar_len_w;
    logic [2:0]  ar_size_w;
    logic [1:0]  ar_burst_w;
    logic        r_ready_w;
    logic        hs_unused, vs_unused, de_unused;

    always_comb begin
      dma_req_o          = '0;
      dma_req_o.ar_valid = ar_valid_w;
      dma_req_o.ar.addr  = {32'h0, ar_addr_w};
      dma_req_o.ar.len   = ar_len_w;
      dma_req_o.ar.size  = ar_size_w;
      dma_req_o.ar.burst = ar_burst_w;
      dma_req_o.r_ready  = r_ready_w;
    end

    g6lc_dp_display_top #(
      .DpEn            (1'b1),
      .NumLanes        (NumLanes),
      .SimpleFbBase    (SimpleFbBase),
      .HAct            (HAct),
      .VAct            (VAct),
      .TrainWaitCycles (TrainWaitCycles)
    ) i_dp (
      .clk_i           (clk_i),
      .rst_ni          (rst_ni),
      .scanout_i       (sc_desc),
      .scanout_flush_i (scanout_flush_i),
      .ar_valid_o      (ar_valid_w),
      .ar_ready_i      (dma_rsp_i.ar_ready),
      .ar_addr_o       (ar_addr_w),
      .ar_len_o        (ar_len_w),
      .ar_size_o       (ar_size_w),
      .ar_burst_o      (ar_burst_w),
      .r_valid_i       (dma_rsp_i.r_valid),
      .r_ready_o       (r_ready_w),
      .r_data_i        (dma_rsp_i.r.data),
      .r_last_i        (dma_rsp_i.r.last),
      .hpd_i           (hpd_i),
      .aux_tx_valid_o  (aux_tx_valid_o),
      .aux_tx_ready_i  (aux_tx_ready_i),
      .aux_tx_data_o   (aux_tx_data_o),
      .aux_tx_last_o   (aux_tx_last_o),
      .aux_rx_valid_i  (aux_rx_valid_i),
      .aux_rx_data_i   (aux_rx_data_i),
      .aux_rx_last_i   (aux_rx_last_i),
      .dp_sym_o        (dp_sym_o),
      .link_up_o       (dp_link_up_o),
      .hpd_connected_o (dp_hpd_connected_o),
      .hpd_irq_o       (dp_hpd_irq_o),
      .msa_sent_o      (dp_msa_sent_o),
      .hs_o            (hs_unused),
      .vs_o            (vs_unused),
      .de_o            (de_unused),
      .display_event_o (display_event_o)
    );

    logic unused_sync;
    assign unused_sync = hs_unused | vs_unused | de_unused;
  end
endmodule

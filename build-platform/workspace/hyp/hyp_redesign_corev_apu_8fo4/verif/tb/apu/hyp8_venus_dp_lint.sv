// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Elaboration only: exercise the enabled preset, not the default ApuOff.
module hyp8_venus_dp_lint #(
  parameter int unsigned Ports = g6lc_apu_cfg_pkg::apu_eff_ext_dma_channels(g6lc_apu_cfg_pkg::ApuHyp8Venus)
)(input logic clk_i, rst_ni);
  import g6lc_apu_bus_pkg::*;
  import g6lc_apu_cfg_pkg::*;
  apu_dma_axi_resp_t dma_rsp [Ports-1:0];
  for (genvar i = 0; i < Ports; i++) assign dma_rsp[i] = '0;
  logic enabled, flush, display_event;
  logic [31:0] res_id, stride;
  logic [63:0] base_addr;
  logic [15:0] width, height, flush_seq;
  logic [7:0] format;

  g6lc_apu_sys_mc #(
    .ApuCfg(ApuHyp8Venus), .ExtDmaPorts(Ports),
    .CoreCfg(build_config_pkg::build_config(g6lc_config_pkg::g6lc_cfg))
  ) i_sys (
    .clk_i, .rst_ni, .testmode_i('0), .guest_req_i('0), .guest_rsp_o(),
    .control_req_i('0), .control_rsp_o(), .control_aw_authorized_i('0),
    .control_ar_authorized_i('0), .guest_irq_o(), .control_irq_o(), .vq_state_o(),
    .queue_enable_o(), .backend_reset_req_o(), .backend_queue_stop_req_o(),
    .backend_reset_done_i('0), .backend_idle_i('1), .used_valid_i('0),
    .used_qid_i('0), .used_context_i('0), .used_fence_i('0), .used_len_i('0),
    .used_ready_o(), .cfg_display_event_i(display_event), .bus_fault_o(),
    .dma_req_o(), .dma_rsp_i(dma_rsp), .guest_hold_i('0), .guest_epoch_i('0),
    .ctrl_hold_i('0), .ctrl_epoch_i('0), .epoch_o(),
    .scanout_enabled_o(enabled), .scanout_res_id_o(res_id),
    .scanout_base_addr_o(base_addr), .scanout_stride_o(stride),
    .scanout_width_o(width), .scanout_height_o(height), .scanout_format_o(format),
    .scanout_flush_seq_o(flush_seq), .scanout_flush_o(flush)
  );

  g6lc_apu_dp_attach #(.DpEn(1'b1)) i_dp (
    .clk_i, .rst_ni, .scanout_enabled_i(enabled), .scanout_res_id_i(res_id),
    .scanout_base_addr_i(base_addr), .scanout_stride_i(stride),
    .scanout_width_i(width), .scanout_height_i(height), .scanout_format_i(format),
    .scanout_flush_seq_i(flush_seq), .scanout_flush_i(flush),
    .display_event_o(display_event), .dma_req_o(), .dma_rsp_i('0), .hpd_i('0),
    .aux_tx_valid_o(), .aux_tx_data_o(), .aux_tx_last_o(), .aux_tx_ready_i('0),
    .aux_rx_valid_i('0), .aux_rx_data_i('0), .aux_rx_last_i('0),
    .dp_sym_o(), .dp_link_up_o(), .dp_hpd_connected_o(), .dp_hpd_irq_o(), .dp_msa_sent_o()
  );
endmodule

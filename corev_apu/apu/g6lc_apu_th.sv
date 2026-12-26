// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Testharness bus adapter: two AXI4-64 slave ports (guest + control) converted
// to AXI-Lite 32, then g6lc_apu_attach. PLIC source 9 is spliced; source 8
// stays the AI island. Default-off. Not instantiated on the production
// testharness xbar. FeatureVirgl stays illegal.

// Interplay: ApuXbar --> TestharnessAttach(th) --> Axi4LiteAdapter + attach. See AGENTS-impl-interplays.md.
module g6lc_apu_th
  import g6lc_apu_cfg_pkg::*;
  import g6lc_apu_pkg::*;
  import g6lc_apu_bus_pkg::*;
#(
  parameter apu_cfg_t ApuCfg = ApuOff,
  parameter config_pkg::cva6_cfg_t CoreCfg = config_pkg::cva6_cfg_t'(0),
  parameter int unsigned HartIdWidth = 32,
  parameter int unsigned NumSources = 30,
  parameter type axi4_req_t = apu_dma_axi_req_t,
  parameter type axi4_rsp_t = apu_dma_axi_resp_t,
  parameter type dma_req_t = apu_dma_axi_req_t,
  parameter type dma_rsp_t = apu_dma_axi_resp_t
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic testmode_i,
  input  axi4_req_t guest_req_i,
  output axi4_rsp_t guest_rsp_o,
  input  axi4_req_t control_req_i,
  output axi4_rsp_t control_rsp_o,
  input  logic [HartIdWidth-1:0] control_aw_hart_i,
  input  logic [HartIdWidth-1:0] control_ar_hart_i,
  input  logic [NumSources-1:0] irq_sources_i,
  output logic [NumSources-1:0] irq_sources_o,
  output logic guest_irq_o,
  output logic control_irq_o,
  output logic plic_irq_o,
  output logic [31:0] plic_source_o,
  output logic [63:0] guest_base_o,
  output logic [63:0] guest_end_o,
  output logic [63:0] control_base_o,
  output logic [63:0] control_end_o,
  output apu_vq_state_t vq_state_o [APU_NUM_QUEUES],
  output logic [APU_NUM_QUEUES-1:0] queue_enable_o,
  output logic backend_reset_req_o,
  output logic [APU_NUM_QUEUES-1:0] backend_queue_stop_req_o,
  input  logic backend_reset_done_i,
  input  logic [APU_NUM_QUEUES-1:0] backend_idle_i,
  input  logic used_valid_i,
  input  logic [31:0] used_qid_i,
  input  logic [31:0] used_context_i,
  input  logic [63:0] used_fence_i,
  input  logic [31:0] used_len_i,
  output logic used_ready_o,
  input  logic cfg_display_event_i,
  output logic bus_fault_o,
  output dma_req_t dma_req_o,
  input  dma_rsp_t dma_rsp_i,
  output logic        scanout_enabled_o,
  output logic [31:0] scanout_res_id_o,
  output logic [63:0] scanout_base_addr_o,
  output logic [31:0] scanout_stride_o,
  output logic [15:0] scanout_width_o,
  output logic [15:0] scanout_height_o,
  output logic [7:0]  scanout_format_o,
  output logic [15:0] scanout_flush_seq_o,
  output logic        scanout_flush_o
);
  localparam bit Enable = ApuCfg.Enable;
  apu_axi_req_t guest_lite, control_lite;
  apu_axi_resp_t guest_lite_rsp, control_lite_rsp;
  logic [HartIdWidth-1:0] control_aw_hart_q, control_ar_hart_q;
  logic guest_hold, ctrl_hold;
  logic [31:0] guest_admitted, ctrl_admitted, epoch;

  if (Enable) begin : gen_source
    // Split 32-bit hart ID capture into two 16-bit processes to halve guard
    // broadcast fanout below the 8.0 FO4 budget (A146).
    wire aw_cap = control_req_i.aw_valid & control_rsp_o.aw_ready;
    wire ar_cap = control_req_i.ar_valid & control_rsp_o.ar_ready;
    localparam int unsigned HW_LO = (HartIdWidth > 16) ? 16 : HartIdWidth;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        control_aw_hart_q[HW_LO-1:0] <= '0;
        control_ar_hart_q[HW_LO-1:0] <= '0;
      end else begin
        if (aw_cap) control_aw_hart_q[HW_LO-1:0] <= control_aw_hart_i[HW_LO-1:0];
        if (ar_cap) control_ar_hart_q[HW_LO-1:0] <= control_ar_hart_i[HW_LO-1:0];
      end
    end
    if (HartIdWidth > 16) begin : g_hart_hi
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          control_aw_hart_q[HartIdWidth-1:16] <= '0;
          control_ar_hart_q[HartIdWidth-1:16] <= '0;
        end else begin
          if (aw_cap) control_aw_hart_q[HartIdWidth-1:16] <= control_aw_hart_i[HartIdWidth-1:16];
          if (ar_cap) control_ar_hart_q[HartIdWidth-1:16] <= control_ar_hart_i[HartIdWidth-1:16];
        end
      end
    end
  end else begin : gen_source_off
    assign control_aw_hart_q = '0;
    assign control_ar_hart_q = '0;
  end

  g6lc_apu_axi4_lite #(.Enable(Enable), .axi4_req_t(axi4_req_t),
                       .axi4_rsp_t(axi4_rsp_t)) i_guest (
    .clk_i, .rst_ni, .testmode_i,
    .slv_req_i(guest_req_i), .slv_rsp_o(guest_rsp_o),
    .lite_req_o(guest_lite), .lite_rsp_i(guest_lite_rsp),
    .epoch_i(epoch), .hold_o(guest_hold), .admitted_o(guest_admitted)
  );
  g6lc_apu_axi4_lite #(.Enable(Enable), .axi4_req_t(axi4_req_t),
                       .axi4_rsp_t(axi4_rsp_t)) i_control (
    .clk_i, .rst_ni, .testmode_i,
    .slv_req_i(control_req_i), .slv_rsp_o(control_rsp_o),
    .lite_req_o(control_lite), .lite_rsp_i(control_lite_rsp),
    .epoch_i(epoch), .hold_o(ctrl_hold), .admitted_o(ctrl_admitted)
  );
  g6lc_apu_attach #(
    .ApuCfg(ApuCfg), .CoreCfg(CoreCfg), .HartIdWidth(HartIdWidth),
    .NumSources(NumSources), .dma_req_t(dma_req_t), .dma_rsp_t(dma_rsp_t)
  ) i_attach (
    .clk_i, .rst_ni, .testmode_i,
    .guest_req_i(guest_lite), .guest_rsp_o(guest_lite_rsp),
    .control_req_i(control_lite), .control_rsp_o(control_lite_rsp),
    .control_aw_hart_i(control_aw_hart_q), .control_ar_hart_i(control_ar_hart_q),
    .irq_sources_i, .irq_sources_o,
    .guest_irq_o, .control_irq_o, .plic_irq_o, .plic_source_o,
    .guest_base_o, .guest_end_o, .control_base_o, .control_end_o,
    .vq_state_o, .queue_enable_o, .backend_reset_req_o,
    .backend_queue_stop_req_o, .backend_reset_done_i, .backend_idle_i,
    .used_valid_i, .used_qid_i, .used_context_i, .used_fence_i, .used_len_i,
    .used_ready_o, .cfg_display_event_i, .bus_fault_o, .dma_req_o, .dma_rsp_i,
    .guest_hold_i(guest_hold), .guest_epoch_i(guest_admitted),
    .ctrl_hold_i(ctrl_hold), .ctrl_epoch_i(ctrl_admitted), .epoch_o(epoch),
    .scanout_enabled_o, .scanout_res_id_o, .scanout_base_addr_o,
    .scanout_stride_o, .scanout_width_o, .scanout_height_o,
    .scanout_format_o, .scanout_flush_seq_o, .scanout_flush_o
  );
endmodule

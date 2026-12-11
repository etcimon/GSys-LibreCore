// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2023 Commissariat a l'Energie Atomique et aux Energies
//                Alternatives (CEA)
//
// Licensed under the Solderpad Hardware License, Version 2.1 (the “License”);
// you may not use this file except in compliance with the License.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
// You may obtain a copy of the License at https://solderpad.org/licenses/
//
// Authors: Cesar Fuguet
// Date: February, 2023
// Description: Wrapper for the Core-V High-Performance L1 data cache (CV-HPDcache)

`include "hpdcache_typedef.svh"

module g6lc_hpdcache_wrapper
//  Parameters
//  {{{
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter hpdcache_pkg::hpdcache_cfg_t HPDcacheCfg = '0,
    parameter type dcache_req_i_t = logic,
    parameter type dcache_req_o_t = logic,
    parameter int NumPorts = 4,
    parameter int NrHwPrefetchers = 4,

    parameter type hpdcache_mem_addr_t = logic,
    parameter type hpdcache_mem_id_t = logic,
    parameter type hpdcache_mem_data_t = logic,
    parameter type hpdcache_mem_be_t = logic,
    parameter type hpdcache_mem_req_t = logic,
    parameter type hpdcache_mem_req_w_t = logic,
    parameter type hpdcache_mem_resp_r_t = logic,
    parameter type hpdcache_mem_resp_w_t = logic,
    parameter type hpdcache_req_offset_t = logic,
    parameter type hpdcache_data_word_t = logic,
    parameter type hpdcache_req_data_t = logic,
    parameter type hpdcache_req_be_t = logic,
    parameter type hpdcache_req_sid_t = logic,
    parameter type hpdcache_req_tid_t = logic,
    parameter type hpdcache_tag_t = logic,
    parameter type hpdcache_req_t = logic,
    parameter type hpdcache_rsp_t = logic,
    parameter type hpdcache_wbuf_timecnt_t = logic,
    parameter type hpdcache_data_be_t = logic,

    localparam type hpdcache_nline_t = logic [HPDcacheCfg.nlineWidth-1:0]
)
//  }}}

//  Ports
//  {{{
(

    // Subsystem Clock - SUBSYSTEM
    input logic clk_i,
    // Asynchronous reset active low - SUBSYSTEM
    input logic rst_ni,

    //  D$
    //  {{{
    //    Cache management
    // Data cache enable - CSR_REGFILE
    input  logic dcache_enable_i,
    // Data cache flush - CONTROLLER
    input  logic dcache_flush_i,
    // Flush acknowledge - CONTROLLER
    output logic dcache_flush_ack_o,
    // Load or store miss - PERF_COUNTERS
    output logic dcache_miss_o,

    // AMO request/response - EX_STAGE
    input  g6lc_core_pkg::amo_req_t                 dcache_amo_req_i,
    output g6lc_core_pkg::amo_resp_t                dcache_amo_resp_o,
    // Data cache input request/response ports - EX_STAGE
    input  dcache_req_i_t         [NumPorts-1:0] dcache_req_ports_i,
    output dcache_req_o_t         [NumPorts-1:0] dcache_req_ports_o,
    // Write buffer status - EX_STAGE
    output logic                                 wbuffer_empty_o,
    output logic                                 wbuffer_not_ni_o,
    // Storamic ckpt drain: every store has reached memory. wbuffer_empty_o
    // covers the wbuf + st0->st1 skid but NOT transactions parked in the
    // replay table; rtab_empty_o closes that gap (conservative: also waits
    // for in-flight reads, which drain on their own during a pause).
    output logic                                 stores_quiet_o,

    //  Hardware memory prefetcher configuration
    input  logic [NrHwPrefetchers-1:0]       hwpf_base_set_i,
    input  logic [NrHwPrefetchers-1:0][63:0] hwpf_base_i,
    output logic [NrHwPrefetchers-1:0][63:0] hwpf_base_o,
    input  logic [NrHwPrefetchers-1:0]       hwpf_param_set_i,
    input  logic [NrHwPrefetchers-1:0][63:0] hwpf_param_i,
    output logic [NrHwPrefetchers-1:0][63:0] hwpf_param_o,
    input  logic [NrHwPrefetchers-1:0]       hwpf_throttle_set_i,
    input  logic [NrHwPrefetchers-1:0][63:0] hwpf_throttle_i,
    output logic [NrHwPrefetchers-1:0][63:0] hwpf_throttle_o,
    output logic [               63:0]       hwpf_status_o,

    input  logic              dcache_mem_req_read_ready_i,
    output logic              dcache_mem_req_read_valid_o,
    output hpdcache_mem_req_t dcache_mem_req_read_o,

    output logic                 dcache_mem_resp_read_ready_o,
    input  logic                 dcache_mem_resp_read_valid_i,
    input  hpdcache_mem_resp_r_t dcache_mem_resp_read_i,

    input logic            dcache_mem_resp_read_inval_i,
    input hpdcache_nline_t dcache_mem_resp_read_inval_nline_i,

    input  logic              dcache_mem_req_write_ready_i,
    output logic              dcache_mem_req_write_valid_o,
    output hpdcache_mem_req_t dcache_mem_req_write_o,

    input  logic                dcache_mem_req_write_data_ready_i,
    output logic                dcache_mem_req_write_data_valid_o,
    output hpdcache_mem_req_w_t dcache_mem_req_write_data_o,

    output logic                 dcache_mem_resp_write_ready_o,
    input  logic                 dcache_mem_resp_write_valid_i,
    input  hpdcache_mem_resp_w_t dcache_mem_resp_write_i,

    // T9a eWT CMO sideband from the store adapter (see g6lc_hpdcache_if_adapter)
    output logic                        cmo_valid_o,
    output logic [1:0]                  cmo_op_o,
    output logic [G6LCCfg.PLEN-1:0]     cmo_addr_o,
    input  logic                        cmo_ready_i,
    input  logic                        cmo_done_i
);

  localparam int HPDCACHE_NREQUESTERS = NumPorts + 1;

  typedef logic [63:0] hwpf_stride_param_t;

  logic                        dcache_req_valid[HPDCACHE_NREQUESTERS];
  logic                        dcache_req_ready[HPDCACHE_NREQUESTERS];
  hpdcache_req_t               dcache_req      [HPDCACHE_NREQUESTERS];
  logic                        dcache_req_abort[HPDCACHE_NREQUESTERS];
  hpdcache_tag_t               dcache_req_tag  [HPDCACHE_NREQUESTERS];
  hpdcache_pkg::hpdcache_pma_t dcache_req_pma  [HPDCACHE_NREQUESTERS];
  logic                        dcache_rsp_valid[HPDCACHE_NREQUESTERS];
  hpdcache_rsp_t               dcache_rsp      [HPDCACHE_NREQUESTERS];
  logic dcache_read_miss, dcache_write_miss;
  logic wbuf_empty;

  logic                                   [                1:0] snoop_valid;
  logic                                   [                1:0] snoop_abort;
  hpdcache_req_offset_t                   [                1:0] snoop_addr_offset;
  hpdcache_tag_t                          [                1:0] snoop_addr_tag;
  logic                                   [                1:0] snoop_phys_indexed;

  hwpf_stride_pkg::hwpf_stride_throttle_t [NrHwPrefetchers-1:0] hwpf_throttle_in;
  hwpf_stride_pkg::hwpf_stride_throttle_t [NrHwPrefetchers-1:0] hwpf_throttle_out;

  logic [NrHwPrefetchers-1:0]       hwpf_base_set_sel;
  logic [NrHwPrefetchers-1:0][63:0] hwpf_base_sel;
  logic [NrHwPrefetchers-1:0]       hwpf_param_set_sel;
  logic [NrHwPrefetchers-1:0][63:0] hwpf_param_sel;
  logic [NrHwPrefetchers-1:0]       hwpf_throttle_set_sel;
  logic [NrHwPrefetchers-1:0][63:0] hwpf_throttle_sel;

  generate
    dcache_req_i_t dcache_req_ports[NumPorts - 1];

    for (genvar r = 0; r < (NumPorts - 1); r++) begin : gen_g6lc_hpdcache_load_if_adapter
      assign dcache_req_ports[r] = dcache_req_ports_i[r];

      g6lc_hpdcache_if_adapter #(
          .G6LCCfg              (G6LCCfg),
          .HPDcacheCfg          (HPDcacheCfg),
          .hpdcache_tag_t       (hpdcache_tag_t),
          .hpdcache_req_offset_t(hpdcache_req_offset_t),
          .hpdcache_req_sid_t   (hpdcache_req_sid_t),
          .hpdcache_req_t       (hpdcache_req_t),
          .hpdcache_rsp_t       (hpdcache_rsp_t),
          .dcache_req_i_t       (dcache_req_i_t),
          .dcache_req_o_t       (dcache_req_o_t),
          .InvalidateOnFlush    (1'b0),
          .IsLoadPort           (1'b1)
      ) i_g6lc_hpdcache_load_if_adapter (
          .clk_i,
          .rst_ni,

          .hpdcache_req_sid_i(hpdcache_req_sid_t'(r)),

          .g6lc_req_i     (dcache_req_ports[r]),
          .g6lc_req_o     (dcache_req_ports_o[r]),
          .g6lc_amo_req_i ('0),
          .g6lc_amo_resp_o(  /* unused */),

          .g6lc_dcache_flush_i    (1'b0),
          .g6lc_dcache_flush_ack_o(  /* unused */),

          .hpdcache_req_valid_o(dcache_req_valid[r]),
          .hpdcache_req_ready_i(dcache_req_ready[r]),
          .hpdcache_req_o      (dcache_req[r]),
          .hpdcache_req_abort_o(dcache_req_abort[r]),
          .hpdcache_req_tag_o  (dcache_req_tag[r]),
          .hpdcache_req_pma_o  (dcache_req_pma[r]),

          .hpdcache_rsp_valid_i(dcache_rsp_valid[r]),
          .hpdcache_rsp_i      (dcache_rsp[r]),

          .cmo_valid_o(),
          .cmo_op_o   (),
          .cmo_addr_o (),
          .cmo_ready_i(1'b0),
          .cmo_done_i (1'b0)
      );
    end

    g6lc_hpdcache_if_adapter #(
        .G6LCCfg              (G6LCCfg),
        .HPDcacheCfg          (HPDcacheCfg),
        .hpdcache_tag_t       (hpdcache_tag_t),
        .hpdcache_req_offset_t(hpdcache_req_offset_t),
        .hpdcache_req_sid_t   (hpdcache_req_sid_t),
        .hpdcache_req_t       (hpdcache_req_t),
        .hpdcache_rsp_t       (hpdcache_rsp_t),
        .dcache_req_i_t       (dcache_req_i_t),
        .dcache_req_o_t       (dcache_req_o_t),
        .InvalidateOnFlush    (G6LCCfg.DcacheInvalidateOnFlush),
        .IsLoadPort           (1'b0)
    ) i_g6lc_hpdcache_store_if_adapter (
        .clk_i,
        .rst_ni,

        .hpdcache_req_sid_i(hpdcache_req_sid_t'(NumPorts - 1)),

        .g6lc_req_i     (dcache_req_ports_i[NumPorts-1]),
        .g6lc_req_o     (dcache_req_ports_o[NumPorts-1]),
        .g6lc_amo_req_i (dcache_amo_req_i),
        .g6lc_amo_resp_o(dcache_amo_resp_o),

        .g6lc_dcache_flush_i    (dcache_flush_i),
        .g6lc_dcache_flush_ack_o(dcache_flush_ack_o),

        .hpdcache_req_valid_o(dcache_req_valid[NumPorts-1]),
        .hpdcache_req_ready_i(dcache_req_ready[NumPorts-1]),
        .hpdcache_req_o      (dcache_req[NumPorts-1]),
        .hpdcache_req_abort_o(dcache_req_abort[NumPorts-1]),
        .hpdcache_req_tag_o  (dcache_req_tag[NumPorts-1]),
        .hpdcache_req_pma_o  (dcache_req_pma[NumPorts-1]),

        .hpdcache_rsp_valid_i(dcache_rsp_valid[NumPorts-1]),
        .hpdcache_rsp_i      (dcache_rsp[NumPorts-1]),

        // T9a eWT CMO sideband (store port)
        .cmo_valid_o(cmo_valid_o),
        .cmo_op_o   (cmo_op_o),
        .cmo_addr_o (cmo_addr_o),
        .cmo_ready_i(cmo_ready_i),
        .cmo_done_i (cmo_done_i)
    );
  endgenerate

  //  Snoop load port
  assign snoop_valid[0] = dcache_req_valid[1] & dcache_req_ready[1],
      snoop_abort[0] = dcache_req_abort[1],
      snoop_addr_offset[0] = dcache_req[1].addr_offset,
      snoop_addr_tag[0] = dcache_req_tag[1],
      snoop_phys_indexed[0] = dcache_req[1].phys_indexed;

  //  Snoop Store/AMO port
  assign snoop_valid[1] = dcache_req_valid[NumPorts-1] & dcache_req_ready[NumPorts-1],
      snoop_abort[1] = dcache_req_abort[NumPorts-1],
      snoop_addr_offset[1] = dcache_req[NumPorts-1].addr_offset,
      snoop_addr_tag[1] = dcache_req_tag[NumPorts-1],
      snoop_phys_indexed[1] = dcache_req[NumPorts-1].phys_indexed;

  if (G6LCCfg.HwPrefetchEn) begin : gen_hwpf_auto_train
    logic [G6LCCfg.PLEN-1:0] hwpf_load_paddr;
    hpdcache_nline_t hwpf_load_line;
    logic hwpf_load_fire;
    hpdcache_nline_t hwpf_last_line_q;
    logic hwpf_last_valid_q;
    logic hwpf_snoop_valid_q;
    hpdcache_req_offset_t hwpf_snoop_offset_q;
    hpdcache_tag_t hwpf_snoop_tag_q;
    hpdcache_nline_t hwpf_stride_q;
    logic hwpf_stride_valid_q;
    logic hwpf_active_q;
    logic hwpf_line_forward;
    logic hwpf_line_repeat;
    logic hwpf_line_backward;
    logic hwpf_back_large;
    hpdcache_nline_t hwpf_line_delta;
    logic hwpf_delta_small;
    logic hwpf_delta_repeat;
    logic hwpf_program_event;
    logic hwpf_disable_event;
    logic hwpf_in_stride;
    logic [2:0] hwpf_dev_cnt_q;
    hwpf_stride_pkg::hwpf_stride_base_t hwpf_auto_base;

    assign hwpf_load_paddr = G6LCCfg.PLEN'({hwpf_snoop_tag_q, hwpf_snoop_offset_q});
    assign hwpf_load_line  = hpdcache_nline_t'(hwpf_load_paddr[G6LCCfg.PLEN-1:HPDcacheCfg.clOffsetWidth]);
    assign hwpf_load_fire  = hwpf_snoop_valid_q;

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        hwpf_snoop_valid_q <= 1'b0;
        hwpf_snoop_offset_q <= '0;
        hwpf_snoop_tag_q <= '0;
      end else begin
        hwpf_snoop_valid_q <= snoop_valid[0] && !snoop_abort[0] && !snoop_phys_indexed[0];
        if (!snoop_phys_indexed[0]) begin
          hwpf_snoop_offset_q <= snoop_addr_offset[0];
          hwpf_snoop_tag_q <= snoop_addr_tag[0];
        end
      end
    end
    assign hwpf_line_delta = hwpf_load_line - hwpf_last_line_q;
    assign hwpf_line_forward = hwpf_last_valid_q && (hwpf_load_line > hwpf_last_line_q);
    assign hwpf_line_repeat  = hwpf_last_valid_q && (hwpf_load_line == hwpf_last_line_q);
    assign hwpf_delta_small  = hwpf_line_forward && (hwpf_line_delta <= hpdcache_nline_t'(7'd64));
    assign hwpf_delta_repeat = hwpf_delta_small && hwpf_stride_valid_q && (hwpf_line_delta == hwpf_stride_q);
    assign hwpf_program_event = hwpf_load_fire && !hwpf_active_q && hwpf_delta_repeat;
    assign hwpf_in_stride = hwpf_line_forward && (hwpf_line_delta == hwpf_stride_q);
    // G6LC replay-tolerant deviation hysteresis: hpdcache RTAB replays re-enter
    // the snoop stream out of order, so a replayed older line reads as a
    // backward/non-stride delta even though the demand stream is perfectly
    // constant-stride (hyp8 mc census: disarm ~= done once per stream, masking
    // the rearm path entirely). Require four consecutive deviating loads before
    // disarming; any in-stride or repeat load resets the count. Sparse noise
    // never reaches the threshold, a real stream end deviates persistently.
    // G6LC pass-restart exception: a large backward jump is never replay noise
    // (noise deltas are a few lines; scan pass restarts jump thousands). It is
    // the legitimate stream-end signal — disarm immediately, bypassing the
    // hysteresis, or the re-arm/retrigger re-sync at pass boundaries dies and
    // the lead-paced engine stalls ahead of a demand position it never reaches.
    assign hwpf_line_backward = hwpf_last_valid_q && (hwpf_load_line < hwpf_last_line_q);
    assign hwpf_back_large    = hwpf_line_backward &&
                                ((hwpf_last_line_q - hwpf_load_line) > hpdcache_nline_t'(256));
    assign hwpf_disable_event = hwpf_load_fire && hwpf_active_q && hwpf_last_valid_q &&
                                !hwpf_line_repeat && !hwpf_in_stride &&
                                ((hwpf_dev_cnt_q >= 3) || hwpf_back_large);

    always_comb begin
      hwpf_auto_base = '0;
      hwpf_auto_base.base_cline = hwpf_load_line + hwpf_stride_q;
      hwpf_auto_base.rearm = 1'b1;
      hwpf_auto_base.enable = 1'b1;
    end

    always_comb begin
      hwpf_base_set_sel = '0;
      hwpf_base_sel = '0;
      hwpf_param_set_sel = '0;
      hwpf_param_sel = '0;
      hwpf_throttle_set_sel = '0;
      hwpf_throttle_sel = '0;
      if (hwpf_program_event) begin
        hwpf_base_set_sel[0] = 1'b1;
        hwpf_base_sel[0] = 64'(hwpf_auto_base);
        hwpf_param_set_sel[0] = 1'b1;
        hwpf_param_sel[0] = {16'd32, 16'd0, (32'(hwpf_stride_q) - 32'd1)};
        hwpf_throttle_set_sel[0] = 1'b1;
        hwpf_throttle_sel[0] = 64'(32'h0008_0000);
      end else if (hwpf_disable_event) begin
        hwpf_base_set_sel[0] = 1'b1;
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        hwpf_last_line_q <= '0;
        hwpf_last_valid_q <= 1'b0;
        hwpf_stride_q <= '0;
        hwpf_stride_valid_q <= 1'b0;
        hwpf_active_q <= 1'b0;
        hwpf_dev_cnt_q <= '0;
      end else if (hwpf_load_fire) begin
        hwpf_last_line_q <= hwpf_load_line;
        hwpf_last_valid_q <= 1'b1;
        if (!hwpf_active_q || hwpf_in_stride || hwpf_line_repeat) begin
          hwpf_dev_cnt_q <= '0;
        end else if (!hwpf_in_stride) begin
          hwpf_dev_cnt_q <= hwpf_dev_cnt_q + 1'b1;
        end
        if (!hwpf_active_q) begin
          if (hwpf_line_forward) begin
            if (hwpf_delta_repeat) begin
              hwpf_active_q <= 1'b1;
            end else begin
              hwpf_stride_q <= hwpf_line_delta;
              hwpf_stride_valid_q <= hwpf_delta_small;
            end
          end else if (!hwpf_line_repeat) begin
            hwpf_stride_valid_q <= 1'b0;
          end
        end else if (hwpf_disable_event) begin
          hwpf_active_q <= 1'b0;
          hwpf_stride_valid_q <= 1'b0;
        end
      end
    end

//pragma translate_off
`ifndef SYNTHESIS
    // [hwpft] trainer activity census (hyp8 only): with the [hwpf] engine
    // census this discriminates never-trained (fire high, arm=0) from
    // never-triggered (arm high, engine trig=0) from trained-and-dead
    // (arm then disarm churn). Gated on +smt_stats.
    bit tr_en;
    longint unsigned tr_cyc, tr_fire, tr_arm, tr_disarm, tr_fwd;
    initial begin
      tr_en = $test$plusargs("smt_stats");
      tr_cyc = 0; tr_fire = 0; tr_arm = 0; tr_disarm = 0; tr_fwd = 0;
    end
    always @(posedge clk_i) begin
      if (!rst_ni) begin
        tr_cyc <= 0; tr_fire <= 0; tr_arm <= 0; tr_disarm <= 0; tr_fwd <= 0;
      end else if (tr_en) begin
        tr_cyc <= tr_cyc + 1;
        if (hwpf_load_fire)      tr_fire   <= tr_fire + 1;
        if (hwpf_program_event)  tr_arm    <= tr_arm + 1;
        if (hwpf_disable_event)  tr_disarm <= tr_disarm + 1;
        if (hwpf_load_fire && hwpf_line_forward) tr_fwd <= tr_fwd + 1;
        if ((tr_cyc % 100000) == 99999)
          $display("[hwpft] %m cyc=%0d fire=%0d fwd=%0d arm=%0d disarm=%0d",
                   tr_cyc, tr_fire, tr_fwd, tr_arm, tr_disarm);
      end
    end
    final begin
      if (tr_en)
        $display("[hwpft] final %m cyc=%0d fire=%0d fwd=%0d arm=%0d disarm=%0d",
                 tr_cyc, tr_fire, tr_fwd, tr_arm, tr_disarm);
    end
`endif
//pragma translate_on
  end else begin : gen_hwpf_csr_passthrough
    assign hwpf_base_set_sel = hwpf_base_set_i;
    assign hwpf_base_sel = hwpf_base_i;
    assign hwpf_param_set_sel = hwpf_param_set_i;
    assign hwpf_param_sel = hwpf_param_i;
    assign hwpf_throttle_set_sel = hwpf_throttle_set_i;
    assign hwpf_throttle_sel = hwpf_throttle_i;
  end

  generate
    for (genvar h = 0; h < NrHwPrefetchers; h++) begin : gen_hwpf_throttle
      assign hwpf_throttle_in[h] = hwpf_stride_pkg::hwpf_stride_throttle_t'(hwpf_throttle_sel[h]);
      assign hwpf_throttle_o[h]  = hwpf_stride_pkg::hwpf_stride_param_t'(hwpf_throttle_out[h]);
    end
  endgenerate

  hwpf_stride_wrapper #(
      .HPDcacheCfg          (HPDcacheCfg),
      .NUM_HW_PREFETCH      (NrHwPrefetchers),
      .NUM_SNOOP_PORTS      (2),
      .hpdcache_tag_t       (hpdcache_tag_t),
      .hpdcache_req_offset_t(hpdcache_req_offset_t),
      .hpdcache_req_data_t  (hpdcache_req_data_t),
      .hpdcache_req_be_t    (hpdcache_req_be_t),
      .hpdcache_req_sid_t   (hpdcache_req_sid_t),
      .hpdcache_req_tid_t   (hpdcache_req_tid_t),
      .hpdcache_req_t       (hpdcache_req_t),
      .hpdcache_rsp_t       (hpdcache_rsp_t)
  ) i_hwpf_stride_wrapper (
      .clk_i,
      .rst_ni,

      .hwpf_stride_base_set_i    (hwpf_base_set_sel),
      .hwpf_stride_base_i        (hwpf_base_sel),
      .hwpf_stride_base_o        (hwpf_base_o),
      .hwpf_stride_param_set_i   (hwpf_param_set_sel),
      .hwpf_stride_param_i       (hwpf_param_sel),
      .hwpf_stride_param_o       (hwpf_param_o),
      .hwpf_stride_throttle_set_i(hwpf_throttle_set_sel),
      .hwpf_stride_throttle_i    (hwpf_throttle_in),
      .hwpf_stride_throttle_o    (hwpf_throttle_out),
      .hwpf_stride_status_o      (hwpf_status_o),

      .snoop_valid_i       (snoop_valid),
      .snoop_abort_i       (snoop_abort),
      .snoop_addr_offset_i (snoop_addr_offset),
      .snoop_addr_tag_i    (snoop_addr_tag),
      .snoop_phys_indexed_i(snoop_phys_indexed),

      .hpdcache_req_sid_i(hpdcache_req_sid_t'(NumPorts)),

      .hpdcache_req_valid_o(dcache_req_valid[NumPorts]),
      .hpdcache_req_ready_i(dcache_req_ready[NumPorts]),
      .hpdcache_req_o      (dcache_req[NumPorts]),
      .hpdcache_req_abort_o(dcache_req_abort[NumPorts]),
      .hpdcache_req_tag_o  (dcache_req_tag[NumPorts]),
      .hpdcache_req_pma_o  (dcache_req_pma[NumPorts]),
      .hpdcache_rsp_valid_i(dcache_rsp_valid[NumPorts]),
      .hpdcache_rsp_i      (dcache_rsp[NumPorts])
  );

  hpdcache #(
      .HPDcacheCfg          (HPDcacheCfg),
      .wbuf_timecnt_t       (hpdcache_wbuf_timecnt_t),
      .hpdcache_tag_t       (hpdcache_tag_t),
      .hpdcache_data_word_t (hpdcache_data_word_t),
      .hpdcache_data_be_t   (hpdcache_data_be_t),
      .hpdcache_req_offset_t(hpdcache_req_offset_t),
      .hpdcache_req_data_t  (hpdcache_req_data_t),
      .hpdcache_req_be_t    (hpdcache_req_be_t),
      .hpdcache_req_sid_t   (hpdcache_req_sid_t),
      .hpdcache_req_tid_t   (hpdcache_req_tid_t),
      .hpdcache_req_t       (hpdcache_req_t),
      .hpdcache_rsp_t       (hpdcache_rsp_t),
      .hpdcache_mem_addr_t  (hpdcache_mem_addr_t),
      .hpdcache_mem_id_t    (hpdcache_mem_id_t),
      .hpdcache_mem_data_t  (hpdcache_mem_data_t),
      .hpdcache_mem_be_t    (hpdcache_mem_be_t),
      .hpdcache_mem_req_t   (hpdcache_mem_req_t),
      .hpdcache_mem_req_w_t (hpdcache_mem_req_w_t),
      .hpdcache_mem_resp_r_t(hpdcache_mem_resp_r_t),
      .hpdcache_mem_resp_w_t(hpdcache_mem_resp_w_t)
  ) i_hpdcache (
      .clk_i,
      .rst_ni,

      .wbuf_flush_i(dcache_flush_i),

      .core_req_valid_i(dcache_req_valid),
      .core_req_ready_o(dcache_req_ready),
      .core_req_i      (dcache_req),
      .core_req_abort_i(dcache_req_abort),
      .core_req_tag_i  (dcache_req_tag),
      .core_req_pma_i  (dcache_req_pma),

      .core_rsp_valid_o(dcache_rsp_valid),
      .core_rsp_o      (dcache_rsp),

      .mem_req_read_ready_i(dcache_mem_req_read_ready_i),
      .mem_req_read_valid_o(dcache_mem_req_read_valid_o),
      .mem_req_read_o      (dcache_mem_req_read_o),

      .mem_resp_read_ready_o(dcache_mem_resp_read_ready_o),
      .mem_resp_read_valid_i(dcache_mem_resp_read_valid_i),
      .mem_resp_read_i      (dcache_mem_resp_read_i),

      .mem_resp_read_inval_i      (dcache_mem_resp_read_inval_i),
      .mem_resp_read_inval_nline_i(dcache_mem_resp_read_inval_nline_i),

      .mem_req_write_ready_i(dcache_mem_req_write_ready_i),
      .mem_req_write_valid_o(dcache_mem_req_write_valid_o),
      .mem_req_write_o      (dcache_mem_req_write_o),

      .mem_req_write_data_ready_i(dcache_mem_req_write_data_ready_i),
      .mem_req_write_data_valid_o(dcache_mem_req_write_data_valid_o),
      .mem_req_write_data_o      (dcache_mem_req_write_data_o),

      .mem_resp_write_ready_o(dcache_mem_resp_write_ready_o),
      .mem_resp_write_valid_i(dcache_mem_resp_write_valid_i),
      .mem_resp_write_i      (dcache_mem_resp_write_i),

      .evt_cache_write_miss_o (dcache_write_miss),
      .evt_cache_read_miss_o  (dcache_read_miss),
      .evt_cache_dir_unc_err_o(  /* unused */),
      .evt_cache_dir_cor_err_o(  /* unused */),
      .evt_cache_dat_unc_err_o(  /* unused */),
      .evt_cache_dat_cor_err_o(  /* unused */),
      .evt_scrub_complete_o   (  /* unused */),
      .evt_uncached_req_o     (  /* unused */),
      .evt_cmo_req_o          (  /* unused */),
      .evt_write_req_o        (  /* unused */),
      .evt_read_req_o         (  /* unused */),
      .evt_prefetch_req_o     (  /* unused */),
      .evt_req_on_hold_o      (  /* unused */),
      .evt_rtab_rollback_o    (  /* unused */),
      .evt_stall_refill_o     (  /* unused */),
      .evt_stall_o            (  /* unused */),

      .wbuf_empty_o(wbuf_empty),

      .cfg_enable_i                       (dcache_enable_i),
      .cfg_wbuf_threshold_i               (3'd2),
      .cfg_wbuf_reset_timecnt_on_write_i  (1'b1),
      .cfg_wbuf_sequential_waw_i          (1'b0),
      .cfg_wbuf_inhibit_write_coalescing_i(1'b0),
      .cfg_prefetch_updt_plru_i           (1'b1),
      .cfg_error_on_cacheable_amo_i       (1'b0),
      .cfg_rtab_single_entry_i            (1'b0),
      .cfg_default_wb_i                   (1'b0),
      .cfg_scrub_enable_i                 (1'b0),
      .cfg_scrub_period_i                 ('0),
      .cfg_scrub_restart_i                (1'b0)
  );

  // G6LC: a request accepted on the store port at st0 writes the buffer at
  // st1, so wbuf_empty_o lags the grant by one cycle. Cover the skid so
  // no_st_pending (fence, SMT drained handoff) never samples a granted
  // store as "nowhere". A store parked in the replay table is ordered by
  // the cache itself and is not a core-visible pending store.
  logic st_skid_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) st_skid_q <= 1'b0;
    else st_skid_q <= dcache_req_valid[NumPorts-1] & dcache_req_ready[NumPorts-1];
  assign wbuffer_empty_o = wbuf_empty & ~st_skid_q;
  // Storamic ckpt drain quiet: wbuf drained (incl. grant skid) AND the
  // replay table holds no pending transaction, so no store can still be
  // parked between the core port and memory. Hierarchical read of the
  // vendored hpdcache ctrl (same seam the core probes use); rtab_empty_o
  // is an output port of hpdcache_ctrl, already driven inside i_hpdcache.
  assign stores_quiet_o = wbuffer_empty_o & i_hpdcache.hpdcache_ctrl_i.rtab_empty_o;

  assign dcache_miss_o = dcache_read_miss, wbuffer_not_ni_o = wbuffer_empty_o;
  //  }}}

  //pragma translate_off
// G6LC_SIM_NO_HIER_TRACE (opt-in, set by hyp8-build-harness.sh for split-loops
// builds): compiles out this cross-module debug trace. Its dot references
// stop Verilator split_var on the referenced variables. Sim-only.
`ifndef G6LC_SIM_NO_HIER_TRACE
  // T19 witness (defect 2): the core arbiter grants a requester whose valid
  // is low — a PHANTOM request. hpdcache_fxarb latches its grant while the
  // pipeline is not ready (wait_q/gnt_q) and keeps presenting that port
  // until ready returns; if the requester withdrew its valid meanwhile (a
  // CRI protocol violation the pre-T19 load adapter let through on a
  // flush/cancel in WAIT_GNT), the pipeline accepts the port's idle payload.
  // Also counts the withdrawals themselves on the load ports (held by the
  // T19 adapter, wire-through under G6LC_MUT_HPD_REQ_WITHDRAW).
  int unsigned hpd_phantom_cnt = 0, hpd_withdraw_cnt = 0;
  logic [HPDCACHE_NREQUESTERS-1:0] hpd_pend_q;
  always @(posedge clk_i) begin
    if (rst_ni) begin
      if (i_hpdcache.core_req_arbiter_i.arb_req_valid_o &&
          !(|(i_hpdcache.core_req_arbiter_i.arb_req_gnt_d &
              i_hpdcache.core_req_arbiter_i.core_req_valid))) begin
        hpd_phantom_cnt++;
        if (hpd_phantom_cnt <= 20)
          $display("[hpd-phantom] t=%0t gnt=%b valid=%b ready=%0d off=%h tid=%0d need_rsp=%0d",
                   $time, i_hpdcache.core_req_arbiter_i.arb_req_gnt_d,
                   i_hpdcache.core_req_arbiter_i.core_req_valid,
                   i_hpdcache.core_req_arbiter_i.arb_req_ready_i,
                   i_hpdcache.core_req_arbiter_i.arb_req_o.addr_offset,
                   i_hpdcache.core_req_arbiter_i.arb_req_o.tid,
                   i_hpdcache.core_req_arbiter_i.arb_req_o.need_rsp);
      end
      for (int unsigned p = 0; p < NumPorts - 1; p++) begin
        if (hpd_pend_q[p] && !dcache_req_ports_i[p].data_req) hpd_withdraw_cnt++;
        hpd_pend_q[p] <= dcache_req_ports_i[p].data_req & ~dcache_req_ports_o[p].data_gnt;
      end
    end
  end
  final begin
    $display("[hpd-phantom] final phantom_grants=%0d load_port_withdrawals=%0d",
             hpd_phantom_cnt, hpd_withdraw_cnt);
  end
  // T20 witness (defect B): a stage-2 directory update that leaves a way
  // INVALID but FETCHING without an MSHR allocation behind it -- a "zombie"
  // way. Only a miss allocation may write valid=0/fetch=1 (an unused victim
  // pre-allocated for its refill); any other writer (the uncacheable-hit
  // invalidation in hpdcache_ctrl_pe before the fetch-bit fix) parks the way
  // out of victim selection forever (hpdcache_victim_plru: unused_ways =
  // ~fetch & ~valid) and, once every way of a set is a zombie, every miss to
  // that set waits in the replay table on dir_unavailable with nothing to
  // release it. Prints the first 20, totals at the end.
  int unsigned hpd_zombie_cnt = 0;
  always @(posedge clk_i) begin
    if (rst_ni) begin
      if (i_hpdcache.hpdcache_ctrl_i.st2_dir_updt_q &&
          !i_hpdcache.hpdcache_ctrl_i.st2_dir_updt_valid_q &&
          i_hpdcache.hpdcache_ctrl_i.st2_dir_updt_fetch_q &&
          !i_hpdcache.hpdcache_ctrl_i.st2_mshr_alloc_q) begin
        hpd_zombie_cnt++;
        if (hpd_zombie_cnt <= 20)
          $display("[hpd-zombie] t=%0t set=%0d way=%b tag=%h: dir write valid=0 fetch=1 without MSHR alloc",
                   $time, i_hpdcache.hpdcache_ctrl_i.st2_dir_updt_set_q,
                   i_hpdcache.hpdcache_ctrl_i.st2_dir_updt_way_q,
                   i_hpdcache.hpdcache_ctrl_i.st2_dir_updt_tag_q);
      end
    end
  end
  final begin
    $display("[hpd-zombie] final zombie_dir_writes=%0d", hpd_zombie_cnt);
  end
`endif  // G6LC_SIM_NO_HIER_TRACE
  //pragma translate_on

endmodule : g6lc_hpdcache_wrapper

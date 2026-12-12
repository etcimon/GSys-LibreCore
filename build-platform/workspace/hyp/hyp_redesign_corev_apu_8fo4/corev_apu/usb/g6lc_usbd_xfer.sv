// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// USB device bulk transfer leaf (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Precomputes ilen_m1_q / ilen_m2_q at in_start_i (eliminating chained
// isent_q+1 == ilen_q-1) and isolates OUT and IN domains (H-PT1 / A134).

module g6lc_usbd_xfer (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic [3:0]  ep_i,

    input  logic [7:0]  out_data_i,
    input  logic        out_valid_i,
    input  logic        out_sop_i,
    input  logic        out_eop_i,
    output logic        out_accept_o,
    output logic        out_ack_o,
    output logic        out_nak_o,

    output logic [15:0] buf_addr_o,
    output logic [7:0]  buf_wdata_o,
    output logic        buf_we_o,

    input  logic        in_start_i,
    input  logic [15:0] in_len_i,
    input  logic [7:0]  in_rdata_i,
    output logic [15:0] in_raddr_o,
    output logic        in_rreq_o,
    output logic [7:0]  in_data_o,
    output logic        in_valid_o,
    output logic        in_eop_o,
    input  logic        in_ready_i,
    output logic        in_busy_o
);

  // ---- OUT ----
  logic [15:0] wptr_q;
  logic        accepting_q;
  assign out_accept_o = accepting_q;
  assign buf_addr_o   = wptr_q;
  assign buf_wdata_o  = out_data_i;
  assign buf_we_o     = out_valid_i && accepting_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_out_ch
    if (!rst_ni) begin
      wptr_q      <= 16'd0;
      accepting_q <= 1'b1;
      out_ack_o   <= 1'b0;
      out_nak_o   <= 1'b0;
    end else begin
      out_ack_o <= out_valid_i && out_eop_i && accepting_q;
      out_nak_o <= out_valid_i && out_eop_i && !accepting_q;
      if (out_valid_i && accepting_q) wptr_q <= wptr_q + 16'd1;
    end
  end

  // ---- IN ----
  typedef enum logic [1:0] {I_IDLE, I_SEND} ist_e;
  ist_e        ist_q;
  logic [15:0] ilen_m1_q, ilen_m2_q, isent_q;

  assign in_busy_o  = (ist_q != I_IDLE);
  assign in_raddr_o = isent_q;
  assign in_rreq_o  = (ist_q == I_SEND);

  wire ev_start = (ist_q == I_IDLE) && in_start_i;
  wire ev_send  = (ist_q == I_SEND) && in_ready_i;
  wire at_m1    = (isent_q == ilen_m1_q);
  wire at_m2    = (isent_q == ilen_m2_q);

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_in_fsm
    if (!rst_ni) begin
      ist_q     <= I_IDLE;
      ilen_m1_q <= 16'd0;
      ilen_m2_q <= 16'd0;
    end else if (ev_start) begin
      ist_q     <= I_SEND;
      ilen_m1_q <= in_len_i - 16'd1;
      ilen_m2_q <= in_len_i - 16'd2;
    end else if (ev_send && at_m1) begin
      ist_q     <= I_IDLE;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_in_cnt
    if (!rst_ni)                  isent_q <= 16'd0;
    else if (ev_start)            isent_q <= 16'd0;
    else if (ev_send && !at_m1)   isent_q <= isent_q + 16'd1;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_in_data
    if (!rst_ni) begin
      in_data_o  <= 8'd0;
      in_valid_o <= 1'b0;
      in_eop_o   <= 1'b0;
    end else if (ev_start) begin
      in_valid_o <= 1'b1;
      in_data_o  <= in_rdata_i;
      in_eop_o   <= (in_len_i == 16'd1);
    end else if (ev_send) begin
      if (at_m1) begin
        in_valid_o <= 1'b0;
        in_eop_o   <= 1'b0;
      end else begin
        in_data_o <= in_rdata_i;
        in_eop_o  <= at_m2;
      end
    end else begin
      in_eop_o <= 1'b0;
    end
  end

  logic [3:0] unused_ep;
  assign unused_ep = ep_i;
  logic unused_test_en;
  assign unused_test_en = test_en_i ^ out_sop_i;

endmodule

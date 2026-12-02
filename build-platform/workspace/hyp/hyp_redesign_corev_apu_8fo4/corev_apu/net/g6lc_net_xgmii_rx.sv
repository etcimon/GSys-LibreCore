// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Lane-zero-aligned XGMII receive adapter for the first-party wide wire
// stream. XGMII START is converted back to the first preamble octet,
// TERMINATE becomes end-of-frame, and the resulting frame bytes cross into
// the system clock domain as aligned 64-bit stream beats. XGMII has no
// receive backpressure, so FIFO overflow is sticky protocol-visible loss.
// Lane-four starts and lane-aware IFG semantics are intentionally outside
// this lane-zero adapter.

module g6lc_net_xgmii_rx #(
  parameter integer LogDepth = 7
) (
  input  logic        xgmii_clk_i,
  input  logic        xgmii_rst_ni,
  input  logic [63:0] xgmii_rxd_i,
  input  logic [7:0]  xgmii_rxc_i,

  input  logic        sys_clk_i,
  input  logic        sys_rst_ni,
  output logic        m_valid_o,
  input  logic        m_ready_i,
  output logic [63:0] m_data_o,
  output logic [3:0]  m_len_o,
  output logic        m_sof_o,
  output logic        m_eof_o,
  output logic        overflow_o,
  output logic        protocol_error_o,
  output logic [LogDepth:0] level_o
);

  localparam logic [7:0] XGMII_IDLE  = 8'h07;
  localparam logic [7:0] XGMII_START = 8'hfb;
  localparam logic [7:0] XGMII_TERM  = 8'hfd;
  localparam logic [7:0] XGMII_ERROR = 8'hfe;

  function automatic logic [5:0] analyze_beat(
    input logic [63:0] data,
    input logic [7:0]  ctrl,
    input logic        start_frame
  );
    logic [3:0] len;
    logic eof, bad, seen_end;
    logic [7:0] bytev;
    begin
      len = 4'd0;
      eof = 1'b0;
      bad = 1'b0;
      seen_end = 1'b0;
      for (int lane = 0; lane < 8; lane++) begin
        bytev = data[lane*8 +: 8];
        if (!seen_end) begin
          if (ctrl[lane]) begin
            if (start_frame && lane == 0 && bytev == XGMII_START) begin
              len = len + 4'd1;
            end else if (bytev == XGMII_TERM) begin
              eof = 1'b1;
              seen_end = 1'b1;
            end else if (bytev == XGMII_ERROR) begin
              len = len + 4'd1;
              bad = 1'b1;
            end else begin
              eof = 1'b1;
              bad = 1'b1;
              seen_end = 1'b1;
            end
          end else begin
            len = len + 4'd1;
          end
        end
      end
      return {bad, eof, len};
    end
  endfunction

  logic start0, term0, start_misaligned;
  logic [63:0] converted_data;
  logic [5:0] start_info, cont_info;

  always_comb begin
    start0 = xgmii_rxc_i[0] && xgmii_rxd_i[7:0] == XGMII_START;
    term0  = xgmii_rxc_i[0] && xgmii_rxd_i[7:0] == XGMII_TERM;
    start_misaligned = 1'b0;
    converted_data = xgmii_rxd_i;
    for (int lane = 0; lane < 8; lane++) begin
      if (xgmii_rxc_i[lane]) begin
        if (lane == 0 && xgmii_rxd_i[7:0] == XGMII_START) begin
          converted_data[7:0] = 8'h55;
        end else if (xgmii_rxd_i[lane*8 +: 8] != XGMII_TERM &&
                     xgmii_rxd_i[lane*8 +: 8] != XGMII_IDLE) begin
          converted_data[lane*8 +: 8] = 8'h00;
        end
        if (lane != 0 && xgmii_rxd_i[lane*8 +: 8] == XGMII_START) start_misaligned = 1'b1;
      end
    end
  end

  assign start_info = analyze_beat(xgmii_rxd_i, xgmii_rxc_i, 1'b1);
  assign cont_info  = analyze_beat(xgmii_rxd_i, xgmii_rxc_i, 1'b0);

  logic in_frame_q;
  logic pend_valid_q, pend_sof_q, pend_eof_q;
  logic [3:0] pend_len_q;
  logic [63:0] pend_data_q;
  logic overflow_q, protocol_error_q;

  wire term0_continuation = in_frame_q && term0;
  wire fifo_src_valid = pend_valid_q;
  wire fifo_src_eof = pend_eof_q || term0_continuation;
  wire [69:0] fifo_src_data = {fifo_src_eof, pend_sof_q, pend_len_q, pend_data_q};
  logic fifo_src_ready;
  logic [69:0] fifo_dst_data;

  g6lc_net_async_fifo #(
    .Width(70), .LogDepth(LogDepth), .SyncStages(2)
  ) i_fifo (
    .src_clk_i(xgmii_clk_i), .src_rst_ni(xgmii_rst_ni),
    .src_data_i(fifo_src_data), .src_valid_i(fifo_src_valid), .src_ready_o(fifo_src_ready),
    .dst_clk_i(sys_clk_i), .dst_rst_ni(sys_rst_ni),
    .dst_data_o(fifo_dst_data), .dst_valid_o(m_valid_o),
    .dst_ready_i(m_ready_i), .dst_level_o(level_o)
  );

  assign m_data_o = fifo_dst_data[63:0];
  assign m_len_o  = fifo_dst_data[67:64];
  assign m_sof_o  = fifo_dst_data[68];
  assign m_eof_o  = fifo_dst_data[69];
  assign overflow_o = overflow_q;
  assign protocol_error_o = protocol_error_q;

  logic cand_valid, cand_sof, cand_eof, cand_bad;
  logic [3:0] cand_len;
  logic [63:0] cand_data;

  always_comb begin
    cand_valid = 1'b0;
    cand_sof = 1'b0;
    cand_eof = 1'b0;
    cand_bad = 1'b0;
    cand_len = 4'd0;
    cand_data = converted_data;

    if (in_frame_q) begin
      if (!term0) begin
        cand_len = cont_info[3:0];
        cand_eof = cont_info[4];
        cand_bad = cont_info[5];
        cand_valid = cand_len != 0;
      end
    end else if (start0) begin
      cand_len = start_info[3:0];
      cand_eof = start_info[4];
      cand_bad = start_info[5];
      cand_sof = 1'b1;
      cand_valid = cand_len != 0;
    end
  end

  always_ff @(posedge xgmii_clk_i or negedge xgmii_rst_ni) begin
    if (!xgmii_rst_ni) begin
      in_frame_q <= 1'b0;
      pend_valid_q <= 1'b0;
      pend_sof_q <= 1'b0;
      pend_eof_q <= 1'b0;
      pend_len_q <= '0;
      pend_data_q <= '0;
      overflow_q <= 1'b0;
      protocol_error_q <= 1'b0;
    end else begin
      if (fifo_src_valid && !fifo_src_ready) overflow_q <= 1'b1;
      if (start_misaligned) protocol_error_q <= 1'b1;
      if (cand_bad) protocol_error_q <= 1'b1;
      if (in_frame_q && start0) protocol_error_q <= 1'b1;

      if (in_frame_q) begin
        if (term0) begin
          in_frame_q <= 1'b0;
        end else if (cand_valid) begin
          if (cand_eof) in_frame_q <= 1'b0;
        end else begin
          in_frame_q <= 1'b0;
          protocol_error_q <= 1'b1;
        end
      end else if (start0) begin
        in_frame_q <= !cand_eof;
      end

      if (pend_valid_q) begin
        if (cand_valid && !term0_continuation) begin
          pend_valid_q <= 1'b1;
          pend_data_q <= cand_data;
          pend_len_q <= cand_len;
          pend_sof_q <= cand_sof;
          pend_eof_q <= cand_eof;
        end else begin
          pend_valid_q <= 1'b0;
        end
      end else if (cand_valid && !term0_continuation) begin
        pend_valid_q <= 1'b1;
        pend_data_q <= cand_data;
        pend_len_q <= cand_len;
        pend_sof_q <= cand_sof;
        pend_eof_q <= cand_eof;
      end
    end
  end

endmodule

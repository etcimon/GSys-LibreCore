// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Lane-zero-aligned XGMII transmit adapter for the first-party wide wire
// stream. The system-side stream carries Ethernet wire bytes including
// preamble/SFD/FCS in aligned 64-bit beats. This adapter crosses the stream
// into the XGMII clock domain, replaces the first preamble octet with the
// XGMII START control character, inserts TERMINATE after the final data
// octet, emits IDLE otherwise, and enforces a local inter-frame gap.
//
// This is intentionally the lane-zero-aligned XGMII seam. Lane-four starts
// and lane-aware IFG deficit accounting belong to a follow-up PHY adapter;
// the current internal wide stream itself is lane-zero aligned.

module g6lc_net_xgmii_tx #(
  parameter integer LogDepth = 7,
  parameter integer WatermarkBeats = 4,
  parameter integer IfgBeats = 2
) (
  input  logic        sys_clk_i,
  input  logic        sys_rst_ni,
  input  logic        s_valid_i,
  output logic        s_ready_o,
  input  logic [63:0] s_data_i,
  input  logic [3:0]  s_len_i,
  input  logic        s_sof_i,
  input  logic        s_eof_i,

  input  logic        xgmii_clk_i,
  input  logic        xgmii_rst_ni,
  output logic [63:0] xgmii_txd_o,
  output logic [7:0]  xgmii_txc_o,
  output logic        underflow_o,
  output logic        protocol_error_o,
  output logic [LogDepth:0] level_o
);

  localparam logic [7:0] XGMII_IDLE  = 8'h07;
  localparam logic [7:0] XGMII_START = 8'hfb;
  localparam logic [7:0] XGMII_TERM  = 8'hfd;
  localparam logic [7:0] XGMII_ERROR = 8'hfe;

  logic [69:0] fifo_dst_data;
  logic fifo_dst_valid, fifo_dst_ready;

  g6lc_net_async_fifo #(
    .Width(70), .LogDepth(LogDepth), .SyncStages(2)
  ) i_fifo (
    .src_clk_i(sys_clk_i), .src_rst_ni(sys_rst_ni),
    .src_data_i({s_eof_i, s_sof_i, s_len_i, s_data_i}),
    .src_valid_i(s_valid_i), .src_ready_o(s_ready_o),
    .dst_clk_i(xgmii_clk_i), .dst_rst_ni(xgmii_rst_ni),
    .dst_data_o(fifo_dst_data), .dst_valid_o(fifo_dst_valid),
    .dst_ready_i(fifo_dst_ready), .dst_level_o(level_o)
  );

  typedef enum logic [1:0] {ST_IDLE, ST_SEND, ST_TERM, ST_IFG} state_e;
  state_e state_q;
  logic [7:0] ifg_cnt_q;
  logic underflow_q, protocol_error_q, in_frame_q;

  wire [63:0] beat_data = fifo_dst_data[63:0];
  wire [3:0]  beat_len  = fifo_dst_data[67:64];
  wire        beat_sof  = fifo_dst_data[68];
  wire        beat_eof  = fifo_dst_data[69];
  wire        send_valid = (state_q == ST_SEND) && fifo_dst_valid;
  wire        send_fire  = send_valid;

  assign fifo_dst_ready = send_valid;

  always_comb begin
    xgmii_txd_o = {8{XGMII_IDLE}};
    xgmii_txc_o = 8'hff;

    if (state_q == ST_SEND) begin
      if (!fifo_dst_valid) begin
        xgmii_txd_o = {8{XGMII_IDLE}};
        xgmii_txc_o = 8'hff;
        xgmii_txd_o[7:0] = XGMII_ERROR;
      end else begin
        for (int lane = 0; lane < 8; lane++) begin
          if (lane < beat_len) begin
            xgmii_txc_o[lane] = 1'b0;
            xgmii_txd_o[lane*8 +: 8] = beat_data[lane*8 +: 8];
          end
        end
        if (beat_sof) begin
          xgmii_txc_o[0] = 1'b1;
          xgmii_txd_o[7:0] = XGMII_START;
        end
        if (beat_eof && beat_len != 4'd8) begin
          xgmii_txc_o[beat_len[2:0]] = 1'b1;
          xgmii_txd_o[beat_len[2:0]*8 +: 8] = XGMII_TERM;
        end
      end
    end else if (state_q == ST_TERM) begin
      xgmii_txd_o = {8{XGMII_IDLE}};
      xgmii_txc_o = 8'hff;
      xgmii_txd_o[7:0] = XGMII_TERM;
    end
  end

  assign underflow_o = underflow_q;
  assign protocol_error_o = protocol_error_q;

  always_ff @(posedge xgmii_clk_i or negedge xgmii_rst_ni) begin
    if (!xgmii_rst_ni) begin
      state_q <= ST_IDLE;
      ifg_cnt_q <= '0;
      underflow_q <= 1'b0;
      protocol_error_q <= 1'b0;
      in_frame_q <= 1'b0;
    end else begin
      unique case (state_q)
        ST_IDLE: begin
          if (level_o >= (LogDepth+1)'(WatermarkBeats) && fifo_dst_valid) begin
            state_q <= ST_SEND;
          end
        end
        ST_SEND: begin
          if (!fifo_dst_valid) begin
            underflow_q <= 1'b1;
            in_frame_q <= 1'b0;
            state_q <= ST_IFG;
            ifg_cnt_q <= '0;
          end else begin
            if (beat_len == 0 || (!beat_eof && beat_len != 4'd8)) protocol_error_q <= 1'b1;
            if (beat_sof == in_frame_q) protocol_error_q <= 1'b1;
            if (beat_sof) in_frame_q <= 1'b1;
            if (send_fire && beat_eof) begin
              in_frame_q <= 1'b0;
              ifg_cnt_q <= '0;
              state_q <= (beat_len == 4'd8) ? ST_TERM : ST_IFG;
            end
          end
        end
        ST_TERM: begin
          state_q <= ST_IFG;
          ifg_cnt_q <= '0;
        end
        ST_IFG: begin
          if (ifg_cnt_q == 8'(IfgBeats-1)) state_q <= ST_IDLE;
          else ifg_cnt_q <= ifg_cnt_q + 8'd1;
        end
        default: state_q <= ST_IDLE;
      endcase
    end
  end

endmodule

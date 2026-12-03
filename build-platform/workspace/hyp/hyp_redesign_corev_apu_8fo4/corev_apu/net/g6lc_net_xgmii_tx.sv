// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Lane-aware XGMII transmit adapter for the first-party wide wire stream.
// The system-side stream carries Ethernet wire bytes including preamble/SFD/FCS
// in per-frame aligned 64-bit beats. This adapter crosses the stream into the
// XGMII clock domain, repacks the byte stream so frames may start in lane 0 or
// lane 4 of the 64-bit two-column representation, replaces the first preamble
// octet with XGMII START, inserts TERMINATE after the final data octet, and
// uses deficit idle counting to maintain the nominal twelve-character average
// inter-frame gap. The byte repacker is a shallow flop buffer: XGMII has no TX
// backpressure once a frame starts, so source watermarking is retained to avoid
// CDC-induced mid-frame underflow.

module g6lc_net_xgmii_tx #(
  parameter integer LogDepth = 7,
  parameter integer WatermarkBeats = 2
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
    .dst_ready_i(fifo_dst_ready), .dst_level_o(level_o), .src_level_o()
  );

  wire [63:0] beat_data = fifo_dst_data[63:0];
  wire [3:0]  beat_len  = fifo_dst_data[67:64];
  wire        beat_sof  = fifo_dst_data[68];
  wire        beat_eof  = fifo_dst_data[69];
  wire        fifo_pop  = fifo_dst_valid && fifo_dst_ready;

  localparam integer PackDepth = 32;
  localparam integer StartWatermarkBytes = WatermarkBeats * 8;
  logic [7:0] pack_data_mem [0:PackDepth-1];
  logic pack_eof_mem [0:PackDepth-1];
  logic [4:0] pack_wr_ptr_q, pack_rd_ptr_q;
  logic [5:0] pack_count_q;

  function automatic logic [4:0] ptr_add(input logic [4:0] ptr, input integer value);
    return ptr + 5'(value);
  endfunction

  function automatic logic [3:0] dic_ifg(input logic [1:0] len_mod, input logic [1:0] dic);
    begin
      unique case (len_mod)
        2'd0: dic_ifg = 4'd12;
        2'd1: dic_ifg = (dic == 2'd3) ? 4'd15 : 4'd11;
        2'd2: dic_ifg = (dic >= 2'd2) ? 4'd14 : 4'd10;
        default: dic_ifg = (dic == 2'd0) ? 4'd9 : 4'd13;
      endcase
    end
  endfunction

  function automatic logic [1:0] dic_next_value(input logic [1:0] len_mod, input logic [1:0] dic);
    begin
      unique case (len_mod)
        2'd0: dic_next_value = dic;
        2'd1: dic_next_value = (dic == 2'd3) ? 2'd0 : dic + 2'd1;
        2'd2: dic_next_value = (dic >= 2'd2) ? dic - 2'd2 : dic + 2'd2;
        default: dic_next_value = (dic == 2'd0) ? 2'd3 : dic - 2'd1;
      endcase
    end
  endfunction

  logic tx_active_q, term_pending_q;
  logic [1:0] frame_mod_q, dic_q;
  logic [3:0] gap_left_q;
  logic underflow_q, protocol_error_q, in_frame_q;

  logic tx_active_v, term_pending_v, underflow_set_v;
  logic [1:0] frame_mod_v, dic_v;
  logic [3:0] gap_left_v;
  logic [4:0] pack_rd_ptr_v;
  logic [5:0] pack_count_v, consume_count_v;

  assign fifo_dst_ready = (pack_count_q <= 6'(PackDepth-8));
  assign underflow_o = underflow_q;
  assign protocol_error_o = protocol_error_q;

  always_comb begin
    xgmii_txd_o = {8{XGMII_IDLE}};
    xgmii_txc_o = 8'hff;

    tx_active_v = tx_active_q;
    term_pending_v = term_pending_q;
    frame_mod_v = frame_mod_q;
    dic_v = dic_q;
    gap_left_v = gap_left_q;
    pack_rd_ptr_v = pack_rd_ptr_q;
    pack_count_v = pack_count_q;
    consume_count_v = 6'd0;
    underflow_set_v = 1'b0;

    for (int lane = 0; lane < 8; lane++) begin
      xgmii_txd_o[lane*8 +: 8] = XGMII_IDLE;
      xgmii_txc_o[lane] = 1'b1;

      if (tx_active_v) begin
        if (pack_count_v != 6'd0) begin
          xgmii_txc_o[lane] = 1'b0;
          xgmii_txd_o[lane*8 +: 8] = pack_data_mem[pack_rd_ptr_v];
          if (pack_eof_mem[pack_rd_ptr_v]) begin
            gap_left_v = dic_ifg(frame_mod_v + 2'd1, dic_v);
            dic_v = dic_next_value(frame_mod_v + 2'd1, dic_v);
            term_pending_v = 1'b1;
            tx_active_v = 1'b0;
          end
          frame_mod_v = frame_mod_v + 2'd1;
          pack_rd_ptr_v = ptr_add(pack_rd_ptr_v, 1);
          pack_count_v = pack_count_v - 6'd1;
          consume_count_v = consume_count_v + 6'd1;
        end else begin
          xgmii_txd_o[lane*8 +: 8] = XGMII_ERROR;
          underflow_set_v = 1'b1;
          gap_left_v = 4'd12;
          term_pending_v = 1'b1;
          tx_active_v = 1'b0;
        end
      end else if (gap_left_v != 4'd0) begin
        if (term_pending_v) begin
          xgmii_txd_o[lane*8 +: 8] = XGMII_TERM;
          term_pending_v = 1'b0;
        end
        gap_left_v = gap_left_v - 4'd1;
      end else if ((lane == 0 || lane == 4) &&
                   (pack_count_v >= 6'(StartWatermarkBytes))) begin
        xgmii_txd_o[lane*8 +: 8] = XGMII_START;
        frame_mod_v = 2'd1;
        tx_active_v = 1'b1;
        if (pack_eof_mem[pack_rd_ptr_v]) begin
          gap_left_v = dic_ifg(2'd1, dic_v);
          dic_v = dic_next_value(2'd1, dic_v);
          term_pending_v = 1'b1;
          tx_active_v = 1'b0;
        end
        pack_rd_ptr_v = ptr_add(pack_rd_ptr_v, 1);
        pack_count_v = pack_count_v - 6'd1;
        consume_count_v = consume_count_v + 6'd1;
      end
    end
  end

  always_ff @(posedge xgmii_clk_i or negedge xgmii_rst_ni) begin
    if (!xgmii_rst_ni) begin
      pack_wr_ptr_q <= '0;
      pack_rd_ptr_q <= '0;
      pack_count_q <= '0;
      tx_active_q <= 1'b0;
      term_pending_q <= 1'b0;
      frame_mod_q <= '0;
      dic_q <= '0;
      gap_left_q <= '0;
      underflow_q <= 1'b0;
      protocol_error_q <= 1'b0;
      in_frame_q <= 1'b0;
    end else begin
      if (fifo_pop) begin
        for (int lane = 0; lane < 8; lane++) begin
          if (lane < beat_len) begin
            pack_data_mem[ptr_add(pack_wr_ptr_q, lane)] <= beat_data[lane*8 +: 8];
            pack_eof_mem[ptr_add(pack_wr_ptr_q, lane)] <= beat_eof && (32'(lane) == (32'(beat_len) - 32'd1));
          end
        end
        pack_wr_ptr_q <= ptr_add(pack_wr_ptr_q, integer'(beat_len));
        if (beat_len == 0 || (!beat_eof && beat_len != 4'd8)) protocol_error_q <= 1'b1;
        if (beat_sof == in_frame_q) protocol_error_q <= 1'b1;
        if (beat_sof) in_frame_q <= 1'b1;
        if (beat_eof) in_frame_q <= 1'b0;
      end

      pack_rd_ptr_q <= pack_rd_ptr_v;
      pack_count_q <= pack_count_q + (fifo_pop ? {2'h0, beat_len} : 6'd0) - consume_count_v;
      tx_active_q <= tx_active_v;
      term_pending_q <= term_pending_v;
      frame_mod_q <= frame_mod_v;
      dic_q <= dic_v;
      gap_left_q <= gap_left_v;
      if (underflow_set_v) underflow_q <= 1'b1;
    end
  end


endmodule

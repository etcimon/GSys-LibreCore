// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// GMII transmit adapter for the first-party wire-byte stream. The input
// stream carries Ethernet wire octets including preamble/SFD/FCS and is
// produced by a store-and-forward TX queue, so once transmission starts the
// frame bytes are continuous. The adapter buffers enough bytes to cover CDC
// synchronization latency before starting a frame, emits one GMII byte per
// tx-clock cycle, and enforces the inter-frame gap locally. Legal throughput
// configurations must provide input bandwidth at least equal to GMII wire
// bandwidth; a smaller system-side sustained rate cannot be hidden by this
// FIFO.

module g6lc_net_gmii_tx #(
  parameter integer LogDepth = 7,
  parameter integer Watermark = 16,
  parameter integer IfgBytes = 12
) (
  input  logic       sys_clk_i,
  input  logic       sys_rst_ni,
  input  logic       s_valid_i,
  output logic       s_ready_o,
  input  logic [7:0] s_data_i,
  input  logic       s_eof_i,

  input  logic       gmii_clk_i,
  input  logic       gmii_rst_ni,
  output logic [7:0] gmii_txd_o,
  output logic       gmii_tx_en_o,
  output logic       gmii_tx_er_o,
  output logic       underflow_o,
  output logic [LogDepth:0] level_o
);

  logic [8:0] fifo_dst_data;
  logic fifo_dst_valid, fifo_dst_ready;

  g6lc_net_async_fifo #(
    .Width(9), .LogDepth(LogDepth), .SyncStages(2)
  ) i_fifo (
    .src_clk_i(sys_clk_i), .src_rst_ni(sys_rst_ni),
    .src_data_i({s_eof_i, s_data_i}), .src_valid_i(s_valid_i), .src_ready_o(s_ready_o),
    .dst_clk_i(gmii_clk_i), .dst_rst_ni(gmii_rst_ni),
    .dst_data_o(fifo_dst_data), .dst_valid_o(fifo_dst_valid),
    .dst_ready_i(fifo_dst_ready), .dst_level_o(level_o), .src_level_o()
  );

  typedef enum logic [1:0] {ST_IDLE, ST_SEND, ST_IFG} state_e;
  state_e state_q;
  logic [7:0] ifg_cnt_q;
  logic underflow_q;
  wire out_fire = gmii_tx_en_o && (state_q == ST_SEND);

  assign fifo_dst_ready = (state_q == ST_SEND) && fifo_dst_valid;
  assign gmii_tx_en_o  = (state_q == ST_SEND) && fifo_dst_valid;
  assign gmii_txd_o    = fifo_dst_data[7:0];
  assign gmii_tx_er_o  = (state_q == ST_SEND) && !fifo_dst_valid;
  assign underflow_o   = underflow_q;

  always_ff @(posedge gmii_clk_i or negedge gmii_rst_ni) begin
    if (!gmii_rst_ni) begin
      state_q     <= ST_IDLE;
      ifg_cnt_q   <= '0;
      underflow_q <= 1'b0;
    end else begin
      unique case (state_q)
        ST_IDLE: begin
          if (level_o >= (LogDepth+1)'(Watermark)) state_q <= ST_SEND;
        end
        ST_SEND: begin
          if (!fifo_dst_valid) begin
            underflow_q <= 1'b1;
            state_q     <= ST_IFG;
            ifg_cnt_q   <= '0;
          end else if (out_fire && fifo_dst_data[8]) begin
            state_q   <= ST_IFG;
            ifg_cnt_q <= '0;
          end
        end
        ST_IFG: begin
          if (ifg_cnt_q == 8'(IfgBytes-1)) state_q <= ST_IDLE;
          else ifg_cnt_q <= ifg_cnt_q + 8'd1;
        end
        default: state_q <= ST_IDLE;
      endcase
    end
  end

endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// GMII receive adapter for the first-party wire-byte stream. RX_DV/RXD are
// captured in the GMII clock domain, frame EOF is reconstructed when RX_DV
// falls, and bytes cross into the system clock domain through the first-party
// asynchronous FIFO. GMII cannot backpressure; legal configurations must
// satisfy the sustained-bandwidth inequality and size downstream buffering
// accordingly. Overflow is a persistent error indication, never flow control.
// RX_ER corrupts the affected byte so the frame fails RX FCS validation.

module g6lc_net_gmii_rx #(
  parameter integer LogDepth = 8
) (
  input  logic       gmii_clk_i,
  input  logic       gmii_rst_ni,
  input  logic [7:0] gmii_rxd_i,
  input  logic       gmii_rx_dv_i,
  input  logic       gmii_rx_er_i,

  input  logic       sys_clk_i,
  input  logic       sys_rst_ni,
  output logic       m_valid_o,
  input  logic       m_ready_i,
  output logic [7:0] m_data_o,
  output logic       m_last_o,
  output logic       overflow_o,
  output logic [LogDepth:0] level_o
);

  logic pend_valid_q;
  logic [7:0] pend_data_q;
  logic fifo_src_ready;
  logic [8:0] fifo_dst_data;
  logic fifo_dst_valid;
  logic overflow_tog_q;
  logic [1:0] overflow_sync_q;
  logic overflow_seen_q;

  wire [7:0] gmii_byte = gmii_rx_er_i ? (gmii_rxd_i ^ 8'hff) : gmii_rxd_i;
  wire write_valid = pend_valid_q;
  wire write_fire = write_valid && fifo_src_ready;
  wire write_overflow = write_valid && !fifo_src_ready;

  g6lc_net_async_fifo #(
    .Width(9), .LogDepth(LogDepth), .SyncStages(2)
  ) i_fifo (
    .src_clk_i(gmii_clk_i), .src_rst_ni(gmii_rst_ni),
    .src_data_i({!gmii_rx_dv_i, pend_data_q}),
    .src_valid_i(write_valid), .src_ready_o(fifo_src_ready),
    .dst_clk_i(sys_clk_i), .dst_rst_ni(sys_rst_ni),
    .dst_data_o(fifo_dst_data), .dst_valid_o(fifo_dst_valid),
    .dst_ready_i(m_ready_i), .dst_level_o(level_o), .src_level_o()
  );

  assign m_valid_o = fifo_dst_valid;
  assign m_data_o  = fifo_dst_data[7:0];
  assign m_last_o  = fifo_dst_data[8];
  assign overflow_o = overflow_seen_q;

  always_ff @(posedge gmii_clk_i or negedge gmii_rst_ni) begin
    if (!gmii_rst_ni) begin
      pend_valid_q   <= 1'b0;
      pend_data_q    <= '0;
      overflow_tog_q <= 1'b0;
    end else begin
      if (write_overflow) overflow_tog_q <= ~overflow_tog_q;
      if (gmii_rx_dv_i) begin
        pend_valid_q <= 1'b1;
        pend_data_q  <= gmii_byte;
      end else if (write_fire || write_overflow) begin
        pend_valid_q <= 1'b0;
      end
    end
  end

  always_ff @(posedge sys_clk_i or negedge sys_rst_ni) begin
    if (!sys_rst_ni) begin
      overflow_sync_q <= '0;
      overflow_seen_q <= 1'b0;
    end else begin
      overflow_sync_q <= {overflow_sync_q[0], overflow_tog_q};
      if (overflow_sync_q[1] ^ overflow_sync_q[0]) overflow_seen_q <= 1'b1;
    end
  end

endmodule

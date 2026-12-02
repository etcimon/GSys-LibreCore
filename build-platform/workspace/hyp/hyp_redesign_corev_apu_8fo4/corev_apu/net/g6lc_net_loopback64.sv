// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Wide-stream loopback PHY/reactor leaf. It buffers complete aligned 64-bit
// wire beats and preserves lane count plus SOF/EOF framing with backpressure.

module g6lc_net_loopback64 #(
  parameter integer DepthBeats = 256
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic tx_valid_i,
  output logic tx_ready_o,
  input  logic [63:0] tx_data_i,
  input  logic [3:0] tx_len_i,
  input  logic tx_sof_i,
  input  logic tx_eof_i,
  output logic rx_valid_o,
  input  logic rx_ready_i,
  output logic [63:0] rx_data_o,
  output logic [3:0] rx_len_o,
  output logic rx_sof_o,
  output logic rx_eof_o
);
  localparam integer Aw = $clog2(DepthBeats);
  logic [69:0] mem [DepthBeats];
  logic [Aw-1:0] wr_q, rd_q;
  logic [Aw:0] count_q;
  wire full = count_q == DepthBeats[Aw:0];
  wire empty = count_q == '0;
  wire push = tx_valid_i && tx_ready_o;
  wire pop = rx_valid_o && rx_ready_i;

  assign tx_ready_o = !full;
  assign rx_valid_o = !empty;
  assign {rx_eof_o, rx_sof_o, rx_len_o, rx_data_o} = mem[rd_q];

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      wr_q <= '0;
      rd_q <= '0;
      count_q <= '0;
    end else begin
      if (push) begin
        mem[wr_q] <= {tx_eof_i, tx_sof_i, tx_len_i, tx_data_i};
        wr_q <= (wr_q == DepthBeats-1) ? '0 : wr_q + 1'b1;
      end
      if (pop) rd_q <= (rd_q == DepthBeats-1) ? '0 : rd_q + 1'b1;
      unique case ({push, pop})
        2'b10: count_q <= count_q + 1'b1;
        2'b01: count_q <= count_q - 1'b1;
        default: ;
      endcase
    end
  end
endmodule

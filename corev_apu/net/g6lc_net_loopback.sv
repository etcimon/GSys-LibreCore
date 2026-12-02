// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Byte-stream loopback PHY/reactor leaf. It buffers complete TX wire bytes
// and presents them to the RX checker with correct ready/valid backpressure.

module g6lc_net_loopback #(
  parameter integer Depth = 2048
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic tx_valid_i,
  output logic tx_ready_o,
  input  logic [7:0] tx_data_i,
  input  logic tx_eof_i,
  output logic rx_valid_o,
  input  logic rx_ready_i,
  output logic [7:0] rx_data_o,
  output logic rx_last_o
);
  localparam integer Aw = $clog2(Depth);
  logic [8:0] mem [Depth];
  logic [Aw-1:0] wr_q, rd_q;
  logic [Aw:0] count_q;
  wire full = count_q == Depth[Aw:0];
  wire empty = count_q == '0;
  wire push = tx_valid_i && tx_ready_o;
  wire pop = rx_valid_o && rx_ready_i;

  assign tx_ready_o = !full;
  assign rx_valid_o = !empty;
  assign rx_data_o = mem[rd_q][7:0];
  assign rx_last_o = mem[rd_q][8];

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      wr_q <= '0;
      rd_q <= '0;
      count_q <= '0;
    end else begin
      if (push) begin
        mem[wr_q] <= {tx_eof_i, tx_data_i};
        wr_q <= (wr_q == Depth-1) ? '0 : wr_q + 1'b1;
      end
      if (pop) rd_q <= (rd_q == Depth-1) ? '0 : rd_q + 1'b1;
      unique case ({push, pop})
        2'b10: count_q <= count_q + 1'b1;
        2'b01: count_q <= count_q - 1'b1;
        default: ;
      endcase
    end
  end
endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Storage boundary for the first-party network asynchronous FIFO. The FIFO
// clocks are independent, so the single-clock synchronous tc_sram boundary is
// not a valid implementation substrate here. The default implementation is an
// inferred flop array with a source-clock write port and asynchronous read;
// silicon implementations may replace this small module with a timing-qualified
// dual-clock FIFO-memory macro without disturbing the gray-pointer CDC logic.

module g6lc_net_async_fifo_mem #(
  parameter integer Width = 8,
  parameter integer LogDepth = 4
) (
  input  logic             clk_i,
  input  logic             we_i,
  input  logic [LogDepth-1:0] waddr_i,
  input  logic [Width-1:0]   wdata_i,
  input  logic [LogDepth-1:0] raddr_i,
  output logic [Width-1:0]   rdata_o
);

  localparam integer Depth = 1 << LogDepth;

  logic [Width-1:0] mem [0:Depth-1];

  always_ff @(posedge clk_i) begin
    if (we_i) mem[waddr_i] <= wdata_i;
  end

  assign rdata_o = mem[raddr_i];

endmodule

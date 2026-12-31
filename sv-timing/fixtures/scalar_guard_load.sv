// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

module scalar_guard_load (
    input logic clk, a, b, rst_n,
    input logic [3:0] mask,
    input logic [31:0] d,
    output logic [31:0] scalar_q, inverted_q, vector_q
);
  logic enable;
  assign enable = a & b;
  always_ff @(posedge clk) begin
    if (enable == 1'b0) scalar_q <= '0;
    else scalar_q <= d;
    if (!rst_n) inverted_q <= '0;
    else inverted_q <= d;
    if (mask == 1'b0) vector_q <= '0;
    else vector_q <= d;
  end
endmodule

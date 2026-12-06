// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Streaming Internet one's-complement checksum accumulator for the wide
// network datapath. Lane zero is the first byte in time. Pairing restarts at
// the first accepted byte, matching the virtio-net checksum-offload contract
// for the byte range beginning at csum_start.
//
// FO4-optimized (Rank-0, A132/A140): replaces the 8-step serial lane loop with
// constant byte masking into four 16-bit words and a balanced binary adder
// tree (w0+w1 || w2+w3 -> sum0123 + base_sum -> fold20).

module g6lc_net_csum16x8 (
  input  logic        clk_i,
  input  logic        rst_ni,
  input  logic        valid_i,
  input  logic        first_i,
  input  logic        last_i,
  input  logic [63:0] data_i,
  input  logic [3:0]  len_i,   // 1..8; zero encodes eight bytes
  output logic [15:0] sum_o,
  output logic [15:0] checksum_o,
  output logic        done_o
);

  logic [15:0] sum_q;
  logic        odd_next_q;
  logic [15:0] next_sum;
  logic        next_odd;

  logic [3:0]  effective_len;
  logic        start_odd;
  logic [7:0]  b0, b1, b2, b3, b4, b5, b6, b7;
  logic [15:0] w0, w1, w2, w3;
  logic [16:0] s01, s23;
  logic [17:0] s0123;
  logic [18:0] total;
  logic [16:0] fold1, fold2;

  always_comb begin
    effective_len = (len_i == 4'd0) ? 4'd8 : len_i;
    start_odd = first_i ? 1'b0 : odd_next_q;

    b0 = data_i[7:0];
    b1 = (effective_len >= 4'd2) ? data_i[15:8]  : 8'h00;
    b2 = (effective_len >= 4'd3) ? data_i[23:16] : 8'h00;
    b3 = (effective_len >= 4'd4) ? data_i[31:24] : 8'h00;
    b4 = (effective_len >= 4'd5) ? data_i[39:32] : 8'h00;
    b5 = (effective_len >= 4'd6) ? data_i[47:40] : 8'h00;
    b6 = (effective_len >= 4'd7) ? data_i[55:48] : 8'h00;
    b7 = (effective_len >= 4'd8) ? data_i[63:56] : 8'h00;

    // Pair adjacent bytes into four 16-bit big-endian words; an odd starting
    // parity swaps high/low byte weight across all four pairs in parallel.
    w0 = start_odd ? {b1, b0} : {b0, b1};
    w1 = start_odd ? {b3, b2} : {b2, b3};
    w2 = start_odd ? {b5, b4} : {b4, b5};
    w3 = start_odd ? {b7, b6} : {b6, b7};

    // Balanced 3-level parallel tree + 2-step end-around carry fold.
    s01   = {1'b0, w0} + {1'b0, w1};
    s23   = {1'b0, w2} + {1'b0, w3};
    s0123 = {1'b0, s01} + {1'b0, s23};
    total = {1'b0, s0123} + (first_i ? 19'h0 : {3'h0, sum_q});

    fold1 = {1'b0, total[15:0]} + {14'h0, total[18:16]};
    fold2 = {1'b0, fold1[15:0]} + {16'h0, fold1[16]};
    next_sum = fold2[15:0];
    next_odd = start_odd ^ effective_len[0];
  end

  assign sum_o = sum_q;
  assign checksum_o = ~sum_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      sum_q <= 16'h0;
      odd_next_q <= 1'b0;
      done_o <= 1'b0;
    end else begin
      done_o <= valid_i && last_i;
      if (valid_i) begin
        sum_q <= next_sum;
        odd_next_q <= next_odd;
      end
    end
  end

endmodule

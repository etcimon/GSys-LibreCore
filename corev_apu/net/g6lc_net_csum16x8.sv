// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Streaming Internet one's-complement checksum accumulator for the wide
// network datapath. Lane zero is the first byte in time. Pairing restarts at
// the first accepted byte, matching the virtio-net checksum-offload contract
// for the byte range beginning at csum_start. The accumulator accepts one
// beat per cycle; integration into the packet pipeline must account for the
// variable-lane adder tree in timing closure.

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

  function automatic logic [3:0] eff_len(input logic [3:0] len);
    return len == 0 ? 4'd8 : len;
  endfunction

  function automatic logic [15:0] fold20(input logic [19:0] value);
    logic [16:0] once;
    logic [16:0] twice;
    begin
      once = {1'b0, value[15:0]} + {13'h0, value[19:16]};
      twice = {1'b0, once[15:0]} + {16'h0, once[16]};
      return twice[15:0];
    end
  endfunction

  integer lane;
  logic [19:0] total;
  logic [15:0] word;
  logic        byte_odd;
  logic [15:0] base_sum;
  logic [3:0]  effective_len;
  always_comb begin
    base_sum = first_i ? 16'h0 : sum_q;
    effective_len = eff_len(len_i);
    total = {4'h0, base_sum};
    word = 16'h0;
    byte_odd = 1'b0;
    next_sum = 16'h0;
    next_odd = 1'b0;
    for (lane = 0; lane < 8; lane++) begin
      if (lane < effective_len) begin
        byte_odd = first_i ? lane[0] : (odd_next_q ^ lane[0]);
        word = byte_odd ? {8'h0, data_i[lane*8 +: 8]} :
                          {data_i[lane*8 +: 8], 8'h0};
        total = total + {4'h0, word};
      end
    end
    next_sum = fold20(total);
    next_odd = (first_i ? 1'b0 : odd_next_q) ^ effective_len[0];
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

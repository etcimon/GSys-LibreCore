// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// 8-FO4 Carry-Save Pipelined Internet one's-complement checksum accumulator
// (ALGORITHMS-EXPERTS Part XII Tree 5 / A132 / A133):
//   Stage 0: mask lanes, byte-swap on odd start, 4:2 CSA -> (s1_sum_q, s1_cry_q)
//   Stage 1: running carry-save accumulator (cs_sum_q, cs_cry_q) via 4:2 CSA
//            with 0-FO4 end-around carry bit rotation (no carry-propagate add!)
//   Stage 2a: 8-bit speculative split adds (lo0, lo1, hi0, hi1)
//   Stage 2b: zero-adder 2:1 end-around carry-select fold -> sum_q / done_o
// Sustained throughput: 1 beat (8 bytes) per cycle; latency from last beat
// to done_o / settled sum_o: 4 cycles (auto-draining even when last_i == 0).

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

  // ---- Stage 0: lane mask + parity swap + 4:2 CSA (2 gate levels) ----
  logic        odd_next_q;
  wire [3:0]   eff_len   = (len_i == 4'd0) ? 4'd8 : len_i;
  wire         start_odd = first_i ? 1'b0 : odd_next_q;

  wire [7:0] b0 = data_i[7:0];
  wire [7:0] b1 = (eff_len >= 4'd2) ? data_i[15:8]  : 8'h00;
  wire [7:0] b2 = (eff_len >= 4'd3) ? data_i[23:16] : 8'h00;
  wire [7:0] b3 = (eff_len >= 4'd4) ? data_i[31:24] : 8'h00;
  wire [7:0] b4 = (eff_len >= 4'd5) ? data_i[39:32] : 8'h00;
  wire [7:0] b5 = (eff_len >= 4'd6) ? data_i[47:40] : 8'h00;
  wire [7:0] b6 = (eff_len >= 4'd7) ? data_i[55:48] : 8'h00;
  wire [7:0] b7 = (eff_len >= 4'd8) ? data_i[63:56] : 8'h00;

  wire [15:0] w0 = start_odd ? {b1, b0} : {b0, b1};
  wire [15:0] w1 = start_odd ? {b3, b2} : {b2, b3};
  wire [15:0] w2 = start_odd ? {b5, b4} : {b4, b5};
  wire [15:0] w3 = start_odd ? {b7, b6} : {b6, b7};

  // CSA0a: (w0, w1, w2) -> (t0, c0_rot)
  wire [15:0] s0a = w0 ^ w1 ^ w2;
  wire [15:0] c0a = (w0 & w1) | (w0 & w2) | (w1 & w2);
  wire [15:0] c0a_rot = {c0a[14:0], c0a[15]};
  // CSA0b: (s0a, c0a_rot, w3) -> (s0b, c0b_rot)
  wire [15:0] s0b = s0a ^ c0a_rot ^ w3;
  wire [15:0] c0b = (s0a & c0a_rot) | (s0a & w3) | (c0a_rot & w3);
  wire [15:0] c0b_rot = {c0b[14:0], c0b[15]};

  logic        s1_v_q, s1_first_q, s1_last_q;
  logic [15:0] s1_sum_q, s1_cry_q;

  // ---- Stage 1: running carry-save accumulator via 4:2 CSA ----
  logic [15:0] cs_sum_q, cs_cry_q;
  logic        s2a_last_q;
  wire [15:0] acc_s = s1_first_q ? 16'h0 : cs_sum_q;
  wire [15:0] acc_c = s1_first_q ? 16'h0 : cs_cry_q;

  // CSA1a: (s1_sum_q, s1_cry_q, acc_s) -> (s1a, c1a_rot)
  wire [15:0] s1a = s1_sum_q ^ s1_cry_q ^ acc_s;
  wire [15:0] c1a = (s1_sum_q & s1_cry_q) | (s1_sum_q & acc_s) | (s1_cry_q & acc_s);
  wire [15:0] c1a_rot = {c1a[14:0], c1a[15]};
  // CSA1b: (s1a, c1a_rot, acc_c) -> (cs_sum_d, cs_cry_d)
  wire [15:0] cs_sum_d = s1a ^ c1a_rot ^ acc_c;
  wire [15:0] c1b = (s1a & c1a_rot) | (s1a & acc_c) | (c1a_rot & acc_c);
  wire [15:0] cs_cry_d = {c1b[14:0], c1b[15]};

  // ---- Stage 2a: 8-bit speculative split carry-select adds ----
  wire [8:0] lo0_w = {1'b0, cs_sum_q[7:0]}  + {1'b0, cs_cry_q[7:0]};
  wire [8:0] lo1_w = {1'b0, cs_sum_q[7:0]}  + {1'b0, cs_cry_q[7:0]}  + 9'd1;
  wire [8:0] hi0_w = {1'b0, cs_sum_q[15:8]} + {1'b0, cs_cry_q[15:8]};
  wire [8:0] hi1_w = {1'b0, cs_sum_q[15:8]} + {1'b0, cs_cry_q[15:8]} + 9'd1;

  logic [8:0] s2_lo0_q, s2_lo1_q, s2_hi0_q, s2_hi1_q;
  logic       s2b_last_q;

  // ---- Stage 2b: zero-adder end-around carry-select fold ----
  wire        eac_w    = s2_lo0_q[8] ? s2_hi1_q[8] : s2_hi0_q[8];
  wire        hi_sel_w = eac_w ? s2_lo1_q[8] : s2_lo0_q[8];
  wire [15:0] folded_w = {hi_sel_w ? s2_hi1_q[7:0] : s2_hi0_q[7:0],
                          eac_w    ? s2_lo1_q[7:0] : s2_lo0_q[7:0]};

  logic [15:0] sum_q;
  assign sum_o = sum_q;
  assign checksum_o = ~sum_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      odd_next_q <= 1'b0;
      s1_v_q     <= 1'b0;
      s1_first_q <= 1'b0;
      s1_last_q  <= 1'b0;
      s1_sum_q   <= 16'h0;
      s1_cry_q   <= 16'h0;
      cs_sum_q   <= 16'h0;
      cs_cry_q   <= 16'h0;
      s2a_last_q <= 1'b0;
      s2_lo0_q   <= 9'h0;
      s2_lo1_q   <= 9'h0;
      s2_hi0_q   <= 9'h0;
      s2_hi1_q   <= 9'h0;
      s2b_last_q <= 1'b0;
      sum_q      <= 16'h0;
      done_o     <= 1'b0;
    end else begin
      // Stage 0 -> Stage 1
      s1_v_q     <= valid_i;
      s1_first_q <= first_i;
      s1_last_q  <= valid_i && last_i;
      if (valid_i) begin
        odd_next_q <= start_odd ^ eff_len[0];
        s1_sum_q   <= s0b;
        s1_cry_q   <= c0b_rot;
      end

      // Stage 1 -> Stage 2a
      if (s1_v_q) begin
        cs_sum_q <= cs_sum_d;
        cs_cry_q <= cs_cry_d;
      end
      s2a_last_q <= s1_last_q;

      // Stage 2a -> Stage 2b (auto-drains every cycle so last_i==0 callers
      // observe settled sum_o 4 cycles after their final beat)
      s2_lo0_q   <= lo0_w;
      s2_lo1_q   <= lo1_w;
      s2_hi0_q   <= hi0_w;
      s2_hi1_q   <= hi1_w;
      s2b_last_q <= s2a_last_q;

      // Stage 2b -> output
      sum_q  <= folded_w;
      done_o <= s2b_last_q;
    end
  end

endmodule

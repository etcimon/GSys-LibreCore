// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Pipelined balanced-tree segment checker for g6lc_storamic_virtio_blk
// (hyp8 8-FO4 redesign). Replaces the 107.1-FO4 serial MaxSegs 40-bit adder
// chain with a 2-stage balanced tree that settles during the multi-cycle SHdr
// DMA header fetch (0 extra cycles before SCheck).

module g6lc_storamic_virtio_segchk #(
  parameter int unsigned MaxSegs = 16,
  parameter int unsigned SegW    = $clog2(MaxSegs + 1)
) (
  input  logic                      clk_i,
  input  logic                      rst_ni,
  input  logic [SegW-1:0]           last_i,
  input  logic [MaxSegs-1:0][63:0]  saddr_i,
  input  logic [MaxSegs-1:0][31:0]  slen_i,
  input  logic [MaxSegs-1:0]        swr_i,
  input  logic [63:0]               dma_base_i,
  input  logic [64:0]               win_end_i,
  input  logic [31:0]               type_i,
  input  logic [63:0]               sector_i,
  output logic [39:0]               data_total_o,
  output logic                      align_ok_o,
  output logic                      win_ok_o,
  output logic                      dir_ok_o,
  output logic                      ok_len_o,
  output logic [64:0]               end_sector_o
);
  localparam logic [31:0] TIn  = 32'd0;
  localparam logic [31:0] TOut = 32'd1;

  // Pad to 16 entries (or power-of-2 >= MaxSegs) for a balanced binary tree.
  localparam int unsigned PowN = (MaxSegs <= 4)  ? 4  :
                                 (MaxSegs <= 8)  ? 8  :
                                 (MaxSegs <= 16) ? 16 : 32;
  localparam int unsigned HalfN = PowN / 2;
  localparam int unsigned QtrN  = PowN / 4;

  // Stage 1: single constant thermometer decode of last_i + 33-bit pair sums.
  logic [PowN-1:0]        active_mask;
  always_comb begin : p_therm_decode
    active_mask = '1;
    for (int unsigned k = 0; k < PowN; k++) begin
      if (last_i == SegW'(k)) active_mask = (PowN'(1) << k) - PowN'(1);
    end
  end

  logic [PowN-1:0][31:0]  seg_len32;
  logic [PowN-1:0]        seg_align_bad, seg_win_bad, seg_in_bad, seg_out_bad;
  for (genvar i = 0; i < PowN; i++) begin : gen_seg_eval
    if ((i >= 1) && (i < MaxSegs)) begin : gen_live
      wire active_i = active_mask[i];
      logic [64:0] seg_end_i;
      assign seg_len32[i]  = active_i ? slen_i[i] : 32'd0;
      assign seg_end_i     = {1'b0, saddr_i[i]} + 65'(slen_i[i]);
      assign seg_align_bad[i] = active_i &&
          ((saddr_i[i][2:0] != 3'd0) || (slen_i[i][2:0] != 3'd0) || (slen_i[i] == 32'd0));
      assign seg_win_bad[i] = active_i &&
          (({1'b0, saddr_i[i]} < {1'b0, dma_base_i}) || (seg_end_i > win_end_i));
      assign seg_in_bad[i]  = active_i && !swr_i[i];
      assign seg_out_bad[i] = active_i &&  swr_i[i];
    end else begin : gen_pad
      assign seg_len32[i]     = 32'd0;
      assign seg_align_bad[i] = 1'b0;
      assign seg_win_bad[i]   = 1'b0;
      assign seg_in_bad[i]    = 1'b0;
      assign seg_out_bad[i]   = 1'b0;
    end
  end

  logic [HalfN-1:0][32:0] sum_l1, sum_l1_q;
  for (genvar p = 0; p < HalfN; p++) begin : gen_sum_l1
    assign sum_l1[p] = {1'b0, seg_len32[2*p]} + {1'b0, seg_len32[2*p+1]};
  end

  // Register stage 1 (captures while SHdr fetches header beat 0).
  logic                   align_ok_q, win_ok_q, in_dir_ok_q, out_dir_ok_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      sum_l1_q     <= '0;
      align_ok_q   <= 1'b1;
      win_ok_q     <= 1'b1;
      in_dir_ok_q  <= 1'b1;
      out_dir_ok_q <= 1'b1;
    end else begin
      sum_l1_q     <= sum_l1;
      align_ok_q   <= !(|seg_align_bad);
      win_ok_q     <= !(|seg_win_bad);
      in_dir_ok_q  <= !(|seg_in_bad);
      out_dir_ok_q <= !(|seg_out_bad);
    end
  end

  // Stage 2: 4:2 carry-save compress each quad of sum_l1_q into a single
  // 35-bit CPA (max 4*2*(2^32-1) < 2^35), zero-extended to 40 bits.
  logic [1:0][39:0] sum_l3, sum_l3_q;
  if (HalfN >= 8) begin : gen_s2_8
    for (genvar h = 0; h < 2; h++) begin : gen_csa42
      wire [34:0] a = {2'd0, sum_l1_q[4*h + 0]};
      wire [34:0] b = {2'd0, sum_l1_q[4*h + 1]};
      wire [34:0] c = {2'd0, sum_l1_q[4*h + 2]};
      wire [34:0] d = {2'd0, sum_l1_q[4*h + 3]};
      wire [34:0] s0 = a ^ b ^ c;
      wire [34:0] c0 = {((a[33:0] & b[33:0]) | (b[33:0] & c[33:0]) | (a[33:0] & c[33:0])), 1'b0};
      wire [34:0] s1 = s0 ^ c0 ^ d;
      wire [34:0] c1 = {((s0[33:0] & c0[33:0]) | (c0[33:0] & d[33:0]) | (s0[33:0] & d[33:0])), 1'b0};
      assign sum_l3[h] = {5'd0, s1 + c1};
    end
  end else if (HalfN >= 4) begin : gen_s2_4
    assign sum_l3[0] = {6'd0, ({1'b0, sum_l1_q[0]} + {1'b0, sum_l1_q[1]})};
    assign sum_l3[1] = {6'd0, ({1'b0, sum_l1_q[2]} + {1'b0, sum_l1_q[3]})};
  end else begin : gen_s2_2
    assign sum_l3[0] = {7'd0, sum_l1_q[0]};
    assign sum_l3[1] = (HalfN > 1) ? {7'd0, sum_l1_q[1]} : 40'd0;
  end

  logic align_ok_q2, win_ok_q2, in_dir_ok_q2, out_dir_ok_q2;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      sum_l3_q      <= '0;
      align_ok_q2   <= 1'b1;
      win_ok_q2     <= 1'b1;
      in_dir_ok_q2  <= 1'b1;
      out_dir_ok_q2 <= 1'b1;
    end else begin
      sum_l3_q      <= sum_l3;
      align_ok_q2   <= align_ok_q;
      win_ok_q2     <= win_ok_q;
      in_dir_ok_q2  <= in_dir_ok_q;
      out_dir_ok_q2 <= out_dir_ok_q;
    end
  end

  // Stage 3: final 40-bit add registered during SParse (settles before SCheck).
  logic [39:0] final_sum_q;
  logic        ok_len_q, align_ok_q3, win_ok_q3, in_dir_ok_q3, out_dir_ok_q3;
  logic [39:0] final_sum_d;
  assign final_sum_d = sum_l3_q[0] + sum_l3_q[1];
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      final_sum_q   <= '0;
      ok_len_q      <= 1'b1;
      align_ok_q3   <= 1'b1;
      win_ok_q3     <= 1'b1;
      in_dir_ok_q3  <= 1'b1;
      out_dir_ok_q3 <= 1'b1;
    end else begin
      final_sum_q   <= final_sum_d;
      ok_len_q      <= (final_sum_d[8:0] == 9'd0) && (final_sum_d < 40'hFFFF_FFFF);
      align_ok_q3   <= align_ok_q2;
      win_ok_q3     <= win_ok_q2;
      in_dir_ok_q3  <= in_dir_ok_q2;
      out_dir_ok_q3 <= out_dir_ok_q2;
    end
  end

  assign data_total_o = final_sum_q;
  assign align_ok_o   = align_ok_q3;
  assign win_ok_o     = win_ok_q3;
  assign dir_ok_o     = (type_i == TIn)  ? in_dir_ok_q3 :
                        (type_i == TOut) ? out_dir_ok_q3 : 1'b1;
  assign ok_len_o     = ok_len_q;
  assign end_sector_o = {1'b0, sector_i} + {34'd0, final_sum_q[39:9]};
endmodule

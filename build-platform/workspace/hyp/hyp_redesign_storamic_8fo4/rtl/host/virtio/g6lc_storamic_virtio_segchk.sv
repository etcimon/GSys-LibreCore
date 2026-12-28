// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Pipelined balanced-tree segment checker for g6lc_storamic_virtio_blk
// (hyp8 8-FO4 redesign). Repurposes the 3-stage pipeline window across SHdr +
// SParse (Tree 5 §Pipelined arithmetic #1: Stage 1 registers 65-bit segment
// ends + 33-bit pair sums; Stage 2 evaluates 65-bit window bounds + 4:2 CSA;
// Stage 3 registers final 40-bit sum), preserving exact 3-cycle settle latency.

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

  localparam int unsigned PowN = (MaxSegs <= 4)  ? 4  :
                                 (MaxSegs <= 8)  ? 8  :
                                 (MaxSegs <= 16) ? 16 : 32;
  localparam int unsigned HalfN = PowN / 2;

  // Stage 1: direct O(1) per-slot thermometer compare (`SegW'(i) < last_i`) +
  // byte-sliced `seg_len32` + registered `seg_end_q` (removes add->cmp chain!).
  logic [PowN-1:0]        active_mask, active_mask_q;
  logic [PowN-1:0][31:0]  seg_len32;
  logic [PowN-1:0][64:0]  seg_end_c, seg_end_q;
  logic [PowN-1:0]        seg_lo_bad, seg_lo_bad_q;
  logic [PowN-1:0]        seg_align_bad, seg_in_bad, seg_out_bad;

  for (genvar i = 0; i < PowN; i++) begin : gen_seg_s1
    if ((i >= 1) && (i < MaxSegs)) begin : gen_live
      assign active_mask[i] = (SegW'(i) < last_i);
      for (genvar b = 0; b < 4; b++) begin : gen_len_b
        logic am_b;
        assign am_b = active_mask[i];
        assign seg_len32[i][b*8 +: 8] = am_b ? slen_i[i][b*8 +: 8] : 8'h00;
      end
      assign seg_end_c[i]   = {1'b0, saddr_i[i]} + {33'd0, slen_i[i]};
      assign seg_lo_bad[i]  = (saddr_i[i] < dma_base_i);
      wire len_z = (slen_i[i][15:0] == 16'd0) && (slen_i[i][31:16] == 16'd0);
      assign seg_align_bad[i] = active_mask[i] &&
          ((saddr_i[i][2:0] != 3'd0) || (slen_i[i][2:0] != 3'd0) || len_z);
      assign seg_in_bad[i]  = active_mask[i] && !swr_i[i];
      assign seg_out_bad[i] = active_mask[i] &&  swr_i[i];
    end else begin : gen_pad
      assign active_mask[i]   = 1'b0;
      assign seg_len32[i]     = 32'd0;
      assign seg_end_c[i]     = 65'd0;
      assign seg_lo_bad[i]    = 1'b0;
      assign seg_align_bad[i] = 1'b0;
      assign seg_in_bad[i]    = 1'b0;
      assign seg_out_bad[i]   = 1'b0;
    end
  end

  logic [HalfN-1:0][32:0] sum_l1, sum_l1_q;
  for (genvar p = 0; p < HalfN; p++) begin : gen_sum_l1
    assign sum_l1[p] = {1'b0, seg_len32[2*p]} + {1'b0, seg_len32[2*p+1]};
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_sum1
      if (!rst_ni) sum_l1_q[p] <= '0;
      else         sum_l1_q[p] <= sum_l1[p];
    end
  end

  for (genvar i = 0; i < PowN; i++) begin : gen_end_ff
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_end1
      if (!rst_ni) begin
        seg_end_q[i]     <= '0;
        seg_lo_bad_q[i]  <= 1'b0;
        active_mask_q[i] <= 1'b0;
      end else begin
        seg_end_q[i]     <= seg_end_c[i];
        seg_lo_bad_q[i]  <= seg_lo_bad[i];
        active_mask_q[i] <= active_mask[i];
      end
    end
  end

  logic align_ok_q, in_dir_ok_q, out_dir_ok_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_s1_flags
    if (!rst_ni) begin
      align_ok_q   <= 1'b1;
      in_dir_ok_q  <= 1'b1;
      out_dir_ok_q <= 1'b1;
    end else begin
      align_ok_q   <= !(|seg_align_bad);
      in_dir_ok_q  <= !(|seg_in_bad);
      out_dir_ok_q <= !(|seg_out_bad);
    end
  end

  // Stage 2: evaluate 65-bit `seg_end_q[i] > win_end_i` directly from Stage-1 flops!
  logic [PowN-1:0] seg_win_bad_s2;
  for (genvar i = 0; i < PowN; i++) begin : gen_win_s2
    if ((i >= 1) && (i < MaxSegs)) begin : gen_live_w
      assign seg_win_bad_s2[i] = active_mask_q[i] && (seg_lo_bad_q[i] || (seg_end_q[i] > win_end_i));
    end else begin : gen_pad_w
      assign seg_win_bad_s2[i] = 1'b0;
    end
  end

  logic [1:0][39:0] sum_l3, sum_l3_q;
  if (HalfN >= 8) begin : gen_s2_8
    for (genvar h = 0; h < 2; h++) begin : gen_csa42
      // A85: 4-operand `+` uses carry-save + single 35-bit CPA (~11 FO4).
      wire [34:0] qsum = {2'd0, sum_l1_q[4*h + 0]} + {2'd0, sum_l1_q[4*h + 1]} +
                         {2'd0, sum_l1_q[4*h + 2]} + {2'd0, sum_l1_q[4*h + 3]};
      assign sum_l3[h] = {5'd0, qsum};
    end
  end else if (HalfN >= 4) begin : gen_s2_4
    assign sum_l3[0] = {6'd0, ({1'b0, sum_l1_q[0]} + {1'b0, sum_l1_q[1]})};
    assign sum_l3[1] = {6'd0, ({1'b0, sum_l1_q[2]} + {1'b0, sum_l1_q[3]})};
  end else begin : gen_s2_2
    assign sum_l3[0] = {7'd0, sum_l1_q[0]};
    assign sum_l3[1] = (HalfN > 1) ? {7'd0, sum_l1_q[1]} : 40'd0;
  end

  logic align_ok_q2, win_ok_q2, in_dir_ok_q2, out_dir_ok_q2;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_s2_ff
    if (!rst_ni) begin
      sum_l3_q      <= '0;
      align_ok_q2   <= 1'b1;
      win_ok_q2     <= 1'b1;
      in_dir_ok_q2  <= 1'b1;
      out_dir_ok_q2 <= 1'b1;
    end else begin
      sum_l3_q      <= sum_l3;
      align_ok_q2   <= align_ok_q;
      win_ok_q2     <= !(|seg_win_bad_s2);
      in_dir_ok_q2  <= in_dir_ok_q;
      out_dir_ok_q2 <= out_dir_ok_q;
    end
  end

  // Stage 3: register final_sum_q during SParse; evaluate shallow 9-bit/8-bit
  // `ok_len` check off `final_sum_q` in SCheck (breaks add->compare in Stage 3!).
  logic [39:0] final_sum_q;
  logic        align_ok_q3, win_ok_q3, in_dir_ok_q3, out_dir_ok_q3;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_s3_ff
    if (!rst_ni) begin
      final_sum_q   <= '0;
      align_ok_q3   <= 1'b1;
      win_ok_q3     <= 1'b1;
      in_dir_ok_q3  <= 1'b1;
      out_dir_ok_q3 <= 1'b1;
    end else begin
      final_sum_q   <= sum_l3_q[0] + sum_l3_q[1];
      align_ok_q3   <= align_ok_q2;
      win_ok_q3     <= win_ok_q2;
      in_dir_ok_q3  <= in_dir_ok_q2;
      out_dir_ok_q3 <= out_dir_ok_q2;
    end
  end

  // final_sum_q < 40'hFFFF_FFFF iff final_sum_q[39:32] == 0 && final_sum_q[31:0] != '1;
  // combined with final_sum_q[8:0] == 0, final_sum_q[31:0] can NEVER be 32'hFFFF_FFFF
  // when final_sum_q[8:0] == 0, so (final_sum_q[8:0] == 0) && (final_sum_q[39:32] == 0)
  // is 100% IDENTICAL across all 2^40 values!
  assign data_total_o = final_sum_q;
  assign align_ok_o   = align_ok_q3;
  assign win_ok_o     = win_ok_q3;
  wire is_tin  = (type_i[15:0] == TIn[15:0])  && (type_i[31:16] == TIn[31:16]);
  wire is_tout = (type_i[15:0] == TOut[15:0]) && (type_i[31:16] == TOut[31:16]);
  assign dir_ok_o     = is_tin ? in_dir_ok_q3 : (is_tout ? out_dir_ok_q3 : 1'b1);
  assign ok_len_o     = (final_sum_q[8:0] == 9'd0) && (final_sum_q[39:32] == 8'd0);
  assign end_sector_o = {1'b0, sector_i} + {34'd0, final_sum_q[39:9]};
endmodule

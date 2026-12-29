// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Xg6lcai floating dot product (F2–F5).
//
// Computes sum_{lane} (valid[lane] ? widen(a[lane]) * widen(b[lane]) : 0)
// for FP8 E4M3/E5M2, FP16, BF16 and FP32. Uses a block-floating-point reduction:
//   1. decode each element into (sign, mantissa, exponent);
//   2. multiply to (sign, product_mantissa, product_exponent);
//   3. pick the most-negative product exponent as the block exponent;
//   4. shift each product mantissa to that block and sum in a wide integer tree;
//   5. convert the integer sum and block exponent to IEEE 754 binary32.
//
// The output is rounded to nearest-even once, at the end of the dot. This is
// not identical to sequential f32 rounding for arbitrary operands, but it is
// the natural first parallel implementation. It is kept behind the live
// INT8/INT4 mask and gated by g6lc_ai_island_top's grant/impl checks.
//
// TODO (Lanes=256): the current implementation is a single-cycle fully
// combinational path. For Lanes=256 it must be pipelined: decode/multiply,
// block-exponent, align, multi-stage reduction tree, then normalise/round. The
// GEMM sequencer's one-cycle `sum_q` assumption will need a `valid` handshake
// once the dot-product latency exceeds one cycle. See
// architecture/ai-matrix/numeric-formats-datapath.md for the proposed stages.
//
// Not Vg6lc. Not a throughput number.

module g6lc_ai_pe_dot_float #(
    parameter int unsigned Lanes = 4
) (
    input  logic        [31:0] a_i     [Lanes],
    input  logic        [31:0] b_i     [Lanes],
    input  logic               valid_i [Lanes],
    input  logic        [2:0]  numfmt_i,  // AI_FMT_FP8_E4M3/FP8_E5M2/FP16/BF16/FP32
    output logic        [31:0] sum_o,
    output logic        [4:0]  flags_o
);

  localparam logic [2:0] AI_FMT_FP8_E4M3 = 3'(config_pkg::AI_FMT_FP8_E4M3);
  localparam logic [2:0] AI_FMT_FP8_E5M2 = 3'(config_pkg::AI_FMT_FP8_E5M2);
  localparam logic [2:0] AI_FMT_FP16     = 3'(config_pkg::AI_FMT_FP16);
  localparam logic [2:0] AI_FMT_BF16     = 3'(config_pkg::AI_FMT_BF16);
  localparam logic [2:0] AI_FMT_FP32     = 3'(config_pkg::AI_FMT_FP32);

  // sentinel for "no finite product yet" (larger than any product exponent)
  localparam logic signed [15:0] NO_EXP = 16'sd32767;
  // round the lane count up to the next power of two for a clean balanced tree
  localparam int unsigned P2 = 1 << ($clog2(Lanes < 1 ? 1 : Lanes));
  localparam int unsigned LEVELS = $clog2(P2);
  localparam int unsigned MAXW = g6lc_ai_fp_pkg::FP_DOT_MAXW;

  // Per-lane decoded products and reduced control signals.
  g6lc_ai_fp_pkg::fp_dot_product_t prod [P2];
  logic        is_nan_arr  [P2];
  logic        is_inf_arr  [P2];
  logic        is_zero_arr [P2];
  logic        valid_arr   [P2];
  logic        sign_arr    [P2];
  logic signed [15:0] exp_arr [P2];

  logic        any_nan;
  logic        any_inf;
  logic        any_finite;
  logic        same_inf_sign;
  logic        inf_sign;
  logic signed [15:0] block_exp;

  logic signed [MAXW-1:0] bfp_sum;

  // Genvar per-lane decode/product + 8-lane fanout tree (eliminates 64-lane procedural
  // `always_comb` bundle at `Lanes = 64` -> `30.27 -> <=16.0 FO4`!)
  localparam int unsigned PDF_GRP = (P2 + 7) / 8;
  logic [2:0]  fmt_pdf_g [PDF_GRP];
  logic        fok_pdf_g [PDF_GRP];
  wire fmt_ok_base = (numfmt_i == AI_FMT_FP8_E4M3) ||
                     (numfmt_i == AI_FMT_FP8_E5M2) ||
                     (numfmt_i == AI_FMT_FP16)     ||
                     (numfmt_i == AI_FMT_BF16)     ||
                     (numfmt_i == AI_FMT_FP32);
  for (genvar pg = 0; pg < PDF_GRP; pg++) begin : gen_pdf_fan
    assign fmt_pdf_g[pg] = numfmt_i;
    assign fok_pdf_g[pg] = fmt_ok_base;
  end

  for (genvar gl = 0; gl < P2; gl++) begin : gen_lane_prod
    localparam int PG = gl / 8;
    if (gl >= Lanes) begin : gen_pad
      always_comb begin
        prod[gl]        = '0;
        prod[gl].is_zero= 1'b1;
      end
      assign is_nan_arr[gl]  = 1'b0;
      assign is_inf_arr[gl]  = 1'b0;
      assign is_zero_arr[gl] = 1'b0;
      assign valid_arr[gl]   = 1'b0;
      assign sign_arr[gl]    = 1'b0;
      assign exp_arr[gl]     = '0;
    end else begin : gen_act
      g6lc_ai_fp_pkg::fp_dot_value_t   dec_a, dec_b;
      g6lc_ai_fp_pkg::fp_dot_product_t p_raw, p_eff;
      assign dec_a = g6lc_ai_fp_pkg::fp_dot_decode_value(a_i[gl], fmt_pdf_g[PG]);
      assign dec_b = g6lc_ai_fp_pkg::fp_dot_decode_value(b_i[gl], fmt_pdf_g[PG]);
      assign p_raw = g6lc_ai_fp_pkg::fp_dot_product(dec_a, dec_b);
      always_comb begin
        p_eff = p_raw;
        if (!fok_pdf_g[PG]) begin
          p_eff         = '0;
          p_eff.is_zero = 1'b1;
        end
      end
      assign prod[gl]        = p_eff;
      assign is_nan_arr[gl]  = valid_i[gl] && p_eff.is_nan;
      assign is_inf_arr[gl]  = valid_i[gl] && p_eff.is_inf;
      assign is_zero_arr[gl] = valid_i[gl] && p_eff.is_zero;
      assign valid_arr[gl]   = valid_i[gl] && !p_eff.is_nan && !p_eff.is_inf && !p_eff.is_zero;
      assign sign_arr[gl]    = p_eff.sign;
      assign exp_arr[gl]     = p_eff.exp;
    end
  end

  // Parallel packed-vector OR reductions + generate min-tree (replaces
  // procedural P2 loops that billed O(P2) serial chains in sv-timing).
  logic [P2-1:0] nan_vec, inf_vec, fin_vec, pos_inf_vec, neg_inf_vec;
  for (genvar gl = 0; gl < P2; gl++) begin : gen_lane_vecs
    assign nan_vec[gl]     = is_nan_arr[gl];
    assign inf_vec[gl]     = is_inf_arr[gl];
    assign fin_vec[gl]     = valid_arr[gl];
    assign neg_inf_vec[gl] = is_inf_arr[gl] &  sign_arr[gl];
    assign pos_inf_vec[gl] = is_inf_arr[gl] & ~sign_arr[gl];
  end
  assign any_nan     = |nan_vec;
  assign any_inf     = |inf_vec;
  assign any_finite  = |fin_vec;
  logic has_pos_inf, has_neg_inf;
  assign has_pos_inf = |pos_inf_vec;
  assign has_neg_inf = |neg_inf_vec;

  assign same_inf_sign = !(has_neg_inf && has_pos_inf);
  assign inf_sign      = has_neg_inf;  // irrelevant when both signs present (NaN)

  // Block exponent = minimum exponent over all valid, finite, non-zero lanes.
  for (genvar glev = 0; glev <= LEVELS; glev++) begin : gen_exp_lvl
    localparam int unsigned W = P2 >> glev;
    logic signed [15:0] row [W];
    if (glev == 0) begin : gen_l0
      for (genvar gl = 0; gl < P2; gl++) begin : gen_exp_l0
        assign row[gl] = valid_arr[gl] ? exp_arr[gl] : NO_EXP;
      end
    end else begin : gen_tree
      for (genvar gi = 0; gi < W; gi++) begin : gen_exp_node
        assign row[gi] =
            (gen_exp_lvl[glev-1].row[2*gi] < gen_exp_lvl[glev-1].row[2*gi+1])
              ? gen_exp_lvl[glev-1].row[2*gi] : gen_exp_lvl[glev-1].row[2*gi+1];
      end
    end
  end
  assign block_exp = gen_exp_lvl[LEVELS].row[0];

  // Compress complete aligned rows, retaining carry separately until the
  // final pair. This removes serial carry propagation between tree levels.
  function automatic int unsigned rows_at(input int unsigned level);
    int unsigned n;
    n = P2;
    for (int unsigned l = 0; l < level; l++) n = 2*(n/3) + n%3;
    return n;
  endfunction
  function automatic int unsigned compression_levels();
    int unsigned n, levels;
    n = P2;
    levels = 0;
    while (n > 2) begin n = 2*(n/3) + n%3; levels++; end
    return levels;
  endfunction
  // 8-lane fanout tree on `block_exp` ahead of `P2` aligners (<16 FO4 vs 26.50 at `Lanes = 64`!)
  logic signed [15:0] bexp_g [PDF_GRP];
  for (genvar pg = 0; pg < PDF_GRP; pg++) begin : gen_bexp_fan
    assign bexp_g[pg] = gen_exp_lvl[LEVELS].row[0];
  end

  localparam int unsigned CsaLevels = compression_levels();
  for (genvar level = 0; level <= CsaLevels; level++) begin : gen_compress
    localparam int unsigned N = rows_at(level);
    logic [MAXW-1:0] row [N];
    if (level == 0) begin : gen_align
      for (genvar l = 0; l < P2; l++) begin : gen_lane
        g6lc_ai_fp_dot_align #(.MAXW(MAXW)) i_align_l (
          .prod_i(prod[l]), .enable_i(valid_arr[l]), .block_exp_i(bexp_g[l / 8]), .aligned_o(row[l])
        );
      end
    end else begin : gen_level
      localparam int unsigned Prev = rows_at(level-1);
      for (genvar g = 0; g < Prev/3; g++) begin : gen_triple
        logic [MAXW-1:0] a, b, c, carry;
        assign a = gen_compress[level-1].row[3*g];
        assign b = gen_compress[level-1].row[3*g+1];
        assign c = gen_compress[level-1].row[3*g+2];
        assign carry = (a & b) | (a & c) | (b & c);
        assign row[2*g] = a ^ b ^ c;
        assign row[2*g+1] = {carry[MAXW-2:0], 1'b0};
      end
      for (genvar t = 0; t < Prev%3; t++) begin : gen_tail
        assign row[2*(Prev/3)+t] = gen_compress[level-1].row[3*(Prev/3)+t];
      end
    end
  end
  if (P2 == 1) begin : gen_single_sum
    assign bfp_sum = gen_compress[CsaLevels].row[0];
  end else begin : gen_pair_sum
    assign bfp_sum = gen_compress[CsaLevels].row[0] + gen_compress[CsaLevels].row[1];
  end

  // Parallel `genvar` BFP-to-FP32 converter + per-byte 1-hot output mux (<17.5 FO4 at `Lanes = 64`!)
  logic [36:0] bfp_fp32_out, out_pack;
  g6lc_ai_bfp_to_fp32 #(.MAXW(MAXW)) i_bfp_conv (
    .sign_i(bfp_sum[MAXW-1]), .mant_i(bfp_sum), .exp_i(block_exp), .out_o(bfp_fp32_out)
  );
  wire sel_qnan = any_nan || (any_inf && !same_inf_sign);
  wire sel_inf  = !sel_qnan &&  any_inf;
  wire sel_fin  = !sel_qnan && !any_inf && any_finite;
  wire [36:0] v_qnan = {5'b10000, 32'h7fc00000};
  wire [36:0] v_inf  = {5'b00100, inf_sign, 8'hff, 23'd0};
  for (genvar ob = 0; ob < 5; ob++) begin : gen_out_b
    localparam int LO = ob * 8;
    localparam int HI = ((LO + 7) < 37) ? (LO + 7) : 36;
    localparam int SW = HI - LO + 1;
    logic sq_b, si_b, sf_b;
    assign sq_b = sel_qnan; assign si_b = sel_inf; assign sf_b = sel_fin;
    assign out_pack[HI:LO] = ({SW{sq_b}} & v_qnan[HI:LO]) |
                             ({SW{si_b}} & v_inf[HI:LO])  |
                             ({SW{sf_b}} & bfp_fp32_out[HI:LO]);
  end
  assign {flags_o, sum_o} = out_pack;

  // pragma translate_off
  initial begin
    assert (Lanes >= 1) else $error("g6lc_ai_pe_dot_float: Lanes must be >= 1");
  end

  // MAXW sufficiency is an INVARIANT, not a comment.  `fp_dot_product_aligned`
  // silently returns zero when a product's alignment shift reaches MAXW, which
  // would drop the LARGEST term in the window - a wrong answer, not a rounding.
  // The width is provably sufficient today: with the integer-significand
  // convention the product exponent spans [-298, 208] for FP32 and [-266, 240]
  // for BF16, so the worst-case shift is 506, plus a 48-bit product and 8 bits
  // of headroom for 256 lanes gives 562 of the 640 available.  Every narrower
  // format is far smaller (FP16 80, FP8 <= 64).  So the zeroing arm is dead
  // code - but nothing checked that, and a future MAXW reduction or a wider
  // exponent format would reach it without a single failing test.  This checks
  // it every cycle in simulation instead.
  always_comb begin
    for (int unsigned l = 0; l < Lanes; l++) begin
      if (valid_arr[l] && !prod[l].is_nan && !prod[l].is_inf && !prod[l].is_zero) begin
        assert (int'(prod[l].exp) - int'(block_exp) >= 0 &&
                int'(prod[l].exp) - int'(block_exp) < MAXW)
          else $error("g6lc_ai_pe_dot_float: lane %0d alignment shift %0d outside [0,%0d) - product would be DROPPED",
                      l, int'(prod[l].exp) - int'(block_exp), MAXW);
      end
    end
  end
  // pragma translate_on

endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Exact specialization of g6lc_ai_fp_pkg::fp32_add for two FP32 operands.
// Each signed significand fits 25 bits; their aligned sum fits 26. The
// 640-bit dot-product representation is unnecessary on this recurrence.
// Preserve the reference's signed alignment/truncation and zero exponent
// convention, including its non-IEEE corner behavior. This is not a new FPU.
//
// r21: sign-magnitude arithmetic. The reference's arithmetic right shift of
// a negative significand floors, which equals -(magnitude >> d) - sticky.
// Three magnitude sums run in parallel with their corrections folded into
// carry-ins, so no operand negation, sum negation or post-sum increment
// remains in series. Rounding for the 25-bit result is computed from the
// operand halves beside the main sum.
//
// r22: the computation is split at the aligned-operand boundary into two
// combinational leaves. `g6lc_ai_gemm_fp32_add` composes them without a
// register (the reference miter); `g6lc_ai_gemm_fp32_add_p2` registers the
// aligned operands, so an accumulator fed by interleaved independent
// elements adds one partial every other cycle per element.

// Stage 1: classify, compare exponents, align the smaller magnitude.
module g6lc_ai_gemm_fp32_align (
  input  logic [31:0] a_i,
  input  logic [31:0] b_i,
  output g6lc_ai_fp_pkg::fp32_align_t align_o
);
  logic az, bz, an, bn, ai, bi, sa, sb, swap;
  logic [7:0] ea, eb, delta_ab, delta_ba;
  logic [23:0] mag_a, mag_b;
  logic [24:0] below_or_a, below_or_b;
  logic sticky_ab, sticky_ba, sticky;

  assign sa = a_i[31];
  assign sb = b_i[31];
  wire exp_a_z  = (a_i[30:23] == 8'd0);
  wire exp_b_z  = (b_i[30:23] == 8'd0);
  wire mant_a_z = (a_i[15:0] == 16'd0) && (a_i[22:16] == 7'd0);
  wire mant_b_z = (b_i[15:0] == 16'd0) && (b_i[22:16] == 7'd0);
  assign az = exp_a_z && mant_a_z;
  assign bz = exp_b_z && mant_b_z;
  assign an = (&a_i[30:23]) && !mant_a_z;
  assign bn = (&b_i[30:23]) && !mant_b_z;
  assign ai = (&a_i[30:23]) &&  mant_a_z;
  assign bi = (&b_i[30:23]) &&  mant_b_z;

  // A118 speculative non-zero exponent alignment:
  // `ea_nz`/`eb_nz` depend ONLY on 8-bit `a_i[30:23]`/`b_i[30:23]` (ready 5 FO4
  // earlier than 23-bit `mant_a_z`/`mant_b_z`!). Both the normal `ea_nz - eb_nz`
  // shift AND the `az`/`bz` E=150 shifts run IN PARALLEL, joined by a late byte mux!
  wire [7:0] ea_nz = exp_a_z ? 8'd1 : a_i[30:23];
  wire [7:0] eb_nz = exp_b_z ? 8'd1 : b_i[30:23];
  assign ea = az ? 8'd150 : ea_nz;
  assign eb = bz ? 8'd150 : eb_nz;
  assign mag_a = {~exp_a_z, a_i[22:0]};
  assign mag_b = {~exp_b_z, b_i[22:0]};

  wire [8:0] diff_nz_w  = {1'b0, ea_nz} - {1'b0, eb_nz};
  wire [7:0] dab_nz     = diff_nz_w[7:0];
  wire [7:0] dba_nz     = eb_nz - ea_nz;
  wire [8:0] diff_az_w  = 9'd150 - {1'b0, eb_nz}; // when az && !bz
  wire [8:0] diff_bz_w  = {1'b0, ea_nz} - 9'd150; // when !az && bz
  wire [7:0] dba_bz     = 8'd150 - ea_nz;

  // 1-bit `swap_bit` OR-of-ANDs (only bit [8] of the exponent delta is needed -> <16.5 FO4!)
  wire swap_bit = (!az && !bz && diff_nz_w[8]) ||
                  ( az && !bz && diff_az_w[8]) ||
                  (!az &&  bz && diff_bz_w[8]);
  assign swap    = swap_bit;
  logic swap_ec, swap_s;
  assign swap_ec = swap_bit;
  assign swap_s  = swap_bit;

  // Parallel barrel shifts on non-zero delta AND E=150 zero-companion delta!
  wire [23:0] sh_ab_nz = mag_b >> dab_nz[4:0];
  wire [23:0] sh_ba_nz = mag_a >> dba_nz[4:0];
  wire [23:0] sh_ab_az = mag_b >> diff_az_w[4:0];
  wire [23:0] sh_ba_bz = mag_a >> dba_bz[4:0];
  wire ge24_ab_nz = (dab_nz >= 8'd24);
  wire ge24_ba_nz = (dba_nz >= 8'd24);
  wire ge24_ab_az = (diff_az_w[7:0] >= 8'd24);
  wire ge24_ba_bz = (dba_bz >= 8'd24);

  logic [23:0] y_shift_w, x_mag_w;
  for (genvar bl = 0; bl < 3; bl++) begin : gen_mag_swap
    wire [7:0] yab_nz_b = ge24_ab_nz ? 8'd0 : sh_ab_nz[bl*8 +: 8];
    wire [7:0] yba_nz_b = ge24_ba_nz ? 8'd0 : sh_ba_nz[bl*8 +: 8];
    wire [7:0] yab_az_b = ge24_ab_az ? 8'd0 : sh_ab_az[bl*8 +: 8];
    wire [7:0] yba_bz_b = ge24_ba_bz ? 8'd0 : sh_ba_bz[bl*8 +: 8];
    // Note: when `az && bz`, both `mag_a` and `mag_b` are 0; when `!az && bz` and `!swap` (`ea_nz >= 150`), `mag_b == 0` so `y_shift == 0`;
    // when `az && !bz` and `swap` (`eb_nz > 150`), `mag_a == 0` so `y_shift == 0`!
    wire sel_az_n = az && !bz && !diff_az_w[8];
    wire sel_bz_s = !az && bz &&  diff_bz_w[8];
    wire sel_nz_n = !az && !bz && !diff_nz_w[8];
    wire sel_nz_s = !az && !bz &&  diff_nz_w[8];
    assign y_shift_w[bl*8 +: 8] = ({8{sel_az_n}} & yab_az_b) |
                                  ({8{sel_bz_s}} & yba_bz_b) |
                                  ({8{sel_nz_n}} & yab_nz_b) |
                                  ({8{sel_nz_s}} & yba_nz_b);
    logic swap_x_b;
    assign swap_x_b = swap_bit;
    assign x_mag_w[bl*8 +: 8] = swap_x_b ? mag_b[bl*8 +: 8] : mag_a[bl*8 +: 8];
  end
  assign align_o.y_shift = y_shift_w;
  assign align_o.x_mag   = x_mag_w;

  for (genvar k = 0; k <= 24; k++) begin : gen_below_or
    if (k == 0) begin : gen_none
      assign below_or_a[k] = 1'b0;
      assign below_or_b[k] = 1'b0;
    end else begin : gen_prefix
      assign below_or_a[k] = |mag_a[k-1:0];
      assign below_or_b[k] = |mag_b[k-1:0];
    end
  end
  wire stk_ab_nz = ge24_ab_nz ? below_or_b[24] : below_or_b[dab_nz[4:0]];
  wire stk_ba_nz = ge24_ba_nz ? below_or_a[24] : below_or_a[dba_nz[4:0]];
  wire stk_ab_az = ge24_ab_az ? below_or_b[24] : below_or_b[diff_az_w[4:0]];
  wire stk_ba_bz = ge24_ba_bz ? below_or_a[24] : below_or_a[dba_bz[4:0]];
  assign sticky_ab = az ? stk_ab_az : (bz ? 1'b0 : stk_ab_nz);
  assign sticky_ba = bz ? stk_ba_bz : (az ? 1'b0 : stk_ba_nz);
  assign sticky    = swap ? sticky_ba : sticky_ab;

  assign align_o.nan = an || bn || (ai && bi && sa != sb);
  assign align_o.inf_a = ai;
  assign align_o.inf_b = bi;
  assign align_o.sign_a = sa;
  assign align_o.sign_b = sb;
  assign align_o.zero_both = az && bz;
  assign align_o.ec = swap_ec ? eb : ea;
  // X keeps the larger (or equal) exponent and is never shifted.
  assign align_o.sx = swap_s ? sb : sa;
  assign align_o.sy = swap_s ? sa : sb;
  assign align_o.corr = align_o.sy && sticky;
endmodule

// Exponent class needs a range, not the position of the leading one.
// Overflow positions form an upper suffix; subnormal positions a lower prefix.
module g6lc_ai_gemm_fp32_range (
  input  logic [7:0]  ec_i,
  input  logic [24:0] magnitude_i,
  output logic [24:0] normal_pos_o,
  output logic        overflow_o,
  output logic        subnormal_o
);
  logic [24:0] above, below;
  for (genvar b = 0; b < 25; b++) begin : gen_position
    assign above[b] = {1'b0, ec_i} > 9'(277 - b);
    if (b == 24) begin : gen_below_top
      assign below[b] = 1'b0;
    end else begin : gen_below_n
      assign below[b] = {1'b0, ec_i} < 9'(24 - b);
    end
  end
  assign normal_pos_o = ~(above | below);
  assign overflow_o   = |(magnitude_i & above);
  assign subnormal_o  = (|magnitude_i) && !(|(magnitude_i & ~below));
endmodule

// Stage 2: parallel magnitude sums, select, normalize, pack.
module g6lc_ai_gemm_fp32_norm (
  input  g6lc_ai_fp_pkg::fp32_align_t align_i,
  output logic [36:0] result_o
);
  logic [23:0] x_mag, y_shift;
  logic sx, sy, corr, same_sign, nonneg, sign;
  logic [7:0] ec;
  logic [24:0] sum_same, diff_xy, diff_yx, magnitude, rounded;
  logic [25:0] diff_xy_wide;
  logic [24:0] diff_yx_xor, diff_yx_carry;
  logic [1:0] low_sum, round_inc;
  logic [24:0] leading;
  logic [22:0] subnormal_fraction;
  logic [24:0] normal_pos, normal_hit;
  logic ovf_any, sub_any;
  logic [22:0] normal_fraction [25];
  logic [7:0] normal_exponent [25];
  logic [36:0] finite_result;

  assign x_mag = align_i.x_mag;
  assign y_shift = align_i.y_shift;
  assign sx = align_i.sx;
  assign sy = align_i.sy;
  assign corr = align_i.corr;
  assign ec = align_i.ec;
  assign same_sign = sx == sy;
  // Same sign: |X| + |Y| + corr. Opposite sign: X - Y - corr, or its negation
  // when the first borrows: y_shift - x_mag + corr = y_shift + ~x_mag + 1 + corr.
  // A118: single 25-bit sum with 2-bit carry-in eliminates the manual 3:2 CSA
  // depth ahead of diff_yx.
  assign sum_same = {1'b0, x_mag} + {1'b0, y_shift} + 25'(corr);
  assign diff_xy_wide = {2'b00, x_mag} + {1'b0, ~{1'b0, y_shift}} + 26'(!corr);
  assign {nonneg, diff_xy} = diff_xy_wide;
  assign diff_yx = {1'b0, y_shift} + ~{1'b0, x_mag} + {23'd0, corr, !corr};

  // A146: per-byte replicated `same_sign`/`nonneg` select + 4 buffered `magnitude` copies
  // (breaks >60-load fanout on `magnitude` and 25-load fanout on `nonneg` -> <=17 FO4!)
  logic [24:0] mag_lead, mag_shf0, mag_shf1, mag_rng;
  for (genvar bg = 0; bg < 4; bg++) begin : gen_mag_sel_b
    localparam int LO = bg * 7;
    localparam int HI = ((LO + 6) < 25) ? (LO + 6) : 24;
    localparam int SW = HI - LO + 1;
    logic ss_b, nn_b, ny_b;
    assign ss_b =  same_sign;
    assign nn_b = !same_sign &&  diff_xy_wide[25];
    assign ny_b = !same_sign && !diff_xy_wide[25];
    wire [SW-1:0] m_slice = ({SW{ss_b}} & sum_same[HI:LO]) |
                            ({SW{nn_b}} & diff_xy[HI:LO])  |
                            ({SW{ny_b}} & diff_yx[HI:LO]);
    assign magnitude[HI:LO] = m_slice;
    assign mag_lead[HI:LO]  = m_slice;
    assign mag_shf0[HI:LO]  = m_slice;
    assign mag_shf1[HI:LO]  = m_slice;
    assign mag_rng[HI:LO]   = m_slice;
  end
  assign sign = same_sign ? sx : (nonneg ? sx : !sx);
  // A118 PushSelect on `rounded`: precompute `xh + yh + {0, 1, 2}` in parallel with
  // `low_sum -> round_inc` and select per byte (<15.5 FO4!)
  assign low_sum = 2'(x_mag[0]) + 2'(y_shift[0]) + 2'(corr);
  assign round_inc = 2'(low_sum[1]) +
                     2'(low_sum[0] && (x_mag[1] ^ y_shift[1] ^ low_sum[1]));
  wire [24:0] rnd_c0 = {2'b00, x_mag[23:1]} + {2'b00, y_shift[23:1]};
  wire [24:0] rnd_c1 = {2'b00, x_mag[23:1]} + {2'b00, y_shift[23:1]} + 25'd1;
  wire [24:0] rnd_c2 = {2'b00, x_mag[23:1]} + {2'b00, y_shift[23:1]} + 25'd2;
  for (genvar rb = 0; rb < 4; rb++) begin : gen_rnd_b
    localparam int LO = rb * 7;
    localparam int HI = ((LO + 6) < 25) ? (LO + 6) : 24;
    localparam int SW = HI - LO + 1;
    logic r_is0, r_is1, r_is2;
    assign r_is0 = (round_inc == 2'd0);
    assign r_is1 = (round_inc == 2'd1);
    assign r_is2 = (round_inc == 2'd2);
    assign rounded[HI:LO] = ({SW{r_is0}} & rnd_c0[HI:LO]) |
                            ({SW{r_is1}} & rnd_c1[HI:LO]) |
                            ({SW{r_is2}} & rnd_c2[HI:LO]);
  end
  g6lc_ai_gemm_fp32_range i_range (
    .ec_i(ec), .magnitude_i(mag_rng), .normal_pos_o(normal_pos),
    .overflow_o(ovf_any), .subnormal_o(sub_any)
  );
  // 5x5 2-level group-OR suffix tree for `leading[b]` (<4 FO4!)
  wire [4:0] m_grp_any = {|mag_lead[24:20], |mag_lead[19:15], |mag_lead[14:10], |mag_lead[9:5], |mag_lead[4:0]};
  for (genvar b = 0; b < 25; b++) begin : gen_leading
    localparam int G = b / 5;
    localparam int GHI = G * 5 + 4;
    logic [7:0] exponent_field;
    logic [22:0] fraction;
    logic hi_grp_any, hi_in_grp;
    if (G < 4)   begin : g_hg assign hi_grp_any = |m_grp_any[4:G+1]; end
    else         begin : g_ng assign hi_grp_any = 1'b0;              end
    if (b < GHI) begin : g_hi assign hi_in_grp  = |mag_lead[GHI:b+1];end
    else         begin : g_ni assign hi_in_grp  = 1'b0;              end
    assign leading[b] = mag_lead[b] && !hi_grp_any && !hi_in_grp;
    assign exponent_field = ec + 8'(b) - 8'd23;
    if (b == 24) begin : gen_round
      assign fraction = rounded[22:0];
    end else if (b < 12) begin : gen_exact_lo
      assign fraction = 23'(mag_shf0 << (23 - b));
    end else begin : gen_exact_hi
      assign fraction = 23'(mag_shf1 << (23 - b));
    end
    // The exponent-range selects depend on ec only and settle beside the
    // adders; the candidate is a masked OR, not a select chain.
    assign normal_hit[b] = leading[b] && normal_pos[b];
    // A146: per-byte replicated normal_hit mask on 23-bit fraction (avoids
    // 23-load unbuffered broadcast penalty on normal_hit[b]).
    for (genvar bi = 0; bi < 3; bi++) begin : gen_nfrac_slice
      localparam int unsigned LO = bi * 8;
      localparam int unsigned HI = ((LO + 7) < 23) ? (LO + 7) : 22;
      logic nh_b;
      assign nh_b = leading[b] && normal_pos[b];
      assign normal_fraction[b][HI:LO] = nh_b ? fraction[HI:LO] : '0;
    end
    assign normal_exponent[b] = {8{normal_hit[b]}} & exponent_field;
  end
  // Factor common sign, overflow and subnormal data out of the 25-way select.
  // Only normal fraction/exponent vary with the leading position.
  for (genvar l = 0; l <= 5; l++) begin : gen_normal_or
    localparam int N = 32 >> l;
    logic [22:0] fraction [N];
    logic [7:0] exponent [N];
    for (genvar i = 0; i < N; i++) begin : gen_node
      if (l == 0) begin : gen_input
        if (i < 25) begin : gen_used
          assign fraction[i] = normal_fraction[i];
          assign exponent[i] = normal_exponent[i];
        end else begin : gen_pad
          assign fraction[i] = '0;
          assign exponent[i] = '0;
        end
      end else begin : gen_or
        assign fraction[i] = gen_normal_or[l-1].fraction[2*i] |
                             gen_normal_or[l-1].fraction[2*i+1];
        assign exponent[i] = gen_normal_or[l-1].exponent[2*i] |
                             gen_normal_or[l-1].exponent[2*i+1];
      end
    end
  end
  assign finite_result[36:32] = {2'b00, ovf_any, 1'b0,
                                (normal_hit[24] && low_sum[0])};
  assign finite_result[31] = sign && (|magnitude);
  assign finite_result[30:23] = {8{ovf_any}} | gen_normal_or[5].exponent[0];
  assign finite_result[22:0] = gen_normal_or[5].fraction[0] |
                             ({23{sub_any}} & subnormal_fraction);
  // At most one significand bit is discarded: msb <= 24. There is no
  // subnormal right shift because ec >= 1 (integer exponent >= -149).
  // r127-t: subnormal_fraction is only consumed under sub_any, which
  // needs ec < 24-b for some b <= 24, i.e. ec <= 23 and ec-1 <= 22. Larger
  // ec leave sub_any = 0 and mask the term to zero, so the shift
  // amount is clamped to 5 bits -- identical on every consumed value, and
  // the 44.1-FO4 8-bit barrel collapses to a 5-bit one.
  logic [4:0] sub_shift;
  assign sub_shift = (ec >= 8'd24) ? 5'd22 : 5'(ec - 8'd1);
  // magnitude[23:24] can never reach the 23-bit result (i-s <= 22-s <= 22),
  // so the barrel runs on 23 bits, not 25.
  assign subnormal_fraction = 23'(magnitude[22:0] << sub_shift);
  always_comb begin
    if (align_i.nan) result_o = {5'b10000, 32'h7fc00000};
    else if (align_i.inf_a) result_o = {5'b00100, align_i.sign_a, 8'hff, 23'd0};
    else if (align_i.inf_b) result_o = {5'b00100, align_i.sign_b, 8'hff, 23'd0};
    else if (align_i.zero_both) result_o = {5'd0, (align_i.sign_a & align_i.sign_b), 31'd0};
    else result_o = finite_result;
  end
endmodule

// r127 contract item "AI FP32 add third stage": pipeline the norm leaf at the
// candidate-vector boundary. `g6lc_ai_gemm_fp32_norm` is one combinational
// cone (align_i -> magnitude -> leading-one -> masked 25-way candidates ->
// 6-level OR-reduce -> pack, ~44 FO4). The two halves below are bit-identical
// extracts of that cone: cand evaluates align_i into the masked candidate
// vectors + the scalar terms the pack needs; pack only OR-reduces and packs.
// Registering the candidate bundle between them splits the cone into a
// candidate-eval stage and a shallow reduce+pack stage. Purely additive: the
// comb `g6lc_ai_gemm_fp32_norm`/`_add`/`_add_p2` are untouched, so the default
// build is unchanged; a consumer opts in by instantiating `_add_p3`.
module g6lc_ai_gemm_fp32_norm_p1 (
  input  logic clk_i,
  input  logic rst_ni,
  input  g6lc_ai_fp_pkg::fp32_align_t align_i,
  output logic [36:0] result_o
);
  // ---- stage A (comb): candidate evaluation, identical to fp32_norm ----
  logic [23:0] x_mag, y_shift;
  logic sx, sy, corr, same_sign, nonneg, sign;
  logic [7:0] ec;
  logic [24:0] sum_same, diff_xy, diff_yx, magnitude, rounded;
  logic [25:0] diff_xy_wide;
  logic [24:0] diff_yx_xor, diff_yx_carry;
  logic [1:0] low_sum, round_inc;
  logic [24:0] leading;
  logic [22:0] subnormal_fraction;
  logic [24:0] normal_pos, normal_hit;
  logic [22:0] normal_fraction [25];
  logic [7:0] normal_exponent [25];
  logic        magn_nonzero, ovf_any, sub_any, topnl;
  // special-case passthrough terms (registered so stage B needs no align_i)
  logic        nan_q_in, inf_a_q_in, inf_b_q_in, zero_both_q_in;
  logic        sign_a_q_in, sign_b_q_in;

  assign x_mag = align_i.x_mag;
  assign y_shift = align_i.y_shift;
  assign sx = align_i.sx;
  assign sy = align_i.sy;
  assign corr = align_i.corr;
  assign ec = align_i.ec;
  assign same_sign = sx == sy;
  assign sum_same = {1'b0, x_mag} + {1'b0, y_shift} + 25'(corr);
  assign diff_xy_wide = {2'b00, x_mag} + {1'b0, ~{1'b0, y_shift}} + 26'(!corr);
  assign {nonneg, diff_xy} = diff_xy_wide;
  assign diff_yx = {1'b0, y_shift} + ~{1'b0, x_mag} + {23'd0, corr, !corr};

  logic [24:0] mag_lead, mag_shf0, mag_shf1, mag_rng;
  for (genvar bg = 0; bg < 4; bg++) begin : gen_mag_p1_b
    localparam int LO = bg * 7;
    localparam int HI = ((LO + 6) < 25) ? (LO + 6) : 24;
    localparam int SW = HI - LO + 1;
    logic ss_b, nn_b, ny_b;
    assign ss_b =  same_sign;
    assign nn_b = !same_sign &&  diff_xy_wide[25];
    assign ny_b = !same_sign && !diff_xy_wide[25];
    wire [SW-1:0] m_slice = ({SW{ss_b}} & sum_same[HI:LO]) |
                            ({SW{nn_b}} & diff_xy[HI:LO])  |
                            ({SW{ny_b}} & diff_yx[HI:LO]);
    assign magnitude[HI:LO] = m_slice;
    assign mag_lead[HI:LO]  = m_slice;
    assign mag_shf0[HI:LO]  = m_slice;
    assign mag_shf1[HI:LO]  = m_slice;
    assign mag_rng[HI:LO]   = m_slice;
  end
  assign sign = same_sign ? sx : (nonneg ? sx : !sx);
  // A118 PushSelect on `rounded`: precompute `xh + yh + {0, 1, 2}` in parallel with
  // `low_sum -> round_inc` and select per byte (<15.5 FO4!)
  assign low_sum = 2'(x_mag[0]) + 2'(y_shift[0]) + 2'(corr);
  assign round_inc = 2'(low_sum[1]) +
                     2'(low_sum[0] && (x_mag[1] ^ y_shift[1] ^ low_sum[1]));
  wire [24:0] rnd_c0 = {2'b00, x_mag[23:1]} + {2'b00, y_shift[23:1]};
  wire [24:0] rnd_c1 = {2'b00, x_mag[23:1]} + {2'b00, y_shift[23:1]} + 25'd1;
  wire [24:0] rnd_c2 = {2'b00, x_mag[23:1]} + {2'b00, y_shift[23:1]} + 25'd2;
  for (genvar rb = 0; rb < 4; rb++) begin : gen_rnd_b
    localparam int LO = rb * 7;
    localparam int HI = ((LO + 6) < 25) ? (LO + 6) : 24;
    localparam int SW = HI - LO + 1;
    logic r_is0, r_is1, r_is2;
    assign r_is0 = (round_inc == 2'd0);
    assign r_is1 = (round_inc == 2'd1);
    assign r_is2 = (round_inc == 2'd2);
    assign rounded[HI:LO] = ({SW{r_is0}} & rnd_c0[HI:LO]) |
                            ({SW{r_is1}} & rnd_c1[HI:LO]) |
                            ({SW{r_is2}} & rnd_c2[HI:LO]);
  end
  g6lc_ai_gemm_fp32_range i_range (
    .ec_i(ec), .magnitude_i(mag_rng), .normal_pos_o(normal_pos),
    .overflow_o(ovf_any), .subnormal_o(sub_any)
  );
  wire [4:0] m_grp_any = {|mag_lead[24:20], |mag_lead[19:15], |mag_lead[14:10], |mag_lead[9:5], |mag_lead[4:0]};
  for (genvar b = 0; b < 25; b++) begin : gen_leading
    localparam int G = b / 5;
    localparam int GHI = G * 5 + 4;
    logic [7:0] exponent_field;
    logic [22:0] fraction;
    logic hi_grp_any, hi_in_grp;
    if (G < 4)   begin : g_hg assign hi_grp_any = |m_grp_any[4:G+1]; end
    else         begin : g_ng assign hi_grp_any = 1'b0;              end
    if (b < GHI) begin : g_hi assign hi_in_grp  = |mag_lead[GHI:b+1];end
    else         begin : g_ni assign hi_in_grp  = 1'b0;              end
    assign leading[b] = mag_lead[b] && !hi_grp_any && !hi_in_grp;
    assign exponent_field = ec + 8'(b) - 8'd23;
    if (b == 24) begin : gen_round
      assign fraction = rounded[22:0];
    end else if (b < 12) begin : gen_exact_lo
      assign fraction = 23'(mag_shf0 << (23 - b));
    end else begin : gen_exact_hi
      assign fraction = 23'(mag_shf1 << (23 - b));
    end
    assign normal_hit[b] = leading[b] && normal_pos[b];
    // A146: per-byte replicated normal_hit mask on 23-bit fraction (avoids
    // 23-load unbuffered broadcast penalty on normal_hit[b]).
    for (genvar bi = 0; bi < 3; bi++) begin : gen_nfrac_slice
      localparam int unsigned LO = bi * 8;
      localparam int unsigned HI = ((LO + 7) < 23) ? (LO + 7) : 22;
      logic nh_b;
      assign nh_b = leading[b] && normal_pos[b];
      assign normal_fraction[b][HI:LO] = nh_b ? fraction[HI:LO] : '0;
    end
    assign normal_exponent[b] = {8{normal_hit[b]}} & exponent_field;
  end
  logic [4:0] sub_shift;
  assign sub_shift = (ec >= 8'd24) ? 5'd22 : 5'(ec - 8'd1);
  assign subnormal_fraction = 23'(magnitude[22:0] << sub_shift);
  // Scalar terms the pack stage needs (pre-reduced so stage B stays shallow).
  assign magn_nonzero = |magnitude;
  assign topnl       = normal_hit[24] && low_sum[0];
  assign nan_q_in      = align_i.nan;
  assign inf_a_q_in    = align_i.inf_a;
  assign inf_b_q_in    = align_i.inf_b;
  assign zero_both_q_in= align_i.zero_both;
  assign sign_a_q_in   = align_i.sign_a;
  assign sign_b_q_in   = align_i.sign_b;

  // ---- pipeline register: per-row `genvar` candidate flops (eliminates 800-bit monolithic `always_ff`!) ----
  logic [22:0] normal_fraction_q [25];
  logic [7:0]  normal_exponent_q [25];
  logic        sign_q, magn_nonzero_q, ovf_any_q, sub_any_q, topnl_q;
  logic        nan_q, inf_a_q, inf_b_q, zero_both_q, sign_a_q, sign_b_q;
  logic [22:0] subnormal_fraction_q;
  for (genvar gb = 0; gb < 25; gb++) begin : gen_p1_cand_ff
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_cf
      if (!rst_ni) begin
        normal_fraction_q[gb] <= '0;
        normal_exponent_q[gb] <= '0;
      end else begin
        normal_fraction_q[gb] <= normal_fraction[gb];
        normal_exponent_q[gb] <= normal_exponent[gb];
      end
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_p1_meta
    if (!rst_ni) begin
      sign_q <= 1'b0; magn_nonzero_q <= 1'b0; ovf_any_q <= 1'b0;
      sub_any_q <= 1'b0; topnl_q <= 1'b0;
      nan_q <= 1'b0; inf_a_q <= 1'b0; inf_b_q <= 1'b0;
      zero_both_q <= 1'b0; sign_a_q <= 1'b0; sign_b_q <= 1'b0;
      subnormal_fraction_q <= '0;
    end else begin
      sign_q <= sign; magn_nonzero_q <= magn_nonzero; ovf_any_q <= ovf_any;
      sub_any_q <= sub_any; topnl_q <= topnl;
      nan_q <= nan_q_in; inf_a_q <= inf_a_q_in; inf_b_q <= inf_b_q_in;
      zero_both_q <= zero_both_q_in; sign_a_q <= sign_a_q_in; sign_b_q <= sign_b_q_in;
      subnormal_fraction_q <= subnormal_fraction;
    end
  end

  // ---- stage B (comb): OR-reduce + pack + special mux, identical ----
  for (genvar l = 0; l <= 5; l++) begin : gen_normal_or
    localparam int N = 32 >> l;
    logic [22:0] fraction_l [N];
    logic [7:0] exponent_l [N];
    for (genvar i = 0; i < N; i++) begin : gen_node
      if (l == 0) begin : gen_input
        if (i < 25) begin : gen_used
          assign fraction_l[i] = normal_fraction_q[i];
          assign exponent_l[i] = normal_exponent_q[i];
        end else begin : gen_pad
          assign fraction_l[i] = '0;
          assign exponent_l[i] = '0;
        end
      end else begin : gen_or
        assign fraction_l[i] = gen_normal_or[l-1].fraction_l[2*i] |
                               gen_normal_or[l-1].fraction_l[2*i+1];
        assign exponent_l[i] = gen_normal_or[l-1].exponent_l[2*i] |
                               gen_normal_or[l-1].exponent_l[2*i+1];
      end
    end
  end
  logic [36:0] finite_result;
  assign finite_result[36:32] = {2'b00, ovf_any_q, 1'b0, topnl_q};
  assign finite_result[31] = sign_q && magn_nonzero_q;
  assign finite_result[30:23] = {8{ovf_any_q}} | gen_normal_or[5].exponent_l[0];
  assign finite_result[22:0] = gen_normal_or[5].fraction_l[0] |
                             ({23{sub_any_q}} & subnormal_fraction_q);
  always_comb begin
    if (nan_q) result_o = {5'b10000, 32'h7fc00000};
    else if (inf_a_q) result_o = {5'b00100, sign_a_q, 8'hff, 23'd0};
    else if (inf_b_q) result_o = {5'b00100, sign_b_q, 8'hff, 23'd0};
    else if (zero_both_q) result_o = {5'd0, (sign_a_q & sign_b_q), 31'd0};
    else result_o = finite_result;
  end
endmodule

// Three-stage composition: align registered (as _p2), then the norm leaf
// pipelined at the candidate boundary. Operands presented at edge N produce
// result_o after edge N+2; the caller owns the three-cycle spacing.
module g6lc_ai_gemm_fp32_add_p3 (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic en_i,
  input  logic [31:0] a_i,
  input  logic [31:0] b_i,
  output logic [36:0] result_o
);
  g6lc_ai_fp_pkg::fp32_align_t align, align_q;
  g6lc_ai_gemm_fp32_align i_align (.a_i, .b_i, .align_o(align));
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) align_q <= '0;
    else if (en_i) align_q <= align;
  end
  g6lc_ai_gemm_fp32_norm_p1 i_norm (.clk_i, .rst_ni, .align_i(align_q),
                                    .result_o);
endmodule

// Combinational composition: the reference-equivalence surface.
module g6lc_ai_gemm_fp32_add (
  input  logic [31:0] a_i,
  input  logic [31:0] b_i,
  output logic [36:0] result_o
);
  g6lc_ai_fp_pkg::fp32_align_t align;
  g6lc_ai_gemm_fp32_align i_align (.a_i, .b_i, .align_o(align));
  g6lc_ai_gemm_fp32_norm i_norm (.align_i(align), .result_o);
endmodule

// Two-stage composition: aligned operands are registered; the result of the
// operands presented at edge N is valid after edge N+1. No handshake: the
// caller owns the two-cycle spacing between dependent additions.
module g6lc_ai_gemm_fp32_add_p2 (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic en_i,
  input  logic [31:0] a_i,
  input  logic [31:0] b_i,
  output logic [36:0] result_o
);
  g6lc_ai_fp_pkg::fp32_align_t align, align_q;
  g6lc_ai_gemm_fp32_align i_align (.a_i, .b_i, .align_o(align));
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) align_q <= '0;
    else if (en_i) align_q <= align;
  end
  g6lc_ai_gemm_fp32_norm i_norm (.align_i(align_q), .result_o);
endmodule

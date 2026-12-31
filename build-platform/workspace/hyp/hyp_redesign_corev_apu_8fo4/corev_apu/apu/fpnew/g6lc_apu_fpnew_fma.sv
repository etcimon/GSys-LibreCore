// Copyright 2019 ETH Zurich and University of Bologna.
//
// Copyright and related rights are licensed under the Solderpad Hardware
// License, Version 0.51 (the "License"); you may not use this file except in
// compliance with the License. You may obtain a copy of the License at
// http://solderpad.org/licenses/SHL-0.51. Unless required by applicable law
// or agreed to in writing, software, hardware and materials distributed under
// this License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.
//
// SPDX-License-Identifier: SHL-0.51

// Author: Stefan Mach <smach@iis.ee.ethz.ch>

`include "common_cells/registers.svh"

// Single 3:2 Carry-Save Adder (CSA) compression layer for staged FMA mantissa
// multiplication. Compresses N_IN rows of width W into 2*(N_IN/3)+(N_IN%3)
// rows with zero carry propagation (constant ~3 FO4 regardless of W).
module g6lc_apu_fma_csa_layer #(
  parameter int unsigned N_IN  = 3,
  parameter int unsigned W     = 48,
  localparam int unsigned G    = N_IN / 3,
  localparam int unsigned R    = N_IN % 3,
  localparam int unsigned N_OUT = 2 * G + R
) (
  input  logic [N_IN-1:0][W-1:0]  in_i,
  output logic [N_OUT-1:0][W-1:0] out_o
);
  for (genvar g = 0; g < G; g++) begin : gen_csa
    localparam int unsigned I0 = 3 * g;
    localparam int unsigned I1 = 3 * g + 1;
    localparam int unsigned I2 = 3 * g + 2;
    localparam int unsigned O0 = 2 * g;
    localparam int unsigned O1 = 2 * g + 1;
    logic [W-1:0] a, b, c, sum_w, maj_w;
    assign a     = in_i[I0];
    assign b     = in_i[I1];
    assign c     = in_i[I2];
    assign sum_w = a ^ b ^ c;
    assign maj_w = (a & b) | (a & c) | (b & c);
    assign out_o[O0] = sum_w;
    assign out_o[O1] = {maj_w[W-2:0], 1'b0};
  end
  for (genvar r = 0; r < R; r++) begin : gen_rem
    localparam int unsigned IR = 3 * G + r;
    localparam int unsigned OR = 2 * G + r;
    assign out_o[OR] = in_i[IR];
  end
endmodule

// Three consecutive CSA layers (compressing up to 53 -> 16, 16 -> 6, or 6 -> 2
// rows in one ~9-FO4 combinational stage).
module g6lc_apu_fma_csa_tri #(
  parameter int unsigned N0 = 53,
  parameter int unsigned W  = 106,
  localparam int unsigned N1 = (N0 <= 2) ? N0 : (2 * (N0 / 3) + (N0 % 3)),
  localparam int unsigned N2 = (N1 <= 2) ? N1 : (2 * (N1 / 3) + (N1 % 3)),
  localparam int unsigned N3 = (N2 <= 2) ? N2 : (2 * (N2 / 3) + (N2 % 3))
) (
  input  logic [N0-1:0][W-1:0] in_i,
  output logic [N3-1:0][W-1:0] out_o
);
  logic [N1-1:0][W-1:0] s1;
  logic [N2-1:0][W-1:0] s2;
  g6lc_apu_fma_csa_layer #(.N_IN(N0), .W(W)) i_l1 (.in_i(in_i), .out_o(s1));
  g6lc_apu_fma_csa_layer #(.N_IN(N1), .W(W)) i_l2 (.in_i(s1),   .out_o(s2));
  g6lc_apu_fma_csa_layer #(.N_IN(N2), .W(W)) i_l3 (.in_i(s2),   .out_o(out_o));
endmodule

module g6lc_apu_fpnew_fma #(
  parameter fpnew_pkg::fp_format_e   FpFormat    = fpnew_pkg::fp_format_e'(0),
  parameter int unsigned             NumPipeRegs = 0,
  parameter fpnew_pkg::pipe_config_t PipeConfig  = fpnew_pkg::BEFORE,
  parameter type                     TagType     = logic,
  parameter type                     AuxType     = logic,
  // Do not change
  localparam int unsigned WIDTH = fpnew_pkg::fp_width(FpFormat),
  localparam int unsigned ExtRegEnaWidth = NumPipeRegs == 0 ? 1 : NumPipeRegs
) (
  input logic                      clk_i,
  input logic                      rst_ni,
  // Input signals
  input logic [2:0][WIDTH-1:0]     operands_i, // 3 operands
  input logic [2:0]                is_boxed_i, // 3 operands
  input fpnew_pkg::roundmode_e     rnd_mode_i,
  input fpnew_pkg::operation_e     op_i,
  input logic                      op_mod_i,
  input TagType                    tag_i,
  input logic                      mask_i,
  input AuxType                    aux_i,
  // Input Handshake
  input  logic                     in_valid_i,
  output logic                     in_ready_o,
  input  logic                     flush_i,
  // Output signals
  output logic [WIDTH-1:0]         result_o,
  output fpnew_pkg::status_t       status_o,
  output logic                     extension_bit_o,
  output TagType                   tag_o,
  output logic                     mask_o,
  output AuxType                   aux_o,
  // Output handshake
  output logic                     out_valid_o,
  input  logic                     out_ready_i,
  // Indication of valid data in flight
  output logic                     busy_o,
  // External register enable override
  input  logic [ExtRegEnaWidth-1:0] reg_ena_i,
  // Early valid for external structural hazard generation
  output logic                     early_out_valid_o
);

  // ----------
  // Constants
  // ----------
  localparam int unsigned EXP_BITS = fpnew_pkg::exp_bits(FpFormat);
  localparam int unsigned MAN_BITS = fpnew_pkg::man_bits(FpFormat);
  localparam int unsigned BIAS     = fpnew_pkg::bias(FpFormat);
  // Precision bits 'p' include the implicit bit
  localparam int unsigned PRECISION_BITS = MAN_BITS + 1;
  // The lower 2p+3 bits of the internal FMA result will be needed for leading-zero detection
  localparam int unsigned LOWER_SUM_WIDTH  = 2 * PRECISION_BITS + 3;
  localparam int unsigned LZC_RESULT_WIDTH = $clog2(LOWER_SUM_WIDTH);
  // Internal exponent width of FMA must accommodate all meaningful exponent values
  localparam int unsigned EXP_WIDTH = unsigned'(fpnew_pkg::maximum(EXP_BITS + 2, LZC_RESULT_WIDTH));
  // Shift amount width: maximum internal mantissa size is 3p+4 bits
  localparam int unsigned SHIFT_AMOUNT_WIDTH = $clog2(3 * PRECISION_BITS + 5);
  localparam int unsigned PROD_W = 2 * PRECISION_BITS;
  localparam int unsigned SUM_W  = 3 * PRECISION_BITS + 4;
  // 4-chunk carry-select CPA geometry for the 2p-bit product
  localparam int unsigned CPA_CH_W = (PROD_W + 3) / 4;
  localparam int unsigned CPA_W    = 4 * CPA_CH_W;
  // CSA row counts across the 3 staged 3-layer CSA blocks (9 layers total:
  // converges to exactly 2 rows for every format up to PRECISION_BITS=53).
  function automatic int unsigned csa_tri_out(input int unsigned n0);
    int unsigned n1, n2, n3;
    n1 = (n0 <= 2) ? n0 : (2 * (n0 / 3) + (n0 % 3));
    n2 = (n1 <= 2) ? n1 : (2 * (n1 / 3) + (n1 % 3));
    n3 = (n2 <= 2) ? n2 : (2 * (n2 / 3) + (n2 % 3));
    return n3;
  endfunction
  localparam int unsigned CSA_S2_ROWS = csa_tri_out(PRECISION_BITS);
  localparam int unsigned CSA_S3_ROWS = csa_tri_out(CSA_S2_ROWS);
  localparam int unsigned CSA_S4_ROWS = csa_tri_out(CSA_S3_ROWS);

  typedef struct packed {
    logic                sign;
    logic [EXP_BITS-1:0] exponent;
    logic [MAN_BITS-1:0] mantissa;
  } fp_t;

  // --------------------------------------------------------------------------
  // Balanced 10-stage elastic FMA pipeline (FP_LAT = 10, zero dummy shift
  // stages, zero mixed comb/flop arrays, zero atomic wide Mul operators).
  //   S1 : classify + opcode adjust + eff_sub/tent_sign
  //   S2 : special cases + exp_prod + Mul PP & CSA L1-L3 (53 -> 16 rows)
  //   S3 : exp_diff + tent_exp + Mul CSA L4-L6 (16 -> 6 rows)
  //   S4 : addend_shamt + Mul CSA L7-L9 (6 -> 2 rows)
  //   S5 : addend shift + Mul 4-chunk speculative CPA
  //   S6 : Mul carry-select resolve + sticky_before_add + addend_shifted
  //   S7 : mantissa add/sub (sum_pos/sum_neg) + byte-sliced sum + final_sign
  //   S8 : LZC + prod_anchor + exp_after_lzc + norm_shamt + norm_exp
  //   S9 : sum_shifted + 1-bit fixup + final_exponent + pre_round_abs
  //   S10: fpnew_rounding + uf/of_after_round + special/regular result select
  // --------------------------------------------------------------------------
  logic s1_valid_q, s2_valid_q, s3_valid_q, s4_valid_q, s5_valid_q;
  logic s6_valid_q, s7_valid_q, s8_valid_q, s9_valid_q, s10_valid_q;
  logic s1_ready, s2_ready, s3_ready, s4_ready, s5_ready;
  logic s6_ready, s7_ready, s8_ready, s9_ready, s10_ready;
  logic s1_ena, s2_ena, s3_ena, s4_ena, s5_ena;
  logic s6_ena, s7_ena, s8_ena, s9_ena, s10_ena;

  // Flat parallel bubble-squashing ready via De Morgan: sK_ready = out_ready | ~(&valid[10:K])
  // (replaces 10-deep serial OR chain, cutting 20.0 -> ~4.0 FO4).
  logic [10:1] st_valid_v;
  assign st_valid_v = {s10_valid_q, s9_valid_q, s8_valid_q, s7_valid_q, s6_valid_q,
                       s5_valid_q,  s4_valid_q, s3_valid_q, s2_valid_q, s1_valid_q};
  assign s10_ready = out_ready_i | ~st_valid_v[10];
  assign s9_ready  = out_ready_i | ~(&st_valid_v[10:9]);
  assign s8_ready  = out_ready_i | ~(&st_valid_v[10:8]);
  assign s7_ready  = out_ready_i | ~(&st_valid_v[10:7]);
  assign s6_ready  = out_ready_i | ~(&st_valid_v[10:6]);
  assign s5_ready  = out_ready_i | ~(&st_valid_v[10:5]);
  assign s4_ready  = out_ready_i | ~(&st_valid_v[10:4]);
  assign s3_ready  = out_ready_i | ~(&st_valid_v[10:3]);
  assign s2_ready  = out_ready_i | ~(&st_valid_v[10:2]);
  assign s1_ready  = out_ready_i | ~(&st_valid_v[10:1]);
  assign in_ready_o = s1_ready;

  assign s1_ena  = s1_ready  & in_valid_i;
  assign s2_ena  = s2_ready  & s1_valid_q;
  assign s3_ena  = s3_ready  & s2_valid_q;
  assign s4_ena  = s4_ready  & s3_valid_q;
  assign s5_ena  = s5_ready  & s4_valid_q;
  assign s6_ena  = s6_ready  & s5_valid_q;
  assign s7_ena  = s7_ready  & s6_valid_q;
  assign s8_ena  = s8_ready  & s7_valid_q;
  assign s9_ena  = s9_ready  & s8_valid_q;
  assign s10_ena = s10_ready & s9_valid_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fma_valids
    if (!rst_ni) begin
      s1_valid_q  <= 1'b0; s2_valid_q  <= 1'b0; s3_valid_q  <= 1'b0;
      s4_valid_q  <= 1'b0; s5_valid_q  <= 1'b0; s6_valid_q  <= 1'b0;
      s7_valid_q  <= 1'b0; s8_valid_q  <= 1'b0; s9_valid_q  <= 1'b0;
      s10_valid_q <= 1'b0;
    end else if (flush_i) begin
      s1_valid_q  <= 1'b0; s2_valid_q  <= 1'b0; s3_valid_q  <= 1'b0;
      s4_valid_q  <= 1'b0; s5_valid_q  <= 1'b0; s6_valid_q  <= 1'b0;
      s7_valid_q  <= 1'b0; s8_valid_q  <= 1'b0; s9_valid_q  <= 1'b0;
      s10_valid_q <= 1'b0;
    end else begin
      if (s1_ready)  s1_valid_q  <= in_valid_i;
      if (s2_ready)  s2_valid_q  <= s1_valid_q;
      if (s3_ready)  s3_valid_q  <= s2_valid_q;
      if (s4_ready)  s4_valid_q  <= s3_valid_q;
      if (s5_ready)  s5_valid_q  <= s4_valid_q;
      if (s6_ready)  s6_valid_q  <= s5_valid_q;
      if (s7_ready)  s7_valid_q  <= s6_valid_q;
      if (s8_ready)  s8_valid_q  <= s7_valid_q;
      if (s9_ready)  s9_valid_q  <= s8_valid_q;
      if (s10_ready) s10_valid_q <= s9_valid_q;
    end
  end

  // ==========================================================================
  // Stage 1: Input classification & operand adjustment
  // ==========================================================================
  fpnew_pkg::fp_info_t [2:0] info_raw;
  fpnew_classifier #(
    .FpFormat    ( FpFormat ),
    .NumOperands ( 3        )
  ) i_class_inputs (
    .operands_i ( operands_i ),
    .is_boxed_i ( is_boxed_i ),
    .info_o     ( info_raw   )
  );

  logic rnd_rdn, is_fnmsub, is_add, is_mul;
  fp_t  op_a_raw, op_b_raw, op_c_raw;
  fp_t  operand_a, operand_b, operand_c;
  fpnew_pkg::fp_info_t info_a, info_b, info_c;

  assign rnd_rdn   = (rnd_mode_i == fpnew_pkg::RDN);
  assign is_fnmsub = (op_i == fpnew_pkg::FNMSUB);
  assign is_add    = (op_i == fpnew_pkg::ADD) || (op_i == fpnew_pkg::ADDS);
  assign is_mul    = (op_i == fpnew_pkg::MUL);
  assign op_a_raw  = operands_i[0];
  assign op_b_raw  = operands_i[1];
  assign op_c_raw  = operands_i[2];

  assign operand_a.sign     = is_add ? 1'b0 : is_fnmsub ? ~op_a_raw.sign : op_a_raw.sign;
  assign operand_a.exponent = is_add ? EXP_BITS'(BIAS) : op_a_raw.exponent;
  assign operand_a.mantissa = is_add ? '0 : op_a_raw.mantissa;
  assign operand_b          = op_b_raw;
  assign operand_c.sign     = is_mul ? ~rnd_rdn : (op_c_raw.sign ^ op_mod_i);
  assign operand_c.exponent = is_mul ? '0 : op_c_raw.exponent;
  assign operand_c.mantissa = is_mul ? '0 : op_c_raw.mantissa;
  assign info_a = is_add ? '{is_normal: 1'b1, is_boxed: 1'b1, default: 1'b0} : info_raw[0];
  assign info_b = info_raw[1];
  assign info_c = is_mul ? '{is_zero: 1'b1, is_boxed: 1'b1, default: 1'b0} : info_raw[2];

  logic signed [EXP_WIDTH-1:0] s1_ea_q, s1_eb_q, s1_ec_q;
  logic [PRECISION_BITS-1:0]   s1_ma_q, s1_mb_q, s1_mc_q;
  logic                        s1_za_q, s1_zb_q;
  logic                        s1_infa_q, s1_infb_q, s1_infc_q;
  logic                        s1_any_nan_q, s1_sig_nan_q;
  logic                        s1_sign_a_q, s1_sign_b_q, s1_sign_c_q;
  logic                        s1_eff_sub_q, s1_tent_sign_q;
  fpnew_pkg::roundmode_e       s1_rnd_q;
  TagType                      s1_tag_q;
  logic                        s1_mask_q;
  AuxType                      s1_aux_q;

  localparam logic signed [EXP_WIDTH-1:0] EXP_BIAS_S   = EXP_WIDTH'(BIAS);
  localparam logic signed [EXP_WIDTH-1:0] EXP_ZERO_P_S = EXP_WIDTH'(2) - EXP_WIDTH'(BIAS);

  // Subnormal/zero exponents are 0, so adding is_subnormal (a/b) or ~is_normal
  // (c) is bit-0 OR with zero adder. Subtract BIAS from operand A in S1 (when
  // is_add, operand A = 1.0 so exp_a - BIAS = 0 directly) so S2 is a 2-op add.
  logic [EXP_BITS-1:0]         exp_a_raw_adj, exp_b_adj, exp_c_adj;
  logic signed [EXP_WIDTH-1:0] exp_a_m_bias_raw, exp_a_m_bias_c;
  assign exp_a_raw_adj    = {op_a_raw.exponent[EXP_BITS-1:1], op_a_raw.exponent[0] | info_raw[0].is_subnormal};
  assign exp_a_m_bias_raw = signed'({{(EXP_WIDTH-EXP_BITS){1'b0}}, exp_a_raw_adj}) - EXP_BIAS_S;
  assign exp_a_m_bias_c   = is_add ? '0 : exp_a_m_bias_raw;
  assign exp_b_adj        = {operand_b.exponent[EXP_BITS-1:1], operand_b.exponent[0] | info_b.is_subnormal};
  assign exp_c_adj        = {operand_c.exponent[EXP_BITS-1:1], operand_c.exponent[0] | ~info_c.is_normal};

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fma_s1
    if (!rst_ni) begin
      s1_ea_q <= '0; s1_eb_q <= '0; s1_ec_q <= '0;
      s1_ma_q <= '0; s1_mb_q <= '0; s1_mc_q <= '0;
      s1_za_q <= 1'b0; s1_zb_q <= 1'b0;
      s1_infa_q <= 1'b0; s1_infb_q <= 1'b0; s1_infc_q <= 1'b0;
      s1_any_nan_q <= 1'b0; s1_sig_nan_q <= 1'b0;
      s1_sign_a_q <= 1'b0; s1_sign_b_q <= 1'b0; s1_sign_c_q <= 1'b0;
      s1_eff_sub_q <= 1'b0; s1_tent_sign_q <= 1'b0;
      s1_rnd_q <= fpnew_pkg::RNE; s1_tag_q <= TagType'('0);
      s1_mask_q <= 1'b0; s1_aux_q <= AuxType'('0);
    end else if (s1_ena) begin
      s1_ea_q <= exp_a_m_bias_c;
      s1_eb_q <= signed'({{(EXP_WIDTH-EXP_BITS){1'b0}}, exp_b_adj});
      s1_ec_q <= signed'({{(EXP_WIDTH-EXP_BITS){1'b0}}, exp_c_adj});
      s1_ma_q <= {info_a.is_normal, operand_a.mantissa};
      s1_mb_q <= {info_b.is_normal, operand_b.mantissa};
      s1_mc_q <= {info_c.is_normal, operand_c.mantissa};
      s1_za_q <= info_a.is_zero; s1_zb_q <= info_b.is_zero;
      s1_infa_q <= info_a.is_inf; s1_infb_q <= info_b.is_inf; s1_infc_q <= info_c.is_inf;
      s1_any_nan_q <= info_a.is_nan | info_b.is_nan | info_c.is_nan;
      s1_sig_nan_q <= info_a.is_signalling | info_b.is_signalling | info_c.is_signalling;
      s1_sign_a_q <= operand_a.sign; s1_sign_b_q <= operand_b.sign; s1_sign_c_q <= operand_c.sign;
      s1_eff_sub_q <= operand_a.sign ^ operand_b.sign ^ operand_c.sign;
      s1_tent_sign_q <= operand_a.sign ^ operand_b.sign;
      s1_rnd_q <= rnd_mode_i; s1_tag_q <= tag_i;
      s1_mask_q <= mask_i; s1_aux_q <= aux_i;
    end
  end

  // ==========================================================================
  // Stage 2: Special cases + exponent product + Mul partial products & CSA 1-3
  // ==========================================================================
  fp_t                s2_spec_res_c;
  fpnew_pkg::status_t s2_spec_stat_c;
  logic               s2_res_spec_c;
  logic               s2_inf_zero, s2_any_inf, s2_ab_inf, s2_inf_cancel;

  assign s2_inf_zero   = (s1_infa_q && s1_zb_q) || (s1_za_q && s1_infb_q);
  assign s2_any_inf    = s1_infa_q | s1_infb_q | s1_infc_q;
  assign s2_ab_inf     = s1_infa_q | s1_infb_q;
  assign s2_inf_cancel = s2_ab_inf && s1_infc_q && s1_eff_sub_q;

  always_comb begin : special_cases
    s2_spec_res_c  = '{sign: 1'b0, exponent: '1, mantissa: 2**(MAN_BITS-1)};
    s2_spec_stat_c = '0;
    s2_res_spec_c  = 1'b0;
    if (s2_inf_zero) begin
      s2_res_spec_c     = 1'b1;
      s2_spec_stat_c.NV = 1'b1;
    end else if (s1_any_nan_q) begin
      s2_res_spec_c     = 1'b1;
      s2_spec_stat_c.NV = s1_sig_nan_q;
    end else if (s2_any_inf) begin
      s2_res_spec_c = 1'b1;
      if (s2_inf_cancel) begin
        s2_spec_stat_c.NV = 1'b1;
      end else if (s2_ab_inf) begin
        s2_spec_res_c = '{sign: s1_sign_a_q ^ s1_sign_b_q, exponent: '1, mantissa: '0};
      end else begin
        s2_spec_res_c = '{sign: s1_sign_c_q, exponent: '1, mantissa: '0};
      end
    end
  end

  logic signed [EXP_WIDTH-1:0] s2_exp_addend_c, s2_exp_prod_sum, s2_exp_prod_c;
  assign s2_exp_addend_c = s1_ec_q;
  assign s2_exp_prod_sum = s1_ea_q + s1_eb_q;
  assign s2_exp_prod_c   = (s1_za_q || s1_zb_q) ? EXP_ZERO_P_S : s2_exp_prod_sum;

  // Partial product bit-matrix (zero wide select broadcast, zero atomic Mul)
  logic [PRECISION_BITS-1:0][PROD_W-1:0] pp_rows;
  for (genvar j = 0; j < PRECISION_BITS; j++) begin : gen_pp_row
    for (genvar k = 0; k < PROD_W; k++) begin : gen_pp_bit
      if ((k >= j) && ((k - j) < PRECISION_BITS)) begin : gen_and
        assign pp_rows[j][k] = s1_ma_q[k - j] & s1_mb_q[j];
      end else begin : gen_z
        assign pp_rows[j][k] = 1'b0;
      end
    end
  end

  logic [CSA_S2_ROWS-1:0][PROD_W-1:0] csa_s2_c, s2_csa_q;
  g6lc_apu_fma_csa_tri #(.N0(PRECISION_BITS), .W(PROD_W)) i_csa_s2 (.in_i(pp_rows), .out_o(csa_s2_c));

  logic signed [EXP_WIDTH-1:0] s2_exp_addend_q, s2_exp_prod_q;
  logic [PRECISION_BITS-1:0]   s2_mc_q;
  logic                        s2_eff_sub_q, s2_tent_sign_q, s2_res_spec_q;
  fp_t                         s2_spec_res_q;
  fpnew_pkg::status_t          s2_spec_stat_q;
  fpnew_pkg::roundmode_e       s2_rnd_q;
  TagType                      s2_tag_q;
  logic                        s2_mask_q;
  AuxType                      s2_aux_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fma_s2
    if (!rst_ni) begin
      s2_csa_q <= '0;
      s2_exp_addend_q <= '0; s2_exp_prod_q <= '0; s2_mc_q <= '0;
      s2_eff_sub_q <= 1'b0; s2_tent_sign_q <= 1'b0; s2_res_spec_q <= 1'b0;
      s2_spec_res_q <= '0; s2_spec_stat_q <= '0;
      s2_rnd_q <= fpnew_pkg::RNE; s2_tag_q <= TagType'('0);
      s2_mask_q <= 1'b0; s2_aux_q <= AuxType'('0);
    end else if (s2_ena) begin
      s2_csa_q <= csa_s2_c;
      s2_exp_addend_q <= s2_exp_addend_c;
      s2_exp_prod_q   <= s2_exp_prod_c;
      s2_mc_q         <= s1_mc_q;
      s2_eff_sub_q    <= s1_eff_sub_q;
      s2_tent_sign_q  <= s1_tent_sign_q;
      s2_res_spec_q   <= s2_res_spec_c;
      s2_spec_res_q   <= s2_spec_res_c;
      s2_spec_stat_q  <= s2_spec_stat_c;
      s2_rnd_q        <= s1_rnd_q;
      s2_tag_q        <= s1_tag_q;
      s2_mask_q       <= s1_mask_q;
      s2_aux_q        <= s1_aux_q;
    end
  end

  // ==========================================================================
  // Stage 3: Exponent difference & tentative exponent + Mul CSA 4-6
  // ==========================================================================
  logic signed [EXP_WIDTH-1:0] s3_exp_diff_c, s3_tent_exp_c;
  assign s3_exp_diff_c = s2_exp_addend_q - s2_exp_prod_q;
  assign s3_tent_exp_c = (s2_exp_addend_q > s2_exp_prod_q) ? s2_exp_addend_q : s2_exp_prod_q;

  logic [CSA_S3_ROWS-1:0][PROD_W-1:0] csa_s3_c, s3_csa_q;
  g6lc_apu_fma_csa_tri #(.N0(CSA_S2_ROWS), .W(PROD_W)) i_csa_s3 (.in_i(s2_csa_q), .out_o(csa_s3_c));

  logic signed [EXP_WIDTH-1:0] s3_exp_prod_q, s3_exp_diff_q, s3_tent_exp_q;
  logic [PRECISION_BITS-1:0]   s3_mc_q;
  logic                        s3_eff_sub_q, s3_tent_sign_q, s3_res_spec_q;
  fp_t                         s3_spec_res_q;
  fpnew_pkg::status_t          s3_spec_stat_q;
  fpnew_pkg::roundmode_e       s3_rnd_q;
  TagType                      s3_tag_q;
  logic                        s3_mask_q;
  AuxType                      s3_aux_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fma_s3
    if (!rst_ni) begin
      s3_csa_q <= '0;
      s3_exp_prod_q <= '0; s3_exp_diff_q <= '0; s3_tent_exp_q <= '0; s3_mc_q <= '0;
      s3_eff_sub_q <= 1'b0; s3_tent_sign_q <= 1'b0; s3_res_spec_q <= 1'b0;
      s3_spec_res_q <= '0; s3_spec_stat_q <= '0;
      s3_rnd_q <= fpnew_pkg::RNE; s3_tag_q <= TagType'('0);
      s3_mask_q <= 1'b0; s3_aux_q <= AuxType'('0);
    end else if (s3_ena) begin
      s3_csa_q       <= csa_s3_c;
      s3_exp_prod_q  <= s2_exp_prod_q;
      s3_exp_diff_q  <= s3_exp_diff_c;
      s3_tent_exp_q  <= s3_tent_exp_c;
      s3_mc_q        <= s2_mc_q;
      s3_eff_sub_q   <= s2_eff_sub_q;
      s3_tent_sign_q <= s2_tent_sign_q;
      s3_res_spec_q  <= s2_res_spec_q;
      s3_spec_res_q  <= s2_spec_res_q;
      s3_spec_stat_q <= s2_spec_stat_q;
      s3_rnd_q       <= s2_rnd_q;
      s3_tag_q       <= s2_tag_q;
      s3_mask_q      <= s2_mask_q;
      s3_aux_q       <= s2_aux_q;
    end
  end

  // ==========================================================================
  // Stage 4: Addend shift amount + Mul CSA 7-9 (converges to 2 rows)
  // ==========================================================================
  logic [SHIFT_AMOUNT_WIDTH-1:0] s4_add_shamt_c;
  always_comb begin : addend_shift_amount
    if (s3_exp_diff_q <= signed'(-2 * PRECISION_BITS - 1))
      s4_add_shamt_c = SHIFT_AMOUNT_WIDTH'(3 * PRECISION_BITS + 4);
    else if (s3_exp_diff_q <= signed'(PRECISION_BITS + 2))
      s4_add_shamt_c = SHIFT_AMOUNT_WIDTH'(unsigned'(signed'(PRECISION_BITS) + 3 - s3_exp_diff_q));
    else
      s4_add_shamt_c = '0;
  end

  logic [CSA_S4_ROWS-1:0][PROD_W-1:0] csa_s4_c;
  g6lc_apu_fma_csa_tri #(.N0(CSA_S3_ROWS), .W(PROD_W)) i_csa_s4 (.in_i(s3_csa_q), .out_o(csa_s4_c));

  logic [PROD_W-1:0]             s4_prod_s_q, s4_prod_c_q;
  logic [SHIFT_AMOUNT_WIDTH-1:0] s4_add_shamt_q;
  logic signed [EXP_WIDTH-1:0]   s4_exp_prod_q, s4_exp_diff_q, s4_tent_exp_q;
  logic [PRECISION_BITS-1:0]     s4_mc_q;
  logic                          s4_eff_sub_q, s4_tent_sign_q, s4_res_spec_q;
  fp_t                           s4_spec_res_q;
  fpnew_pkg::status_t            s4_spec_stat_q;
  fpnew_pkg::roundmode_e         s4_rnd_q;
  TagType                        s4_tag_q;
  logic                          s4_mask_q;
  AuxType                        s4_aux_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fma_s4
    if (!rst_ni) begin
      s4_prod_s_q <= '0; s4_prod_c_q <= '0; s4_add_shamt_q <= '0;
      s4_exp_prod_q <= '0; s4_exp_diff_q <= '0; s4_tent_exp_q <= '0; s4_mc_q <= '0;
      s4_eff_sub_q <= 1'b0; s4_tent_sign_q <= 1'b0; s4_res_spec_q <= 1'b0;
      s4_spec_res_q <= '0; s4_spec_stat_q <= '0;
      s4_rnd_q <= fpnew_pkg::RNE; s4_tag_q <= TagType'('0);
      s4_mask_q <= 1'b0; s4_aux_q <= AuxType'('0);
    end else if (s4_ena) begin
      s4_prod_s_q    <= csa_s4_c[0];
      s4_prod_c_q    <= (CSA_S4_ROWS > 1) ? csa_s4_c[1] : '0;
      s4_add_shamt_q <= s4_add_shamt_c;
      s4_exp_prod_q  <= s3_exp_prod_q;
      s4_exp_diff_q  <= s3_exp_diff_q;
      s4_tent_exp_q  <= s3_tent_exp_q;
      s4_mc_q        <= s3_mc_q;
      s4_eff_sub_q   <= s3_eff_sub_q;
      s4_tent_sign_q <= s3_tent_sign_q;
      s4_res_spec_q  <= s3_res_spec_q;
      s4_spec_res_q  <= s3_spec_res_q;
      s4_spec_stat_q <= s3_spec_stat_q;
      s4_rnd_q       <= s3_rnd_q;
      s4_tag_q       <= s3_tag_q;
      s4_mask_q      <= s3_mask_q;
      s4_aux_q       <= s3_aux_q;
    end
  end

  // ==========================================================================
  // Stage 5: Addend right-shift + Mul 4-chunk speculative CPA
  // ==========================================================================
  logic [SUM_W-1:0]          s5_addend_after_c;
  logic [PRECISION_BITS-1:0] s5_addend_sticky_c;
  assign {s5_addend_after_c, s5_addend_sticky_c} =
      {s4_mc_q, {SUM_W{1'b0}}} >> s4_add_shamt_q;

  logic [CPA_W-1:0] cpa_a_pad, cpa_b_pad;
  assign cpa_a_pad = CPA_W'(s4_prod_s_q);
  assign cpa_b_pad = CPA_W'(s4_prod_c_q);

  logic [3:0][CPA_CH_W-1:0] cpa_sum0_c, cpa_sum1_c, s5_cpa_sum0_q, s5_cpa_sum1_q;
  logic [3:0]               cpa_c0_c, cpa_c1_c, s5_cpa_c0_q, s5_cpa_c1_q;
  for (genvar ch = 0; ch < 4; ch++) begin : gen_cpa_chunks
    logic [CPA_CH_W-1:0] a_ch, b_ch;
    assign a_ch = cpa_a_pad[ch*CPA_CH_W +: CPA_CH_W];
    assign b_ch = cpa_b_pad[ch*CPA_CH_W +: CPA_CH_W];
    assign {cpa_c0_c[ch], cpa_sum0_c[ch]} = {1'b0, a_ch} + {1'b0, b_ch};
    assign {cpa_c1_c[ch], cpa_sum1_c[ch]} = {1'b0, a_ch} + {1'b0, b_ch} + (CPA_CH_W + 1)'(1);
  end

  logic [SUM_W-1:0]              s5_addend_after_q;
  logic                          s5_sticky_before_q;
  logic [SHIFT_AMOUNT_WIDTH-1:0] s5_add_shamt_q;
  logic signed [EXP_WIDTH-1:0]   s5_exp_prod_q, s5_exp_diff_q, s5_tent_exp_q;
  logic                          s5_eff_sub_q, s5_tent_sign_q, s5_res_spec_q;
  fp_t                           s5_spec_res_q;
  fpnew_pkg::status_t            s5_spec_stat_q;
  fpnew_pkg::roundmode_e         s5_rnd_q;
  TagType                        s5_tag_q;
  logic                          s5_mask_q;
  AuxType                        s5_aux_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fma_s5
    if (!rst_ni) begin
      s5_cpa_sum0_q <= '0; s5_cpa_sum1_q <= '0; s5_cpa_c0_q <= '0; s5_cpa_c1_q <= '0;
      s5_addend_after_q <= '0; s5_sticky_before_q <= 1'b0; s5_add_shamt_q <= '0;
      s5_exp_prod_q <= '0; s5_exp_diff_q <= '0; s5_tent_exp_q <= '0;
      s5_eff_sub_q <= 1'b0; s5_tent_sign_q <= 1'b0; s5_res_spec_q <= 1'b0;
      s5_spec_res_q <= '0; s5_spec_stat_q <= '0;
      s5_rnd_q <= fpnew_pkg::RNE; s5_tag_q <= TagType'('0);
      s5_mask_q <= 1'b0; s5_aux_q <= AuxType'('0);
    end else if (s5_ena) begin
      s5_cpa_sum0_q      <= cpa_sum0_c;
      s5_cpa_sum1_q      <= cpa_sum1_c;
      s5_cpa_c0_q        <= cpa_c0_c;
      s5_cpa_c1_q        <= cpa_c1_c;
      s5_addend_after_q  <= s5_addend_after_c;
      s5_sticky_before_q <= |s5_addend_sticky_c;
      s5_add_shamt_q     <= s4_add_shamt_q;
      s5_exp_prod_q      <= s4_exp_prod_q;
      s5_exp_diff_q      <= s4_exp_diff_q;
      s5_tent_exp_q      <= s4_tent_exp_q;
      s5_eff_sub_q       <= s4_eff_sub_q;
      s5_tent_sign_q     <= s4_tent_sign_q;
      s5_res_spec_q      <= s4_res_spec_q;
      s5_spec_res_q      <= s4_spec_res_q;
      s5_spec_stat_q     <= s4_spec_stat_q;
      s5_rnd_q           <= s4_rnd_q;
      s5_tag_q           <= s4_tag_q;
      s5_mask_q          <= s4_mask_q;
      s5_aux_q           <= s4_aux_q;
    end
  end

  // ==========================================================================
  // Stage 6: Mul carry-select resolve + addend invert/carry-in prep
  // ==========================================================================
  logic             cpa_cin0, cpa_cin1, cpa_cin2, cpa_cin3;
  logic [3:0]       cpa_cin;
  logic [CPA_W-1:0] prod_pad_c;
  assign cpa_cin0 = 1'b0;
  assign cpa_cin1 = s5_cpa_c0_q[0];
  assign cpa_cin2 = s5_cpa_c0_q[1] | (s5_cpa_c1_q[1] & cpa_cin1);
  assign cpa_cin3 = s5_cpa_c0_q[2] | (s5_cpa_c1_q[2] & cpa_cin2);
  assign cpa_cin  = {cpa_cin3, cpa_cin2, cpa_cin1, cpa_cin0};
  for (genvar ch = 0; ch < 4; ch++) begin : gen_cpa_sel
    for (genvar bi = 0; bi < (CPA_CH_W + 7) / 8; bi++) begin : gen_cpa_b
      localparam int unsigned LO = bi * 8;
      localparam int unsigned HI = ((LO + 7) < CPA_CH_W) ? (LO + 7) : (CPA_CH_W - 1);
      logic cin_b;
      assign cin_b = cpa_cin[ch];
      assign prod_pad_c[ch*CPA_CH_W + LO +: (HI - LO + 1)] =
          cin_b ? s5_cpa_sum1_q[ch][HI:LO] : s5_cpa_sum0_q[ch][HI:LO];
    end
  end

  logic [SUM_W-1:0] s6_addend_sh_c;
  for (genvar bi = 0; bi < (SUM_W + 7) / 8; bi++) begin : gen_add_inv
    localparam int unsigned LO = bi * 8;
    localparam int unsigned HI = ((LO + 7) < SUM_W) ? (LO + 7) : (SUM_W - 1);
    logic inv_b;
    assign inv_b = s5_eff_sub_q;
    assign s6_addend_sh_c[HI:LO] = inv_b ? ~s5_addend_after_q[HI:LO] : s5_addend_after_q[HI:LO];
  end

  logic [PROD_W-1:0]             s6_product_q;
  logic [SUM_W-1:0]              s6_addend_after_q, s6_addend_sh_q;
  logic                          s6_inject_cin_q, s6_sticky_before_q;
  logic [SHIFT_AMOUNT_WIDTH-1:0] s6_add_shamt_q;
  logic signed [EXP_WIDTH-1:0]   s6_exp_prod_q, s6_exp_diff_q, s6_tent_exp_q;
  logic                          s6_eff_sub_q, s6_tent_sign_q, s6_res_spec_q;
  fp_t                           s6_spec_res_q;
  fpnew_pkg::status_t            s6_spec_stat_q;
  fpnew_pkg::roundmode_e         s6_rnd_q;
  TagType                        s6_tag_q;
  logic                          s6_mask_q;
  AuxType                        s6_aux_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fma_s6
    if (!rst_ni) begin
      s6_product_q <= '0; s6_addend_after_q <= '0; s6_addend_sh_q <= '0;
      s6_inject_cin_q <= 1'b0; s6_sticky_before_q <= 1'b0; s6_add_shamt_q <= '0;
      s6_exp_prod_q <= '0; s6_exp_diff_q <= '0; s6_tent_exp_q <= '0;
      s6_eff_sub_q <= 1'b0; s6_tent_sign_q <= 1'b0; s6_res_spec_q <= 1'b0;
      s6_spec_res_q <= '0; s6_spec_stat_q <= '0;
      s6_rnd_q <= fpnew_pkg::RNE; s6_tag_q <= TagType'('0);
      s6_mask_q <= 1'b0; s6_aux_q <= AuxType'('0);
    end else if (s6_ena) begin
      s6_product_q       <= prod_pad_c[PROD_W-1:0];
      s6_addend_after_q  <= s5_addend_after_q;
      s6_addend_sh_q     <= s6_addend_sh_c;
      s6_inject_cin_q    <= s5_eff_sub_q & ~s5_sticky_before_q;
      s6_sticky_before_q <= s5_sticky_before_q;
      s6_add_shamt_q     <= s5_add_shamt_q;
      s6_exp_prod_q      <= s5_exp_prod_q;
      s6_exp_diff_q      <= s5_exp_diff_q;
      s6_tent_exp_q      <= s5_tent_exp_q;
      s6_eff_sub_q       <= s5_eff_sub_q;
      s6_tent_sign_q     <= s5_tent_sign_q;
      s6_res_spec_q      <= s5_res_spec_q;
      s6_spec_res_q      <= s5_spec_res_q;
      s6_spec_stat_q     <= s5_spec_stat_q;
      s6_rnd_q           <= s5_rnd_q;
      s6_tag_q           <= s5_tag_q;
      s6_mask_q          <= s5_mask_q;
      s6_aux_q           <= s5_aux_q;
    end
  end

  // ==========================================================================
  // Stage 7: Mantissa adder (sum_pos / sum_neg) + byte-sliced sum & final_sign
  // ==========================================================================
  logic [SUM_W-1:0] product_shifted;
  logic [SUM_W:0]   sum_pos, sum_neg;
  logic             sum_carry;
  logic [SUM_W-1:0] s7_sum_c;
  logic             s7_final_sign_c;

  assign product_shifted = {{(PRECISION_BITS + 2){1'b0}}, s6_product_q, 2'b00};
  assign sum_pos         = {1'b0, product_shifted} + {1'b0, s6_addend_sh_q} + (SUM_W + 1)'(s6_inject_cin_q);
  assign sum_carry       = sum_pos[SUM_W];
  assign sum_neg         = {1'b0, s6_addend_after_q} - {1'b0, product_shifted};

  for (genvar bi = 0; bi < (SUM_W + 7) / 8; bi++) begin : gen_sum_sel
    localparam int unsigned LO = bi * 8;
    localparam int unsigned HI = ((LO + 7) < SUM_W) ? (LO + 7) : (SUM_W - 1);
    logic use_neg_b;
    assign use_neg_b = s6_eff_sub_q && ~sum_carry;
    assign s7_sum_c[HI:LO] = use_neg_b ? sum_neg[HI:LO] : sum_pos[HI:LO];
  end

  assign s7_final_sign_c = (s6_eff_sub_q && (sum_carry == s6_tent_sign_q))
                           ? 1'b1
                           : (s6_eff_sub_q ? 1'b0 : s6_tent_sign_q);

  logic [SUM_W-1:0]              s7_sum_q;
  logic                          s7_final_sign_q, s7_sticky_before_q;
  logic [SHIFT_AMOUNT_WIDTH-1:0] s7_add_shamt_q;
  logic signed [EXP_WIDTH-1:0]   s7_exp_prod_q, s7_exp_prod_p1_q, s7_exp_diff_q, s7_tent_exp_q;
  logic                          s7_eff_sub_q, s7_res_spec_q;
  fp_t                           s7_spec_res_q;
  fpnew_pkg::status_t            s7_spec_stat_q;
  fpnew_pkg::roundmode_e         s7_rnd_q;
  TagType                        s7_tag_q;
  logic                          s7_mask_q;
  AuxType                        s7_aux_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fma_s7
    if (!rst_ni) begin
      s7_sum_q <= '0; s7_final_sign_q <= 1'b0; s7_sticky_before_q <= 1'b0;
      s7_add_shamt_q <= '0; s7_exp_prod_q <= '0; s7_exp_prod_p1_q <= '0;
      s7_exp_diff_q <= '0; s7_tent_exp_q <= '0;
      s7_eff_sub_q <= 1'b0; s7_res_spec_q <= 1'b0;
      s7_spec_res_q <= '0; s7_spec_stat_q <= '0;
      s7_rnd_q <= fpnew_pkg::RNE; s7_tag_q <= TagType'('0);
      s7_mask_q <= 1'b0; s7_aux_q <= AuxType'('0);
    end else if (s7_ena) begin
      s7_sum_q           <= s7_sum_c;
      s7_final_sign_q    <= s7_final_sign_c;
      s7_sticky_before_q <= s6_sticky_before_q;
      s7_add_shamt_q     <= s6_add_shamt_q;
      s7_exp_prod_q      <= s6_exp_prod_q;
      s7_exp_prod_p1_q   <= s6_exp_prod_q + EXP_WIDTH'(1);
      s7_exp_diff_q      <= s6_exp_diff_q;
      s7_tent_exp_q      <= s6_tent_exp_q;
      s7_eff_sub_q       <= s6_eff_sub_q;
      s7_res_spec_q      <= s6_res_spec_q;
      s7_spec_res_q      <= s6_spec_res_q;
      s7_spec_stat_q     <= s6_spec_stat_q;
      s7_rnd_q           <= s6_rnd_q;
      s7_tag_q           <= s6_tag_q;
      s7_mask_q          <= s6_mask_q;
      s7_aux_q           <= s6_aux_q;
    end
  end

  // ==========================================================================
  // Stage 8: Leading-zero count + normalization shift amount & exponent
  // ==========================================================================
  logic [LOWER_SUM_WIDTH-1:0]  sum_lower;
  logic [LZC_RESULT_WIDTH-1:0] leading_zero_count;
  logic signed [LZC_RESULT_WIDTH:0] leading_zero_count_sgn;
  logic                        lzc_zeroes;

  assign sum_lower = s7_sum_q[LOWER_SUM_WIDTH-1:0];
  lzc #(
    .WIDTH ( LOWER_SUM_WIDTH ),
    .MODE  ( 1               )
  ) i_lzc (
    .in_i    ( sum_lower          ),
    .cnt_o   ( leading_zero_count ),
    .empty_o ( lzc_zeroes         )
  );

  assign leading_zero_count_sgn = signed'({1'b0, leading_zero_count});

  logic signed [EXP_WIDTH-1:0]   exp_after_lzc;
  logic                          prod_anchor, exp_norm_ok, exp_sel_lzc;
  logic [SHIFT_AMOUNT_WIDTH-1:0] s8_norm_shamt_c, shamt_lzc, shamt_sub;
  logic signed [EXP_WIDTH-1:0]   s8_norm_exp_c;

  // 2-operand subtract off pre-incremented s7_exp_prod_p1_q (no 3-op adder)
  assign exp_after_lzc = s7_exp_prod_p1_q - EXP_WIDTH'(leading_zero_count_sgn);
  assign prod_anchor   = (s7_exp_diff_q <= 0)
                      || (s7_eff_sub_q && (s7_exp_diff_q <= 2));
  assign exp_norm_ok   = (exp_after_lzc >= 0) && !lzc_zeroes;
  assign exp_sel_lzc   = prod_anchor && exp_norm_ok;
  assign shamt_lzc     = SHIFT_AMOUNT_WIDTH'(PRECISION_BITS + 2) + SHIFT_AMOUNT_WIDTH'(leading_zero_count);
  assign shamt_sub     = SHIFT_AMOUNT_WIDTH'(unsigned'(EXP_WIDTH'(PRECISION_BITS + 2) + s7_exp_prod_q));

  assign s8_norm_shamt_c = prod_anchor ? (exp_norm_ok ? shamt_lzc : shamt_sub) : s7_add_shamt_q;
  // Flat one-hot select: prod_anchor & !exp_norm_ok yields 0 directly.
  assign s8_norm_exp_c   = ({EXP_WIDTH{exp_sel_lzc}} & exp_after_lzc)
                         | ({EXP_WIDTH{!prod_anchor}} & s7_tent_exp_q);

  logic [SUM_W-1:0]              s8_sum_q;
  logic [SHIFT_AMOUNT_WIDTH-1:0] s8_norm_shamt_q;
  logic signed [EXP_WIDTH-1:0]   s8_norm_exp_q;
  logic                          s8_final_sign_q, s8_sticky_before_q;
  logic                          s8_eff_sub_q, s8_res_spec_q;
  fp_t                           s8_spec_res_q;
  fpnew_pkg::status_t            s8_spec_stat_q;
  fpnew_pkg::roundmode_e         s8_rnd_q;
  TagType                        s8_tag_q;
  logic                          s8_mask_q;
  AuxType                        s8_aux_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fma_s8
    if (!rst_ni) begin
      s8_sum_q <= '0; s8_norm_shamt_q <= '0; s8_norm_exp_q <= '0;
      s8_final_sign_q <= 1'b0; s8_sticky_before_q <= 1'b0;
      s8_eff_sub_q <= 1'b0; s8_res_spec_q <= 1'b0;
      s8_spec_res_q <= '0; s8_spec_stat_q <= '0;
      s8_rnd_q <= fpnew_pkg::RNE; s8_tag_q <= TagType'('0);
      s8_mask_q <= 1'b0; s8_aux_q <= AuxType'('0);
    end else if (s8_ena) begin
      s8_sum_q           <= s7_sum_q;
      s8_norm_shamt_q    <= s8_norm_shamt_c;
      s8_norm_exp_q      <= s8_norm_exp_c;
      s8_final_sign_q    <= s7_final_sign_q;
      s8_sticky_before_q <= s7_sticky_before_q;
      s8_eff_sub_q       <= s7_eff_sub_q;
      s8_res_spec_q      <= s7_res_spec_q;
      s8_spec_res_q      <= s7_spec_res_q;
      s8_spec_stat_q     <= s7_spec_stat_q;
      s8_rnd_q           <= s7_rnd_q;
      s8_tag_q           <= s7_tag_q;
      s8_mask_q          <= s7_mask_q;
      s8_aux_q           <= s7_aux_q;
    end
  end

  // ==========================================================================
  // Stage 9: Normalization shift + 1-bit fixup + pre-round classification
  // ==========================================================================
  logic [SUM_W:0]              sum_shifted, norm_vec;
  logic [PRECISION_BITS:0]     final_mantissa;
  logic [2*PRECISION_BITS+2:0] sum_sticky_bits;
  logic                        carry_bit, sum_msb, exp_gt1, denorm_fix, exp_to_zero;
  logic signed [EXP_WIDTH-1:0] norm_exp_p1, norm_exp_m1, final_exponent;
  logic                        sticky_after_norm, of_before_round;
  logic [EXP_BITS-1:0]         pre_round_exponent;
  logic [MAN_BITS-1:0]         pre_round_mantissa;
  logic [1:0]                  round_sticky_bits;

  // Parallel exponent +/-1 candidates AND overflow flags off flops (never wait on sum_shifted)
  localparam logic signed [EXP_WIDTH-1:0] EXP_MAX_S = EXP_WIDTH'(2**(EXP_BITS) - 1);
  logic of_p1, of_m1, of_eq, keep_exp;
  assign norm_exp_p1 = s8_norm_exp_q + EXP_WIDTH'(1);
  assign norm_exp_m1 = s8_norm_exp_q - EXP_WIDTH'(1);
  assign exp_gt1     = (s8_norm_exp_q > EXP_WIDTH'(1));
  assign of_p1       = (norm_exp_p1   >= EXP_MAX_S);
  assign of_m1       = (norm_exp_m1   >= EXP_MAX_S);
  assign of_eq       = (s8_norm_exp_q >= EXP_MAX_S);

  assign sum_shifted = {1'b0, s8_sum_q} << s8_norm_shamt_q;
  assign carry_bit   = sum_shifted[SUM_W];
  assign sum_msb     = sum_shifted[SUM_W - 1];
  assign denorm_fix  = !carry_bit && !sum_msb && exp_gt1;
  assign exp_to_zero = !carry_bit && !sum_msb && !exp_gt1;
  assign keep_exp    = !carry_bit && sum_msb;

  // Byte-sliced 1-bit normalization shift mux (avoids 164-load broadcast)
  logic [SUM_W:0] sh_r1, sh_l1;
  assign sh_r1 = {1'b0, sum_shifted[SUM_W:1]};
  assign sh_l1 = {sum_shifted[SUM_W-1:0], 1'b0};
  for (genvar bi = 0; bi < (SUM_W + 8) / 8; bi++) begin : gen_norm_fix
    localparam int unsigned LO = bi * 8;
    localparam int unsigned HI = ((LO + 7) <= SUM_W) ? (LO + 7) : SUM_W;
    logic cb_b, df_b;
    assign cb_b = carry_bit;
    assign df_b = denorm_fix;
    assign norm_vec[HI:LO] = cb_b ? sh_r1[HI:LO] : (df_b ? sh_l1[HI:LO] : sum_shifted[HI:LO]);
  end
  assign {final_mantissa, sum_sticky_bits} = norm_vec[SUM_W-1:0];

  // Flat one-hot exponent & pre-computed overflow select (zero compare after mux)
  assign final_exponent  = ({EXP_WIDTH{carry_bit}}  & norm_exp_p1)
                         | ({EXP_WIDTH{denorm_fix}} & norm_exp_m1)
                         | ({EXP_WIDTH{keep_exp}}   & s8_norm_exp_q);
  assign of_before_round = (carry_bit & of_p1) | (denorm_fix & of_m1) | (keep_exp & of_eq);

  assign sticky_after_norm  = (|sum_sticky_bits) | s8_sticky_before_q;
  assign pre_round_exponent = of_before_round ? EXP_BITS'(2**(EXP_BITS) - 2) : unsigned'(final_exponent[EXP_BITS-1:0]);
  for (genvar bi = 0; bi < (MAN_BITS + 7) / 8; bi++) begin : gen_pr_mant
    localparam int unsigned LO = bi * 8;
    localparam int unsigned HI = ((LO + 7) < MAN_BITS) ? (LO + 7) : (MAN_BITS - 1);
    logic of_b;
    assign of_b = of_before_round;
    assign pre_round_mantissa[HI:LO] = of_b ? '1 : final_mantissa[HI + 1 : LO + 1];
  end
  assign round_sticky_bits  = of_before_round ? 2'b11 : {final_mantissa[0], sticky_after_norm};

  logic [EXP_BITS+MAN_BITS-1:0] s9_pre_round_abs_q;
  logic                         s9_pre_round_sign_q, s9_of_before_q, s9_sticky_msb_q;
  logic [1:0]                   s9_round_sticky_q;
  logic                         s9_eff_sub_q, s9_res_spec_q;
  fp_t                          s9_spec_res_q;
  fpnew_pkg::status_t           s9_spec_stat_q;
  fpnew_pkg::roundmode_e        s9_rnd_q;
  TagType                       s9_tag_q;
  logic                         s9_mask_q;
  AuxType                       s9_aux_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fma_s9
    if (!rst_ni) begin
      s9_pre_round_abs_q <= '0; s9_pre_round_sign_q <= 1'b0;
      s9_of_before_q <= 1'b0; s9_sticky_msb_q <= 1'b0; s9_round_sticky_q <= '0;
      s9_eff_sub_q <= 1'b0; s9_res_spec_q <= 1'b0;
      s9_spec_res_q <= '0; s9_spec_stat_q <= '0;
      s9_rnd_q <= fpnew_pkg::RNE; s9_tag_q <= TagType'('0);
      s9_mask_q <= 1'b0; s9_aux_q <= AuxType'('0);
    end else if (s9_ena) begin
      s9_pre_round_abs_q  <= {pre_round_exponent, pre_round_mantissa};
      s9_pre_round_sign_q <= s8_final_sign_q;
      s9_of_before_q      <= of_before_round;
      s9_sticky_msb_q     <= sum_sticky_bits[MAN_BITS*2 + 4];
      s9_round_sticky_q   <= round_sticky_bits;
      s9_eff_sub_q        <= s8_eff_sub_q;
      s9_res_spec_q       <= s8_res_spec_q;
      s9_spec_res_q       <= s8_spec_res_q;
      s9_spec_stat_q      <= s8_spec_stat_q;
      s9_rnd_q            <= s8_rnd_q;
      s9_tag_q            <= s8_tag_q;
      s9_mask_q           <= s8_mask_q;
      s9_aux_q            <= s8_aux_q;
    end
  end

  // ==========================================================================
  // Stage 10: Rounding, post-round flags, and special/regular output capture
  // ==========================================================================
  logic                         rounded_sign, result_zero;
  logic [EXP_BITS+MAN_BITS-1:0] rounded_abs;
  logic                         uf_after_round, of_after_round;
  logic [WIDTH-1:0]             regular_result, s10_res_c;
  fpnew_pkg::status_t           regular_status, s10_stat_c;

  fpnew_rounding #(
    .AbsWidth ( EXP_BITS + MAN_BITS )
  ) i_fpnew_rounding (
    .abs_value_i             ( s9_pre_round_abs_q  ),
    .sign_i                  ( s9_pre_round_sign_q ),
    .round_sticky_bits_i     ( s9_round_sticky_q   ),
    .rnd_mode_i              ( s9_rnd_q            ),
    .effective_subtraction_i ( s9_eff_sub_q        ),
    .abs_rounded_o           ( rounded_abs         ),
    .sign_o                  ( rounded_sign        ),
    .exact_zero_o            ( result_zero         )
  );

  logic [EXP_BITS-1:0] rnd_exp, pre_exp;
  assign rnd_exp = rounded_abs[EXP_BITS+MAN_BITS-1:MAN_BITS];
  assign pre_exp = s9_pre_round_abs_q[EXP_BITS+MAN_BITS-1:MAN_BITS];

  assign uf_after_round = (rnd_exp == '0)
        || ((pre_exp == '0) && (rnd_exp == EXP_BITS'(1)) &&
           ((s9_round_sticky_q != 2'b11) || (!s9_sticky_msb_q && ((s9_rnd_q == fpnew_pkg::RNE) || (s9_rnd_q == fpnew_pkg::RMM)))));
  assign of_after_round = (&rnd_exp);

  logic reg_of, reg_nx;
  assign reg_of            = s9_of_before_q | of_after_round;
  assign reg_nx            = (|s9_round_sticky_q) | reg_of;
  assign regular_result    = {rounded_sign, rounded_abs};
  assign regular_status.NV = 1'b0;
  assign regular_status.DZ = 1'b0;
  assign regular_status.OF = reg_of;
  assign regular_status.NX = reg_nx;
  assign regular_status.UF = uf_after_round & reg_nx;

  logic [WIDTH-1:0] s9_spec_res_bits;
  assign s9_spec_res_bits = s9_spec_res_q;
  for (genvar bi = 0; bi < (WIDTH + 7) / 8; bi++) begin : gen_res_sel
    localparam int unsigned LO = bi * 8;
    localparam int unsigned HI = ((LO + 7) < WIDTH) ? (LO + 7) : (WIDTH - 1);
    logic spec_b;
    assign spec_b = s9_res_spec_q;
    assign s10_res_c[HI:LO] = spec_b ? s9_spec_res_bits[HI:LO] : regular_result[HI:LO];
  end
  assign s10_stat_c = s9_res_spec_q ? s9_spec_stat_q : regular_status;

  logic [WIDTH-1:0]   s10_result_q;
  fpnew_pkg::status_t s10_status_q;
  TagType             s10_tag_q;
  logic               s10_mask_q;
  AuxType             s10_aux_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fma_s10
    if (!rst_ni) begin
      s10_result_q <= '0; s10_status_q <= '0;
      s10_tag_q <= TagType'('0); s10_mask_q <= 1'b0; s10_aux_q <= AuxType'('0);
    end else if (s10_ena) begin
      s10_result_q <= s10_res_c;
      s10_status_q <= s10_stat_c;
      s10_tag_q    <= s9_tag_q;
      s10_mask_q   <= s9_mask_q;
      s10_aux_q    <= s9_aux_q;
    end
  end

  assign result_o          = s10_result_q;
  assign status_o          = s10_status_q;
  assign extension_bit_o   = 1'b1; // always NaN-Box result
  assign tag_o             = s10_tag_q;
  assign mask_o            = s10_mask_q;
  assign aux_o             = s10_aux_q;
  assign out_valid_o       = s10_valid_q;
  assign busy_o            = |{in_valid_i, s1_valid_q, s2_valid_q, s3_valid_q, s4_valid_q,
                               s5_valid_q, s6_valid_q, s7_valid_q, s8_valid_q, s9_valid_q, s10_valid_q};
  assign early_out_valid_o = (s10_valid_q & ~out_ready_i) | s9_valid_q;

  logic _unused_fma;
  assign _unused_fma = &{1'b0, reg_ena_i, result_zero, PipeConfig[0]};
endmodule

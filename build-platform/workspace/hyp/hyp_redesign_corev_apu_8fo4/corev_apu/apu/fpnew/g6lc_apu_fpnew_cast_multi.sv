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

module g6lc_apu_fpnew_cast_multi #(
  parameter fpnew_pkg::fmt_logic_t   FpFmtConfig  = '1,
  parameter fpnew_pkg::ifmt_logic_t  IntFmtConfig = '1,
  // FPU configuration
  parameter int unsigned             NumPipeRegs = 0,
  parameter fpnew_pkg::pipe_config_t PipeConfig  = fpnew_pkg::BEFORE,
  parameter type                     TagType     = logic,
  parameter type                     AuxType     = logic,
  // Do not change
  localparam int unsigned WIDTH = fpnew_pkg::maximum(fpnew_pkg::max_fp_width(FpFmtConfig),
                                                     fpnew_pkg::max_int_width(IntFmtConfig)),
  localparam int unsigned NUM_FORMATS = fpnew_pkg::NUM_FP_FORMATS,
  localparam int unsigned ExtRegEnaWidth = NumPipeRegs == 0 ? 1 : NumPipeRegs
) (
  input  logic                   clk_i,
  input  logic                   rst_ni,
  // Input signals
  input  logic [WIDTH-1:0]       operands_i, // 1 operand
  input  logic [NUM_FORMATS-1:0] is_boxed_i, // 1 operand
  input  fpnew_pkg::roundmode_e  rnd_mode_i,
  input  fpnew_pkg::operation_e  op_i,
  input  logic                   op_mod_i,
  input  fpnew_pkg::fp_format_e  src_fmt_i,
  input  fpnew_pkg::fp_format_e  dst_fmt_i,
  input  fpnew_pkg::int_format_e int_fmt_i,
  input  TagType                 tag_i,
  input  logic                   mask_i,
  input  AuxType                 aux_i,
  // Input Handshake
  input  logic                   in_valid_i,
  output logic                   in_ready_o,
  input  logic                   flush_i,
  // Output signals
  output logic [WIDTH-1:0]       result_o,
  output fpnew_pkg::status_t     status_o,
  output logic                   extension_bit_o,
  output TagType                 tag_o,
  output logic                   mask_o,
  output AuxType                 aux_o,
  // Output handshake
  output logic                   out_valid_o,
  input  logic                   out_ready_i,
  // Indication of valid data in flight
  output logic                   busy_o,
  // External register enable override
  input  logic [ExtRegEnaWidth-1:0] reg_ena_i,
  // Early valid for external structural hazard generation
  output logic                   early_out_valid_o
);

  // ----------
  // Constants
  // ----------
  localparam int unsigned NUM_INT_FORMATS = fpnew_pkg::NUM_INT_FORMATS;
  localparam int unsigned MAX_INT_WIDTH   = fpnew_pkg::max_int_width(IntFmtConfig);

  localparam fpnew_pkg::fp_encoding_t SUPER_FORMAT = fpnew_pkg::super_format(FpFmtConfig);

  localparam int unsigned SUPER_EXP_BITS = SUPER_FORMAT.exp_bits;
  localparam int unsigned SUPER_MAN_BITS = SUPER_FORMAT.man_bits;
  localparam int unsigned SUPER_BIAS     = 2**(SUPER_EXP_BITS - 1) - 1;

  // The internal mantissa includes normal bit or an entire integer
  localparam int unsigned INT_MAN_WIDTH = fpnew_pkg::maximum(SUPER_MAN_BITS + 1, MAX_INT_WIDTH);
  // If needed, there will be a LZC for renormalization
  localparam int unsigned LZC_RESULT_WIDTH = $clog2(INT_MAN_WIDTH);
  // The internal exponent must be able to represent the smallest denormal input value as signed
  // or the number of bits in an integer
  localparam int unsigned INT_EXP_WIDTH = fpnew_pkg::maximum($clog2(MAX_INT_WIDTH),
      fpnew_pkg::maximum(SUPER_EXP_BITS, $clog2(SUPER_BIAS + SUPER_MAN_BITS))) + 1;
  // Pipelines
  localparam NUM_INP_REGS = PipeConfig == fpnew_pkg::BEFORE
                            ? NumPipeRegs
                            : (PipeConfig == fpnew_pkg::DISTRIBUTED
                               ? ((NumPipeRegs + 1) / 3) // Second to get distributed regs
                               : 0); // no regs here otherwise
  localparam NUM_MID_REGS = PipeConfig == fpnew_pkg::INSIDE
                          ? NumPipeRegs
                          : (PipeConfig == fpnew_pkg::DISTRIBUTED
                             ? ((NumPipeRegs + 2) / 3) // First to get distributed regs
                             : 0); // no regs here otherwise
  localparam NUM_OUT_REGS = PipeConfig == fpnew_pkg::AFTER
                            ? NumPipeRegs
                            : (PipeConfig == fpnew_pkg::DISTRIBUTED
                               ? (NumPipeRegs / 3) // Last to get distributed regs
                               : 0); // no regs here otherwise

  // ---------------
  // Input pipeline
  // ---------------
  // Selected pipeline output signals as non-arrays
  logic [WIDTH-1:0]       operands_q;
  logic [NUM_FORMATS-1:0] is_boxed_q;
  logic                   op_mod_q;
  fpnew_pkg::fp_format_e  src_fmt_q;
  fpnew_pkg::fp_format_e  dst_fmt_q;
  fpnew_pkg::int_format_e int_fmt_q;

  // Input pipeline signals, index i holds signal after i register stages
  logic                   [0:NUM_INP_REGS][WIDTH-1:0]       inp_pipe_operands_q;
  logic                   [0:NUM_INP_REGS][NUM_FORMATS-1:0] inp_pipe_is_boxed_q;
  fpnew_pkg::roundmode_e  [0:NUM_INP_REGS]                  inp_pipe_rnd_mode_q;
  fpnew_pkg::operation_e  [0:NUM_INP_REGS]                  inp_pipe_op_q;
  logic                   [0:NUM_INP_REGS]                  inp_pipe_op_mod_q;
  fpnew_pkg::fp_format_e  [0:NUM_INP_REGS]                  inp_pipe_src_fmt_q;
  fpnew_pkg::fp_format_e  [0:NUM_INP_REGS]                  inp_pipe_dst_fmt_q;
  fpnew_pkg::int_format_e [0:NUM_INP_REGS]                  inp_pipe_int_fmt_q;
  TagType                 [0:NUM_INP_REGS]                  inp_pipe_tag_q;
  logic                   [0:NUM_INP_REGS]                  inp_pipe_mask_q;
  AuxType                 [0:NUM_INP_REGS]                  inp_pipe_aux_q;
  logic                   [0:NUM_INP_REGS]                  inp_pipe_valid_q;
  // Ready signal is combinatorial for all stages
  logic [0:NUM_INP_REGS] inp_pipe_ready;

  // Input stage: First element of pipeline is taken from inputs
  assign inp_pipe_operands_q[0] = operands_i;
  assign inp_pipe_is_boxed_q[0] = is_boxed_i;
  assign inp_pipe_rnd_mode_q[0] = rnd_mode_i;
  assign inp_pipe_op_q[0]       = op_i;
  assign inp_pipe_op_mod_q[0]   = op_mod_i;
  assign inp_pipe_src_fmt_q[0]  = src_fmt_i;
  assign inp_pipe_dst_fmt_q[0]  = dst_fmt_i;
  assign inp_pipe_int_fmt_q[0]  = int_fmt_i;
  assign inp_pipe_tag_q[0]      = tag_i;
  assign inp_pipe_mask_q[0]     = mask_i;
  assign inp_pipe_aux_q[0]      = aux_i;
  assign inp_pipe_valid_q[0]    = in_valid_i;
  // Input stage: Propagate pipeline ready signal to updtream circuitry
  assign in_ready_o = inp_pipe_ready[0];
  // Generate the register stages
  for (genvar i = 0; i < NUM_INP_REGS; i++) begin : gen_input_pipeline
    // Internal register enable for this stage
    logic reg_ena;
    // Determine the ready signal of the current stage - advance the pipeline:
    // 1. if the next stage is ready for our data
    // 2. if the next stage only holds a bubble (not valid) -> we can pop it
    assign inp_pipe_ready[i] = inp_pipe_ready[i+1] | ~inp_pipe_valid_q[i+1];
    // Valid: enabled by ready signal, synchronous clear with the flush signal
    `FFLARNC(inp_pipe_valid_q[i+1], inp_pipe_valid_q[i], inp_pipe_ready[i], flush_i, 1'b0, clk_i, rst_ni)
    // Enable register if pipleine ready and a valid data item is present
    assign reg_ena = (inp_pipe_ready[i] & inp_pipe_valid_q[i]) | reg_ena_i[i];
    // Generate the pipeline registers within the stages, use enable-registers
    `FFL(inp_pipe_operands_q[i+1], inp_pipe_operands_q[i], reg_ena, '0)
    `FFL(inp_pipe_is_boxed_q[i+1], inp_pipe_is_boxed_q[i], reg_ena, '0)
    `FFL(inp_pipe_rnd_mode_q[i+1], inp_pipe_rnd_mode_q[i], reg_ena, fpnew_pkg::RNE)
    `FFL(inp_pipe_op_q[i+1],       inp_pipe_op_q[i],       reg_ena, fpnew_pkg::FMADD)
    `FFL(inp_pipe_op_mod_q[i+1],   inp_pipe_op_mod_q[i],   reg_ena, '0)
    `FFL(inp_pipe_src_fmt_q[i+1],  inp_pipe_src_fmt_q[i],  reg_ena, fpnew_pkg::fp_format_e'(0))
    `FFL(inp_pipe_dst_fmt_q[i+1],  inp_pipe_dst_fmt_q[i],  reg_ena, fpnew_pkg::fp_format_e'(0))
    `FFL(inp_pipe_int_fmt_q[i+1],  inp_pipe_int_fmt_q[i],  reg_ena, fpnew_pkg::int_format_e'(0))
    `FFL(inp_pipe_tag_q[i+1],      inp_pipe_tag_q[i],      reg_ena, TagType'('0))
    `FFL(inp_pipe_mask_q[i+1],     inp_pipe_mask_q[i],     reg_ena, '0)
    `FFL(inp_pipe_aux_q[i+1],      inp_pipe_aux_q[i],      reg_ena, AuxType'('0))
  end
  // Output stage: assign selected pipe outputs to signals for later use
  assign operands_q = inp_pipe_operands_q[NUM_INP_REGS];
  assign is_boxed_q = inp_pipe_is_boxed_q[NUM_INP_REGS];
  assign op_mod_q   = inp_pipe_op_mod_q[NUM_INP_REGS];
  assign src_fmt_q  = inp_pipe_src_fmt_q[NUM_INP_REGS];
  assign dst_fmt_q  = inp_pipe_dst_fmt_q[NUM_INP_REGS];
  assign int_fmt_q  = inp_pipe_int_fmt_q[NUM_INP_REGS];

  // -----------------
  // Input processing
  // -----------------
  logic src_is_int, dst_is_int; // if 0, it's a float

  assign src_is_int = (inp_pipe_op_q[NUM_INP_REGS] == fpnew_pkg::I2F);
  assign dst_is_int = (inp_pipe_op_q[NUM_INP_REGS] == fpnew_pkg::F2I);

  logic [INT_MAN_WIDTH-1:0] encoded_mant; // input mantissa with implicit bit

  logic        [NUM_FORMATS-1:0]                    fmt_sign;
  logic signed [NUM_FORMATS-1:0][INT_EXP_WIDTH-1:0] fmt_exponent;
  logic        [NUM_FORMATS-1:0][INT_MAN_WIDTH-1:0] fmt_mantissa;
  logic signed [NUM_FORMATS-1:0][INT_EXP_WIDTH-1:0] fmt_shift_compensation; // for LZC

  fpnew_pkg::fp_info_t [NUM_FORMATS-1:0] info;

  logic [NUM_INT_FORMATS-1:0][INT_MAN_WIDTH-1:0] ifmt_input_val;
  logic [NUM_INT_FORMATS-1:0][INT_MAN_WIDTH-1:0] ifmt_abs_val;
  logic [NUM_INT_FORMATS-1:0]                    ifmt_sign_val;
  logic                                          int_sign;
  logic [INT_MAN_WIDTH-1:0]                      int_value, int_mantissa;

  // FP Input initialization
  for (genvar fmt = 0; fmt < int'(NUM_FORMATS); fmt++) begin : fmt_init_inputs
    // Set up some constants
    localparam int unsigned FP_WIDTH = fpnew_pkg::fp_width(fpnew_pkg::fp_format_e'(fmt));
    localparam int unsigned EXP_BITS = fpnew_pkg::exp_bits(fpnew_pkg::fp_format_e'(fmt));
    localparam int unsigned MAN_BITS = fpnew_pkg::man_bits(fpnew_pkg::fp_format_e'(fmt));

    if (FpFmtConfig[fmt]) begin : active_format
      localparam fpnew_pkg::fp_format_e FpFormat = fpnew_pkg::fp_format_e'(fmt);

      // Classify input
      fpnew_classifier #(
        .FpFormat    ( FpFormat ),
        .NumOperands ( 1        )
      ) i_fpnew_classifier (
        .operands_i ( operands_q[FP_WIDTH-1:0] ),
        .is_boxed_i ( is_boxed_q[fmt]          ),
        .info_o     ( info[fmt]                )
      );

      assign fmt_sign[fmt]     = operands_q[FP_WIDTH-1];
      assign fmt_exponent[fmt] = signed'({1'b0, operands_q[MAN_BITS+:EXP_BITS]});
      assign fmt_mantissa[fmt] = {info[fmt].is_normal, operands_q[MAN_BITS-1:0]}; // zero pad
      // Compensation for the difference in mantissa widths used for leading-zero count
      assign fmt_shift_compensation[fmt] = signed'(INT_MAN_WIDTH - 1 - MAN_BITS);
    end else begin : inactive_format
      assign info[fmt]                   = '{default: fpnew_pkg::DONT_CARE}; // format disabled
      assign fmt_sign[fmt]               = fpnew_pkg::DONT_CARE;             // format disabled
      assign fmt_exponent[fmt]           = '{default: fpnew_pkg::DONT_CARE}; // format disabled
      assign fmt_mantissa[fmt]           = '{default: fpnew_pkg::DONT_CARE}; // format disabled
      assign fmt_shift_compensation[fmt] = '{default: fpnew_pkg::DONT_CARE}; // format disabled
    end
  end

  // Sign-extend and per-format magnitude-negate INT input in parallel (< 14 FO4)
  for (genvar ifmt = 0; ifmt < int'(NUM_INT_FORMATS); ifmt++) begin : gen_sign_extend_int
    localparam int unsigned INT_WIDTH = fpnew_pkg::int_width(fpnew_pkg::int_format_e'(ifmt));

    if (IntFmtConfig[ifmt]) begin : active_format
      wire is_neg_w = operands_q[INT_WIDTH-1] & ~op_mod_q;
      wire [INT_WIDTH-1:0] neg_mag_w = -operands_q[INT_WIDTH-1:0];
      wire [INT_WIDTH-1:0] abs_mag_w = is_neg_w ? neg_mag_w : operands_q[INT_WIDTH-1:0];
      always_comb begin : sign_ext_input
        ifmt_input_val[ifmt]                = '{default: is_neg_w};
        ifmt_input_val[ifmt][INT_WIDTH-1:0] = operands_q[INT_WIDTH-1:0];
        ifmt_abs_val[ifmt]                  = '0;
        ifmt_abs_val[ifmt][INT_WIDTH-1:0]   = abs_mag_w;
      end
      assign ifmt_sign_val[ifmt] = is_neg_w;
    end else begin : inactive_format
      assign ifmt_input_val[ifmt] = '{default: fpnew_pkg::DONT_CARE};
      assign ifmt_abs_val[ifmt]   = '{default: fpnew_pkg::DONT_CARE};
      assign ifmt_sign_val[ifmt]  = fpnew_pkg::DONT_CARE;
    end
  end

  // Construct input mantissa from integer via pre-negated per-format magnitude
  assign int_value    = ifmt_input_val[int_fmt_q];
  assign int_sign     = ifmt_sign_val[int_fmt_q];
  assign int_mantissa = ifmt_abs_val[int_fmt_q];

  // select mantissa with source format
  assign encoded_mant = src_is_int ? int_mantissa : fmt_mantissa[src_fmt_q];

  // --------------
  // Normalization (constant per-format LUTs replace variable 2** barrels)
  // --------------
  function automatic logic signed [INT_EXP_WIDTH-1:0] cast_bias(
      input fpnew_pkg::fp_format_e fmt);
    unique case (fmt)
      fpnew_pkg::FP32:    return INT_EXP_WIDTH'(127);
      fpnew_pkg::FP64:    return INT_EXP_WIDTH'(1023);
      fpnew_pkg::FP16:    return INT_EXP_WIDTH'(15);
      fpnew_pkg::FP8:     return INT_EXP_WIDTH'(15);
      fpnew_pkg::FP16ALT: return INT_EXP_WIDTH'(127);
      default:            return '0;
    endcase
  endfunction
  function automatic logic signed [INT_EXP_WIDTH-1:0] cast_exp_max(
      input fpnew_pkg::fp_format_e fmt);
    unique case (fmt)
      fpnew_pkg::FP32:    return INT_EXP_WIDTH'(255);
      fpnew_pkg::FP64:    return INT_EXP_WIDTH'(2047);
      fpnew_pkg::FP16:    return INT_EXP_WIDTH'(31);
      fpnew_pkg::FP8:     return INT_EXP_WIDTH'(31);
      fpnew_pkg::FP16ALT: return INT_EXP_WIDTH'(255);
      default:            return '0;
    endcase
  endfunction
  function automatic logic signed [INT_EXP_WIDTH-1:0] cast_man_s(
      input fpnew_pkg::fp_format_e fmt);
    unique case (fmt)
      fpnew_pkg::FP32:    return INT_EXP_WIDTH'(23);
      fpnew_pkg::FP64:    return INT_EXP_WIDTH'(52);
      fpnew_pkg::FP16:    return INT_EXP_WIDTH'(10);
      fpnew_pkg::FP8:     return INT_EXP_WIDTH'(2);
      fpnew_pkg::FP16ALT: return INT_EXP_WIDTH'(7);
      default:            return '0;
    endcase
  endfunction
  function automatic logic signed [INT_EXP_WIDTH-1:0] cast_int_w(
      input fpnew_pkg::int_format_e ifmt);
    unique case (ifmt)
      fpnew_pkg::INT8:  return INT_EXP_WIDTH'(8);
      fpnew_pkg::INT16: return INT_EXP_WIDTH'(16);
      fpnew_pkg::INT32: return INT_EXP_WIDTH'(32);
      fpnew_pkg::INT64: return INT_EXP_WIDTH'(64);
      default:          return '0;
    endcase
  endfunction

  logic signed [INT_EXP_WIDTH-1:0] src_bias;
  logic signed [INT_EXP_WIDTH-1:0] src_exp;
  logic signed [INT_EXP_WIDTH-1:0] src_subnormal;
  logic signed [INT_EXP_WIDTH-1:0] src_offset;

  assign src_bias      = cast_bias(src_fmt_q);
  assign src_exp       = fmt_exponent[src_fmt_q];
  assign src_subnormal = signed'({1'b0, info[src_fmt_q].is_subnormal});
  assign src_offset    = fmt_shift_compensation[src_fmt_q];
  // OR subnormal into LSB (when is_subnormal==1, raw exponent is 0) and fold constant (offset - bias):
  wire signed [INT_EXP_WIDTH-1:0] src_exp_adj_w = {src_exp[INT_EXP_WIDTH-1:1], src_exp[0] | info[src_fmt_q].is_subnormal};
  wire signed [INT_EXP_WIDTH-1:0] src_off_m_bias = src_offset - src_bias;
  wire signed [INT_EXP_WIDTH-1:0] dst_bias_w     = cast_bias(dst_fmt_q);

  logic                            input_sign;   // input sign
  logic signed [INT_EXP_WIDTH-1:0] input_exp;    // unbiased true exponent
  logic        [INT_MAN_WIDTH-1:0] input_mant;   // normalized input mantissa
  logic                            mant_is_zero; // for integer zeroes

  logic signed [INT_EXP_WIDTH-1:0] fp_input_exp;
  logic signed [INT_EXP_WIDTH-1:0] int_input_exp;

  // Input mantissa needs to be normalized
  logic [LZC_RESULT_WIDTH-1:0] renorm_shamt;     // renormalization shift amount
  logic [LZC_RESULT_WIDTH:0]   renorm_shamt_sgn; // signed form for calculations

  // Leading-zero counter is needed for renormalization
  lzc #(
    .WIDTH ( INT_MAN_WIDTH ),
    .MODE  ( 1             ) // MODE = 1 counts leading zeroes
  ) i_lzc (
    .in_i    ( encoded_mant ),
    .cnt_o   ( renorm_shamt ),
    .empty_o ( mant_is_zero )
  );
  assign renorm_shamt_sgn = signed'({1'b0, renorm_shamt});

  // Get the sign from the proper source
  assign input_sign = src_is_int ? int_sign : fmt_sign[src_fmt_q];
  // Realign input mantissa, append zeroes if destination is wider
  assign input_mant = encoded_mant << renorm_shamt;

  // Single 3:2 CSA for fp_input_exp and parallel 3:2 CSA for destination_exp (eliminates serial bias adder!):
  wire signed [INT_EXP_WIDTH-1:0] neg_renorm_w = -signed'(INT_EXP_WIDTH'(renorm_shamt_sgn));
  wire [INT_EXP_WIDTH-1:0] fpie_s = src_exp_adj_w ^ src_off_m_bias ^ neg_renorm_w;
  wire [INT_EXP_WIDTH-1:0] fpie_c = ((src_exp_adj_w & src_off_m_bias) |
                                     (src_exp_adj_w & neg_renorm_w) |
                                     (src_off_m_bias & neg_renorm_w)) << 1;
  assign fp_input_exp  = signed'(fpie_s + fpie_c);
  assign int_input_exp = signed'(INT_EXP_WIDTH'(INT_MAN_WIDTH - 1) + neg_renorm_w);
  assign input_exp     = src_is_int ? int_input_exp : fp_input_exp;

  logic signed [INT_EXP_WIDTH-1:0] destination_exp;
  wire signed [INT_EXP_WIDTH-1:0] fp_rebias_const = src_off_m_bias + dst_bias_w;
  wire [INT_EXP_WIDTH-1:0] fpde_s = src_exp_adj_w ^ fp_rebias_const ^ neg_renorm_w;
  wire [INT_EXP_WIDTH-1:0] fpde_c = ((src_exp_adj_w & fp_rebias_const) |
                                     (src_exp_adj_w & neg_renorm_w) |
                                     (fp_rebias_const & neg_renorm_w)) << 1;
  wire signed [INT_EXP_WIDTH-1:0] fp_dest_exp_w  = signed'(fpde_s + fpde_c);
  wire signed [INT_EXP_WIDTH-1:0] int_dest_exp_w = signed'((INT_EXP_WIDTH'(INT_MAN_WIDTH - 1) + dst_bias_w) + neg_renorm_w);
  assign destination_exp = src_is_int ? int_dest_exp_w : fp_dest_exp_w;

  // ---------------
  // Internal pipeline
  // ---------------
  // Pipeline output signals as non-arrays
  logic                            input_sign_q;
  logic signed [INT_EXP_WIDTH-1:0] input_exp_q;
  logic [INT_MAN_WIDTH-1:0]        input_mant_q;
  logic signed [INT_EXP_WIDTH-1:0] destination_exp_q;
  logic                            src_is_int_q;
  logic                            dst_is_int_q;
  fpnew_pkg::fp_info_t             info_q;
  logic                            mant_is_zero_q;
  logic                            op_mod_q2;
  fpnew_pkg::roundmode_e           rnd_mode_q;
  fpnew_pkg::fp_format_e           src_fmt_q2;
  fpnew_pkg::fp_format_e           dst_fmt_q2;
  fpnew_pkg::int_format_e          int_fmt_q2;
  // Internal pipeline signals, index i holds signal after i register stages


  logic                   [0:NUM_MID_REGS]                    mid_pipe_input_sign_q;
  logic signed            [0:NUM_MID_REGS][INT_EXP_WIDTH-1:0] mid_pipe_input_exp_q;
  logic                   [0:NUM_MID_REGS][INT_MAN_WIDTH-1:0] mid_pipe_input_mant_q;
  logic signed            [0:NUM_MID_REGS][INT_EXP_WIDTH-1:0] mid_pipe_dest_exp_q;
  logic                   [0:NUM_MID_REGS]                    mid_pipe_src_is_int_q;
  logic                   [0:NUM_MID_REGS]                    mid_pipe_dst_is_int_q;
  fpnew_pkg::fp_info_t    [0:NUM_MID_REGS]                    mid_pipe_info_q;
  logic                   [0:NUM_MID_REGS]                    mid_pipe_mant_zero_q;
  logic                   [0:NUM_MID_REGS]                    mid_pipe_op_mod_q;
  fpnew_pkg::roundmode_e  [0:NUM_MID_REGS]                    mid_pipe_rnd_mode_q;
  fpnew_pkg::fp_format_e  [0:NUM_MID_REGS]                    mid_pipe_src_fmt_q;
  fpnew_pkg::fp_format_e  [0:NUM_MID_REGS]                    mid_pipe_dst_fmt_q;
  fpnew_pkg::int_format_e [0:NUM_MID_REGS]                    mid_pipe_int_fmt_q;
  TagType                 [0:NUM_MID_REGS]                    mid_pipe_tag_q;
  logic                   [0:NUM_MID_REGS]                    mid_pipe_mask_q;
  AuxType                 [0:NUM_MID_REGS]                    mid_pipe_aux_q;
  logic                   [0:NUM_MID_REGS]                    mid_pipe_valid_q;
  // Ready signal is combinatorial for all stages
  logic [0:NUM_MID_REGS] mid_pipe_ready;

  // Input stage: First element of pipeline is taken from upstream logic
  assign mid_pipe_input_sign_q[0] = input_sign;
  assign mid_pipe_input_exp_q[0]  = input_exp;
  assign mid_pipe_input_mant_q[0] = input_mant;
  assign mid_pipe_dest_exp_q[0]   = destination_exp;
  assign mid_pipe_src_is_int_q[0] = src_is_int;
  assign mid_pipe_dst_is_int_q[0] = dst_is_int;
  assign mid_pipe_info_q[0]       = (NUM_FORMATS > 0 && (int'(FpFmtConfig[0]) + int'(FpFmtConfig[1]) + int'(FpFmtConfig[2]) + int'(FpFmtConfig[3]) + int'(FpFmtConfig[4])) == 1)
                                    ? info[FpFmtConfig[0] ? 0 : (FpFmtConfig[1] ? 1 : (FpFmtConfig[2] ? 2 : (FpFmtConfig[3] ? 3 : 4)))]
                                    : info[inp_pipe_src_fmt_q[NUM_INP_REGS]];
  assign mid_pipe_mant_zero_q[0]  = mant_is_zero;
  assign mid_pipe_op_mod_q[0]     = op_mod_q;
  assign mid_pipe_rnd_mode_q[0]   = inp_pipe_rnd_mode_q[NUM_INP_REGS];
  assign mid_pipe_src_fmt_q[0]    = src_fmt_q;
  assign mid_pipe_dst_fmt_q[0]    = dst_fmt_q;
  assign mid_pipe_int_fmt_q[0]    = int_fmt_q;
  assign mid_pipe_tag_q[0]        = inp_pipe_tag_q[NUM_INP_REGS];
  assign mid_pipe_mask_q[0]       = inp_pipe_mask_q[NUM_INP_REGS];
  assign mid_pipe_aux_q[0]        = inp_pipe_aux_q[NUM_INP_REGS];
  assign mid_pipe_valid_q[0]      = inp_pipe_valid_q[NUM_INP_REGS];
  // Input stage: Propagate pipeline ready signal to input pipe
  assign inp_pipe_ready[NUM_INP_REGS] = mid_pipe_ready[0];

  // Generate the register stages
  for (genvar i = 0; i < NUM_MID_REGS; i++) begin : gen_inside_pipeline
    // Internal register enable for this stage
    logic reg_ena;
    // Determine the ready signal of the current stage - advance the pipeline:
    // 1. if the next stage is ready for our data
    // 2. if the next stage only holds a bubble (not valid) -> we can pop it
    assign mid_pipe_ready[i] = mid_pipe_ready[i+1] | ~mid_pipe_valid_q[i+1];
    // Valid: enabled by ready signal, synchronous clear with the flush signal
    `FFLARNC(mid_pipe_valid_q[i+1], mid_pipe_valid_q[i], mid_pipe_ready[i], flush_i, 1'b0, clk_i, rst_ni)
    // Enable register if pipleine ready and a valid data item is present
    assign reg_ena = (mid_pipe_ready[i] & mid_pipe_valid_q[i]) | reg_ena_i[NUM_INP_REGS + i];
    // Generate the pipeline registers within the stages, use enable-registers
    `FFL(mid_pipe_input_sign_q[i+1], mid_pipe_input_sign_q[i], reg_ena, '0)
    `FFL(mid_pipe_input_exp_q[i+1],  mid_pipe_input_exp_q[i],  reg_ena, '0)
    `FFL(mid_pipe_input_mant_q[i+1], mid_pipe_input_mant_q[i], reg_ena, '0)
    `FFL(mid_pipe_dest_exp_q[i+1],   mid_pipe_dest_exp_q[i],   reg_ena, '0)
    `FFL(mid_pipe_src_is_int_q[i+1], mid_pipe_src_is_int_q[i], reg_ena, '0)
    `FFL(mid_pipe_dst_is_int_q[i+1], mid_pipe_dst_is_int_q[i], reg_ena, '0)
    `FFL(mid_pipe_info_q[i+1],       mid_pipe_info_q[i],       reg_ena, '0)
    `FFL(mid_pipe_mant_zero_q[i+1],  mid_pipe_mant_zero_q[i],  reg_ena, '0)
    `FFL(mid_pipe_op_mod_q[i+1],     mid_pipe_op_mod_q[i],     reg_ena, '0)
    `FFL(mid_pipe_rnd_mode_q[i+1],   mid_pipe_rnd_mode_q[i],   reg_ena, fpnew_pkg::RNE)
    `FFL(mid_pipe_src_fmt_q[i+1],    mid_pipe_src_fmt_q[i],    reg_ena, fpnew_pkg::fp_format_e'(0))
    `FFL(mid_pipe_dst_fmt_q[i+1],    mid_pipe_dst_fmt_q[i],    reg_ena, fpnew_pkg::fp_format_e'(0))
    `FFL(mid_pipe_int_fmt_q[i+1],    mid_pipe_int_fmt_q[i],    reg_ena, fpnew_pkg::int_format_e'(0))
    `FFL(mid_pipe_tag_q[i+1],        mid_pipe_tag_q[i],        reg_ena, TagType'('0))
    `FFL(mid_pipe_mask_q[i+1],       mid_pipe_mask_q[i],       reg_ena, '0)
    `FFL(mid_pipe_aux_q[i+1],        mid_pipe_aux_q[i],        reg_ena, AuxType'('0))
  end
  // Output stage: assign selected pipe outputs to signals for later use
  assign input_sign_q      = mid_pipe_input_sign_q[NUM_MID_REGS];
  assign input_exp_q       = mid_pipe_input_exp_q[NUM_MID_REGS];
  assign input_mant_q      = mid_pipe_input_mant_q[NUM_MID_REGS];
  assign destination_exp_q = mid_pipe_dest_exp_q[NUM_MID_REGS];
  assign src_is_int_q      = mid_pipe_src_is_int_q[NUM_MID_REGS];
  assign dst_is_int_q      = mid_pipe_dst_is_int_q[NUM_MID_REGS];
  assign info_q            = mid_pipe_info_q[NUM_MID_REGS];
  assign mant_is_zero_q    = mid_pipe_mant_zero_q[NUM_MID_REGS];
  assign op_mod_q2         = mid_pipe_op_mod_q[NUM_MID_REGS];
  assign rnd_mode_q        = mid_pipe_rnd_mode_q[NUM_MID_REGS];
  assign src_fmt_q2        = mid_pipe_src_fmt_q[NUM_MID_REGS];
  assign dst_fmt_q2        = mid_pipe_dst_fmt_q[NUM_MID_REGS];
  assign int_fmt_q2        = mid_pipe_int_fmt_q[NUM_MID_REGS];

  // --------
  // Casting
  // --------
  logic [INT_EXP_WIDTH-1:0] final_exp;        // after eventual adjustments

  logic [2*INT_MAN_WIDTH:0]  preshift_mant;    // mantissa before final shift
  logic [2*INT_MAN_WIDTH:0]  destination_mant; // mantissa from shifter, with rnd bit
  logic [SUPER_MAN_BITS-1:0] final_mant;       // mantissa after adjustments
  logic [MAX_INT_WIDTH-1:0]  final_int;        // integer shifted in position

  logic [$clog2(INT_MAN_WIDTH+1)-1:0] denorm_shamt; // shift amount for denormalization

  logic [1:0] fp_round_sticky_bits, int_round_sticky_bits, round_sticky_bits;
  logic       of_before_round, uf_before_round;


  // Parallelized adjustment muxes using constant LUTs (eliminates 46.5 FO4 denorm_shamt chain):
  localparam int unsigned SHAMT_W = $clog2(INT_MAN_WIDTH + 1);
  wire signed [INT_EXP_WIDTH-1:0] dst_exp_max_w  = cast_exp_max(dst_fmt_q2);
  wire signed [INT_EXP_WIDTH-1:0] dst_man_s_w    = cast_man_s(dst_fmt_q2);
  wire signed [INT_EXP_WIDTH-1:0] dst_int_lim_w  = cast_int_w(int_fmt_q2) - INT_EXP_WIDTH'(1) + signed'({1'b0, op_mod_q2});
  wire signed [INT_EXP_WIDTH-1:0] dst_int_m1_w   = cast_int_w(int_fmt_q2) - INT_EXP_WIDTH'(1);

  wire int_of_w = (input_exp_q >= dst_int_lim_w) &&
                  !(!op_mod_q2 && input_sign_q && (input_exp_q == dst_int_m1_w));
  wire int_uf_w = (input_exp_q < -INT_EXP_WIDTH'(1));
  wire [SHAMT_W-1:0] int_shamt_def = SHAMT_W'(unsigned'(INT_EXP_WIDTH'(MAX_INT_WIDTH - 1) - input_exp_q));
  wire [SHAMT_W-1:0] int_shamt_w   = int_of_w ? '0 :
                                     int_uf_w ? SHAMT_W'(MAX_INT_WIDTH + 1) : int_shamt_def;

  wire fp_is_inf_w  = ~src_is_int_q && info_q.is_inf;
  wire fp_is_of_w   = !fp_is_inf_w && (destination_exp_q >= dst_exp_max_w);
  wire fp_is_sub_w  = (destination_exp_q < INT_EXP_WIDTH'(1)) && (destination_exp_q >= -dst_man_s_w);
  wire fp_is_uf2_w  = (destination_exp_q < -dst_man_s_w);
  wire [SHAMT_W-1:0] fp_base_shamt = SHAMT_W'(unsigned'(INT_EXP_WIDTH'(SUPER_MAN_BITS) - dst_man_s_w));
  wire [SHAMT_W-1:0] fp_sub_shamt  = SHAMT_W'(unsigned'((INT_EXP_WIDTH'(SUPER_MAN_BITS + 1) - dst_man_s_w) - destination_exp_q));
  // Note: (SUPER_MAN_BITS - man_bits) + 2 + man_bits == SUPER_MAN_BITS + 2!
  wire [SHAMT_W-1:0] fp_shamt_w    = (!fp_is_inf_w && !fp_is_of_w && fp_is_sub_w) ? fp_sub_shamt :
                                     (!fp_is_inf_w && !fp_is_of_w && fp_is_uf2_w) ? SHAMT_W'(SUPER_MAN_BITS + 2) :
                                                                                    fp_base_shamt;

  assign denorm_shamt    = dst_is_int_q ? int_shamt_w : fp_shamt_w;
  assign of_before_round = dst_is_int_q ? int_of_w    : fp_is_of_w;
  assign uf_before_round = dst_is_int_q ? (!int_of_w && int_uf_w) : (!fp_is_inf_w && !fp_is_of_w && (fp_is_sub_w || fp_is_uf2_w));
  assign final_exp       = dst_is_int_q ? unsigned'(destination_exp_q) :
                           fp_is_inf_w  ? unsigned'(dst_exp_max_w) :
                           fp_is_of_w   ? unsigned'(dst_exp_max_w - INT_EXP_WIDTH'(1)) :
                           (fp_is_sub_w || fp_is_uf2_w) ? '0 : unsigned'(destination_exp_q);
  wire [2*INT_MAN_WIDTH:0] shifted_in_mant = {1'b0, input_mant_q, {(INT_MAN_WIDTH){1'b0}}} << 1;
  assign preshift_mant   = (!dst_is_int_q && fp_is_inf_w) ? '0 :
                           (!dst_is_int_q && fp_is_of_w)  ? '1 : shifted_in_mant;

  localparam NUM_FP_STICKY  = 2 * INT_MAN_WIDTH - SUPER_MAN_BITS - 1; // removed mantissa, 1. and R
  localparam NUM_INT_STICKY = 2 * INT_MAN_WIDTH - MAX_INT_WIDTH; // removed int and R

  // Mantissa adjustment shift
  assign destination_mant = preshift_mant >> denorm_shamt;
  // Extract final mantissa and round bit, discard the normal bit (for FP)
  assign {final_mant, fp_round_sticky_bits[1]} =
      destination_mant[2*INT_MAN_WIDTH-1-:SUPER_MAN_BITS+1];
  assign {final_int, int_round_sticky_bits[1]} = destination_mant[2*INT_MAN_WIDTH-:MAX_INT_WIDTH+1];
  // Collapse sticky bits
  assign fp_round_sticky_bits[0]  = (| {destination_mant[NUM_FP_STICKY-1:0]});
  assign int_round_sticky_bits[0] = (| {destination_mant[NUM_INT_STICKY-1:0]});

  // select RS bits for destination operation
  assign round_sticky_bits = dst_is_int_q ? int_round_sticky_bits : fp_round_sticky_bits;

  // ----------------------------
  // Rounding and classification
  // ----------------------------
  logic [WIDTH-1:0] pre_round_abs;  // absolute value of result before rnd
  logic             of_after_round; // overflow
  logic             uf_after_round; // underflow

  logic [NUM_FORMATS-1:0][WIDTH-1:0] fmt_pre_round_abs; // per format
  logic [NUM_FORMATS-1:0]            fmt_of_after_round;
  logic [NUM_FORMATS-1:0]            fmt_uf_after_round;

  logic [NUM_INT_FORMATS-1:0][WIDTH-1:0] ifmt_pre_round_abs;      // per format
  logic [NUM_INT_FORMATS-1:0][WIDTH-1:0] ifmt_rounded_signed_res; // per format
  logic [NUM_INT_FORMATS-1:0]            ifmt_of_after_round;

  logic             rounded_sign;
  logic [WIDTH-1:0] rounded_abs; // absolute value of result after rounding
  logic             result_true_zero;

  logic [WIDTH-1:0] rounded_uint_res;     // after possible inversion
  logic [WIDTH-1:0] rounded_int_res;      // sign-extended, after possible inversion
  logic             rounded_int_res_zero; // after rounding


  // Pack exponent and mantissa into proper rounding form
  for (genvar fmt = 0; fmt < int'(NUM_FORMATS); fmt++) begin : gen_res_assemble
    // Set up some constants
    localparam int unsigned EXP_BITS = fpnew_pkg::exp_bits(fpnew_pkg::fp_format_e'(fmt));
    localparam int unsigned MAN_BITS = fpnew_pkg::man_bits(fpnew_pkg::fp_format_e'(fmt));

    if (FpFmtConfig[fmt]) begin : active_format
      always_comb begin : assemble_result
        fmt_pre_round_abs[fmt] = {final_exp[EXP_BITS-1:0], final_mant[MAN_BITS-1:0]}; // 0-extend
      end
    end else begin : inactive_format
      assign fmt_pre_round_abs[fmt] = '{default: fpnew_pkg::DONT_CARE};
    end
  end

  // Zero-extend integer result
  for (genvar ifmt = 0; ifmt < int'(NUM_INT_FORMATS); ifmt++) begin : gen_int_res_zero_ext
    // Set up some constants
    localparam int unsigned INT_WIDTH = fpnew_pkg::int_width(fpnew_pkg::int_format_e'(ifmt));

    if (IntFmtConfig[ifmt]) begin : active_format
      always_comb begin : assemble_result
        // zero-extend absolute value result
        ifmt_pre_round_abs[ifmt]                = '0;
        ifmt_pre_round_abs[ifmt][INT_WIDTH-1:0] = final_int[INT_WIDTH-1:0];
      end
    end else begin : inactive_format
      assign ifmt_pre_round_abs[ifmt] = '{default: fpnew_pkg::DONT_CARE};
    end
  end

  // Select output with destination format and operation
  assign pre_round_abs = dst_is_int_q ? ifmt_pre_round_abs[int_fmt_q2] : fmt_pre_round_abs[dst_fmt_q2];

  fpnew_rounding #(
    .AbsWidth ( WIDTH )
  ) i_fpnew_rounding (
    .abs_value_i             ( pre_round_abs     ),
    .sign_i                  ( input_sign_q      ), // source format
    .round_sticky_bits_i     ( round_sticky_bits ),
    .rnd_mode_i              ( rnd_mode_q        ),
    .effective_subtraction_i ( 1'b0              ), // no operation happened
    .abs_rounded_o           ( rounded_abs       ),
    .sign_o                  ( rounded_sign      ),
    .exact_zero_o            ( result_true_zero  )
  );

  logic [NUM_FORMATS-1:0][WIDTH-1:0] fmt_result;

  // Detect overflows and inject sign
  // Note: pre_round_abs[EXP_BITS+MAN_BITS-1:MAN_BITS] == '0 iff final_exp[EXP_BITS-1:0] == '0,
  // which cuts pre_round_abs out of fmt_uf_after_round!
  wire fp_tie_guard_w = (round_sticky_bits != 2'b11) ||
                        (!destination_mant[NUM_FP_STICKY-1] &&
                         ((rnd_mode_q == fpnew_pkg::RNE) || (rnd_mode_q == fpnew_pkg::RMM)));
  for (genvar fmt = 0; fmt < int'(NUM_FORMATS); fmt++) begin : gen_sign_inject
    localparam int unsigned FP_WIDTH = fpnew_pkg::fp_width(fpnew_pkg::fp_format_e'(fmt));
    localparam int unsigned EXP_BITS = fpnew_pkg::exp_bits(fpnew_pkg::fp_format_e'(fmt));
    localparam int unsigned MAN_BITS = fpnew_pkg::man_bits(fpnew_pkg::fp_format_e'(fmt));

    if (FpFmtConfig[fmt]) begin : active_format
      wire pre_exp_zero_w = (final_exp[EXP_BITS-1:0] == '0);
      wire rnd_exp_zero_w = (rounded_abs[EXP_BITS+MAN_BITS-1:MAN_BITS] == '0);
      wire rnd_exp_one_w  = (rounded_abs[EXP_BITS+MAN_BITS-1:MAN_BITS] == EXP_BITS'(1));
      always_comb begin : post_process
        fmt_uf_after_round[fmt] = rnd_exp_zero_w || (pre_exp_zero_w && rnd_exp_one_w && fp_tie_guard_w);
        fmt_of_after_round[fmt] = (rounded_abs[EXP_BITS+MAN_BITS-1:MAN_BITS] == '1);

        fmt_result[fmt]               = '1;
        fmt_result[fmt][FP_WIDTH-1:0] = (src_is_int_q & mant_is_zero_q)
                                        ? '0
                                        : {rounded_sign, rounded_abs[EXP_BITS+MAN_BITS-1:0]};
      end
    end else begin : inactive_format
      assign fmt_uf_after_round[fmt] = fpnew_pkg::DONT_CARE;
      assign fmt_of_after_round[fmt] = fpnew_pkg::DONT_CARE;
      assign fmt_result[fmt]         = '{default: fpnew_pkg::DONT_CARE};
    end
  end

  // Per-format narrow negation + sign-extension (< 10 FO4 instead of 64b rounded_uint_res = 12.5 FO4):
  assign rounded_uint_res = rounded_sign ? unsigned'(-rounded_abs) : rounded_abs;
  for (genvar ifmt = 0; ifmt < int'(NUM_INT_FORMATS); ifmt++) begin : gen_int_res_sign_ext
    localparam int unsigned INT_WIDTH = fpnew_pkg::int_width(fpnew_pkg::int_format_e'(ifmt));

    if (IntFmtConfig[ifmt]) begin : active_format
      wire [INT_WIDTH-1:0] neg_slice_w = -rounded_abs[INT_WIDTH-1:0];
      wire [INT_WIDTH-1:0] sel_slice_w = rounded_sign ? neg_slice_w : rounded_abs[INT_WIDTH-1:0];
      always_comb begin : assemble_result
        ifmt_rounded_signed_res[ifmt]                = '{default: sel_slice_w[INT_WIDTH-1]};
        ifmt_rounded_signed_res[ifmt][INT_WIDTH-1:0] = sel_slice_w;
      end
    end else begin : inactive_format
      assign ifmt_rounded_signed_res[ifmt] = '{default: fpnew_pkg::DONT_CARE};
    end
  end

  // Two's-complement identity: (-x)[INT_WIDTH-1:0] == 0 iff x[INT_WIDTH-1:0] == '0!
  logic [NUM_INT_FORMATS-1:0] ifmt_abs_low_zero;
  for (genvar ifmt = 0; ifmt < int'(NUM_INT_FORMATS); ifmt++) begin : gen_int_zero_chk
    localparam int unsigned INT_WIDTH = fpnew_pkg::int_width(fpnew_pkg::int_format_e'(ifmt));
    if (IntFmtConfig[ifmt]) begin : active_format
      assign ifmt_abs_low_zero[ifmt] = (rounded_abs[INT_WIDTH-1:0] == '0) && (ifmt_pre_round_abs[ifmt][INT_WIDTH-1:0] == '0);
    end else begin : inactive_format
      assign ifmt_abs_low_zero[ifmt] = fpnew_pkg::DONT_CARE;
    end
  end
  assign rounded_int_res = (ACTIVE_INT_CNT == 1) ? ifmt_rounded_signed_res[SINGLE_INT_IDX]
                                                 : ifmt_rounded_signed_res[int_fmt_q2];
  assign rounded_int_res_zero = (ACTIVE_INT_CNT == 1) ? ifmt_abs_low_zero[SINGLE_INT_IDX]
                                                      : ifmt_abs_low_zero[int_fmt_q2];

  // Detect integer overflows after rounding using exact two's-complement bit identities
  // (~(-x)[W-1] === (x[W-1] == (|x[W-2:0])) and for !rounded_sign, rounded_int_res === rounded_abs),
  // completely bypassing the 64b negator (-12 FO4)!
  wire signed [INT_EXP_WIDTH-1:0] f2i_fast_exp_w =
      (NUM_MID_REGS == 0 && !src_is_int_q)
          ? (info_q.is_normal ? (fmt_exponent[src_fmt_q] - src_bias) : -INT_EXP_WIDTH'(16))
          : input_exp_q;

  for (genvar ifmt = 0; ifmt < int'(NUM_INT_FORMATS); ifmt++) begin : gen_int_overflow
    localparam int unsigned INT_WIDTH = fpnew_pkg::int_width(fpnew_pkg::int_format_e'(ifmt));

    if (IntFmtConfig[ifmt]) begin : active_format
      wire exp_eq_pos_max = (f2i_fast_exp_w == signed'(INT_EXP_WIDTH'(INT_WIDTH - 2) + signed'({1'b0, op_mod_q2})));
      wire exp_eq_neg_max = (f2i_fast_exp_w == signed'(INT_EXP_WIDTH'(INT_WIDTH - 1)));
      wire pos_msb_bit    = op_mod_q2 ? rounded_abs[INT_WIDTH-1] : rounded_abs[INT_WIDTH-2];
      wire neg_msb_zero   = (rounded_abs[INT_WIDTH-1] == (|rounded_abs[INT_WIDTH-2:0]));
      wire pos_of_w       = !rounded_sign && exp_eq_pos_max && ~pos_msb_bit;
      wire neg_of_w       = !op_mod_q2 && rounded_sign && exp_eq_neg_max && neg_msb_zero;
      assign ifmt_of_after_round[ifmt] = pos_of_w | neg_of_w;
    end else begin : inactive_format
      assign ifmt_of_after_round[ifmt] = fpnew_pkg::DONT_CARE;
    end
  end

  // Single-active-format shortcut when only 1 FP or 1 INT format is enabled in config:
  localparam int unsigned ACTIVE_FP_CNT  = int'(FpFmtConfig[0]) + int'(FpFmtConfig[1]) + int'(FpFmtConfig[2]) + int'(FpFmtConfig[3]) + int'(FpFmtConfig[4]);
  localparam int unsigned SINGLE_FP_IDX  = FpFmtConfig[0] ? 0 : (FpFmtConfig[1] ? 1 : (FpFmtConfig[2] ? 2 : (FpFmtConfig[3] ? 3 : 4)));
  localparam int unsigned ACTIVE_INT_CNT = int'(IntFmtConfig[0]) + int'(IntFmtConfig[1]) + int'(IntFmtConfig[2]) + int'(IntFmtConfig[3]);
  localparam int unsigned SINGLE_INT_IDX = IntFmtConfig[0] ? 0 : (IntFmtConfig[1] ? 1 : (IntFmtConfig[2] ? 2 : 3));

  wire fp_uf_sel_w  = (ACTIVE_FP_CNT  == 1) ? fmt_uf_after_round[SINGLE_FP_IDX]  : fmt_uf_after_round[dst_fmt_q2];
  wire fp_of_sel_w  = (ACTIVE_FP_CNT  == 1) ? fmt_of_after_round[SINGLE_FP_IDX]  : fmt_of_after_round[dst_fmt_q2];
  wire int_of_sel_w = (ACTIVE_INT_CNT == 1) ? ifmt_of_after_round[SINGLE_INT_IDX] : ifmt_of_after_round[int_fmt_q2];

  assign uf_after_round = fp_uf_sel_w;
  assign of_after_round = dst_is_int_q ? int_of_sel_w : fp_of_sel_w;

  // -------------------------
  // FP Special case handling
  // -------------------------
  logic [WIDTH-1:0]   fp_special_result;
  fpnew_pkg::status_t fp_special_status;
  logic               fp_result_is_special;

  logic [NUM_FORMATS-1:0][WIDTH-1:0] fmt_special_result;

  // Special result construction: fp_result_is_special requires ~src_is_int_q, so when NUM_MID_REGS==0,
  // using dedicated fmt_sign directly avoids the high-fanout src_fmt_q -> input_sign cone (-10 FO4)!
  wire fp_spec_sign_w = (NUM_MID_REGS == 0)
                        ? ((ACTIVE_FP_CNT == 1) ? fmt_sign[SINGLE_FP_IDX] : fmt_sign[inp_pipe_src_fmt_q[NUM_INP_REGS]])
                        : input_sign_q;
  for (genvar fmt = 0; fmt < int'(NUM_FORMATS); fmt++) begin : gen_special_results
    localparam int unsigned FP_WIDTH = fpnew_pkg::fp_width(fpnew_pkg::fp_format_e'(fmt));
    localparam int unsigned EXP_BITS = fpnew_pkg::exp_bits(fpnew_pkg::fp_format_e'(fmt));
    localparam int unsigned MAN_BITS = fpnew_pkg::man_bits(fpnew_pkg::fp_format_e'(fmt));

    localparam logic [EXP_BITS-1:0] QNAN_EXPONENT = '1;
    localparam logic [MAN_BITS-1:0] QNAN_MANTISSA = 2**(MAN_BITS-1);

    if (FpFmtConfig[fmt]) begin : active_format
      always_comb begin : special_results
        logic [FP_WIDTH-1:0] special_res;
        special_res = info_q.is_zero
                      ? {fp_spec_sign_w, {(FP_WIDTH-1){1'b0}}}
                      : {1'b0, QNAN_EXPONENT, QNAN_MANTISSA};

        fmt_special_result[fmt]               = '1;
        fmt_special_result[fmt][FP_WIDTH-1:0] = special_res;
      end
    end else begin : inactive_format
      assign fmt_special_result[fmt] = '{default: fpnew_pkg::DONT_CARE};
    end
  end

  // Detect special case from source format, I2F casts don't produce a special result
  assign fp_result_is_special = ~src_is_int_q & (info_q.is_zero |
                                                 info_q.is_nan |
                                                 ~info_q.is_boxed);

  // Signalling input NaNs raise invalid flag, otherwise no flags set
  assign fp_special_status = '{NV: info_q.is_signalling, default: 1'b0};

  // Assemble result according to destination format
  assign fp_special_result = (ACTIVE_FP_CNT == 1) ? fmt_special_result[SINGLE_FP_IDX]
                                                  : fmt_special_result[dst_fmt_q2];

  // --------------------------
  // INT Special case handling
  // --------------------------
  logic [WIDTH-1:0]   int_special_result;
  fpnew_pkg::status_t int_special_status;
  logic               int_result_is_special;

  logic [NUM_INT_FORMATS-1:0][WIDTH-1:0] ifmt_special_result;

  // Dedicated F2I sign bypasses high-fanout src_fmt_q -> input_sign mux when NUM_MID_REGS==0 (-10 FO4):
  wire f2i_sign_w = (NUM_MID_REGS == 0 && !src_is_int_q) ? fp_spec_sign_w : input_sign_q;

  // Special result construction
  for (genvar ifmt = 0; ifmt < int'(NUM_INT_FORMATS); ifmt++) begin : gen_special_results_int
    localparam int unsigned INT_WIDTH = fpnew_pkg::int_width(fpnew_pkg::int_format_e'(ifmt));

    if (IntFmtConfig[ifmt]) begin : active_format
      always_comb begin : special_results
        automatic logic [INT_WIDTH-1:0] special_res;
        special_res[INT_WIDTH-2:0] = '1;
        special_res[INT_WIDTH-1]   = op_mod_q2;
        if (f2i_sign_w && !info_q.is_nan)
          special_res = ~special_res;
        ifmt_special_result[ifmt]                = '{default: special_res[INT_WIDTH-1]};
        ifmt_special_result[ifmt][INT_WIDTH-1:0] = special_res;
      end
    end else begin : inactive_format
      assign ifmt_special_result[ifmt] = '{default: fpnew_pkg::DONT_CARE};
    end
  end

  // Detect special case from source format (inf, nan, overflow, nan-boxing or negative unsigned)
  assign int_result_is_special = info_q.is_nan | info_q.is_inf |
                                 of_before_round | of_after_round | ~info_q.is_boxed |
                                 (f2i_sign_w & op_mod_q2 & ~rounded_int_res_zero);

  // All integer special cases are invalid
  assign int_special_status = '{NV: 1'b1, default: 1'b0};

  fpnew_pkg::status_t int_regular_status, fp_regular_status;
  logic [WIDTH-1:0]   fp_result, int_result;
  fpnew_pkg::status_t fp_status, int_status;

  wire fp_of_eff_w = (src_is_int_q | ~info_q.is_inf) & (of_before_round | of_after_round);
  wire fp_rs_nz_w  = (|fp_round_sticky_bits);
  assign fp_regular_status.NV = 1'b0;
  assign fp_regular_status.DZ = 1'b0;
  assign fp_regular_status.OF = fp_of_eff_w;
  assign fp_regular_status.NX = fp_rs_nz_w | fp_of_eff_w;
  assign fp_regular_status.UF = uf_after_round & (fp_rs_nz_w | fp_of_eff_w);
  assign int_regular_status = '{NV: of_before_round | of_after_round,
                                NX: (| int_round_sticky_bits), default: 1'b0};

  wire [WIDTH-1:0] fp_reg_res_sel_w  = (ACTIVE_FP_CNT  == 1) ? fmt_result[SINGLE_FP_IDX]          : fmt_result[dst_fmt_q2];
  wire [WIDTH-1:0] int_spc_res_sel_w = (ACTIVE_INT_CNT == 1) ? ifmt_special_result[SINGLE_INT_IDX] : ifmt_special_result[int_fmt_q2];
  assign int_special_result = int_spc_res_sel_w;
  assign fp_result  = fp_result_is_special  ? fp_special_result : fp_reg_res_sel_w;
  assign fp_status  = fp_result_is_special  ? fp_special_status : fp_regular_status;
  assign int_result = int_result_is_special ? int_special_result : rounded_int_res;
  assign int_status = int_result_is_special ? int_special_status : int_regular_status;

  // Final results for output pipeline (direct per-field status_d cuts 5 FO4 serial mux chain!)
  logic [WIDTH-1:0]   result_d;
  fpnew_pkg::status_t status_d;
  logic               extension_bit;

  always_comb begin : p_result_d_flat
    unique case ({dst_is_int_q, dst_is_int_q ? int_result_is_special : fp_result_is_special})
      2'b00:   result_d = fp_reg_res_sel_w;
      2'b01:   result_d = fp_special_result;
      2'b10:   result_d = rounded_int_res;
      default: result_d = int_spc_res_sel_w;
    endcase
  end
  assign status_d.NV = dst_is_int_q ? (int_result_is_special | of_before_round | of_after_round)
                                    : (fp_result_is_special & info_q.is_signalling);
  assign status_d.DZ = 1'b0;
  assign status_d.OF = ~dst_is_int_q & ~fp_result_is_special & fp_of_eff_w;
  assign status_d.UF = ~dst_is_int_q & ~fp_result_is_special & uf_after_round & (fp_rs_nz_w | fp_of_eff_w);
  assign status_d.NX = dst_is_int_q ? (~int_result_is_special & (|int_round_sticky_bits))
                                    : (~fp_result_is_special & (fp_rs_nz_w | fp_of_eff_w));

  // MSB of int result decides extension, otherwise NaN box
  assign extension_bit = dst_is_int_q ? (int_result_is_special ? int_spc_res_sel_w[WIDTH-1] : rounded_int_res[WIDTH-1]) : 1'b1;

  // ----------------
  // Output Pipeline
  // ----------------
  // Output pipeline signals, index i holds signal after i register stages
  logic               [0:NUM_OUT_REGS][WIDTH-1:0] out_pipe_result_q;
  fpnew_pkg::status_t [0:NUM_OUT_REGS]            out_pipe_status_q;
  logic               [0:NUM_OUT_REGS]            out_pipe_ext_bit_q;
  TagType             [0:NUM_OUT_REGS]            out_pipe_tag_q;
  logic               [0:NUM_OUT_REGS]            out_pipe_mask_q;
  AuxType             [0:NUM_OUT_REGS]            out_pipe_aux_q;
  logic               [0:NUM_OUT_REGS]            out_pipe_valid_q;
  // Ready signal is combinatorial for all stages
  logic [0:NUM_OUT_REGS] out_pipe_ready;

  // Input stage: First element of pipeline is taken from inputs
  assign out_pipe_result_q[0]  = result_d;
  assign out_pipe_status_q[0]  = status_d;
  assign out_pipe_ext_bit_q[0] = extension_bit;
  assign out_pipe_tag_q[0]     = mid_pipe_tag_q[NUM_MID_REGS];
  assign out_pipe_mask_q[0]    = mid_pipe_mask_q[NUM_MID_REGS];
  assign out_pipe_aux_q[0]     = mid_pipe_aux_q[NUM_MID_REGS];
  assign out_pipe_valid_q[0]   = mid_pipe_valid_q[NUM_MID_REGS];
  // Input stage: Propagate pipeline ready signal to inside pipe
  assign mid_pipe_ready[NUM_MID_REGS] = out_pipe_ready[0];
  // Generate the register stages
  for (genvar i = 0; i < NUM_OUT_REGS; i++) begin : gen_output_pipeline
    // Internal register enable for this stage
    logic reg_ena;
    // Determine the ready signal of the current stage - advance the pipeline:
    // 1. if the next stage is ready for our data
    // 2. if the next stage only holds a bubble (not valid) -> we can pop it
    assign out_pipe_ready[i] = out_pipe_ready[i+1] | ~out_pipe_valid_q[i+1];
    // Valid: enabled by ready signal, synchronous clear with the flush signal
    `FFLARNC(out_pipe_valid_q[i+1], out_pipe_valid_q[i], out_pipe_ready[i], flush_i, 1'b0, clk_i, rst_ni)
    // Enable register if pipleine ready and a valid data item is present
    assign reg_ena = (out_pipe_ready[i] & out_pipe_valid_q[i]) | reg_ena_i[NUM_INP_REGS + NUM_MID_REGS + i];
    // Generate the pipeline registers within the stages, use enable-registers
    `FFL(out_pipe_result_q[i+1],  out_pipe_result_q[i],  reg_ena, '0)
    `FFL(out_pipe_status_q[i+1],  out_pipe_status_q[i],  reg_ena, '0)
    `FFL(out_pipe_ext_bit_q[i+1], out_pipe_ext_bit_q[i], reg_ena, '0)
    `FFL(out_pipe_tag_q[i+1],     out_pipe_tag_q[i],     reg_ena, TagType'('0))
    `FFL(out_pipe_mask_q[i+1],    out_pipe_mask_q[i],    reg_ena, '0)
    `FFL(out_pipe_aux_q[i+1],     out_pipe_aux_q[i],     reg_ena, AuxType'('0))
  end
  // Output stage: Ready travels backwards from output side, driven by downstream circuitry
  assign out_pipe_ready[NUM_OUT_REGS] = out_ready_i;
  // Output stage: assign module outputs
  assign result_o        = out_pipe_result_q[NUM_OUT_REGS];
  assign status_o        = out_pipe_status_q[NUM_OUT_REGS];
  assign extension_bit_o = out_pipe_ext_bit_q[NUM_OUT_REGS];
  assign tag_o           = out_pipe_tag_q[NUM_OUT_REGS];
  assign mask_o          = out_pipe_mask_q[NUM_OUT_REGS];
  assign aux_o           = out_pipe_aux_q[NUM_OUT_REGS];
  assign out_valid_o     = out_pipe_valid_q[NUM_OUT_REGS];
  assign busy_o          = (| {inp_pipe_valid_q, mid_pipe_valid_q, out_pipe_valid_q});

  // Early valid_o signal. This is used for dispatching instructions for dual-issue processor.
  if (NUM_OUT_REGS > 0) begin
    assign early_out_valid_o = |{out_pipe_valid_q[NUM_OUT_REGS] & ~out_pipe_ready[NUM_OUT_REGS],
                                 out_pipe_valid_q[NUM_OUT_REGS-1]};
  end else if (NUM_MID_REGS > 0) begin
    assign early_out_valid_o = |{mid_pipe_valid_q[NUM_MID_REGS] & ~mid_pipe_ready[NUM_OUT_REGS],
                                 mid_pipe_valid_q[NUM_MID_REGS-1]};
  end else if (NUM_INP_REGS > 0) begin
    assign early_out_valid_o = |{inp_pipe_valid_q[NUM_INP_REGS] & ~inp_pipe_ready[NUM_INP_REGS],
                                 inp_pipe_valid_q[NUM_INP_REGS-1]};
  end else begin
    assign early_out_valid_o = 1'b0;
  end

endmodule

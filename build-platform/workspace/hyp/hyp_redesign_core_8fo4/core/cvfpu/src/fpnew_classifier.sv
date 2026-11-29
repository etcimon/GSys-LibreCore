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

module fpnew_classifier #(
  parameter fpnew_pkg::fp_format_e   FpFormat = fpnew_pkg::fp_format_e'(0),
  parameter int unsigned             NumOperands = 1,
  // Do not change
  localparam int unsigned WIDTH = fpnew_pkg::fp_width(FpFormat)
) (
  input  logic                [NumOperands-1:0][WIDTH-1:0] operands_i,
  input  logic                [NumOperands-1:0]            is_boxed_i,
  output fpnew_pkg::fp_info_t [NumOperands-1:0]            info_o
);

  localparam int unsigned EXP_BITS = fpnew_pkg::exp_bits(FpFormat);
  localparam int unsigned MAN_BITS = fpnew_pkg::man_bits(FpFormat);

  // Type definition
  typedef struct packed {
    logic                sign;
    logic [EXP_BITS-1:0] exponent;
    logic [MAN_BITS-1:0] mantissa;
  } fp_t;

  // Iterate through all operands
  for (genvar op = 0; op < int'(NumOperands); op++) begin : gen_num_values

    fp_t  value;
    logic is_boxed, exp_zero, exp_ones, man_zero, man_msb;

    // Flat parallel classification directly from (is_boxed, exp_zero, exp_ones,
    // man_zero, man_msb) — breaks the is_zero -> is_subnormal and is_nan ->
    // is_signalling -> is_quiet serial chains and removes the always_comb bundle.
    assign value    = operands_i[op];
    assign is_boxed = is_boxed_i[op];
    assign exp_zero = (value.exponent == '0);
    assign exp_ones = (&value.exponent);
    assign man_zero = (value.mantissa == '0);
    assign man_msb  = value.mantissa[MAN_BITS-1];

    assign info_o[op].is_normal     = is_boxed && !exp_zero && !exp_ones;
    assign info_o[op].is_zero       = is_boxed &&  exp_zero &&  man_zero;
    assign info_o[op].is_subnormal  = is_boxed &&  exp_zero && !man_zero;
    assign info_o[op].is_inf        = is_boxed &&  exp_ones &&  man_zero;
    assign info_o[op].is_nan        = !is_boxed || (exp_ones && !man_zero);
    assign info_o[op].is_signalling = is_boxed && exp_ones && !man_zero && !man_msb;
    assign info_o[op].is_quiet      = !is_boxed || (exp_ones && !man_zero && man_msb);
    assign info_o[op].is_boxed      = is_boxed;
  end
endmodule

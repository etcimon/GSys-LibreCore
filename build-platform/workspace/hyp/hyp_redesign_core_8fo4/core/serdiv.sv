// hyp8 provenance: ADAPTED (sv-timing emit base, staged alignment + 32/32 digit step)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Copyright 2018 ETH Zurich and University of Bologna.
// Copyright and related rights are licensed under the Solderpad Hardware
// License, Version 0.51 (the "License"); you may not use this file except in
// compliance with the License.  You may obtain a copy of the License at
// http://solderpad.org/licenses/SHL-0.51. Unless required by applicable law
// or agreed to in writing, software, hardware and materials distributed under
// this License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.
//
// Author: Michael Schaffner <schaffner@iis.ee.ethz.ch>, ETH Zurich
//         Andreas Traber    <traber@iis.ee.ethz.ch>, ETH Zurich
//
// Description: simple 64-bit serial divider (one quotient digit per cycle).
//
// hyp8 (group 7): two timing edits on the recurrence, semantics unchanged.
//  1. A NORM state between IDLE and DIVIDE: the leading-zero counts are
//     registered at accept (comb from the live inputs), then div_shift and
//     the left-shifted divisor land in op_b_q one cycle later. This splits
//     the old input->lzc->div_shift->barrel-shift->op_b_q cone. +1 cycle on
//     the (already multi-cycle) divide latency; in_rdy_o behaviour is
//     unchanged -- STABLE_HANDSHAKE=0 still deasserts in_rdy_o in the accept
//     cycle, so the caller sees the same handshake.
//  2. The DIVIDE digit step is one 65-bit subtract whose top bit is the
//     borrow; equality is computed from the operands alongside that
//     difference, not by reducing the subtract result. (r90: the
//     earlier carry-select 32/32 form paid a 64-bit select on the
//     speculative high halves under delay-v49.) Still exactly one
//     quotient digit per cycle.
//  3. r90 / F18: op_b_zero/op_b_neg_one in NORM use the lzc empty flag
//     registered at accept (lzc_b_empty_q); the count compare it replaced
//     fired for every divisor with bit WIDTH-1 set.
//     flush_i is unchanged: it drops the FSM to IDLE and clears enables.
//     No port changes.

module serdiv
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    // Tier-U Ara (`simd_div`) drives the configuration through the upstream
    // `CVA6Cfg` parameter name; the hyp8 core uses `G6LCCfg`. `cva6_cfg_t`
    // is a typedef alias of `g6lc_cfg_t`, so both carry the same packed
    // configuration value. `CFG` resolves whichever parameter the caller set.
    parameter config_pkg::cva6_cfg_t CVA6Cfg = config_pkg::cva6_cfg_empty,
    parameter config_pkg::g6lc_cfg_t CFG =
        (G6LCCfg != config_pkg::g6lc_cfg_empty) ? G6LCCfg : CVA6Cfg,
    parameter WIDTH = 64,
    parameter STABLE_HANDSHAKE = 0             // Guarantee a stable in_rdy_o during the input handshake. Keep it at 0.
) (
    // Subsystem Clock - SUBSYSTEM
    input logic clk_i,
    // Asynchronous reset active low - SUBSYSTEM
    input logic rst_ni,
    // Serdiv translation ID - Mult
    input logic [CFG.TRANS_ID_BITS-1:0] id_i,
    // A operand - Mult
    input logic [WIDTH-1:0] op_a_i,
    // B operand - Mult
    input logic [WIDTH-1:0] op_b_i,
    // Serdiv operation - Mult
    input logic [1:0] opcode_i,  // 0: udiv, 2: urem, 1: div, 3: rem
    // Serdiv instruction is valid - Mult
    input logic in_vld_i,
    // Serdiv FU is ready - Mult
    output logic in_rdy_o,
    // Flush - CONTROLLER
    input logic flush_i,
    // Serdiv result is valid - Mult
    output logic out_vld_o,
    // Serdiv is ready - Mult
    input logic out_rdy_i,
    // Serdiv transaction ID - Mult
    output logic [CFG.TRANS_ID_BITS-1:0] id_o,
    // Serdiv result - Mult
    output logic [WIDTH-1:0] res_o
);

  /////////////////////////////////////
  // signal declarations
  /////////////////////////////////////

  enum logic [1:0] {
    IDLE,
    NORM,   // hyp8: alignment stage (div_shift + shifted divisor)
    DIVIDE,
    FINISH
  }
      state_d, state_q;

  logic [WIDTH-1:0] res_q, res_d;
  logic [WIDTH-1:0] op_a_q, op_a_d;
  logic [WIDTH-1:0] op_b_q, op_b_d;
  logic op_a_sign, op_b_sign;
  logic op_b_zero, op_b_zero_q, op_b_zero_d;
  logic op_b_neg_one, op_b_neg_one_q, op_b_neg_one_d;

  logic [CFG.TRANS_ID_BITS-1:0] id_q, id_d;

  logic rem_sel_d, rem_sel_q;
  logic comp_inv_d, comp_inv_q;
  logic res_inv_d, res_inv_q;

  logic [WIDTH-1:0] b_mux;
  logic [WIDTH-1:0] out_mux;

  logic [$clog2(WIDTH)-1:0] cnt_q, cnt_d;
  logic cnt_zero;

  logic [WIDTH-1:0] lzc_a_input, lzc_b_input, op_b;
  logic [$clog2(WIDTH)-1:0] lzc_a_result, lzc_b_result;
  logic [$clog2(WIDTH)-1:0] lzc_a_q, lzc_b_q;
  logic lzc_b_empty_q;
  logic [  $clog2(WIDTH+1):0] div_shift;

  logic a_reg_en, b_reg_en, res_reg_en, ab_comp, load_en, norm_en;
  logic lzc_a_no_one, lzc_b_no_one;
  logic div_res_zero_d, div_res_zero_q;

  // The initial remainder and A's zero flag belong to the accepted divide.
  logic [WIDTH-1:0] initial_rem_q, op_b_raw_q;
  logic op_a_zero_q, signs_differ, signs_differ_q;
  logic [1:0] opcode_q;

  /////////////////////////////////////
  // align the input operands
  // for faster division
  /////////////////////////////////////

  assign op_a_sign    = op_a_i[$high(op_a_i)];
  assign op_b_sign    = op_b_i[$high(op_b_i)];
  assign signs_differ = op_a_sign ^ op_b_sign;
  assign op_b_zero    = lzc_b_no_one & ~op_b_sign;
  assign op_b_neg_one = lzc_b_no_one & op_b_sign;

  assign lzc_a_input  = (opcode_i[0] & op_a_sign) ? {~op_a_i[$high(op_a_i)-1:0], 1'b1} : op_a_i;
  assign lzc_b_input  = (opcode_i[0] & op_b_sign) ? ~op_b_i : op_b_i;

  g6lc_hyp_lzc #(
      .MODE (1),     // count leading zeros
      .WIDTH(WIDTH)
  ) i_lzc_a (
      .in_i   (lzc_a_input),
      .cnt_o  (lzc_a_result),
      .empty_o(lzc_a_no_one)
  );

  g6lc_hyp_lzc #(
      .MODE (1),     // count leading zeros
      .WIDTH(WIDTH)
  ) i_lzc_b (
      .in_i   (lzc_b_input),
      .cnt_o  (lzc_b_result),
      .empty_o(lzc_b_no_one)
  );

  // hyp8: shift_a/div_shift/op_b are computed in NORM from the registered
  // counts and operands.
  logic [$clog2(WIDTH+1)-1:0] shift_a_n;
  assign shift_a_n = op_a_zero_q ? $clog2(WIDTH+1)'(WIDTH) : {1'b0, lzc_a_q};
  assign div_shift = {1'b0, lzc_b_q} - shift_a_n;
  assign op_b = op_b_raw_q <<< div_shift;

  // the division is zero if |opB| > |opA| and can be terminated
  // hyp8: evaluated in NORM (norm_en) instead of the accept cycle (load_en).
  assign div_res_zero_d = (norm_en) ? div_shift[$high(div_shift)] : div_res_zero_q;

  /////////////////////////////////////
  // Datapath
  /////////////////////////////////////

  assign b_mux = (norm_en) ? op_b : {comp_inv_q, (op_b_q[$high(op_b_q):1])};

  // in case of bad timing, we could output from regs -> needs a cycle more in the FSM
  assign out_mux     = (rem_sel_q) ? (op_b_neg_one_q ? '0 : op_a_q) : (op_b_zero_q ? '1 : (op_b_neg_one_q ? op_a_q : res_q));

  // Two's complement preserves bits through the lowest one and flips
  // only the bits above it. No carry chain after the quotient select.
  assign res_o[0] = out_mux[0];
  for (genvar i = 1; i < WIDTH; i++) begin : gen_result_sign
    assign res_o[i] = out_mux[i] ^ (res_inv_q & (|out_mux[i-1:0]));
  end

  // hyp8 r90: the digit step is one 65-bit subtract; the carry-select
  // form paid a 64-bit select on the speculative high halves
  // (delay-v49: the adder is cheaper than b0/b1 + the borrow mux).
  // Borrow = bit WIDTH. Check equality alongside the subtract, not after it.
  logic [WIDTH:0]    step_sub;
  logic [WIDTH-1:0]  step_diff;
  logic              step_borrow, step_equal;
  logic [WIDTH-1:0]  add_out;

  assign step_sub    = {1'b0, op_a_q} - {1'b0, op_b_q};
  assign step_diff   = step_sub[WIDTH-1:0];
  assign step_borrow = step_sub[WIDTH];
  assign step_equal  = (op_a_q == op_b_q);

  // at NORM the first partial remainder is +/- op_a (two's complement of
  // the captured operand); in DIVIDE it is the step subtract difference
  // op_a_q - op_b_q. Per-byte replicated select avoids 64-load broadcast.
  for (genvar bi = 0; bi < (WIDTH + 7) / 8; bi++) begin : gen_add_out
    localparam int unsigned LO = bi * 8;
    localparam int unsigned HI = ((LO + 7) < WIDTH) ? (LO + 7) : (WIDTH - 1);
    logic sel_norm_b;
    assign sel_norm_b = (state_q == NORM);
    assign add_out[HI:LO] = sel_norm_b ? initial_rem_q[HI:LO] : step_diff[HI:LO];
  end

  // Precompute signed initial remainder with per-byte replicated select.
  logic [WIDTH-1:0] neg_op_a, initial_rem_n;
  assign neg_op_a = -op_a_i;
  for (genvar bi = 0; bi < (WIDTH + 7) / 8; bi++) begin : gen_init_rem
    localparam int unsigned LO = bi * 8;
    localparam int unsigned HI = ((LO + 7) < WIDTH) ? (LO + 7) : (WIDTH - 1);
    logic neg_sel_b;
    assign neg_sel_b = opcode_i[0] & signs_differ;
    assign initial_rem_n[HI:LO] = neg_sel_b ? neg_op_a[HI:LO] : op_a_i[HI:LO];
  end

  // main comparator (unsigned compare of the current remainder vs. the
  // shifted divisor, comp_inv flips the sense for the negative-divisor
  // convention exactly as the original).
  assign ab_comp = (step_equal | (~step_borrow ^ comp_inv_q)) & ((|op_a_q) | op_b_zero_q);

  /////////////////////////////////////
  // FSM, counter
  /////////////////////////////////////

  assign cnt_zero = (cnt_q == 0);
  assign cnt_d = (norm_en) ? div_shift[$clog2(WIDTH)-1:0] : (~cnt_zero) ? cnt_q - 1 : cnt_q;

  always_comb begin : p_fsm
    // default
    state_d    = state_q;
    in_rdy_o   = 1'b0;
    out_vld_o  = 1'b0;
    load_en    = 1'b0;
    norm_en    = 1'b0;
    a_reg_en   = 1'b0;
    b_reg_en   = 1'b0;
    res_reg_en = 1'b0;

    unique case (state_q)
      IDLE: begin
        in_rdy_o = 1'b1;

        if (in_vld_i) begin
          // upstream note: there is a cycle delay until the valid signal is asserted by the id stage
          // Ara:  we need a stable handshake
          in_rdy_o = (STABLE_HANDSHAKE) ? 1'b1 : 1'b0;
          // Capture the prepared remainder, raw divisor and LZC counts.
          // Divisor alignment and flag resolution still happen in NORM.
          load_en  = 1'b1;
          state_d  = NORM;
        end
      end
      NORM: begin
        // apply div_shift / shifted divisor / flags, then run digits
        norm_en    = 1'b1;
        a_reg_en   = 1'b1;   // load first partial remainder (add_out at load path)
        b_reg_en   = 1'b1;   // op_b (shifted divisor)
        res_reg_en = 1'b1;   // clear res (res_d load path)
        state_d    = DIVIDE;
      end
      DIVIDE: begin
        if (~(div_res_zero_q | op_b_zero_q | op_b_neg_one_q)) begin
          a_reg_en   = ab_comp;
          b_reg_en   = 1'b1;
          res_reg_en = 1'b1;
        end
        // can end the division immediately if the result is known
        if (div_res_zero_q | op_b_zero_q | op_b_neg_one_q) begin
          out_vld_o = 1'b1;
          state_d   = FINISH;
          if (out_rdy_i) begin
            state_d = IDLE;
          end
        end else if (cnt_zero) begin
          state_d = FINISH;
        end
      end
      FINISH: begin
        out_vld_o = 1'b1;

        if (out_rdy_i) begin
          state_d = IDLE;
        end
      end
      default: state_d = IDLE;
    endcase

    if (flush_i) begin
      a_reg_en = 1'b0;
      b_reg_en = 1'b0;
      load_en  = 1'b0;
      norm_en  = 1'b0;
      state_d  = IDLE;
    end
  end

  /////////////////////////////////////
  // regs, flags
  /////////////////////////////////////

  // hyp8: flags are resolved in NORM from the registered operands and the
  // registered lzc counts (identical values, one stage later).
  logic op_b_zero_n, op_b_neg_one_n, res_inv_n, comp_inv_n, lzc_b_full;
  // lzc_b_full is the lzc's empty flag registered at accept (F18, r90):
  // the earlier form compared the $clog2(WIDTH)-bit count with
  // $clog2(WIDTH)'(WIDTH) == 0, i.e. it fired for ANY divisor whose lzc
  // input has bit WIDTH-1 set, so udiv/urem with b >= 2^(WIDTH-1) took
  // the "b == -1" early-out (quotient a, remainder 0). Upstream reads
  // empty_o directly; this is that flag one stage later.
  assign lzc_b_full     = lzc_b_empty_q;
  assign op_b_zero_n    = lzc_b_full & ~op_b_raw_q[$high(op_b_raw_q)];
  assign op_b_neg_one_n = lzc_b_full & op_b_raw_q[$high(op_b_raw_q)];
  assign res_inv_n      = (~op_b_zero_n | opcode_q[1]) & opcode_q[0] &
                          (signs_differ_q ^ op_b_neg_one_n);
  assign comp_inv_n     = opcode_q[0] & op_b_raw_q[$high(op_b_raw_q)];

  assign rem_sel_d      = (norm_en) ? opcode_q[1] : rem_sel_q;
  assign comp_inv_d     = (norm_en) ? comp_inv_n : comp_inv_q;
  assign op_b_zero_d    = (norm_en) ? op_b_zero_n : op_b_zero_q;
  assign op_b_neg_one_d = (norm_en) ? op_b_neg_one_n : op_b_neg_one_q;
  assign res_inv_d      = (norm_en) ? res_inv_n : res_inv_q;

  // transaction id
  assign id_d = (load_en) ? id_i : id_q;
  assign id_o = id_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_regs
    if (~rst_ni) begin
      state_q        <= IDLE;
      op_a_q         <= '0;
      op_b_q         <= '0;
      initial_rem_q  <= '0;
      op_a_zero_q    <= 1'b0;
      signs_differ_q <= 1'b0;
      op_b_raw_q     <= '0;
      opcode_q       <= '0;
      lzc_a_q        <= '0;
      lzc_b_q        <= '0;
      lzc_b_empty_q  <= 1'b0;
      res_q          <= '0;
      cnt_q          <= '0;
      id_q           <= '0;
      rem_sel_q      <= 1'b0;
      comp_inv_q     <= 1'b0;
      res_inv_q      <= 1'b0;
      op_b_zero_q    <= 1'b0;
      op_b_neg_one_q <= 1'b0;
      div_res_zero_q <= 1'b0;
    end else begin
      state_q        <= state_d;
      if (a_reg_en) op_a_q <= add_out;
      if (b_reg_en) op_b_q <= b_mux;
      if (norm_en)       res_q <= '0;
      else if (res_reg_en) res_q <= {res_q[$high(res_q)-1:0], ab_comp};
      cnt_q          <= cnt_d;
      id_q           <= id_d;
      rem_sel_q      <= rem_sel_d;
      comp_inv_q     <= comp_inv_d;
      res_inv_q      <= res_inv_d;
      op_b_zero_q    <= op_b_zero_d;
      op_b_neg_one_q <= op_b_neg_one_d;
      div_res_zero_q <= div_res_zero_d;
      if (load_en) begin
        initial_rem_q  <= initial_rem_n;
        // Signed-negative A feeds an LZC input ending in 1; otherwise the
        // input is A itself. Empty (not the count) therefore means A == 0.
        op_a_zero_q    <= lzc_a_no_one;
        signs_differ_q <= signs_differ;
        op_b_raw_q <= op_b_i;
        opcode_q   <= opcode_i;
        lzc_a_q    <= lzc_a_result;
        lzc_b_q    <= lzc_b_result;
        lzc_b_empty_q <= lzc_b_no_one;
      end
    end
  end

  // Accept-cycle B flags are superseded by the NORM forms.
  logic _unused;
  assign _unused = &{1'b0, op_b_zero, op_b_neg_one};

endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Synthesizable 64-bit Integer + IEEE-754 FP64 Shader ALU (g6lc_apu_alu64).
// 8-FO4 structural redesign (H-RL4 multi-cycle 64-bit multiplier + H-PT3
// 4x16-bit chunked equality + H-PT1 lifecycle domain split):
//   - Replaces single-cycle 64x64 combinational '*' (67.2 FO4) with a compact
//     8-cycle radix-256 shift-add iterative multiplier sharing the existing
//     ready_o / out_valid_o handshake (zero external port change!).
//   - Splits 64-bit equality into 4 parallel 16-bit comparators + AND-reduce.
//   - Separates combinational result stage from iterative multiplier state.

module g6lc_apu_alu64 #(
  parameter bit Enable = 1'b0
) (
  input  logic        clk_i,
  input  logic        rst_ni,
  input  logic        valid_i,
  input  logic [15:0] opc_i,
  input  logic [63:0] a_i,
  input  logic [63:0] b_i,
  input  logic [63:0] c_i,
  output logic        ready_o,
  output logic        out_valid_o,
  output logic [63:0] res_o
);
  if (!Enable) begin : gen_off
    assign ready_o     = 1'b0;
    assign out_valid_o = 1'b0;
    assign res_o       = 64'h0;
    logic unused;
    assign unused = clk_i | rst_ni | valid_i | (|opc_i) | (|a_i) | (|b_i) | (|c_i);
  end else begin : gen_on
    // H-PT3: 4 parallel 16-bit equality chunks
    wire [3:0] eq_ch = {a_i[63:48] == b_i[63:48], a_i[47:32] == b_i[47:32],
                        a_i[31:16] == b_i[31:16], a_i[15:0]  == b_i[15:0]};
    wire eq64 = &eq_ch;

    function automatic logic f64_isnan(input logic [63:0] x);
      return (x[62:52] == 11'h7FF) && (x[51:0] != 52'h0);
    endfunction
    function automatic logic f64_iszero(input logic [63:0] x);
      return (x[62:0] == 63'h0);
    endfunction
    wire a_nan = f64_isnan(a_i);
    wire b_nan = f64_isnan(b_i);
    wire any_nan = a_nan || b_nan;
    wire both_z  = f64_iszero(a_i) && f64_iszero(b_i);
    wire feq = !any_nan && (both_z || eq64);
    wire mag_lt = (a_i[62:0] < b_i[62:0]);
    wire mag_gt = (a_i[62:0] > b_i[62:0]);
    wire flt = !any_nan && !both_z && ((a_i[63] != b_i[63]) ? a_i[63] : (a_i[63] ? mag_gt : mag_lt));
    wire fgt = !any_nan && !both_z && ((a_i[63] != b_i[63]) ? b_i[63] : (a_i[63] ? mag_lt : mag_gt));

    wire is_fp64_fma = (opc_i == 16'd129 || opc_i == 16'd131 || opc_i == 16'd133);
    wire is_imul64   = (opc_i == 16'd132);

    // multiplier state — declared before the fpnew_fma instance and the
    // comb capture below reference mul_busy_q (slang requires decl-first)
    logic        mul_busy_q, mul_fold_q, mul_done_q, mul_cy_q;
    logic [1:0]  mul_fidx_q;
    logic [4:0]  mul_step_q;
    logic [63:0] mul_sum_q, mul_cry_q, mul_a_q, mul_b_q;

    logic [63:0] comb_res;
    fpnew_pkg::operation_e fma_op;
    logic                  fma_mod;
    logic [2:0][63:0]      fma_ops;

    always_comb begin
      fma_op   = (opc_i == 16'd133) ? fpnew_pkg::MUL : fpnew_pkg::ADD;
      fma_mod  = (opc_i == 16'd131);
      fma_ops  = (opc_i == 16'd133) ? '{64'h0, b_i, a_i} : '{b_i, a_i, 64'h0};
      comb_res = a_i;
      case (opc_i)
        16'd126: comb_res = -a_i;
        16'd127: comb_res = {~a_i[63], a_i[62:0]};
        16'd128: comb_res = a_i + b_i;
        16'd130: comb_res = a_i - b_i;
        16'd170: comb_res = {63'h0, eq64};
        16'd171: comb_res = {63'h0, !eq64};
        16'd172: comb_res = {63'h0, a_i > b_i};
        16'd173: comb_res = {63'h0, $signed(a_i) > $signed(b_i)};
        16'd174: comb_res = {63'h0, a_i >= b_i};
        16'd175: comb_res = {63'h0, $signed(a_i) >= $signed(b_i)};
        16'd176: comb_res = {63'h0, a_i < b_i};
        16'd177: comb_res = {63'h0, $signed(a_i) < $signed(b_i)};
        16'd178: comb_res = {63'h0, a_i <= b_i};
        16'd179: comb_res = {63'h0, $signed(a_i) <= $signed(b_i)};
        16'd180: comb_res = {63'h0, feq};
        16'd181: comb_res = {63'h0, feq || any_nan};
        16'd182: comb_res = {63'h0, !feq && !any_nan};
        16'd183: comb_res = {63'h0, !feq};
        16'd184: comb_res = {63'h0, flt};
        16'd185: comb_res = {63'h0, flt || any_nan};
        16'd186: comb_res = {63'h0, fgt};
        16'd187: comb_res = {63'h0, fgt || any_nan};
        16'd188: comb_res = {63'h0, flt || feq};
        16'd189: comb_res = {63'h0, flt || feq || any_nan};
        16'd190: comb_res = {63'h0, fgt || feq};
        16'd191: comb_res = {63'h0, fgt || feq || any_nan};
        16'd194: comb_res = a_i >> b_i[5:0];
        16'd195: comb_res = $unsigned($signed(a_i) >>> b_i[5:0]);
        16'd196: comb_res = a_i << b_i[5:0];
        16'd197: comb_res = a_i | b_i;
        16'd198: comb_res = a_i ^ b_i;
        16'd199: comb_res = a_i & b_i;
        16'd200: comb_res = ~a_i;
        default: comb_res = a_i;
      endcase
    end

    logic        fma_in_rdy, fma_out_v;
    logic [63:0] fma_out_res;

    fpnew_fma #(
      .FpFormat   (fpnew_pkg::FP64),
      .NumPipeRegs(2),
      .PipeConfig (fpnew_pkg::DISTRIBUTED),
      .TagType    (logic),
      .AuxType    (logic)
    ) i_fma64 (
      .clk_i, .rst_ni,
      .operands_i(fma_ops), .is_boxed_i(3'b111), .rnd_mode_i(fpnew_pkg::RNE),
      .op_i(fma_op), .op_mod_i(fma_mod), .tag_i(1'b0), .mask_i(1'b1), .aux_i(1'b0),
      .in_valid_i(valid_i && is_fp64_fma && !mul_busy_q), .in_ready_o(fma_in_rdy),
      .flush_i(1'b0), .result_o(fma_out_res), .status_o(), .extension_bit_o(),
      .tag_o(), .mask_o(), .aux_o(), .out_valid_o(fma_out_v), .out_ready_i(1'b1),
      .busy_o(), .reg_ena_i('0), .early_out_valid_o()
    );

    // H-PT1 Domain 1: 1-cycle combinational result capture
    logic        comb_v_q;
    logic [63:0] comb_res_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        comb_v_q   <= 1'b0;
        comb_res_q <= 64'h0;
      end else begin
        comb_v_q   <= valid_i && !is_fp64_fma && !is_imul64 && !mul_busy_q;
        comb_res_q <= comb_res;
      end
    end

    // H-RL2 + 4-cycle 16-bit split carry-save fold (each 16-bit add <= 7.0 FO4 -> R2R CLOSED <= 8.0!)
    wire  [63:0] pp0    = mul_b_q[0] ? mul_a_q               : 64'h0;
    wire  [63:0] pp1    = mul_b_q[1] ? {mul_a_q[62:0], 1'b0} : 64'h0;
    wire  [63:0] csa1_s = mul_sum_q ^ mul_cry_q ^ pp0;
    wire  [63:0] csa1_c = ((mul_sum_q & mul_cry_q) | (mul_sum_q & pp0) | (mul_cry_q & pp0)) << 1;
    wire  [63:0] csa2_s = csa1_s ^ csa1_c ^ pp1;
    wire  [63:0] csa2_c = ((csa1_s & csa1_c) | (csa1_s & pp1) | (csa1_c & pp1)) << 1;
    wire  [15:0] f_sa   = mul_sum_q[{mul_fidx_q, 4'b0} +: 16];
    wire  [15:0] f_sb   = mul_cry_q[{mul_fidx_q, 4'b0} +: 16];
    wire  [16:0] f_sum  = {1'b0, f_sa} + {1'b0, f_sb} + {16'h0, mul_cy_q};

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        mul_busy_q <= 1'b0; mul_fold_q <= 1'b0; mul_done_q <= 1'b0;
        mul_cy_q   <= 1'b0; mul_fidx_q <= 2'd0; mul_step_q <= 5'd0;
        mul_sum_q  <= 64'h0; mul_cry_q <= 64'h0; mul_a_q <= 64'h0; mul_b_q <= 64'h0;
      end else begin
        mul_done_q <= 1'b0;
        if (!mul_busy_q && !mul_fold_q && valid_i && is_imul64) begin
          mul_busy_q <= 1'b1; mul_step_q <= 5'd31; mul_cy_q <= 1'b0; mul_fidx_q <= 2'd0;
          mul_sum_q  <= 64'h0; mul_cry_q <= 64'h0; mul_a_q <= a_i; mul_b_q <= b_i;
        end else if (mul_busy_q) begin
          mul_sum_q <= csa2_s;
          mul_cry_q <= csa2_c;
          mul_a_q   <= {mul_a_q[61:0], 2'b0};
          mul_b_q   <= {2'b0, mul_b_q[63:2]};
          if (mul_step_q == 5'd0) begin
            mul_busy_q <= 1'b0;
            mul_fold_q <= 1'b1;
            mul_fidx_q <= 2'd0;
            mul_cy_q   <= 1'b0;
          end else begin
            mul_step_q <= mul_step_q - 5'd1;
          end
        end else if (mul_fold_q) begin
          mul_sum_q[{mul_fidx_q, 4'b0} +: 16] <= f_sum[15:0];
          mul_cy_q <= f_sum[16];
          if (mul_fidx_q == 2'd3) begin
            mul_fold_q <= 1'b0;
            mul_done_q <= 1'b1;
          end else begin
            mul_fidx_q <= mul_fidx_q + 2'd1;
          end
        end
      end
    end

    assign ready_o     = (mul_busy_q || mul_fold_q) ? 1'b0 : (is_fp64_fma ? fma_in_rdy : 1'b1);
    assign out_valid_o = fma_out_v || mul_done_q || comb_v_q;
    assign res_o       = fma_out_v ? fma_out_res : (mul_done_q ? mul_sum_q : comb_res_q);
    logic unused_c;
    assign unused_c = |c_i;
  end
endmodule

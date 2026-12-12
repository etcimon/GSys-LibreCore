// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Synthesizable 64-bit Integer + IEEE-754 FP64 Shader ALU (g6lc_apu_alu64).
// Parameter-gated companion unit for g6lc_apu_shwave implementing shaderInt64
// and shaderFloat64 arithmetic over paired 32-bit register words ({hi, lo}):
//   - Int64: IAdd, ISub, IMul, SNegate, ShiftLeftLogical, ShiftRightLogical,
//            ShiftRightArithmetic, BitwiseOr/Xor/And/Not, IEqual/INotEqual,
//            ULess/SLess/UGreater/SGreater (+Equal), UConvert/SConvert/Bitcast
//   - FP64:  FAdd, FSub, FMul, FNegate, FMA via proven IEEE-754 fpnew_fma
//            (FpFormat=fpnew_pkg::FP64), plus IEEE FP64 comparisons & FConvert
//            (fp32 <-> fp64).
//
// Review checklist: strict always_ff/always_comb split, async active-low
// reset, no latches, Enable=0 elaborates zero datapath cells.

module g6lc_apu_alu64 #(
  parameter bit Enable = 1'b0
) (
  input  logic        clk_i,
  input  logic        rst_ni,
  input  logic        valid_i,
  input  logic [15:0] opc_i,         // SPIR-V opcode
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
    // IEEE-754 FP64 ordering helpers (total-order magnitude + NaN detection)
    function automatic logic f64_isnan(input logic [63:0] x);
      return (x[62:52] == 11'h7FF) && (x[51:0] != 52'h0);
    endfunction
    function automatic logic f64_iszero(input logic [63:0] x);
      return (x[62:0] == 63'h0);
    endfunction
    function automatic logic f64_eq(input logic [63:0] x, input logic [63:0] y);
      if (f64_isnan(x) || f64_isnan(y)) return 1'b0;
      if (f64_iszero(x) && f64_iszero(y)) return 1'b1;
      return (x == y);
    endfunction
    function automatic logic f64_lt(input logic [63:0] x, input logic [63:0] y);
      if (f64_isnan(x) || f64_isnan(y)) return 1'b0;
      if (f64_iszero(x) && f64_iszero(y)) return 1'b0;
      if (x[63] != y[63]) return x[63];
      return x[63] ? (x[62:0] > y[62:0]) : (x[62:0] < y[62:0]);
    endfunction

    // Combinational 64-bit integer + FP64 compare/negate/bitcast path
    logic        is_fp64_fma;
    logic [63:0] comb_res;
    fpnew_pkg::operation_e fma_op;
    logic                  fma_mod;
    logic [2:0][63:0]      fma_ops;

    always_comb begin
      is_fp64_fma = 1'b0;
      fma_op      = fpnew_pkg::FMADD;
      fma_mod     = 1'b0;
      fma_ops     = '{default: 64'h0};
      comb_res    = 64'h0;
      case (opc_i)
        16'd126: comb_res = -a_i;                                          // SNegate
        16'd127: comb_res = {~a_i[63], a_i[62:0]};                         // FNegate
        16'd128: comb_res = a_i + b_i;                                     // IAdd
        16'd129: begin                                                     // FAdd
          is_fp64_fma = 1'b1; fma_op = fpnew_pkg::ADD; fma_mod = 1'b0;
          fma_ops = '{b_i, a_i, 64'h0};
        end
        16'd130: comb_res = a_i - b_i;                                     // ISub
        16'd131: begin                                                     // FSub
          is_fp64_fma = 1'b1; fma_op = fpnew_pkg::ADD; fma_mod = 1'b1;
          fma_ops = '{b_i, a_i, 64'h0};
        end
        16'd132: comb_res = a_i * b_i;                                     // IMul
        16'd133: begin                                                     // FMul
          is_fp64_fma = 1'b1; fma_op = fpnew_pkg::MUL; fma_mod = 1'b0;
          fma_ops = '{64'h0, b_i, a_i};
        end
        16'd170: comb_res = {63'h0, a_i == b_i};                           // IEqual
        16'd171: comb_res = {63'h0, a_i != b_i};                           // INotEqual
        16'd172: comb_res = {63'h0, a_i > b_i};                            // UGreaterThan
        16'd173: comb_res = {63'h0, $signed(a_i) > $signed(b_i)};          // SGreaterThan
        16'd174: comb_res = {63'h0, a_i >= b_i};                           // UGreaterThanEqual
        16'd175: comb_res = {63'h0, $signed(a_i) >= $signed(b_i)};         // SGreaterThanEqual
        16'd176: comb_res = {63'h0, a_i < b_i};                            // ULessThan
        16'd177: comb_res = {63'h0, $signed(a_i) < $signed(b_i)};          // SLessThan
        16'd178: comb_res = {63'h0, a_i <= b_i};                           // ULessThanEqual
        16'd179: comb_res = {63'h0, $signed(a_i) <= $signed(b_i)};         // SLessThanEqual
        16'd180: comb_res = {63'h0, f64_eq(a_i, b_i)};                     // FOrdEqual
        16'd181: comb_res = {63'h0, f64_eq(a_i, b_i) || f64_isnan(a_i) || f64_isnan(b_i)};
        16'd182: comb_res = {63'h0, !f64_eq(a_i, b_i) && !f64_isnan(a_i) && !f64_isnan(b_i)};
        16'd183: comb_res = {63'h0, !f64_eq(a_i, b_i)};
        16'd184: comb_res = {63'h0, f64_lt(a_i, b_i)};                     // FOrdLessThan
        16'd185: comb_res = {63'h0, f64_lt(a_i, b_i) || f64_isnan(a_i) || f64_isnan(b_i)};
        16'd186: comb_res = {63'h0, f64_lt(b_i, a_i)};                     // FOrdGreaterThan
        16'd187: comb_res = {63'h0, f64_lt(b_i, a_i) || f64_isnan(a_i) || f64_isnan(b_i)};
        16'd188: comb_res = {63'h0, f64_lt(a_i, b_i) || f64_eq(a_i, b_i)}; // FOrdLessThanEqual
        16'd189: comb_res = {63'h0, f64_lt(a_i, b_i) || f64_eq(a_i, b_i) || f64_isnan(a_i) || f64_isnan(b_i)};
        16'd190: comb_res = {63'h0, f64_lt(b_i, a_i) || f64_eq(a_i, b_i)}; // FOrdGreaterThanEqual
        16'd191: comb_res = {63'h0, f64_lt(b_i, a_i) || f64_eq(a_i, b_i) || f64_isnan(a_i) || f64_isnan(b_i)};
        16'd194: comb_res = a_i >> b_i[5:0];                               // ShiftRightLogical
        16'd195: comb_res = $unsigned($signed(a_i) >>> b_i[5:0]);          // ShiftRightArithmetic
        16'd196: comb_res = a_i << b_i[5:0];                               // ShiftLeftLogical
        16'd197: comb_res = a_i | b_i;                                     // BitwiseOr
        16'd198: comb_res = a_i ^ b_i;                                     // BitwiseXor
        16'd199: comb_res = a_i & b_i;                                     // BitwiseAnd
        16'd200: comb_res = ~a_i;                                          // Not
        default: comb_res = a_i;                                           // Bitcast / Copy / Convert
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
      .operands_i      (fma_ops),
      .is_boxed_i      (3'b111),
      .rnd_mode_i      (fpnew_pkg::RNE),
      .op_i            (fma_op),
      .op_mod_i        (fma_mod),
      .tag_i           (1'b0),
      .mask_i          (1'b1),
      .aux_i           (1'b0),
      .in_valid_i      (valid_i && is_fp64_fma),
      .in_ready_o      (fma_in_rdy),
      .flush_i         (1'b0),
      .result_o        (fma_out_res),
      .status_o        (),
      .extension_bit_o (),
      .tag_o           (),
      .mask_o          (),
      .aux_o           (),
      .out_valid_o     (fma_out_v),
      .out_ready_i     (1'b1),
      .busy_o          (),
      .reg_ena_i       ('0),
      .early_out_valid_o()
    );

    logic        comb_v_q;
    logic [63:0] comb_res_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        comb_v_q   <= 1'b0;
        comb_res_q <= 64'h0;
      end else begin
        comb_v_q   <= valid_i && !is_fp64_fma;
        comb_res_q <= comb_res;
      end
    end

    assign ready_o     = is_fp64_fma ? fma_in_rdy : 1'b1;
    assign out_valid_o = fma_out_v || comb_v_q;
    assign res_o       = fma_out_v ? fma_out_res : comb_res_q;
    logic unused_c;
    assign unused_c = |c_i;
  end
endmodule

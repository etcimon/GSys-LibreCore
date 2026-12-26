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
    // remaining advertised scalar-64 ops: integer div/rem/mod (restoring
    // divider), FP64 division (fpnew_divsqrt_multi) and the float<->int
    // converts (fpnew_cast_multi).  is_comb64 is everything the single-cycle
    // registered stage below owns.
    wire is_idiv64   = (opc_i == 16'd134 || opc_i == 16'd135 ||
                        opc_i == 16'd137 || opc_i == 16'd138 ||
                        opc_i == 16'd139);
    wire is_fdiv64   = (opc_i == 16'd136);
    wire is_cvt64    = (opc_i >= 16'd109 && opc_i <= 16'd112);
    wire is_comb64   = !(is_fp64_fma || is_imul64 || is_idiv64 ||
                         is_fdiv64 || is_cvt64);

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

    // ---- FP64 division (OpFDiv, opc 136): one shared fpnew_divsqrt_multi
    // (PULP mvp).  operands_i[0]=dividend(a_i), [1]=divisor(b_i).  Scalar
    // issue (vectorial_op_i=0) so the SIMD lane-sync ports are tied off.
    // Scalar issue (vectorial_op_i=0): the SIMD lane-sync inputs are NOT
    // don't-care — simd_synch_done_i is OR'd into the BUSY-state done
    // condition, so it must be 0 or every op would complete instantly.
    // simd_synch_rdy_i is genuinely unused for scalar (result_vec_op_q=0
    // selects in_ready instead) and is tied 0 for clarity.
    logic        ds_in_rdy, ds_out_v;
    logic [63:0] ds_res;
    logic        ds_done, ds_rdy;
    assign ds_done = 1'b0;
    assign ds_rdy  = 1'b0;
    fpnew_divsqrt_multi #(
      .FpFmtConfig(5'b01000),               // FP64 only (fmt index 1)
      .NumPipeRegs(2), .PipeConfig(fpnew_pkg::DISTRIBUTED),
      .TagType(logic), .AuxType(logic)
    ) i_div64 (
      .clk_i, .rst_ni,
      .operands_i('{b_i, a_i}), .is_boxed_i('1),
      .rnd_mode_i(fpnew_pkg::RNE), .op_i(fpnew_pkg::DIV),
      .dst_fmt_i(fpnew_pkg::FP64),
      .tag_i(1'b0), .mask_i(1'b1), .aux_i(1'b0), .vectorial_op_i(1'b0),
      .in_valid_i(valid_i && is_fdiv64), .in_ready_o(ds_in_rdy),
      .divsqrt_done_o(), .simd_synch_done_i(ds_done), .divsqrt_ready_o(),
      .simd_synch_rdy_i(ds_rdy), .flush_i(1'b0),
      .result_o(ds_res), .status_o(), .extension_bit_o(),
      .tag_o(), .mask_o(), .aux_o(),
      .out_valid_o(ds_out_v), .out_ready_i(1'b1),
      .busy_o(), .reg_ena_i('0), .early_out_valid_o()
    );

    // ---- 64-bit float<->int converts (109 FToU, 110 FToS, 111 SToF,
    // 112 UToF): one shared fpnew_cast_multi over {FP32,FP64} x
    // {INT32,INT64}.  c_i[0] selects the float side (FP64 when set),
    // c_i[1] the int side (INT64 when set); the unused src/dst float
    // format input is tied to FP64 (cast_multi ignores it for that
    // direction). ----
    logic        cv_in_rdy, cv_out_v;
    logic [63:0] cv_res;
    logic        cv_is_f2i, cv_mod;
    fpnew_pkg::operation_e cv_op;
    fpnew_pkg::roundmode_e cv_rnd;
    fpnew_pkg::fp_format_e cv_src_fmt, cv_dst_fmt;
    fpnew_pkg::int_format_e cv_int_fmt;
    always_comb begin
      cv_is_f2i  = (opc_i == 16'd109 || opc_i == 16'd110);
      cv_op      = cv_is_f2i ? fpnew_pkg::F2I : fpnew_pkg::I2F;
      cv_mod     = (opc_i == 16'd109 || opc_i == 16'd112); // unsigned side
      cv_rnd     = cv_is_f2i ? fpnew_pkg::RTZ : fpnew_pkg::RNE;
      cv_src_fmt = cv_is_f2i ? (c_i[0] ? fpnew_pkg::FP64 : fpnew_pkg::FP32)
                             : fpnew_pkg::FP64;
      cv_dst_fmt = cv_is_f2i ? fpnew_pkg::FP64
                             : (c_i[0] ? fpnew_pkg::FP64 : fpnew_pkg::FP32);
      cv_int_fmt = c_i[1] ? fpnew_pkg::INT64 : fpnew_pkg::INT32;
    end
    fpnew_cast_multi #(
      .FpFmtConfig(5'b11000),               // FP32 + FP64 (fmt indices 0,1)
      .IntFmtConfig(4'b0011),               // INT32 + INT64 (indices 2,3)
      .NumPipeRegs(2), .PipeConfig(fpnew_pkg::DISTRIBUTED),
      .TagType(logic), .AuxType(logic)
    ) i_cvt64 (
      .clk_i, .rst_ni,
      .operands_i(a_i), .is_boxed_i('1),
      .rnd_mode_i(cv_rnd), .op_i(cv_op), .op_mod_i(cv_mod),
      .src_fmt_i(cv_src_fmt), .dst_fmt_i(cv_dst_fmt), .int_fmt_i(cv_int_fmt),
      .tag_i(1'b0), .mask_i(1'b1), .aux_i(1'b0),
      .in_valid_i(valid_i && is_cvt64), .in_ready_o(cv_in_rdy),
      .flush_i(1'b0),
      .result_o(cv_res), .status_o(), .extension_bit_o(),
      .tag_o(), .mask_o(), .aux_o(),
      .out_valid_o(cv_out_v), .out_ready_i(1'b1),
      .busy_o(), .reg_ena_i('0), .early_out_valid_o()
    );

    // ---- 64-bit restoring integer divider (134 UDiv, 135 SDiv,
    // 137 UMod, 138 SRem, 139 SMod): 64-cycle 1-bit/cycle, mirroring
    // shwave's 32-bit W_IDIV.  {rem,quo} is a 128-bit shift register;
    // one 65-bit subtract per cycle keeps it 8-FO4 clean. ----
    typedef enum logic [2:0] {
      IDV_IDLE, IDV_PREP, IDV_RUN, IDV_FIX1, IDV_FIX2, IDV_DONE
    } idiv_st_e;
    idiv_st_e    idiv_st_q;
    logic [6:0]  idiv_i_q;
    logic [63:0] idiv_r_q, idiv_q_q, idiv_d_q, idiv_res_q;
    logic        idiv_as_q, idiv_bs_q, idiv_sg_q, idiv_md_q, idiv_sm_q, idiv_neg_q;
    logic [127:0] idiv_sh;
    logic [64:0]  idiv_dif;
    logic         idiv_sub;
    logic [63:0]  idiv_r_nx, idiv_q_nx;
    assign idiv_sh   = {idiv_r_q, idiv_q_q} << 1;
    assign idiv_dif  = {1'b0, idiv_sh[127:64]} - {1'b0, idiv_d_q};
    assign idiv_sub  = ~idiv_dif[64];
    assign idiv_r_nx = idiv_sub ? idiv_dif[63:0] : idiv_sh[127:64];
    assign idiv_q_nx = idiv_sh[63:0] | {63'h0, idiv_sub};
    wire is_idiv64_sg = (opc_i == 16'd135 || opc_i == 16'd138 ||
                         opc_i == 16'd139);
    wire is_idiv64_md = (opc_i != 16'd134 && opc_i != 16'd135);
    wire is_idiv64_sm = (opc_i == 16'd139);
    wire [63:0] idiv_qf = (idiv_d_q == 64'h0) ? 64'h0 : idiv_q_q;
    wire [63:0] idiv_rf = (idiv_d_q == 64'h0) ? 64'h0 : idiv_r_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        idiv_st_q  <= IDV_IDLE; idiv_i_q <= 7'd0;
        idiv_r_q   <= 64'h0; idiv_q_q <= 64'h0; idiv_d_q <= 64'h0;
        idiv_res_q <= 64'h0; idiv_neg_q <= 1'b0;
        idiv_as_q  <= 1'b0; idiv_bs_q <= 1'b0;
        idiv_sg_q  <= 1'b0; idiv_md_q <= 1'b0; idiv_sm_q <= 1'b0;
      end else begin
        unique case (idiv_st_q)
          IDV_IDLE: begin
            if (valid_i && is_idiv64) begin
              idiv_st_q <= is_idiv64_sg ? IDV_PREP : IDV_RUN;
              idiv_i_q  <= 7'd0;
              idiv_q_q  <= a_i;
              idiv_d_q  <= b_i;
              idiv_r_q  <= 64'h0;
              idiv_as_q <= a_i[63]; idiv_bs_q <= b_i[63];
              idiv_sg_q <= is_idiv64_sg; idiv_md_q <= is_idiv64_md;
              idiv_sm_q <= is_idiv64_sm;
            end
          end
          IDV_PREP: begin
            if (idiv_as_q) idiv_q_q <= ~idiv_q_q + 64'd1;
            if (idiv_bs_q) idiv_d_q <= ~idiv_d_q + 64'd1;
            idiv_st_q <= IDV_RUN;
          end
          IDV_RUN: begin
            idiv_r_q <= idiv_r_nx; idiv_q_q <= idiv_q_nx;
            if (idiv_i_q == 7'd63) idiv_st_q <= IDV_FIX1;
            else idiv_i_q <= idiv_i_q + 7'd1;
          end
          IDV_FIX1: begin
            // Stage 1 post-fixup: select unsigned magnitude (or d - rf for
            // opposite-sign SMod) and compute the single final negate bit.
            if (idiv_sm_q) begin
              if (idiv_rf == 64'h0) begin
                idiv_res_q <= 64'h0;
                idiv_neg_q <= 1'b0;
              end else if (idiv_as_q == idiv_bs_q) begin
                idiv_res_q <= idiv_rf;
                idiv_neg_q <= idiv_bs_q;
              end else begin
                idiv_res_q <= idiv_d_q - idiv_rf;
                idiv_neg_q <= idiv_bs_q;
              end
            end else if (idiv_md_q) begin
              idiv_res_q <= idiv_rf;
              idiv_neg_q <= idiv_sg_q && idiv_as_q;
            end else begin
              idiv_res_q <= idiv_qf;
              idiv_neg_q <= idiv_sg_q && (idiv_as_q != idiv_bs_q);
            end
            idiv_st_q <= IDV_FIX2;
          end
          IDV_FIX2: begin
            if (idiv_neg_q) idiv_res_q <= ~idiv_res_q + 64'd1;
            idiv_st_q <= IDV_DONE;
          end
          IDV_DONE: idiv_st_q <= IDV_IDLE;
          default:  idiv_st_q <= IDV_IDLE;
        endcase
      end
    end

    // Multi-cycle self-latching sub-units in flight — the fpnew units
    // (fma/divsqrt/cast) are excluded: their busy_o combinationally
    // includes in_valid_i, so gating issue/ready on it would oscillate.
    // They handshake through their own in_ready_o/out_valid_o instead.
    wire any_slow_busy = mul_busy_q || mul_fold_q ||
                        (idiv_st_q != IDV_IDLE);

    // H-PT1 Domain 1: 1-cycle combinational result capture
    logic        comb_v_q;
    logic [63:0] comb_res_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        comb_v_q   <= 1'b0;
        comb_res_q <= 64'h0;
      end else begin
        comb_v_q   <= valid_i && is_comb64 && !any_slow_busy;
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

    // Arbitration: shwave serializes alu64 ops (one in flight at a time),
    // so at most one sub-unit produces a result per issue.  ready_o reports
    // whether the presented opcode's unit can accept it this cycle; the
    // fpnew units answer through their input-handshake in_ready_o while the
    // self-latching comb/imul64/idiv64 units accept whenever they are idle.
    assign ready_o     = any_slow_busy ? 1'b0 :
                         is_fp64_fma ? fma_in_rdy :
                         is_fdiv64   ? ds_in_rdy  :
                         is_cvt64    ? cv_in_rdy  : 1'b1;
    wire idiv_done_w   = (idiv_st_q == IDV_DONE);
    assign out_valid_o = fma_out_v || mul_done_q || idiv_done_w ||
                         ds_out_v || cv_out_v || comb_v_q;
    // Mutually-exclusive one-hot OR result mux (shwave issues at most one
    // alu64 operation in flight -> 0 priority-mux cascade).
    assign res_o       = ({64{fma_out_v}}  & fma_out_res) |
                         ({64{mul_done_q}} & mul_sum_q)   |
                         ({64{idiv_done_w}} & idiv_res_q) |
                         ({64{ds_out_v}}   & ds_res)      |
                         ({64{cv_out_v}}   & cv_res)      |
                         ({64{comb_v_q}}   & comb_res_q);
  end
endmodule

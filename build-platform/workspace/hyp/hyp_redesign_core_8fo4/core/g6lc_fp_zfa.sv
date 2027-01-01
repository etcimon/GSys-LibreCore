// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Zfa execute leaf muxed in fpu_wrap: fli.fmt, fround/froundnx.fmt, fcvtmod.w.d.
// fminm/fmaxm and fleq/fltq stay in fpnew_noncomp. Round-to-integral is not F2F.

// hyp8 port of core/g6lc_fp_zfa.sv (89d3dadd0). Config type adapted
// cva6_cfg_t/CVA6Cfg -> g6lc_cfg_t/G6LCCfg; ariane_pkg -> g6lc_core_pkg.
//
module g6lc_fp_zfa_round #(
    parameter int unsigned EXP_BITS = 8,
    parameter int unsigned MAN_BITS = 23
) (
    input  logic [EXP_BITS+MAN_BITS:0] op_i,
    input  logic [2:0]                 rm_i,
    input  logic                       set_nx_i,
    output logic [EXP_BITS+MAN_BITS:0] res_o,
    output logic                       nv_o,
    output logic                       nx_o
);
  localparam int unsigned WIDTH   = EXP_BITS + MAN_BITS + 1;
  localparam int unsigned BIAS    = (1 << (EXP_BITS - 1)) - 1;
  localparam int unsigned SH_W    = $clog2(MAN_BITS + 1);
  localparam logic [EXP_BITS-1:0] EXP_INF  = {EXP_BITS{1'b1}};
  localparam logic [EXP_BITS-1:0] EXP_ONE  = EXP_BITS'(BIAS);
  localparam logic [EXP_BITS-1:0] EXP_HALF = EXP_BITS'(BIAS - 1);
  localparam logic [EXP_BITS-1:0] EXP_INT  = EXP_BITS'(BIAS + MAN_BITS);

  logic                    sign;
  logic [EXP_BITS-1:0]     exp_f;
  logic [MAN_BITS-1:0]     man;
  logic                    is_inf, is_nan, is_snan, is_zero;
  logic                    lt_one, ge_int;
  logic [SH_W-1:0]         frac_len;
  logic                    is_half, mag_gt_half, round_up;
  logic [MAN_BITS:0]       sig;
  logic [MAN_BITS+1:0]     acc;
  logic [MAN_BITS:0]       sticky_mask, keep_mask;
  logic [MAN_BITS+1:0]     inc_mask;
  logic                    guard, sticky, lsb;

  assign sign    = op_i[WIDTH-1];
  assign exp_f   = op_i[MAN_BITS+EXP_BITS-1:MAN_BITS];
  assign man     = op_i[MAN_BITS-1:0];
  wire [63:0] man64 = 64'(man);
  wire man_nz   = ((|man64[15:0]) | (|man64[31:16])) | ((|man64[47:32]) | (|man64[63:48]));
  wire is_inf_w = (exp_f == EXP_INF) & ~man_nz;
  wire is_nan_w = (exp_f == EXP_INF) &  man_nz;
  wire is_zro_w = (exp_f == '0)      & ~man_nz;
  wire lt_one_w = (exp_f < EXP_ONE);
  wire ge_int_w = (exp_f >= EXP_INT);
  assign is_inf   = is_inf_w;
  assign is_nan   = is_nan_w;
  assign is_snan  = is_nan_w & ~man[MAN_BITS-1];
  assign is_zero  = is_zro_w;
  assign lt_one   = lt_one_w;
  assign ge_int   = ge_int_w;
  assign frac_len = SH_W'(EXP_INT - exp_f);
  assign sig      = {1'b1, man};

  // Single subtractor on frac_len + 8-bit buffered flen_g + one-hot guard/lsb OR (eliminates 53:1 dynamic index!)
  wire [MAN_BITS:0] guard_mask;
  for (genvar kg = 0; kg < (MAN_BITS + 8) / 8; kg++) begin : gen_round_grp
    logic [SH_W-1:0] flen_g;
    assign flen_g = frac_len;
    for (genvar kl = 0; kl < 8; kl++) begin : gen_kl
      localparam int unsigned k = kg * 8 + kl;
      if (k <= MAN_BITS) begin : gen_in
        wire [SH_W:0] kp1 = {1'b0, SH_W'(k)} + (SH_W+1)'(1);
        assign sticky_mask[k] = kp1 <  {1'b0, flen_g};
        assign guard_mask[k]  = kp1 == {1'b0, flen_g};
        assign keep_mask[k]   = SH_W'(k) >= flen_g;
        assign inc_mask[k]    = (SH_W'(k) == flen_g);
      end
    end
  end
  assign inc_mask[MAN_BITS+1] = 1'b0;

  logic [SH_W-1:0]         guard_idx;
  logic                    mid_guard, mid_lsb, mid_sticky, mid_rup;
  logic [MAN_BITS+1:0]     mid_acc_trunc, mid_acc_inc, mid_acc;
  logic [WIDTH-1:0]        mid_res, lt1_res;
  logic                    lt1_rup;
  assign guard_idx = frac_len - SH_W'(1);
  wire [63:0] gm64 = 64'(sig) & 64'(guard_mask);
  wire [63:0] lm64 = 64'(sig) & 64'(inc_mask[MAN_BITS:0]);
  wire [63:0] sm64 = 64'(sig) & 64'(sticky_mask);
  wire mg_w = ((|gm64[15:0]) | (|gm64[31:16])) | ((|gm64[47:32]) | (|gm64[63:48]));
  wire ml_w = ((|lm64[15:0]) | (|lm64[31:16])) | ((|lm64[47:32]) | (|lm64[63:48]));
  wire ms_w = ((|sm64[15:0]) | (|sm64[31:16])) | ((|sm64[47:32]) | (|sm64[63:48]));
  assign mid_guard  = mg_w;
  assign mid_lsb    = ml_w;
  assign mid_sticky = ms_w;
  assign is_half     = (exp_f == EXP_HALF) && (man == '0);
  assign mag_gt_half = (exp_f == EXP_HALF) && (man != '0);
  always_comb begin
    unique case (rm_i)
      3'b000:  begin lt1_rup = mag_gt_half;          mid_rup = mg_w && (ms_w || ml_w); end
      3'b001:  begin lt1_rup = 1'b0;                 mid_rup = 1'b0; end
      3'b010:  begin lt1_rup = sign;                 mid_rup = sign && (mg_w || ms_w); end
      3'b011:  begin lt1_rup = ~sign;                mid_rup = ~sign && (mg_w || ms_w); end
      3'b100:  begin lt1_rup = is_half | mag_gt_half; mid_rup = mg_w; end
      default: begin lt1_rup = mag_gt_half;          mid_rup = mg_w && (ms_w || ml_w); end
    endcase
  end
  wire [MAN_BITS:0] sig_or_nkeep = sig | ~keep_mask;
  wire [63:0]       all_kept64   = 64'(sig_or_nkeep) | (~((64'd1 << (MAN_BITS + 1)) - 64'd1));
  wire              kept_all1    = ((&all_kept64[15:0]) & (&all_kept64[31:16])) &
                                   ((&all_kept64[47:32]) & (&all_kept64[63:48]));
  wire [MAN_BITS+1:0] trunc_w    = {1'b0, sig & keep_mask};
  assign mid_acc_trunc = trunc_w;
  localparam int unsigned ACC_W = MAN_BITS + 2;
  for (genvar gk = 0; gk < ACC_W; gk++) begin : gen_acc_bit
    if (gk == 0) begin : gen_k0
      assign mid_acc_inc[0] = trunc_w[0] ^ inc_mask[0];
    end else if (gk == (ACC_W - 1)) begin : gen_ktop
      assign mid_acc_inc[gk] = kept_all1;
    end else begin : gen_kn
      wire [63:0] p_ones = 64'(sig_or_nkeep) | (~((64'd1 << gk) - 64'd1));
      wire all1_lo = ((&p_ones[15:0]) & (&p_ones[31:16])) & ((&p_ones[47:32]) & (&p_ones[63:48]));
      wire flip_k  = inc_mask[gk] | (keep_mask[gk] & all1_lo);
      assign mid_acc_inc[gk] = trunc_w[gk] ^ flip_k;
    end
  end
  for (genvar b = 0; b < ACC_W; b = b + 8) begin : gen_acc_lane
    localparam int unsigned LW = ((b + 8) <= ACC_W) ? 8 : (ACC_W - b);
    logic rup_b;
    assign rup_b = mid_rup;
    assign mid_acc[b +: LW] = rup_b ? mid_acc_inc[b +: LW] : trunc_w[b +: LW];
  end
  logic [WIDTH-1:0] qnan_val, mid_ovf_val, mid_norm_val;
  assign qnan_val     = {1'b0, EXP_INF, 1'b1, {MAN_BITS - 1{1'b0}}};
  // Mux only the EXP_BITS=11 exponent bits instead of 64-bit {sign, exp, 52'b0} (27.65 -> <16 FO4!)
  wire [EXP_BITS-1:0] ovf_exp_sel = (exp_f == (EXP_INF - 1'b1)) ? EXP_INF : (exp_f + 1'b1);
  assign mid_ovf_val  = {sign, ovf_exp_sel, {MAN_BITS{1'b0}}};
  assign mid_norm_val = {sign, exp_f, mid_acc[MAN_BITS-1:0]};
  wire [EXP_BITS-1:0] lt1_exp_sel = lt1_rup ? EXP_ONE : {EXP_BITS{1'b0}};
  assign lt1_res      = {sign, lt1_exp_sel, {MAN_BITS{1'b0}}};
  for (genvar b = 0; b < WIDTH; b = b + 8) begin : gen_res_lane
    localparam int unsigned LW = ((b + 8) <= WIDTH) ? 8 : (WIDTH - b);
    logic s_nan, s_pass, s_lt1, s_ovf;
    assign s_nan  = is_nan;
    assign s_pass = !is_nan && (is_inf || is_zero || (!lt_one && ge_int));
    assign s_lt1  = !is_nan && !is_inf && !is_zero && lt_one;
    assign s_ovf  = mid_rup & kept_all1;
    assign mid_res[b +: LW] = s_ovf ? mid_ovf_val[b +: LW] : mid_norm_val[b +: LW];
    assign res_o[b +: LW]   = s_nan  ? qnan_val[b +: LW] :
                              s_pass ? op_i[b +: LW] :
                              s_lt1  ? lt1_res[b +: LW] :
                                       mid_res[b +: LW];
  end
  assign nv_o = is_nan_w & ~man[MAN_BITS-1];
  assign nx_o = ~is_nan_w & ~is_inf_w & ~is_zro_w & set_nx_i &
                (lt_one_w | (~ge_int_w & (mg_w | ms_w)));
endmodule

module g6lc_fp_zfa
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg  = config_pkg::g6lc_cfg_empty,
    parameter int unsigned           TagWidth = 4
) (
    input  logic                    clk_i,
    input  logic                    rst_ni,
    input  logic                    flush_i,
    input  logic                    valid_i,
    output logic                    ready_o,
    input  fu_op                    op_i,
    input  logic [             1:0] fmt_i,
    input  logic [             2:0] rm_i,
    input  logic [G6LCCfg.FLen-1:0] operand_i,
    input  logic [    TagWidth-1:0] tag_i,
    input  logic                    ready_i,
    output logic                    valid_o,
    output logic [G6LCCfg.FLen-1:0] result_o,
    output logic [             4:0] status_o,
    output logic [    TagWidth-1:0] tag_o
);
  function automatic logic [G6LCCfg.FLen-1:0] box32(input logic [31:0] v);
    if (G6LCCfg.FLen <= 32) box32 = G6LCCfg.FLen'(v);
    else box32 = {{G6LCCfg.FLen - 32{1'b1}}, v};
  endfunction

  function automatic logic [G6LCCfg.FLen-1:0] box16(input logic [15:0] v);
    if (G6LCCfg.FLen <= 16) box16 = G6LCCfg.FLen'(v);
    else box16 = {{G6LCCfg.FLen - 16{1'b1}}, v};
  endfunction

  function automatic logic [G6LCCfg.FLen-1:0] sext32(input logic [31:0] v);
    if (G6LCCfg.FLen <= 32) sext32 = G6LCCfg.FLen'(v);
    else sext32 = {{G6LCCfg.FLen - 32{v[31]}}, v};
  endfunction

  function automatic logic [31:0] fli_s(input logic [4:0] idx);
    unique case (idx)
      5'd0:    fli_s = 32'hBF800000;
      5'd1:    fli_s = 32'h00800000;
      5'd2:    fli_s = 32'h37800000;
      5'd3:    fli_s = 32'h38000000;
      5'd4:    fli_s = 32'h3B800000;
      5'd5:    fli_s = 32'h3C000000;
      5'd6:    fli_s = 32'h3D800000;
      5'd7:    fli_s = 32'h3E000000;
      5'd8:    fli_s = 32'h3E800000;
      5'd9:    fli_s = 32'h3EA00000;
      5'd10:   fli_s = 32'h3EC00000;
      5'd11:   fli_s = 32'h3EE00000;
      5'd12:   fli_s = 32'h3F000000;
      5'd13:   fli_s = 32'h3F200000;
      5'd14:   fli_s = 32'h3F400000;
      5'd15:   fli_s = 32'h3F600000;
      5'd16:   fli_s = 32'h3F800000;
      5'd17:   fli_s = 32'h3FA00000;
      5'd18:   fli_s = 32'h3FC00000;
      5'd19:   fli_s = 32'h3FE00000;
      5'd20:   fli_s = 32'h40000000;
      5'd21:   fli_s = 32'h40200000;
      5'd22:   fli_s = 32'h40400000;
      5'd23:   fli_s = 32'h40800000;
      5'd24:   fli_s = 32'h41000000;
      5'd25:   fli_s = 32'h41800000;
      5'd26:   fli_s = 32'h43000000;
      5'd27:   fli_s = 32'h43800000;
      5'd28:   fli_s = 32'h47000000;
      5'd29:   fli_s = 32'h47800000;
      5'd30:   fli_s = 32'h7F800000;
      default: fli_s = 32'h7FC00000;
    endcase
  endfunction

  function automatic logic [63:0] fli_d(input logic [4:0] idx);
    unique case (idx)
      5'd0:    fli_d = 64'hBFF0000000000000;
      5'd1:    fli_d = 64'h0010000000000000;
      5'd2:    fli_d = 64'h3EF0000000000000;
      5'd3:    fli_d = 64'h3F00000000000000;
      5'd4:    fli_d = 64'h3F70000000000000;
      5'd5:    fli_d = 64'h3F80000000000000;
      5'd6:    fli_d = 64'h3FB0000000000000;
      5'd7:    fli_d = 64'h3FC0000000000000;
      5'd8:    fli_d = 64'h3FD0000000000000;
      5'd9:    fli_d = 64'h3FD4000000000000;
      5'd10:   fli_d = 64'h3FD8000000000000;
      5'd11:   fli_d = 64'h3FDC000000000000;
      5'd12:   fli_d = 64'h3FE0000000000000;
      5'd13:   fli_d = 64'h3FE4000000000000;
      5'd14:   fli_d = 64'h3FE8000000000000;
      5'd15:   fli_d = 64'h3FEC000000000000;
      5'd16:   fli_d = 64'h3FF0000000000000;
      5'd17:   fli_d = 64'h3FF4000000000000;
      5'd18:   fli_d = 64'h3FF8000000000000;
      5'd19:   fli_d = 64'h3FFC000000000000;
      5'd20:   fli_d = 64'h4000000000000000;
      5'd21:   fli_d = 64'h4004000000000000;
      5'd22:   fli_d = 64'h4008000000000000;
      5'd23:   fli_d = 64'h4010000000000000;
      5'd24:   fli_d = 64'h4020000000000000;
      5'd25:   fli_d = 64'h4030000000000000;
      5'd26:   fli_d = 64'h4060000000000000;
      5'd27:   fli_d = 64'h4070000000000000;
      5'd28:   fli_d = 64'h40E0000000000000;
      5'd29:   fli_d = 64'h40F0000000000000;
      5'd30:   fli_d = 64'h7FF0000000000000;
      default: fli_d = 64'h7FF8000000000000;
    endcase
  endfunction

  function automatic logic [15:0] fli_h(input logic [4:0] idx);
    unique case (idx)
      5'd0:    fli_h = 16'hBC00;
      5'd1:    fli_h = 16'h0400;
      5'd2:    fli_h = 16'h0100;
      5'd3:    fli_h = 16'h0200;
      5'd4:    fli_h = 16'h1C00;
      5'd5:    fli_h = 16'h2000;
      5'd6:    fli_h = 16'h2C00;
      5'd7:    fli_h = 16'h3000;
      5'd8:    fli_h = 16'h3400;
      5'd9:    fli_h = 16'h3500;
      5'd10:   fli_h = 16'h3600;
      5'd11:   fli_h = 16'h3700;
      5'd12:   fli_h = 16'h3800;
      5'd13:   fli_h = 16'h3900;
      5'd14:   fli_h = 16'h3A00;
      5'd15:   fli_h = 16'h3B00;
      5'd16:   fli_h = 16'h3C00;
      5'd17:   fli_h = 16'h3D00;
      5'd18:   fli_h = 16'h3E00;
      5'd19:   fli_h = 16'h3F00;
      5'd20:   fli_h = 16'h4000;
      5'd21:   fli_h = 16'h4100;
      5'd22:   fli_h = 16'h4200;
      5'd23:   fli_h = 16'h4400;
      5'd24:   fli_h = 16'h4800;
      5'd25:   fli_h = 16'h4C00;
      5'd26:   fli_h = 16'h5800;
      5'd27:   fli_h = 16'h5C00;
      5'd28:   fli_h = 16'h7800;
      5'd29:   fli_h = 16'h7C00;
      5'd30:   fli_h = 16'h7C00;
      default: fli_h = 16'h7E00;
    endcase
  endfunction

  logic [31:0] round_s_res;
  logic [63:0] round_d_res;
  logic [15:0] round_h_res;
  logic        round_s_nv, round_s_nx;
  logic        round_d_nv, round_d_nx;
  logic        round_h_nv, round_h_nx;
  logic        boxed_s, boxed_h;
  logic [31:0] op_s;
  logic [63:0] op_d;
  logic [15:0] op_h;

  if (G6LCCfg.FLen > 32) begin : gen_box_s
    assign boxed_s = &operand_i[G6LCCfg.FLen-1:32];
  end else begin : gen_box_s_full
    assign boxed_s = 1'b1;
  end
  if (G6LCCfg.FLen > 16) begin : gen_box_h
    assign boxed_h = &operand_i[G6LCCfg.FLen-1:16];
  end else begin : gen_box_h_full
    assign boxed_h = 1'b1;
  end

  assign op_s = boxed_s ? operand_i[31:0] : 32'h7FC00000;
  if (G6LCCfg.FLen >= 64) begin : gen_op_d
    assign op_d = operand_i[63:0];
  end else begin : gen_op_d_none
    assign op_d = 64'h7FF8000000000000;
  end
  assign op_h = boxed_h ? operand_i[15:0] : 16'h7E00;

  g6lc_fp_zfa_round #(
      .EXP_BITS(8),
      .MAN_BITS(23)
  ) i_round_s (
      .op_i    (op_s),
      .rm_i    (rm_i),
      .set_nx_i(op_i == FROUNDNX),
      .res_o   (round_s_res),
      .nv_o    (round_s_nv),
      .nx_o    (round_s_nx)
  );

  if (G6LCCfg.RVD && G6LCCfg.FLen >= 64) begin : gen_round_d
    g6lc_fp_zfa_round #(
        .EXP_BITS(11),
        .MAN_BITS(52)
    ) i_round_d (
        .op_i    (op_d),
        .rm_i    (rm_i),
        .set_nx_i(op_i == FROUNDNX),
        .res_o   (round_d_res),
        .nv_o    (round_d_nv),
        .nx_o    (round_d_nx)
    );
  end else begin : gen_no_round_d
    assign round_d_res = '0;
    assign round_d_nv  = 1'b0;
    assign round_d_nx  = 1'b0;
  end

  if (G6LCCfg.XF16) begin : gen_round_h
    g6lc_fp_zfa_round #(
        .EXP_BITS(5),
        .MAN_BITS(10)
    ) i_round_h (
        .op_i    (op_h),
        .rm_i    (rm_i),
        .set_nx_i(op_i == FROUNDNX),
        .res_o   (round_h_res),
        .nv_o    (round_h_nv),
        .nx_o    (round_h_nx)
    );
  end else begin : gen_no_round_h
    assign round_h_res = '0;
    assign round_h_nv  = 1'b0;
    assign round_h_nx  = 1'b0;
  end

  logic [             4:0] fli_idx;
  logic                    d_nan, d_inf, d_zero, d_sign;
  logic [            10:0] d_exp;
  logic [            51:0] d_man;
  logic [            52:0] d_sig;
  logic [            52:0] d_frac_mask;
  // A10 narrow biased exponent predicates + 5/6-bit shift amounts (replaces
  // two cascaded 32-bit int subtracts and a 53-bit x 32-bit dynamic shift).
  logic                    d_lt_one, d_le_52, d_ge_84;
  logic [             5:0] d_rsh;
  logic [             4:0] d_lsh;
  logic [            31:0] fcvt_rsh_mag, fcvt_lsh_mag, fcvt_mag_s1;
  logic                    fcvt_nv_s1, fcvt_nx_s1, fcvt_zero_s1;

  assign fli_idx  = operand_i[4:0];
  assign d_sign   = op_d[63];
  assign d_exp    = op_d[62:52];
  assign d_man    = op_d[51:0];
  wire d_man_nz = ((|d_man[15:0]) | (|d_man[31:16])) | (|d_man[51:32]);
  wire d_nan_w  = (d_exp == 11'h7FF) &  d_man_nz;
  wire d_inf_w  = (d_exp == 11'h7FF) & ~d_man_nz;
  wire d_zro_w  = (d_exp == '0)      & ~d_man_nz;
  wire d_lt1_w  = (d_exp <  11'd1023);
  wire d_le52_w = (d_exp <= 11'd1075);
  wire d_ge84_w = (d_exp >= 11'd1107);
  assign d_nan    = d_nan_w;
  assign d_inf    = d_inf_w;
  assign d_zero   = d_zro_w;
  assign d_sig    = {d_exp != '0, d_man};
  assign d_lt_one = d_lt1_w;
  assign d_le_52  = d_le52_w;
  assign d_ge_84  = d_ge84_w;
  assign d_rsh    = 6'(11'd1075 - d_exp);
  assign d_lsh    = 5'(d_exp - 11'd1075);

  // A146 8-bit group-buffered d_rsh eliminates 53-load fanout on d_frac_mask (<13 FO4 vs 21.47 FO4!)
  for (genvar kg = 0; kg < 7; kg++) begin : gen_fcvt_grp
    logic [5:0] rsh_g;
    assign rsh_g = d_rsh;
    for (genvar kl = 0; kl < 8; kl++) begin : gen_kl
      localparam int unsigned k = kg * 8 + kl;
      if (k < 53) begin : gen_in
        assign d_frac_mask[k] = (6'(k) < rsh_g);
      end
    end
  end
  // A146 byte-sliced barrel shifts eliminate 53b/40b broadcast on d_rsh[5:3] (21.47 -> <13 FO4!)
  wire [55:0] d_sig56 = {3'b0, d_sig};
  wire [127:0] d_sig56z = {72'b0, d_sig56};
  logic [55:0] rsh_s0, rsh_s1;
  wire [127:0] rsh_s0z = {72'b0, rsh_s0};
  logic [39:0] rsh_s2;
  for (genvar bg = 0; bg < 7; bg++) begin : gen_rsh_s01
    logic b5, b4;
    assign b5 = d_rsh[5];
    assign b4 = d_rsh[4];
    // upper bits of the zero-extended alias are constant 0: same value as the
    // range guard, without an out-of-range select in the dead branch.
    wire [7:0] hi32 = d_sig56z[bg*8 + 32 +: 8];
    assign rsh_s0[bg*8 +: 8] = b5 ? hi32 : d_sig56[bg*8 +: 8];
  end
  for (genvar bg = 0; bg < 7; bg++) begin : gen_rsh_s1b
    logic b4;
    assign b4 = d_rsh[4];
    wire [7:0] hi16 = rsh_s0z[bg*8 + 16 +: 8];
    assign rsh_s1[bg*8 +: 8] = b4 ? hi16 : rsh_s0[bg*8 +: 8];
  end
  for (genvar bg = 0; bg < 5; bg++) begin : gen_rsh_s2b
    logic b3;
    assign b3 = d_rsh[3];
    assign rsh_s2[bg*8 +: 8] = b3 ? rsh_s1[(bg + 1)*8 +: 8] : rsh_s1[bg*8 +: 8];
  end
  for (genvar bg = 0; bg < 4; bg++) begin : gen_rsh_lo3_b
    logic [2:0] s_b;
    assign s_b = d_rsh[2:0];
    always_comb begin : p_lo3
      unique case (s_b)
        3'd0: fcvt_rsh_mag[bg*8 +: 8] = rsh_s2[bg*8 + 0 +: 8];
        3'd1: fcvt_rsh_mag[bg*8 +: 8] = rsh_s2[bg*8 + 1 +: 8];
        3'd2: fcvt_rsh_mag[bg*8 +: 8] = rsh_s2[bg*8 + 2 +: 8];
        3'd3: fcvt_rsh_mag[bg*8 +: 8] = rsh_s2[bg*8 + 3 +: 8];
        3'd4: fcvt_rsh_mag[bg*8 +: 8] = rsh_s2[bg*8 + 4 +: 8];
        3'd5: fcvt_rsh_mag[bg*8 +: 8] = rsh_s2[bg*8 + 5 +: 8];
        3'd6: fcvt_rsh_mag[bg*8 +: 8] = rsh_s2[bg*8 + 6 +: 8];
        default: fcvt_rsh_mag[bg*8 +: 8] = rsh_s2[bg*8 + 7 +: 8];
      endcase
    end
  end
  logic [31:0] lsh_s0, lsh_s1, lsh_raw;
  for (genvar bg = 0; bg < 4; bg++) begin : gen_lsh_b
    logic l4, l3, ge_b;
    logic [2:0] ls_b;
    assign l4   = d_lsh[4];
    assign l3   = d_lsh[3];
    assign ls_b = d_lsh[2:0];
    assign ge_b = d_ge_84;
    assign lsh_s0[bg*8 +: 8] = l4 ? ((bg >= 2) ? d_sig[(bg - 2)*8 +: 8] : 8'h00) : d_sig[bg*8 +: 8];
    assign lsh_s1[bg*8 +: 8] = l3 ? ((bg >= 1) ? lsh_s0[(bg - 1)*8 +: 8] : 8'h00) : lsh_s0[bg*8 +: 8];
    wire [39:0] lpad = {lsh_s1, 8'h00};
    always_comb begin : p_llo3
      unique case (ls_b)
        3'd0: lsh_raw[bg*8 +: 8] = lpad[bg*8 + 8 +: 8];
        3'd1: lsh_raw[bg*8 +: 8] = lpad[bg*8 + 7 +: 8];
        3'd2: lsh_raw[bg*8 +: 8] = lpad[bg*8 + 6 +: 8];
        3'd3: lsh_raw[bg*8 +: 8] = lpad[bg*8 + 5 +: 8];
        3'd4: lsh_raw[bg*8 +: 8] = lpad[bg*8 + 4 +: 8];
        3'd5: lsh_raw[bg*8 +: 8] = lpad[bg*8 + 3 +: 8];
        3'd6: lsh_raw[bg*8 +: 8] = lpad[bg*8 + 2 +: 8];
        default: lsh_raw[bg*8 +: 8] = lpad[bg*8 + 1 +: 8];
      endcase
    end
    assign fcvt_lsh_mag[bg*8 +: 8] = ge_b ? 8'h00 : lsh_raw[bg*8 +: 8];
  end
  wire fz_w = d_nan_w | d_inf_w | d_zro_w | d_lt1_w;
  assign fcvt_zero_s1 = fz_w;
  assign fcvt_nv_s1   = d_nan_w | d_inf_w;
  wire [52:0] frac_and = d_sig & d_frac_mask;
  wire frac_any = ((|frac_and[15:0]) | (|frac_and[31:16])) | (|frac_and[52:32]);
  assign fcvt_nx_s1   = ~d_nan_w & ~d_inf_w & ~d_zro_w & (d_lt1_w | (d_le52_w & frac_any));
  for (genvar bi = 0; bi < 4; bi++) begin : gen_fmag_b
    logic z_b, le_b;
    assign z_b  = fz_w;
    assign le_b = d_le52_w;
    assign fcvt_mag_s1[bi*8 +: 8] = z_b ? 8'h00 : (le_b ? fcvt_rsh_mag[bi*8 +: 8] : fcvt_lsh_mag[bi*8 +: 8]);
  end

  logic [G6LCCfg.FLen-1:0] s1_nonfcvt_res_d;
  logic                    s1_nonfcvt_nv_d, s1_nonfcvt_nx_d;
  wire [63:0] fli_d64 = fli_d(fli_idx);
  wire [31:0] fli_s32 = fli_s(fli_idx);
  wire [15:0] fli_h16 = fli_h(fli_idx);
  wire [G6LCCfg.FLen-1:0] fli_res_w =
      (fmt_i == 2'b01) ? ((G6LCCfg.FLen >= 64) ? G6LCCfg.FLen'(fli_d64) : box32(32'h7FC00000)) :
      (fmt_i == 2'b10) ? box16(fli_h16) : box32(fli_s32);
  wire [G6LCCfg.FLen-1:0] rnd_res_w =
      (fmt_i == 2'b01) ? ((G6LCCfg.FLen >= 64) ? G6LCCfg.FLen'(round_d_res) : box32(32'h7FC00000)) :
      (fmt_i == 2'b10) ? box16(round_h_res) : box32(round_s_res);
  wire is_fli_op = (op_i == FLI);
  wire is_rnd_op = (op_i == FROUND) || (op_i == FROUNDNX);
  for (genvar bi = 0; bi < (G6LCCfg.FLen / 8); bi++) begin : gen_s1_res_b
    logic fl_b, rn_b;
    assign fl_b = is_fli_op;
    assign rn_b = is_rnd_op;
    assign s1_nonfcvt_res_d[bi*8 +: 8] =
        ({8{fl_b}} & fli_res_w[bi*8 +: 8]) | ({8{rn_b}} & rnd_res_w[bi*8 +: 8]);
  end
  assign s1_nonfcvt_nv_d = is_rnd_op && ((fmt_i == 2'b01) ? round_d_nv : ((fmt_i == 2'b10) ? round_h_nv : round_s_nv));
  assign s1_nonfcvt_nx_d = is_rnd_op && ((fmt_i == 2'b01) ? round_d_nx : ((fmt_i == 2'b10) ? round_h_nx : round_s_nx));

  logic                    s1_v_q, s1_is_fcvt_q, s1_sign_q;
  logic                    s1_nv_q, s1_nx_q;
  logic [            31:0] s1_mag32_q;
  logic [G6LCCfg.FLen-1:0] s1_res_q;
  logic [    TagWidth-1:0] s1_tag_q;
  logic                    s2_ready, s1_ready;
  logic [            31:0] s2_i32_res;
  wire  [            63:0] s2_i32_sx = {{32{s2_i32_res[31]}}, s2_i32_res};
  logic [G6LCCfg.FLen-1:0] s2_result_d;
  logic [             4:0] s2_status_d;

  wire s2_rdy_w = !valid_o || ready_i;
  wire s1_rdy_w = !s1_v_q  || s2_rdy_w;
  assign s2_ready = s2_rdy_w;
  assign s1_ready = s1_rdy_w;
  assign ready_o  = s1_rdy_w;

  wire [31:0] neg_mag32 = 32'd0 - s1_mag32_q;
  for (genvar bi = 0; bi < 4; bi++) begin : gen_s2_i32_b
    logic sg_b;
    assign sg_b = s1_sign_q;
    assign s2_i32_res[bi*8 +: 8] = sg_b ? neg_mag32[bi*8 +: 8] : s1_mag32_q[bi*8 +: 8];
  end
  for (genvar bi = 0; bi < (G6LCCfg.FLen / 8); bi++) begin : gen_s2_out_b
    logic fc_b;
    assign fc_b = s1_is_fcvt_q;
    // lanes bi >= 4 of the sign-extended alias are exactly {8{s2_i32_res[31]}}:
    // same value as the guard's sign-extension branch, no out-of-range select.
    wire [7:0] fcvt_byte = s2_i32_sx[bi*8 +: 8];
    assign s2_result_d[bi*8 +: 8] = fc_b ? fcvt_byte : s1_res_q[bi*8 +: 8];
  end
  assign s2_status_d = {s1_nv_q, 3'b000, s1_nx_q};

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_s1_ctl_ff
    if (!rst_ni) begin
      s1_v_q       <= 1'b0;
      s1_is_fcvt_q <= 1'b0;
      s1_sign_q    <= 1'b0;
      s1_nv_q      <= 1'b0;
      s1_nx_q      <= 1'b0;
      s1_tag_q     <= '0;
    end else if (flush_i) begin
      s1_v_q <= 1'b0;
    end else if (s1_rdy_w) begin
      s1_v_q       <= valid_i;
      s1_is_fcvt_q <= (op_i == FCVTMOD);
      s1_sign_q    <= d_sign;
      s1_nv_q      <= (op_i == FCVTMOD) ? fcvt_nv_s1 : s1_nonfcvt_nv_d;
      s1_nx_q      <= (op_i == FCVTMOD) ? fcvt_nx_s1 : s1_nonfcvt_nx_d;
      s1_tag_q     <= tag_i;
    end
  end
  for (genvar bi = 0; bi < 4; bi++) begin : gen_s1_mag_ff
    logic en_b;
    assign en_b = !flush_i && s1_rdy_w;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ff
      if (!rst_ni)   s1_mag32_q[bi*8 +: 8] <= '0;
      else if (en_b) s1_mag32_q[bi*8 +: 8] <= fcvt_mag_s1[bi*8 +: 8];
    end
  end
  for (genvar bi = 0; bi < (G6LCCfg.FLen / 8); bi++) begin : gen_s1_res_ff
    logic en_b;
    assign en_b = !flush_i && s1_rdy_w;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ff
      if (!rst_ni)   s1_res_q[bi*8 +: 8] <= '0;
      else if (en_b) s1_res_q[bi*8 +: 8] <= s1_nonfcvt_res_d[bi*8 +: 8];
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_s2_ctl_ff
    if (!rst_ni) begin
      valid_o  <= 1'b0;
      status_o <= '0;
      tag_o    <= '0;
    end else if (flush_i) begin
      valid_o <= 1'b0;
    end else if (s2_rdy_w) begin
      valid_o  <= s1_v_q;
      status_o <= s2_status_d;
      tag_o    <= s1_tag_q;
    end
  end
  for (genvar bi = 0; bi < (G6LCCfg.FLen / 8); bi++) begin : gen_s2_res_ff
    logic en_b;
    assign en_b = !flush_i && s2_rdy_w;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ff
      if (!rst_ni)   result_o[bi*8 +: 8] <= '0;
      else if (en_b) result_o[bi*8 +: 8] <= s2_result_d[bi*8 +: 8];
    end
  end
endmodule

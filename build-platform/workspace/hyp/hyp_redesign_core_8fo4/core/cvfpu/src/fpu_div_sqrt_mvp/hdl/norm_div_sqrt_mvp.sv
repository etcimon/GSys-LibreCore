// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2018 ETH Zurich and University of Bologna.
// Copyright and related rights are licensed under the Solderpad Hardware
// License, Version 0.51 (the “License”); you may not use this file except in
// compliance with the License.  You may obtain a copy of the License at
// http://solderpad.org/licenses/SHL-0.51. Unless required by applicable law
// or agreed to in writing, software, hardware and materials distributed under
// this License is distributed on an “AS IS” BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.

////////////////////////////////////////////////////////////////////////////////
// Company:        IIS @ ETHZ - Federal Institute of Technology               //
//                                                                            //
// Engineers:      Lei Li    lile@iis.ee.ethz.ch                              //
//                                                                            //
// Additional contributions by:                                               //
//                                                                            //
//                                                                            //
//                                                                            //
// Create Date:    09/03/2018                                                 //
// Design Name:    FPU                                                        //
// Module Name:    norm_div_sqrt_mvp.sv                                       //
// Project Name:                                                              //
// Language:       SystemVerilog                                              //
//                                                                            //
// Description:    Floating point Normalizer/Rounding unit                    //
//                 Since this module is design as a combinatinal logic, it can//
//                 be added arbinary register stages for different frequency  //
//                 in the wrapper module.                                     //
//                                                                            //
//                                                                            //
//                                                                            //
// Revision Date:  12/04/2018                                                 //
//                 Lei Li                                                     //
//                 To address some requirements by Stefan                     //
//                                                                            //
//                                                                            //
//                                                                            //
//                                                                            //
//                                                                            //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

import defs_div_sqrt_mvp::*;

module norm_div_sqrt_mvp
  (//Inputs
   input logic [C_MANT_FP64+4:0]                Mant_in_DI,  // Include the needed 4-bit for rounding and hidden bit
   input logic signed [C_EXP_FP64+1:0]          Exp_in_DI,
   input logic                                  Sign_in_DI,
   input logic                                  Div_enable_SI,
   input logic                                  Sqrt_enable_SI,
   input logic                                  Inf_a_SI,
   input logic                                  Inf_b_SI,
   input logic                                  Zero_a_SI,
   input logic                                  Zero_b_SI,
   input logic                                  NaN_a_SI,
   input logic                                  NaN_b_SI,
   input logic                                  SNaN_SI,
   input logic [C_RM-1:0]                       RM_SI,
   input logic                                  Full_precision_SI,
   input logic                                  FP32_SI,
   input logic                                  FP64_SI,
   input logic                                  FP16_SI,
   input logic                                  FP16ALT_SI,
   //Outputs
   output logic [C_EXP_FP64+C_MANT_FP64:0]      Result_DO,
   output logic [4:0]                           Fflags_SO //{NV,DZ,OF,UF,NX}
   );


   logic                                        Sign_res_D;

   logic                                        NV_OP_S;
   logic                                        Exp_OF_S;
   logic                                        Exp_UF_S;
   logic                                        Div_Zero_S;
   logic                                        In_Exact_S;

   /////////////////////////////////////////////////////////////////////////////
   // Normalization                                                           //
   /////////////////////////////////////////////////////////////////////////////
   logic [C_MANT_FP64:0]                        Mant_res_norm_D;
   logic [C_EXP_FP64-1:0]                       Exp_res_norm_D;

   /////////////////////////////////////////////////////////////////////////////
   // Right shift operations for negtive exponents                            //
   /////////////////////////////////////////////////////////////////////////////

  logic  [C_EXP_FP64+1:0]                       Exp_Max_RS_FP64_D;
  logic  [C_EXP_FP32+1:0]                       Exp_Max_RS_FP32_D;
  logic  [C_EXP_FP16+1:0]                       Exp_Max_RS_FP16_D;
  logic  [C_EXP_FP16ALT+1:0]                    Exp_Max_RS_FP16ALT_D;
  //
  assign Exp_Max_RS_FP64_D=Exp_in_DI[C_EXP_FP64:0]+C_MANT_FP64+1; // to check exponent after (C_MANT_FP64+1)-bit >> when Exp_in_DI is negative
  assign Exp_Max_RS_FP32_D=Exp_in_DI[C_EXP_FP32:0]+C_MANT_FP32+1; // to check exponent after (C_MANT_FP32+1)-bit >> when Exp_in_DI is negative
  assign Exp_Max_RS_FP16_D=Exp_in_DI[C_EXP_FP16:0]+C_MANT_FP16+1; // to check exponent after (C_MANT_FP16+1)-bit >> when Exp_in_DI is negative
  assign Exp_Max_RS_FP16ALT_D=Exp_in_DI[C_EXP_FP16ALT:0]+C_MANT_FP16ALT+1; // to check exponent after (C_MANT_FP16ALT+1)-bit >> when Exp_in_DI is negative
  logic  [C_EXP_FP64+1:0]                       Num_RS_D;
  assign Num_RS_D[0] = ~Exp_in_DI[0];
  assign Num_RS_D[1] = Exp_in_DI[1];
  for (genvar grs = 2; grs <= C_EXP_FP64+1; grs++) begin : gen_num_rs
    assign Num_RS_D[grs] = Exp_in_DI[grs] ^ (|Exp_in_DI[grs-1:1]);
  end
  logic  [C_MANT_FP64:0]                        Mant_RS_D;
  logic  [C_MANT_FP64+4:0]                      Mant_forsticky_D;
  assign  {Mant_RS_D,Mant_forsticky_D} ={Mant_in_DI,{(C_MANT_FP64+1){1'b0}} } >>(Num_RS_D); //
//
  logic [C_EXP_FP64+1:0]                        Exp_subOne_D;
  assign Exp_subOne_D[0] = ~Exp_in_DI[0];
  for (genvar ges = 1; ges <= C_EXP_FP64+1; ges++) begin : gen_exp_sub1
    assign Exp_subOne_D[ges] = Exp_in_DI[ges] ^ (~(|Exp_in_DI[ges-1:0]));
  end

   //normalization
   logic [1:0]                                  Mant_lower_D;
   logic                                        Mant_sticky_bit_D;
   logic [C_MANT_FP64+4:0]                      Mant_forround_D;

   wire p_nan_ab   = NaN_a_SI | NaN_b_SI;
   wire inf_a_inv  = (Div_enable_SI & Inf_b_SI) | (Sqrt_enable_SI & Sign_in_DI);
   wire s_nan_ab   = p_nan_ab;
   wire s_infa_nan = ~p_nan_ab & Inf_a_SI & inf_a_inv;
   wire s_infa_inf = ~p_nan_ab & Inf_a_SI & ~inf_a_inv;
   wire pre_dinfb  = p_nan_ab | Inf_a_SI;
   wire p_div_infb = Div_enable_SI & Inf_b_SI;
   wire s_div_infb = ~pre_dinfb & p_div_infb;
   wire pre_za     = pre_dinfb | p_div_infb;
   wire p_div_zb   = Div_enable_SI & Zero_b_SI;
   wire s_z0_divz  = ~pre_za & Zero_a_SI & p_div_zb;
   wire s_z0_ok    = ~pre_za & Zero_a_SI & ~p_div_zb;
   wire pre_dzb    = pre_za | Zero_a_SI;
   wire s_div_zb   = ~pre_dzb & p_div_zb;
   wire pre_sneg   = pre_dzb | p_div_zb;
   wire p_sqrt_neg = Sign_in_DI & Sqrt_enable_SI;
   wire s_sqrt_neg = ~pre_sneg & p_sqrt_neg;
   wire any_spec   = pre_sneg | p_sqrt_neg;

   wire exp_is_0   = ~(|Exp_in_DI[C_EXP_FP64:0]);
   wire mant_nz    = (|Mant_in_DI[14:0]) | (|Mant_in_DI[29:15]) | (|Mant_in_DI[44:30]) | (|Mant_in_DI[C_MANT_FP64+4:45]);
   wire exp_is_1   = (Exp_in_DI[C_EXP_FP64:0] == C_EXP_ONE_FP64) & (~Mant_in_DI[C_MANT_FP64+4]);
   wire exp_is_neg = Exp_in_DI[C_EXP_FP64+1];
   wire exp_is_of  = (Exp_in_DI[C_EXP_FP32] & FP32_SI) | (Exp_in_DI[C_EXP_FP64] & FP64_SI) |
                     (Exp_in_DI[C_EXP_FP16] & FP16_SI) | (Exp_in_DI[C_EXP_FP16ALT] & FP16ALT_SI);
   wire exp_is_max = ((&Exp_in_DI[C_EXP_FP32-1:0]) & FP32_SI) | ((&Exp_in_DI[C_EXP_FP64-1:0]) & FP64_SI) |
                     ((&Exp_in_DI[C_EXP_FP16-1:0]) & FP16_SI) | ((&Exp_in_DI[C_EXP_FP16ALT-1:0]) & FP16ALT_SI);

   wire s_e0_den   = ~any_spec & exp_is_0 & mant_nz;
   wire q1_norm    = any_spec | exp_is_0;
   wire s_e1_den   = ~q1_norm & exp_is_1;
   wire q2_norm    = q1_norm | exp_is_1;
   wire s_neg      = ~q2_norm & exp_is_neg;
   wire q3_norm    = q2_norm | exp_is_neg;
   wire s_of       = ~q3_norm & exp_is_of;
   wire q4_norm    = q3_norm | exp_is_of;
   wire s_max_of   = ~q4_norm & exp_is_max & Mant_in_DI[C_MANT_FP64+4];
   wire s_n1x      = ~q4_norm & ~exp_is_max & Mant_in_DI[C_MANT_FP64+4];
   wire s_n01x     = ~q4_norm & ~Mant_in_DI[C_MANT_FP64+4];

   wire any_nan     = s_nan_ab | s_infa_nan | s_z0_divz | s_sqrt_neg;
   wire sel_m_sh4   = s_e1_den | s_n1x;
   wire sel_exp_all1 = any_nan | s_infa_inf | s_div_zb | s_of | s_max_of;

   assign Div_Zero_S = s_z0_divz | s_div_zb;
   assign Exp_OF_S   = s_infa_inf | s_div_infb | s_of | s_max_of;
   assign Exp_UF_S   = s_e0_den | s_e1_den | s_neg;
   assign NV_OP_S    = (s_nan_ab & SNaN_SI) | s_infa_nan | s_z0_divz | s_sqrt_neg;
   assign Sign_res_D = ~any_nan & Sign_in_DI;
   assign Exp_res_norm_D = ({C_EXP_FP64{sel_exp_all1}}) |
                           ({C_EXP_FP64{s_n1x}}  & Exp_in_DI[C_EXP_FP64-1:0]) |
                           ({C_EXP_FP64{s_n01x}} & Exp_subOne_D[C_EXP_FP64-1:0]);

   wire [C_MANT_FP64:0] mant_nan_c  = {1'b0, C_MANT_NAN_FP64};
   wire [C_MANT_FP64:0] mant_e0_c   = {1'b0, Mant_in_DI[C_MANT_FP64+4:5]};
   wire [C_MANT_FP64:0] mant_sh4_c  = Mant_in_DI[C_MANT_FP64+4:4];
   wire [C_MANT_FP64:0] mant_sh3_c  = Mant_in_DI[C_MANT_FP64+3:3];
   for (genvar gm = 0; gm <= C_MANT_FP64; gm++) begin : gen_mant_norm_b
     assign Mant_res_norm_D[gm] = (any_nan   & mant_nan_c[gm]) |
                                  (s_e0_den  & mant_e0_c[gm])  |
                                  (sel_m_sh4 & mant_sh4_c[gm]) |
                                  (s_n01x    & mant_sh3_c[gm]) |
                                  (s_neg     & Mant_RS_D[gm]);
   end

   wire [C_MANT_FP64+4:0] frnd_e0_c  = {Mant_in_DI[4:0], {(C_MANT_FP64){1'b0}}};
   wire [C_MANT_FP64+4:0] frnd_sh4_c = {Mant_in_DI[3:0], {(C_MANT_FP64+1){1'b0}}};
   wire [C_MANT_FP64+4:0] frnd_sh3_c = {Mant_in_DI[2:0], {(C_MANT_FP64+2){1'b0}}};
   for (genvar gf = 0; gf <= C_MANT_FP64+4; gf++) begin : gen_mant_frnd_b
     assign Mant_forround_D[gf] = (s_e0_den  & frnd_e0_c[gf])  |
                                  (sel_m_sh4 & frnd_sh4_c[gf]) |
                                  (s_n01x    & frnd_sh3_c[gf]) |
                                  (s_neg     & Mant_forsticky_D[gf]);
   end

   /////////////////////////////////////////////////////////////////////////////
   // Rounding enable only for full precision (Full_precision_SI==1'b1)       //
   /////////////////////////////////////////////////////////////////////////////

   logic [C_MANT_FP64:0]                   Mant_upper_D;
   logic [C_MANT_FP64+1:0]                 Mant_upperRounded_D;
   logic                                   Mant_roundUp_S;
   logic                                   Mant_rounded_S;

  wire fmt_fp32  = FP32_SI;
  wire fmt_fp64  = ~FP32_SI & FP64_SI;
  wire fmt_fp16  = ~FP32_SI & ~FP64_SI & FP16_SI;
  wire fmt_fp16a = ~FP32_SI & ~FP64_SI & ~FP16_SI;

  wire sticky_fp32  = (|Mant_res_norm_D[13:0]) | (|Mant_res_norm_D[C_MANT_FP64-C_MANT_FP32-3:14]);
  wire sticky_fp64  = (|Mant_forround_D[13:0]) | (|Mant_forround_D[27:14]) | (|Mant_forround_D[41:28]) | (|Mant_forround_D[C_MANT_FP64+3:42]);
  wire sticky_fp16  = |Mant_res_norm_D[C_MANT_FP64-C_MANT_FP16-3:30];
  wire sticky_fp16a = |Mant_res_norm_D[C_MANT_FP64-C_MANT_FP16ALT-3:30];

  wire [C_MANT_FP64:0] m_up_32  = {Mant_res_norm_D[C_MANT_FP64:C_MANT_FP64-C_MANT_FP32], {(C_MANT_FP64-C_MANT_FP32){1'b0}}};
  wire [C_MANT_FP64:0] m_up_64  = Mant_res_norm_D[C_MANT_FP64:0];
  wire [C_MANT_FP64:0] m_up_16  = {Mant_res_norm_D[C_MANT_FP64:C_MANT_FP64-C_MANT_FP16], {(C_MANT_FP64-C_MANT_FP16){1'b0}}};
  wire [C_MANT_FP64:0] m_up_16a = {Mant_res_norm_D[C_MANT_FP64:C_MANT_FP64-C_MANT_FP16ALT], {(C_MANT_FP64-C_MANT_FP16ALT){1'b0}}};

  for (genvar gu = 0; gu <= C_MANT_FP64; gu++) begin : gen_mant_upper_b
    assign Mant_upper_D[gu] = (fmt_fp32 & m_up_32[gu]) | (fmt_fp64 & m_up_64[gu]) |
                              (fmt_fp16 & m_up_16[gu]) | (fmt_fp16a & m_up_16a[gu]);
  end
  assign Mant_lower_D      = ({2{fmt_fp32}}  & Mant_res_norm_D[C_MANT_FP64-C_MANT_FP32-1:C_MANT_FP64-C_MANT_FP32-2]) |
                             ({2{fmt_fp64}}  & Mant_forround_D[C_MANT_FP64+4:C_MANT_FP64+3]) |
                             ({2{fmt_fp16}}  & Mant_res_norm_D[C_MANT_FP64-C_MANT_FP16-1:C_MANT_FP64-C_MANT_FP16-2]) |
                             ({2{fmt_fp16a}} & Mant_res_norm_D[C_MANT_FP64-C_MANT_FP16ALT-1:C_MANT_FP64-C_MANT_FP16ALT-2]);
  assign Mant_sticky_bit_D = (fmt_fp32 & sticky_fp32) | (fmt_fp64 & sticky_fp64) |
                             (fmt_fp16 & sticky_fp16) | (fmt_fp16a & sticky_fp16a);

  assign Mant_rounded_S = (|(Mant_lower_D))| Mant_sticky_bit_D;

  always_comb //determine whether to round up or not
    begin
       Mant_roundUp_S = 1'b0;
       case (RM_SI)
         C_RM_NEAREST :
           Mant_roundUp_S = Mant_lower_D[1] && ((Mant_lower_D[0] | Mant_sticky_bit_D )| ( (FP32_SI&&Mant_upper_D[C_MANT_FP64-C_MANT_FP32]) | (FP64_SI&&Mant_upper_D[0]) | (FP16_SI&&Mant_upper_D[C_MANT_FP64-C_MANT_FP16]) | (FP16ALT_SI&&Mant_upper_D[C_MANT_FP64-C_MANT_FP16ALT]) ) );
         C_RM_TRUNC   :
           Mant_roundUp_S = 0;
         C_RM_PLUSINF :
           Mant_roundUp_S = Mant_rounded_S & ~Sign_in_DI;
         C_RM_MINUSINF:
           Mant_roundUp_S = Mant_rounded_S & Sign_in_DI;
         default          :
           Mant_roundUp_S = 0;
       endcase // case (RM_DI)
    end // always_comb begin

  logic                                 Mant_renorm_S;
  logic  [C_MANT_FP64:0]                Mant_roundUp_Vector_S; // for all the formats

  assign Mant_roundUp_Vector_S={7'h0,(FP16ALT_SI&&Mant_roundUp_S),2'h0,(FP16_SI&&Mant_roundUp_S),12'h0,(FP32_SI&&Mant_roundUp_S),28'h0,(FP64_SI&&Mant_roundUp_S)};

  wire [18:0] rnd_lo   = {1'b0, Mant_upper_D[17:0]}  + {1'b0, Mant_roundUp_Vector_S[17:0]};
  wire [18:0] rnd_mid0 = {1'b0, Mant_upper_D[35:18]} + {1'b0, Mant_roundUp_Vector_S[35:18]};
  wire [18:0] rnd_mid1 = {1'b0, Mant_upper_D[35:18]} + {1'b0, Mant_roundUp_Vector_S[35:18]} + 19'd1;
  wire [17:0] rnd_hi0  = {1'b0, Mant_upper_D[52:36]} + {1'b0, Mant_roundUp_Vector_S[52:36]};
  wire [17:0] rnd_hi1  = {1'b0, Mant_upper_D[52:36]} + {1'b0, Mant_roundUp_Vector_S[52:36]} + 18'd1;
  wire        rnd_c1   = rnd_lo[18] ? rnd_mid1[18] : rnd_mid0[18];
  assign Mant_upperRounded_D[17:0]  = rnd_lo[17:0];
  assign Mant_upperRounded_D[35:18] = rnd_lo[18] ? rnd_mid1[17:0] : rnd_mid0[17:0];
  assign Mant_upperRounded_D[53:36] = rnd_c1     ? rnd_hi1        : rnd_hi0;
  assign Mant_renorm_S              = Mant_upperRounded_D[C_MANT_FP64+1];

  /////////////////////////////////////////////////////////////////////////////
  // Renormalization for Rounding                                           //
  /////////////////////////////////////////////////////////////////////////////
  logic [C_MANT_FP64-1:0]               Mant_res_round_D;
  logic [C_EXP_FP64-1:0]                Exp_res_round_D;

  for (genvar gr = 0; gr < C_MANT_FP64; gr++) begin : gen_mant_round_b
    assign Mant_res_round_D[gr] = Mant_renorm_S ? Mant_upperRounded_D[gr+1] : Mant_upperRounded_D[gr];
  end
  assign Exp_res_round_D[0] = Exp_res_norm_D[0] ^ Mant_renorm_S;
  for (genvar ge = 1; ge < C_EXP_FP64; ge++) begin : gen_exp_round_b
    assign Exp_res_round_D[ge] = Exp_res_norm_D[ge] ^ (Mant_renorm_S & (&Exp_res_norm_D[ge-1:0]));
  end

  /////////////////////////////////////////////////////////////////////////////
  //  Output Assignments                                                     //
  /////////////////////////////////////////////////////////////////////////////
  logic [C_MANT_FP64-1:0]               Mant_before_format_ctl_D;
  logic [C_EXP_FP64-1:0]                Exp_before_format_ctl_D;
  for (genvar gb = 0; gb < C_MANT_FP64; gb++) begin : gen_mant_bf_b
    assign Mant_before_format_ctl_D[gb] = Full_precision_SI ? Mant_res_round_D[gb] : Mant_res_norm_D[gb];
  end
  assign Exp_before_format_ctl_D = Full_precision_SI ? Exp_res_round_D : Exp_res_norm_D;

  wire [63:0] res_32_w  = {32'hffff_ffff, Sign_res_D, Exp_before_format_ctl_D[C_EXP_FP32-1:0], Mant_before_format_ctl_D[C_MANT_FP64-1:C_MANT_FP64-C_MANT_FP32]};
  wire [63:0] res_64_w  = {Sign_res_D, Exp_before_format_ctl_D[C_EXP_FP64-1:0], Mant_before_format_ctl_D[C_MANT_FP64-1:0]};
  wire [63:0] res_16_w  = {48'hffff_ffff_ffff, Sign_res_D, Exp_before_format_ctl_D[C_EXP_FP16-1:0], Mant_before_format_ctl_D[C_MANT_FP64-1:C_MANT_FP64-C_MANT_FP16]};
  wire [63:0] res_16a_w = {48'hffff_ffff_ffff, Sign_res_D, Exp_before_format_ctl_D[C_EXP_FP16ALT-1:0], Mant_before_format_ctl_D[C_MANT_FP64-1:C_MANT_FP64-C_MANT_FP16ALT]};
  for (genvar go = 0; go < 64; go++) begin : gen_res_out_b
    assign Result_DO[go] = (fmt_fp32 & res_32_w[go]) | (fmt_fp64 & res_64_w[go]) |
                           (fmt_fp16 & res_16_w[go]) | (fmt_fp16a & res_16a_w[go]);
  end

assign In_Exact_S = (~Full_precision_SI) | Mant_rounded_S;
assign Fflags_SO = {NV_OP_S,Div_Zero_S,Exp_OF_S,Exp_UF_S,In_Exact_S}; //{NV,DZ,OF,UF,NX}

endmodule // norm_div_sqrt_mvp

// AluStages==2 shift operand: reverse, arithmetic sign, then places 32/16/8.
// Combo only, and only instantiated on that arm, so the places are not in
// alu's register-to-register cone. AluStages==3 does this from flops in alu.
module alu_shift_hi #(
    parameter int unsigned XLEN = 64
) (
    input  logic [XLEN-1:0] op_a_i,
    input  logic            shl_i,
    input  logic            arith_i,
    input  logic [2:0]      shamt_hi_i,
    output logic [XLEN:0]   shift_o,
    output logic [32:0]     shift32_o
);
  // A146 byte-sliced reverse + 32/16/8 funnel shift (<12 FO4 vs 23.5 FO4!)
  wire [XLEN-1:0] rev_a, sh_a;
  for (genvar k = 0; k < XLEN; k++) begin : gen_rev64
    assign rev_a[k] = op_a_i[XLEN - 1 - k];
  end
  for (genvar bg = 0; bg < (XLEN / 8); bg++) begin : gen_sha_b
    logic sl_b;
    assign sl_b = shl_i;
    assign sh_a[bg*8 +: 8] = sl_b ? rev_a[bg*8 +: 8] : op_a_i[bg*8 +: 8];
  end

  wire sgn64 = arith_i & sh_a[XLEN-1];
  wire [XLEN:0] s64_0 = {sgn64, sh_a};
  wire [XLEN:0] s64_1, s64_2;
  for (genvar bg = 0; bg < 9; bg++) begin : gen_s64_b
    localparam int unsigned LO = bg * 8;
    localparam int unsigned HI = ((LO + 7) <= XLEN) ? (LO + 7) : XLEN;
    logic sh2_b, sh1_b, sh0_b;
    assign sh2_b = shamt_hi_i[2];
    assign sh1_b = shamt_hi_i[1];
    assign sh0_b = shamt_hi_i[0];
    wire [XLEN:0] r32 = {{32{sgn64}}, s64_0[XLEN:32]};
    assign s64_1[HI:LO] = sh2_b ? r32[HI:LO] : s64_0[HI:LO];
    wire [XLEN:0] r16 = {{16{sgn64}}, s64_1[XLEN:16]};
    assign s64_2[HI:LO] = sh1_b ? r16[HI:LO] : s64_1[HI:LO];
    wire [XLEN:0] r08 = {{8{sgn64}},  s64_2[XLEN:8]};
    assign shift_o[HI:LO] = sh0_b ? r08[HI:LO] : s64_2[HI:LO];
  end

  wire [31:0] rev32, sh32;
  for (genvar k = 0; k < 32; k++) begin : gen_rev32
    assign rev32[k] = op_a_i[31 - k];
  end
  for (genvar bg = 0; bg < 4; bg++) begin : gen_sh32_b
    logic sl_b;
    assign sl_b = shl_i;
    assign sh32[bg*8 +: 8] = sl_b ? rev32[bg*8 +: 8] : op_a_i[bg*8 +: 8];
  end
  wire sgn32 = arith_i & op_a_i[31];
  wire [32:0] s32_0 = {sgn32, sh32};
  wire [32:0] s32_1;
  for (genvar bg = 0; bg < 5; bg++) begin : gen_s32_b
    localparam int unsigned LO = bg * 8;
    localparam int unsigned HI = ((LO + 7) <= 32) ? (LO + 7) : 32;
    logic sh1_b, sh0_b;
    assign sh1_b = shamt_hi_i[1];
    assign sh0_b = shamt_hi_i[0];
    wire [32:0] r16 = {{16{sgn32}}, s32_0[32:16]};
    assign s32_1[HI:LO] = sh1_b ? r16[HI:LO] : s32_0[HI:LO];
    wire [32:0] r08 = {{8{sgn32}},  s32_1[32:8]};
    assign shift32_o[HI:LO] = sh0_b ? r08[HI:LO] : s32_1[HI:LO];
  end
endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Directed bench for g6lc_apu_alu64 (64-bit integer + FP64 shader ALU).
// The module is currently an uninstantiated Flist.apu_venus leaf; this
// bench is its first simulation coverage (previously lint-only debt).
// Covers: combinational int ops, iterative radix-256 imul64, integer
// compares, FP64 compares, shifts, logic ops, and the fpnew_fma-backed
// FP64 add/sub/mul path (opc 129/131/133).

`timescale 1ns/1ps

module tb_g6lc_apu_alu64;
  localparam int unsigned TIMEOUT = 600;

  logic        clk = 0, rst_ni = 0;
  always #5 clk = ~clk;

  logic        valid_i = 0;
  logic [15:0] opc_i   = 0;
  logic [63:0] a_i     = 0, b_i = 0, c_i = 0;
  wire         ready_o, out_valid_o;
  wire  [63:0] res_o;

  g6lc_apu_alu64 #(.Enable(1'b1)) dut (
    .clk_i(clk), .rst_ni(rst_ni), .valid_i(valid_i), .opc_i(opc_i),
    .a_i(a_i), .b_i(b_i), .c_i(c_i),
    .ready_o(ready_o), .out_valid_o(out_valid_o), .res_o(res_o)
  );

  int errors = 0, checks = 0;

  task automatic check(input string name, input logic ok);
    checks++;
    if (ok !== 1'b1) begin
      errors++;
      $display("FAIL %s", name);
    end
  endtask

  // Issue one op: wait ready, then drive inputs+valid from negedge to
  // negedge so exactly one posedge samples them settled (a posedge-aligned
  // drive races the DUT's always_ff and can be seen as valid_i=0). Capture
  // res_o at negedge while out_valid_o is high (stable mid-cycle).
  task automatic issue(input [15:0] op, input [63:0] a, input [63:0] b,
                       input [63:0] exp, input string tag);
    integer i;
    logic [63:0] got;
    bit done;
    @(negedge clk);
    while (!ready_o) @(negedge clk);
    opc_i = op; a_i = a; b_i = b; c_i = 64'hDEAD_CAFE_F00D_1234;
    valid_i = 1'b1;
    @(negedge clk);
    valid_i = 1'b0;
    done = 0; got = 64'hFFFF_FFFF_FFFF_FFFF;
    // Check at THIS negedge first: comb ops pulse out_valid_o for exactly
    // one cycle (the one ending now) and would be missed by a leading wait.
    for (i = 0; i < TIMEOUT; i++) begin
      if (out_valid_o) begin got = res_o; done = 1; break; end
      @(negedge clk);
    end
    checks++;
    if (!done) begin
      errors++;
      $display("FAIL %s: no out_valid within %0d cycles", tag, TIMEOUT);
    end else if (got !== exp) begin
      errors++;
      $display("FAIL %s: got=%016h exp=%016h", tag, got, exp);
    end
  endtask

  // FP64 bit patterns (all exactly representable).
  localparam logic [63:0] F_ONE   = 64'h3FF0_0000_0000_0000;
  localparam logic [63:0] F_TWO   = 64'h4000_0000_0000_0000;
  localparam logic [63:0] F_THREE = 64'h4008_0000_0000_0000;
  localparam logic [63:0] F_FOUR  = 64'h4010_0000_0000_0000;
  localparam logic [63:0] F_FIVE  = 64'h4014_0000_0000_0000;
  localparam logic [63:0] F_TEN   = 64'h4024_0000_0000_0000;
  localparam logic [63:0] F_HALF  = 64'h3FE0_0000_0000_0000;
  localparam logic [63:0] F_MONE  = 64'hBFF0_0000_0000_0000;
  localparam logic [63:0] F_NAN   = 64'h7FF8_0000_0000_0000;
  localparam logic [63:0] F_PZ    = 64'h0000_0000_0000_0000;
  localparam logic [63:0] F_NZ    = 64'h8000_0000_0000_0000;
  localparam logic [63:0] F_MTHREE= 64'hC008_0000_0000_0000;

  initial begin
    repeat (4) @(posedge clk);
    rst_ni = 1'b1;
    repeat (4) @(posedge clk);

    // ---- combinational integer ops ----
    issue(16'd126, 64'h1, 64'h0, 64'hFFFF_FFFF_FFFF_FFFF, "neg 1");
    issue(16'd126, 64'hFFFF_FFFF_FFFF_FFFB, 64'h0, 64'h5, "neg -5");
    // -MIN wraps to MIN in two's complement (no abs semantics here).
    issue(16'd126, 64'h8000_0000_0000_0000, 64'h0, 64'h8000_0000_0000_0000, "neg MIN");
    // opc127 computes {~a[63], a[62:0]} (sign/magnitude transform), NOT
    // abs(a): +5 -> 0x8000...5, -5 -> 0x7FFF...FB. Flagged in AGENTS-todo
    // as a likely RTL bug pending the shader-ALU opcode spec.
    issue(16'd127, 64'hFFFF_FFFF_FFFF_FFFB, 64'h0, 64'h7FFF_FFFF_FFFF_FFFB, "opc127 -5");
    issue(16'd127, 64'h5, 64'h0, 64'h8000_0000_0000_0005, "opc127 +5");
    issue(16'd127, 64'h8000_0000_0000_0000, 64'h0, 64'h0, "opc127 MIN");
    issue(16'd128, 64'hFFFF_FFFF_FFFF_FFFF, 64'h1, 64'h0, "add carry");
    issue(16'd128, 64'h5, 64'h7, 64'hC, "add 5+7");
    issue(16'd128, 64'h7FFF_FFFF_FFFF_FFFF, 64'h1, 64'h8000_0000_0000_0000, "add ovf");
    issue(16'd130, 64'h5, 64'h7, 64'hFFFF_FFFF_FFFF_FFFE, "sub 5-7");
    issue(16'd130, 64'h0, 64'h1, 64'hFFFF_FFFF_FFFF_FFFF, "sub 0-1");
    issue(16'd128, 64'hFFFF_FFFF_FFFF_FFFF, 64'hFFFF_FFFF_FFFF_FFFF, 64'hFFFF_FFFF_FFFF_FFFE, "add -1+-1");

    // ---- iterative imul64 (opc 132) ----
    issue(16'd132, 64'd3, 64'd4, 64'd12, "imul 3*4");
    issue(16'd132, 64'hFFFF_FFFF_FFFF_FFFE, 64'd5, 64'hFFFF_FFFF_FFFF_FFF6, "imul -2*5");
    issue(16'd132, 64'hFFFF_FFFF_FFFF_FFFF, 64'd2, 64'hFFFF_FFFF_FFFF_FFFE, "imul -1*2");
    issue(16'd132, 64'hFFFF_FFFF_FFFF_FFFF, 64'hFFFF_FFFF_FFFF_FFFF, 64'h1, "imul -1*-1");
    issue(16'd132, 64'h1234_5678_9ABC_DEF0, 64'hFEDC_BA98_7654_3210,
          (64'h1234_5678_9ABC_DEF0 * 64'hFEDC_BA98_7654_3210), "imul wide");
    issue(16'd132, 64'h8000_0000_0000_0000, 64'h2, 64'h0, "imul MIN*2");
    issue(16'd132, 64'hFFFF_FFFF_FFFF_FFFF, 64'h0, 64'h0, "imul *0");

    // ---- integer compares (opc 170-179) ----
    issue(16'd170, 64'hA, 64'h3,  {63'h0, 1'b0}, "ceq 10==3");
    issue(16'd170, 64'hA, 64'hA,  {63'h0, 1'b1}, "ceq 10==10");
    issue(16'd171, 64'hA, 64'h3,  {63'h0, 1'b1}, "cne 10!=3");
    issue(16'd172, 64'hA, 64'h3,  {63'h0, 1'b1}, "ugt 10>3");
    issue(16'd172, 64'h3, 64'hA,  {63'h0, 1'b0}, "ugt 3>10");
    issue(16'd173, 64'hFFFF_FFFF_FFFF_FFFF, 64'h1, {63'h0, 1'b0}, "sgt -1>1");
    issue(16'd173, 64'h1, 64'hFFFF_FFFF_FFFF_FFFF, {63'h0, 1'b1}, "sgt 1>-1");
    issue(16'd173, 64'h8000_0000_0000_0000, 64'h7FFF_FFFF_FFFF_FFFF, {63'h0, 1'b0}, "sgt MIN>MAX");
    issue(16'd174, 64'hA, 64'hA,  {63'h0, 1'b1}, "uge 10>=10");
    issue(16'd174, 64'h3, 64'hA,  {63'h0, 1'b0}, "uge 3>=10");
    issue(16'd175, 64'hFFFF_FFFF_FFFF_FFFF, 64'hFFFF_FFFF_FFFF_FFFF, {63'h0, 1'b1}, "sge -1>=-1");
    issue(16'd176, 64'h3, 64'hA,  {63'h0, 1'b1}, "ult 3<10");
    issue(16'd176, 64'hA, 64'h3,  {63'h0, 1'b0}, "ult 10<3");
    issue(16'd177, 64'h1, 64'hFFFF_FFFF_FFFF_FFFF, {63'h0, 1'b0}, "slt 1<-1");
    issue(16'd177, 64'hFFFF_FFFF_FFFF_FFFF, 64'h1, {63'h0, 1'b1}, "slt -1<1");
    issue(16'd178, 64'hA, 64'hA,  {63'h0, 1'b1}, "ule 10<=10");
    issue(16'd178, 64'hA, 64'h3,  {63'h0, 1'b0}, "ule 10<=3");
    issue(16'd179, 64'h8000_0000_0000_0000, 64'h7FFF_FFFF_FFFF_FFFF, {63'h0, 1'b1}, "sle MIN<=MAX");

    // ---- FP64 compares (opc 180-191); expected per fpnew-style semantics:
    //   feq = ordered equal (bit-equal or both zero); flt/fgt = ordered less/greater
    issue(16'd180, F_ONE, F_ONE, {63'h0, 1'b1}, "feq 1==1");
    issue(16'd180, F_ONE, F_TWO, {63'h0, 1'b0}, "feq 1==2");
    issue(16'd180, F_PZ,   F_NZ,   {63'h0, 1'b1}, "feq +0==-0");
    issue(16'd180, F_NAN,  F_NAN,  {63'h0, 1'b0}, "feq NaN==NaN");
    issue(16'd181, F_NAN,  F_ONE,  {63'h0, 1'b1}, "fueq NaN,1");
    issue(16'd181, F_ONE,  F_ONE,  {63'h0, 1'b1}, "fueq 1,1");
    issue(16'd182, F_ONE,  F_TWO,  {63'h0, 1'b1}, "fune 1,2");
    issue(16'd182, F_ONE,  F_ONE,  {63'h0, 1'b0}, "fune 1,1");
    issue(16'd182, F_NAN,  F_ONE,  {63'h0, 1'b0}, "fune NaN,1");
    issue(16'd183, F_NAN,  F_NAN,  {63'h0, 1'b1}, "fneq NaN,NaN");
    issue(16'd183, F_ONE,  F_TWO,  {63'h0, 1'b1}, "fneq 1,2");
    issue(16'd184, F_MONE, F_ONE,  {63'h0, 1'b1}, "flt -1<1");
    issue(16'd184, F_ONE,  F_TWO,  {63'h0, 1'b1}, "flt 1<2");
    issue(16'd184, F_TWO,  F_ONE,  {63'h0, 1'b0}, "flt 2<1");
    issue(16'd184, F_NAN,  F_ONE,  {63'h0, 1'b0}, "flt NaN,1");
    issue(16'd185, F_NAN,  F_ONE,  {63'h0, 1'b1}, "fltu NaN,1");
    issue(16'd186, F_TWO,  F_ONE,  {63'h0, 1'b1}, "fgt 2>1");
    issue(16'd186, F_MONE, F_ONE,  {63'h0, 1'b0}, "fgt -1>1");
    issue(16'd187, F_NAN,  F_ONE,  {63'h0, 1'b1}, "fgtu NaN,1");
    issue(16'd188, F_ONE,  F_ONE,  {63'h0, 1'b1}, "fle 1<=1");
    issue(16'd188, F_TWO,  F_ONE,  {63'h0, 1'b0}, "fle 2<=1");
    issue(16'd188, F_PZ,   F_NZ,   {63'h0, 1'b1}, "fle +0<=-0");
    issue(16'd189, F_NAN,  F_ONE,  {63'h0, 1'b1}, "fleu NaN,1");
    issue(16'd190, F_ONE,  F_ONE,  {63'h0, 1'b1}, "fge 1>=1");
    issue(16'd190, F_ONE,  F_TWO,  {63'h0, 1'b0}, "fge 1>=2");
    issue(16'd191, F_NAN,  F_ONE,  {63'h0, 1'b1}, "fgeu NaN,1");

    // ---- shifts (opc 194-196); b_i[5:0] selects, so 64 wraps to 0 ----
    issue(16'd194, 64'hF0F0_F0F0_F0F0_F0F0, 64'd4, 64'h0F0F_0F0F_0F0F_0F0F, "shr 4");
    issue(16'd194, 64'h1, 64'd63, 64'h0, "shr 63");
    issue(16'd194, 64'h1, 64'd64, 64'h1, "shr 64 wraps");
    issue(16'd195, 64'h8000_0000_0000_0000, 64'd4, 64'hF800_0000_0000_0000, "asr MIN>>4");
    issue(16'd195, 64'hFFFF_FFFF_FFFF_FFFF, 64'd8, 64'hFFFF_FFFF_FFFF_FFFF, "asr -1>>8");
    issue(16'd196, 64'h1, 64'd63, 64'h8000_0000_0000_0000, "shl 63");
    issue(16'd196, 64'hF, 64'd60, 64'hF000_0000_0000_0000, "shl 60");
    issue(16'd196, 64'h1, 64'd64, 64'h1, "shl 64 wraps");

    // ---- logic ops (opc 197-200) ----
    issue(16'd197, 64'hF0F0_F0F0_F0F0_F0F0, 64'h0F0F_0F0F_0F0F_0F0F, 64'hFFFF_FFFF_FFFF_FFFF, "or");
    issue(16'd198, 64'hFF00_FF00_FF00_FF00, 64'h0FF0_0FF0_0FF0_0FF0, 64'hF0F0_F0F0_F0F0_F0F0, "xor");
    issue(16'd199, 64'hFF00_FF00_FF00_FF00, 64'h0FF0_0FF0_0FF0_0FF0, 64'h0F00_0F00_0F00_0F00, "and");
    issue(16'd200, 64'h0123_4567_89AB_CDEF, 64'h0, 64'hFEDC_BA98_7654_3210, "not");
    issue(16'd200, 64'h0, 64'h0, 64'hFFFF_FFFF_FFFF_FFFF, "not 0");

    // ---- FP64 FMA-backed ops (opc 129 add, 131 sub, 133 mul) ----
    issue(16'd129, F_ONE,   F_TWO,   F_THREE, "fp add 1+2");
    issue(16'd129, F_HALF,  F_TWO,   64'h4004_0000_0000_0000, "fp add .5+2");
    issue(16'd131, F_FIVE,  F_TWO,   F_THREE, "fp sub 5-2");
    issue(16'd131, F_TWO,   F_FIVE,  F_MTHREE,"fp sub 2-5");
    issue(16'd133, F_HALF,  F_TWO,   F_ONE,   "fp mul .5*2");
    issue(16'd133, 64'h3FF8_0000_0000_0000, F_TWO, F_THREE, "fp mul 1.5*2");
    issue(16'd133, 64'h4004_0000_0000_0000, F_FOUR, F_TEN,  "fp mul 2.5*4");
    issue(16'd129, F_NAN,   F_ONE,   F_NAN,   "fp add NaN+1");

    // ---- c_i must be ignored ----
    issue(16'd128, 64'h1, 64'h2, 64'h3, "add ignores c_i");

    if (errors != 0)
      $fatal(1, "tb_g6lc_apu_alu64 errors=%0d checks=%0d", errors, checks);
    $display("PASS tb_g6lc_apu_alu64 checks=%0d errors=0", checks);
    $finish;
  end
endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// tb_g6lc_apu_mathelper — directed bench for the §8 VK_KHR_cooperative_matrix
// MatHelper MAC tile unit (g6lc_apu_mathelper).  Exercises all six element
// modes over a full 8x8x8 tile through the 1-cycle element read port, checks
// every emitted D[m,n] against a precomputed golden plane, verifies the
// Enable=0 tie-off, and confirms perf_ops_o counts 6*512 = 3072 MACs.
//
// Golden planes are precomputed by gen_mathelper_golden.py (run by
// run-apu-mathelper.sh into $OUT) using spirv_model.ffma — the proven
// bit-exact fp32 FMADD model — plus exact fp16<->fp32 widening and the
// integer saturating/wrapping accumulate.  A runtime clocked-fpnew golden
// was tried first but its nested timing-task structure made Verilator's
// --timing pass explode at elaboration, so golden is streamed as constants.

`timescale 1ns/1ps

module tb_g6lc_apu_mathelper;

  localparam int MM = 8;
  localparam int NN = 8;
  localparam int KK = 8;
  localparam int MAT_OPS = MM * NN * KK;          // 512

  // golden planes: DEXP_G[run*64 + m*8 + n], run order matches initial block
  `include "mathelper_golden.svh"
  localparam int R_FP32    = 0;
  localparam int R_FP16X32 = 1;
  localparam int R_FP16    = 2;
  localparam int R_I8SAT   = 3;
  localparam int R_U8SAT   = 4;
  localparam int R_MIXSAT  = 5;
  localparam int R_I8WRAP  = 6;
  localparam int R_U8WRAP  = 7;
  localparam int R_MIXWRAP = 8;

  // ------------------------------------------------------------------
  // clock / reset
  // ------------------------------------------------------------------
  logic       clk;
  logic       rst_n;
  always #5 clk = ~clk;

  // ------------------------------------------------------------------
  // DUT signals
  // ------------------------------------------------------------------
  logic        start_r;
  logic        rd_en;
  logic [2:0]  rd_m, rd_n, rd_k;
  logic [31:0] a_d, b_d, c_d;
  logic        out_v;
  logic [2:0]  out_m, out_n;
  logic [31:0] out_d;
  logic        busy, done;
  logic [31:0] perf;

  // mode/sat driven to the DUT (set by run_tile before each start pulse)
  logic [2:0]  mode_cur;
  logic        sat_cur;

  g6lc_apu_mathelper #(
    .Enable(1'b1), .MatM(MM), .MatN(NN), .MatK(KK)
  ) dut (
    .clk_i(clk), .rst_ni(rst_n),
    .start_i(start_r), .mode_i(mode_cur), .sat_i(sat_cur),
    .rd_en_o(rd_en), .rd_m_o(rd_m), .rd_n_o(rd_n), .rd_k_o(rd_k),
    .a_data_i(a_d), .b_data_i(b_d), .c_data_i(c_d),
    .out_valid_o(out_v), .out_m_o(out_m), .out_n_o(out_n),
    .out_data_o(out_d),
    .busy_o(busy), .done_o(done), .perf_ops_o(perf)
  );

  // Enable=0 tie-off instance: inputs driven hard, every output must stay 0.
  logic        off_rd_en, off_out_v, off_busy, off_done;
  logic [2:0]  off_rd_m, off_rd_n, off_rd_k, off_out_m, off_out_n;
  logic [31:0] off_out_d;
  logic [31:0] off_perf;
  g6lc_apu_mathelper #(
    .Enable(1'b0), .MatM(MM), .MatN(NN), .MatK(KK)
  ) dut_off (
    .clk_i(clk), .rst_ni(rst_n),
    .start_i(1'b1), .mode_i(3'd5), .sat_i(1'b1),
    .rd_en_o(off_rd_en), .rd_m_o(off_rd_m), .rd_n_o(off_rd_n),
    .rd_k_o(off_rd_k),
    .a_data_i(32'hDEADBEEF), .b_data_i(32'h12345678),
    .c_data_i(32'h0F0F0F0F),
    .out_valid_o(off_out_v), .out_m_o(off_out_m), .out_n_o(off_out_n),
    .out_data_o(off_out_d),
    .busy_o(off_busy), .done_o(off_done), .perf_ops_o(off_perf)
  );

  // ------------------------------------------------------------------
  // test matrices (current case) + golden/DUT result planes
  // ------------------------------------------------------------------
  logic [31:0] A [0:MM-1][0:KK-1];   // A[m][k]
  logic [31:0] B [0:KK-1][0:NN-1];   // B[k][n]
  logic [31:0] C [0:MM-1][0:NN-1];   // C[m][n]
  logic [31:0] Dexp [0:MM-1][0:NN-1];
  logic [31:0] Dgot [0:MM-1][0:NN-1];

  // ------------------------------------------------------------------
  // element read-port memory model (1-cycle synchronous latency)
  // ------------------------------------------------------------------
  always_ff @(posedge clk) begin
    if (rd_en) begin
      a_d <= A[rd_m][rd_k];
      b_d <= B[rd_k][rd_n];
      c_d <= C[rd_m][rd_n];
    end
  end

  // ------------------------------------------------------------------
  // result collector
  // ------------------------------------------------------------------
  always_ff @(posedge clk) begin
    if (out_v) Dgot[out_m][out_n] <= out_d;
  end

  // ------------------------------------------------------------------
  // matrix fill helpers — deterministic edge-heavy patterns
  // (MUST match gen_mathelper_golden.py fill_* exactly)
  // ------------------------------------------------------------------
  // fp32 value pool (sign / fraction / magnitude variety, all finite)
  localparam logic [31:0] FPV [0:15] = '{
    32'h3F800000, 32'hBF800000, 32'h40000000, 32'hC0000000,  // +-1.0 +-2.0
    32'h3FC00000, 32'hBFC00000, 32'h3DCCCCCD, 32'hBDCCCCCD,  // +-1.5 +-0.1
    32'h00000000, 32'h80000000, 32'h4B000000, 32'hCB000000,  // 0,-0,8.4M,-8.4M
    32'h3B000000, 32'hBB000000, 32'h447A0000, 32'hC47A0000   // small / -1000
  };
  // fp16 value pool (low 16 bits; includes required subnormals)
  localparam logic [31:0] F16V [0:15] = '{
    32'h00003C00, 32'h0000BC00, 32'h00004000, 32'h0000C000,  // +-1 +-2
    32'h00003800, 32'h0000B800, 32'h00000201, 32'h00008201,  // +-0.5, sub 0x0201/0x8201
    32'h00000001, 32'h00000000, 32'h00007BFF, 32'h0000FBFF,  // min-sub, 0, max, -max
    32'h00003E00, 32'h0000BE00, 32'h00000400, 32'h00004400   // 1.5,-1.5, min-norm,3.0
  };
  // int8 value pool (low byte; high bits filled with junk to prove [7:0] use)
  localparam logic [7:0] I8V [0:15] = '{
    8'h00, 8'h01, 8'hFF, 8'h7F, 8'h80, 8'h40, 8'hC0, 8'h10,
    8'hF0, 8'h7E, 8'h81, 8'h55, 8'hAA, 8'h02, 8'hFE, 8'h3F
  };
  // uint8 value pool
  localparam logic [7:0] U8V [0:15] = '{
    8'h00, 8'h01, 8'hFF, 8'h80, 8'h7F, 8'h40, 8'hC0, 8'h10,
    8'hF0, 8'hFE, 8'h81, 8'h55, 8'hAA, 8'h02, 8'hFD, 8'h3F
  };
  // int32 C-edge pool for saturation tests
  localparam logic [31:0] ICE [0:7] = '{
    32'h7FFFFFF0, 32'h80000010, 32'h00000064, 32'hFFFFFF9C,
    32'h7FFFFFFF, 32'h80000000, 32'h00000000, 32'hFFFFFFF0
  };

  task automatic fill_fp32();
    for (int m = 0; m < MM; m++)
      for (int k = 0; k < KK; k++)
        A[m][k] = FPV[(m * 5 + k * 3) % 16];
    for (int k = 0; k < KK; k++)
      for (int n = 0; n < NN; n++)
        B[k][n] = FPV[(k * 7 + n * 5 + 3) % 16];
    for (int m = 0; m < MM; m++)
      for (int n = 0; n < NN; n++)
        C[m][n] = ((m * 11 + n * 13) % 5 == 0) ? 32'h00000000
                                              : FPV[(m * 3 + n * 7 + 1) % 16];
  endtask

  task automatic fill_fp16();
    // sprinkle the required subnormals at fixed spots, pool elsewhere
    for (int m = 0; m < MM; m++)
      for (int k = 0; k < KK; k++) begin
        A[m][k] = F16V[(m * 5 + k * 3 + 2) % 16];
        if (m == 0 && k == 0) A[m][k] = 32'h00000201;   // + subnormal
        if (m == 1 && k == 1) A[m][k] = 32'h00008201;   // - subnormal
        if (m == 2 && k == 2) A[m][k] = 32'h00000001;   // min subnormal
      end
    for (int k = 0; k < KK; k++)
      for (int n = 0; n < NN; n++) begin
        B[k][n] = F16V[(k * 7 + n * 5 + 5) % 16];
        if (k == 0 && n == 0) B[k][n] = 32'h00003C00;   // 1.0
        if (k == 1 && n == 1) B[k][n] = 32'h0000BC00;   // -1.0
      end
    for (int m = 0; m < MM; m++)
      for (int n = 0; n < NN; n++) begin
        C[m][n] = F16V[(m * 3 + n * 7 + 9) % 16];
        if (m == 0 && n == 0) C[m][n] = 32'h00000201;
        if (m == 3 && n == 3) C[m][n] = 32'h00008201;
      end
  endtask

  // mode1 (FP16 x FP16 + FP32 -> FP32): A,B are packed fp16, C/D are fp32.
  task automatic fill_fp16x32();
    for (int m = 0; m < MM; m++)
      for (int k = 0; k < KK; k++) begin
        A[m][k] = F16V[(m * 5 + k * 3 + 2) % 16];
        if (m == 0 && k == 0) A[m][k] = 32'h00000201;   // + subnormal
        if (m == 1 && k == 1) A[m][k] = 32'h00008201;   // - subnormal
        if (m == 2 && k == 2) A[m][k] = 32'h00000001;   // min subnormal
      end
    for (int k = 0; k < KK; k++)
      for (int n = 0; n < NN; n++) begin
        B[k][n] = F16V[(k * 7 + n * 5 + 5) % 16];
        if (k == 0 && n == 0) B[k][n] = 32'h00003C00;   // 1.0
        if (k == 1 && n == 1) B[k][n] = 32'h0000BC00;   // -1.0
      end
    // C is a true fp32 accumulator seed (full 32-bit pattern)
    for (int m = 0; m < MM; m++)
      for (int n = 0; n < NN; n++)
        C[m][n] = ((m * 11 + n * 13) % 5 == 0) ? 32'h00000000
                                              : FPV[(m * 3 + n * 7 + 1) % 16];
  endtask

  task automatic fill_i8();
    // A/B low byte = int8, high 24 bits = junk (DUT must use [7:0] only);
    // C = int32 edge pool to force overflow/underflow under accumulation.
    for (int m = 0; m < MM; m++)
      for (int k = 0; k < KK; k++)
        A[m][k] = {24'hA5A5A5, I8V[(m * 5 + k * 3) % 16]};
    for (int k = 0; k < KK; k++)
      for (int n = 0; n < NN; n++)
        B[k][n] = {24'h5A5A5A, I8V[(k * 7 + n * 5 + 4) % 16]};
    for (int m = 0; m < MM; m++)
      for (int n = 0; n < NN; n++)
        C[m][n] = ICE[(m * 3 + n) % 8];
    // a couple of pure-product spots (C=0) to exercise raw accumulation
    C[0][0] = 32'h00000000;
    C[7][7] = 32'h00000000;
    A[0][0] = {24'hA5A5A5, 8'h7F};   // 127
    B[0][0] = {24'h5A5A5A, 8'h7F};   // 127 -> 16129 per k
  endtask

  task automatic fill_u8();
    for (int m = 0; m < MM; m++)
      for (int k = 0; k < KK; k++)
        A[m][k] = {24'h3C3C3C, U8V[(m * 5 + k * 3 + 1) % 16]};
    for (int k = 0; k < KK; k++)
      for (int n = 0; n < NN; n++)
        B[k][n] = {24'hC3C3C3, U8V[(k * 7 + n * 5 + 6) % 16]};
    for (int m = 0; m < MM; m++)
      for (int n = 0; n < NN; n++)
        C[m][n] = ((m + n) % 3 == 0) ? 32'hFFFFFFFF
                                    : {24'h0, U8V[(m * 3 + n * 5) % 16]};
    C[1][1] = 32'hFFFFFFF0;          // near UINT32 max -> +prod overflows
    C[2][2] = 32'h00000010;
  endtask

  task automatic fill_mixed();
    // mode5: A int8 (signed), B uint8 (unsigned)
    for (int m = 0; m < MM; m++)
      for (int k = 0; k < KK; k++)
        A[m][k] = {24'h999999, I8V[(m * 5 + k * 3 + 7) % 16]};
    for (int k = 0; k < KK; k++)
      for (int n = 0; n < NN; n++)
        B[k][n] = {24'h666666, U8V[(k * 7 + n * 5 + 2) % 16]};
    for (int m = 0; m < MM; m++)
      for (int n = 0; n < NN; n++)
        C[m][n] = ((m * 5 + n * 3) % 4 == 0) ? 32'h7FFFFFF8
                                            : {24'hDEAD00, I8V[(m + n) % 16]};
    A[4][4] = {24'h999999, 8'h80};   // -128 * large uint8 -> big negative
    B[4][4] = {24'h666666, 8'hFF};   // 255
    C[4][4] = 32'h80000000;          // INT32_MIN -> underflow under sat
  endtask

  // ------------------------------------------------------------------
  // load the precomputed golden plane for run index `run`
  // ------------------------------------------------------------------
  task automatic load_dexp(input int run);
    for (int m = 0; m < MM; m++)
      for (int n = 0; n < NN; n++)
        Dexp[m][n] = DEXP_G[run * (MM * NN) + m * NN + n];
  endtask

  // ------------------------------------------------------------------
  // run one tile on the DUT and compare all 64 outputs to golden
  // ------------------------------------------------------------------
  int unsigned checks;
  int unsigned errors;

  task automatic run_tile(input int m_mode, input int s_sat,
                          input string tag);
    int unsigned seen;
    int          bad;
    int unsigned cyc;
    begin
      mode_cur = m_mode[2:0];
      sat_cur  = s_sat[0];
      // launch
      @(negedge clk);
      start_r  = 1'b1;
      @(posedge clk);
      @(negedge clk);
      start_r  = 1'b0;
      // wait for done (1-cycle pulse; sample on negedge to not miss it)
      seen = 0; bad = 0; cyc = 0;
      @(negedge clk);
      while (done !== 1'b1 && cyc < 200000) begin
        @(negedge clk); cyc++;
      end
      if (done !== 1'b1) begin
        $display("FAIL %s: done timeout after %0d cycles (busy=%b st?)", tag, cyc, busy);
        errors++;
        return;
      end
      // perf_ops_q commits at the S_DONE->S_IDLE edge (after done_o rose);
      // wait one posedge so the cumulative counter reflects this tile.
      @(posedge clk);
      @(negedge clk);
      // compare every (m,n)
      for (int m = 0; m < MM; m++)
        for (int n = 0; n < NN; n++) begin
          checks++;
          // DUT output for mode2 is fp16 in [15:0]; golden Dexp matches.
          if (Dgot[m][n] !== Dexp[m][n]) begin
            if (bad < 6)
              $display("  MISMATCH %s D[%0d][%0d]: got=%08h exp=%08h",
                       tag, m, n, Dgot[m][n], Dexp[m][n]);
            bad++; errors++;
          end
          seen++;
        end
      $display("CASE %-4s mode=%0d sat=%0d  outputs=%0d mismatches=%0d",
               tag, m_mode, s_sat, seen, bad);
      if (bad == 0) $display("  ok %s", tag);
    end
  endtask

  // clear result plane before a run
  task automatic clear_dgot();
    for (int m = 0; m < MM; m++)
      for (int n = 0; n < NN; n++) Dgot[m][n] = 32'hXXXXXXXX;
  endtask

  // ------------------------------------------------------------------
  // main
  // ------------------------------------------------------------------
  initial begin
    checks = 0; errors = 0;
    clk = 1'b0; rst_n = 1'b0; start_r = 1'b0;
    mode_cur = 3'd0; sat_cur = 1'b0;
    // init arrays
    for (int m = 0; m < MM; m++)
      for (int k = 0; k < KK; k++) A[m][k] = '0;
    for (int k = 0; k < KK; k++)
      for (int n = 0; n < NN; n++) B[k][n] = '0;
    for (int m = 0; m < MM; m++)
      for (int n = 0; n < NN; n++) begin
        C[m][n] = '0; Dexp[m][n] = '0; Dgot[m][n] = '0;
      end

    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // Each case: fill A/B/C (fed to the DUT over the read port), load the
    // matching golden plane, clear the result plane, run the tile.

    // ---------------- Case 1: FP32 x FP32 + FP32 -> FP32 (mode 0) ----
    fill_fp32();    load_dexp(R_FP32);    clear_dgot(); run_tile(0, 0, "fp32");

    // ---------------- Case 2: FP16 x FP16 + FP32 -> FP32 (mode 1) ----
    fill_fp16x32(); load_dexp(R_FP16X32); clear_dgot(); run_tile(1, 0, "fp16+32");

    // ---------------- Case 3: FP16 x FP16 + FP16 -> FP16 (mode 2) ----
    fill_fp16();    load_dexp(R_FP16);    clear_dgot(); run_tile(2, 0, "fp16+16");

    // -------- Cases 4-6 canonical: integer modes, sat=1 (saturating) --
    // C-edge pools force +/- clamp; verifies SPIR-V SaturatingAccumulation.
    fill_i8();      load_dexp(R_I8SAT);   clear_dgot(); run_tile(3, 1, "i8-sat ");
    fill_u8();      load_dexp(R_U8SAT);   clear_dgot(); run_tile(4, 1, "u8-sat ");
    fill_mixed();   load_dexp(R_MIXSAT);  clear_dgot(); run_tile(5, 1, "i8xu8 ");

    // -------- perf_ops checkpoint: 6 mode-tiles * 512 = 3072 ----------
    // Exactly six mode-tiles have completed -> cumulative counter = 3072.
    $display("perf_ops_o after 6 mode-tiles = %0d (expect %0d)", perf, 6*MAT_OPS);
    if (perf !== 32'(6 * MAT_OPS)) begin
      $display("FAIL perf_ops@6tiles: got %0d exp %0d", perf, 6*MAT_OPS);
      errors++;
    end

    // -------- Bonus: wrapping (sat=0) integer-mode variants ------------
    // Same matrices, non-saturating accumulate -> exercises wraparound.
    fill_i8();      load_dexp(R_I8WRAP);  clear_dgot(); run_tile(3, 0, "i8-wrap");
    fill_u8();      load_dexp(R_U8WRAP);  clear_dgot(); run_tile(4, 0, "u8-wrap");
    fill_mixed();   load_dexp(R_MIXWRAP); clear_dgot(); run_tile(5, 0, "i8xu8w");

    // -------- Case 7: Enable=0 tie-off --------------------------------
    begin : case7
      int bad7;
      bad7 = 0;
      repeat (30) @(negedge clk);
      if (off_rd_en !== 1'b0)  begin $display("FAIL off: rd_en=%b", off_rd_en);  bad7++; end
      if (off_out_v !== 1'b0)  begin $display("FAIL off: out_v=%b",  off_out_v);  bad7++; end
      if (off_busy  !== 1'b0)  begin $display("FAIL off: busy=%b",   off_busy);   bad7++; end
      if (off_done  !== 1'b0)  begin $display("FAIL off: done=%b",   off_done);   bad7++; end
      if (off_rd_m  !== 3'b000) begin $display("FAIL off: rd_m=%b",  off_rd_m);   bad7++; end
      if (off_rd_n  !== 3'b000) begin $display("FAIL off: rd_n=%b",  off_rd_n);   bad7++; end
      if (off_rd_k  !== 3'b000) begin $display("FAIL off: rd_k=%b",  off_rd_k);   bad7++; end
      if (off_out_m !== 3'b000) begin $display("FAIL off: out_m=%b", off_out_m);  bad7++; end
      if (off_out_n !== 3'b000) begin $display("FAIL off: out_n=%b", off_out_n);  bad7++; end
      if (off_out_d !== 32'h0)  begin $display("FAIL off: out_d=%h", off_out_d);  bad7++; end
      if (off_perf  !== 32'h0)  begin $display("FAIL off: perf=%h",  off_perf);   bad7++; end
      if (bad7 == 0) $display("CASE off   Enable=0 tie-off: all outputs 0  ok");
      else           errors += bad7;
    end

    // -------- final perf report: 9 tiles * 512 = 4608 ------------------
    // perf_ops_q accumulates MAT_OPS per completed tile across all runs.
    $display("perf_ops_o final = %0d (%0d tiles x %0d MACs)", perf, 9, MAT_OPS);
    if (perf !== 32'(9 * MAT_OPS)) begin
      $display("FAIL perf_ops final: got %0d exp %0d", perf, 9*MAT_OPS);
      errors++;
    end

    $display("--------------------------------------------------------");
    $display("tb_g6lc_apu_mathelper: checks=%0d errors=%0d", checks, errors);
    if (errors == 0)
      $display("PASS tb_g6lc_apu_mathelper cases=7 checks=%0d", checks);
    else
      $display("FAIL tb_g6lc_apu_mathelper cases=7 checks=%0d errors=%0d",
               checks, errors);
    $finish;
  end

endmodule

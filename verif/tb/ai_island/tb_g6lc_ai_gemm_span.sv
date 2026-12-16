// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Directed corner-case bench for g6lc_ai_gemm_span — per-job operand-residency
// span computation and A/C, B/C aliasing (disjoint) detection for GEMM.
//
// Model (hand-derived from the RTL):
//   pA=(m-1)*stride_a   pB=(n-1)*stride_b   pC=(m-1)*ldc        (32-bit products)
//   sA=pA+k_bytes       sB=pB+k_bytes       sC=(pC+n)<<2        (byte spans)
//   eX=base_X+sX        (AddrWidth+1; bit[AddrWidth]=carry)
//   disjoint_a = !carry(eA) && !carry(eC) && (pc>=eA || pa>=eC)
//   disjoint_b = !carry(eB) && !carry(eC) && (pc>=eB || pb>=eC)
// i.e. disjoint_x = "operand X's [base,base+span) is disjoint from C's".
// A carry out of the end sum forces the corresponding disjoint flag LOW
// (conservative aliasing) — wrap is never reported as disjoint.

`timescale 1ns/1ps

module tb_g6lc_ai_gemm_span;

  localparam int unsigned AW = 64;

  logic             clk_i, rst_ni, start_i;
  logic [31:0]      m_i, n_i, k_bytes_i;
  logic [31:0]      stride_a_i, stride_b_i, ldc_i;
  logic [AW-1:0]    pa_i, pb_i, pc_i;
  logic             valid_o, disjoint_a_o, disjoint_b_o;

  int unsigned errors, checks;

  g6lc_ai_gemm_span #(.AddrWidth(AW)) dut (
      .clk_i, .rst_ni, .start_i,
      .m_i, .n_i, .k_bytes_i, .stride_a_i, .stride_b_i, .ldc_i,
      .pa_i, .pb_i, .pc_i,
      .valid_o, .disjoint_a_o, .disjoint_b_o
  );

  initial clk_i = 0;
  always #5 clk_i = ~clk_i;

  // Drive one descriptor, wait for valid_o (DONE), compare disjoint flags.
  task automatic run_case(
      input string tag,
      input logic [31:0] m, input logic [31:0] n, input logic [31:0] kb,
      input logic [31:0] sa, input logic [31:0] sb, input logic [31:0] ldc,
      input logic [AW-1:0] pa, input logic [AW-1:0] pb, input logic [AW-1:0] pc,
      input bit exp_a, input bit exp_b);
    int cyc;
    begin
      @(negedge clk_i);
      start_i=1; m_i=m; n_i=n; k_bytes_i=kb;
      stride_a_i=sa; stride_b_i=sb; ldc_i=ldc;
      pa_i=pa; pb_i=pb; pc_i=pc;
      @(posedge clk_i); #1;
      start_i=0;
      cyc = 0;
      // First wait for valid_o to DROP (phase left DONE -> LAUNCH/COLLECT),
      // so a stale DONE from the previous case cannot satisfy the wait below.
      while (valid_o && cyc < 50) begin @(posedge clk_i); #1; cyc++; end
      // Then wait for a fresh valid_o (DONE) with a bounded timeout.
      while (!valid_o && cyc < 400) begin @(posedge clk_i); #1; cyc++; end
      checks++;
      if (cyc >= 400) begin
        errors++; $display("FAIL %s: valid_o never asserted (timeout)", tag);
      end else begin
        if (disjoint_a_o !== exp_a || disjoint_b_o !== exp_b) begin
          errors++;
          $display("FAIL %s: got a=%0d b=%0d want a=%0d b=%0d (cyc=%0d)",
                   tag, disjoint_a_o, disjoint_b_o, exp_a, exp_b, cyc);
        end else begin
          $display("ok   %s: a=%0d b=%0d (cyc=%0d)", tag, disjoint_a_o, disjoint_b_o, cyc);
        end
      end
      // return to IDLE/DONE for next start (start_i requires phase in IDLE|DONE)
      repeat (3) @(posedge clk_i); #1;
    end
  endtask

  initial begin
    errors = 0; checks = 0;
    start_i = 0; m_i=0; n_i=0; k_bytes_i=0;
    stride_a_i=0; stride_b_i=0; ldc_i=0; pa_i=0; pb_i=0; pc_i=0;
    rst_ni = 0;
    repeat (4) @(posedge clk_i); #1;
    rst_ni = 1;
    repeat (4) @(posedge clk_i); #1;

    // A: three separate buffers -> both disjoint
    //   pA=7*128=896 sA=960 eA=0x13C0 ; pB=7*256=1792 sB=1856 eB=0x2740
    //   pC=7*32=224 sC=(224+8)*4=928 eC=0x83A0
    run_case("A all-disjoint", 32'd8,32'd8,32'd64, 32'd128,32'd256,32'd32,
             64'h1000,64'h2000,64'h8000, 1'b1, 1'b1);

    // B: C base inside A's span -> A aliases C; B still disjoint
    //   pc=0x1200 in [0x1000,0x13C0); eC=0x1200+928=0x15A0; pb=0x2000>=eC -> b ok
    run_case("B A-overlaps-C", 32'd8,32'd8,32'd64, 32'd128,32'd256,32'd32,
             64'h1000,64'h2000,64'h1200, 1'b0, 1'b1);

    // C: A ends exactly at C base (adjacent) -> still disjoint (>= boundary)
    //   pc=0x13C0 == eA; eC=0x13C0+928=0x1780; pb=0x4000
    run_case("C adjacent-eq", 32'd8,32'd8,32'd64, 32'd128,32'd256,32'd32,
             64'h1000,64'h4000,64'h13C0, 1'b1, 1'b1);

    // D: B base inside C's span -> B aliases C; A disjoint
    //   pc=0x8000,pb=0x8100 in [0x8000,0x83A0); eB=0x8100+1856=0x8840
    run_case("D B-overlaps-C", 32'd8,32'd8,32'd64, 32'd128,32'd256,32'd32,
             64'h1000,64'h8100,64'h8000, 1'b1, 1'b0);

    // E: A end carries past 2^64 -> disjoint_a forced 0; B/C fine
    //   m=2 -> pA=1*0x1FC0=0x1FC0 sA=0x2000; pa=..F000 eA=..F000+0x2000 wraps
    run_case("E end-carry", 32'd2,32'd8,32'd64, 32'h1FC0,32'd256,32'd32,
             64'hFFFFFFFFFFFFF000,64'h2000,64'h8000, 1'b0, 1'b1);

    // F: degenerate m=1,n=1 -> zero products, minimal spans, all disjoint
    //   pA=pB=pC=0; sA=sB=8; sC=(0+1)*4=4
    run_case("F m1n1-min", 32'd1,32'd1,32'd8, 32'd16,32'd32,32'd8,
             64'h1000,64'h2000,64'h3000, 1'b1, 1'b1);

    // G: tiny spans, well-separated bases -> all disjoint
    //   m=n=4 kb=0: pA=pB=24 sA=sB=24; pC=12 sC=(12+4)*4=64
    run_case("G tiny-spans", 32'd4,32'd4,32'd0, 32'd8,32'd8,32'd4,
             64'h1000,64'h2000,64'h4000, 1'b1, 1'b1);

    // H: A and B overlap EACH OTHER but both are disjoint from C.
    //   The unit only guards C aliasing (C is the write target); input-input
    //   overlap is benign and must NOT clear the disjoint flags.
    //   pb=0x1008 sits inside A's [0x1000,0x13C0); C far at 0x8000.
    run_case("H AB-overlap-ok", 32'd8,32'd8,32'd64, 32'd128,32'd256,32'd32,
             64'h1000,64'h1008,64'h8000, 1'b1, 1'b1);

    $display("GEMM_SPAN checks=%0d errors=%0d", checks, errors);
    if (errors == 0) $display("PASS tb_g6lc_ai_gemm_span");
    else             $display("FAIL tb_g6lc_ai_gemm_span errors=%0d", errors);
    $finish;
  end

endmodule

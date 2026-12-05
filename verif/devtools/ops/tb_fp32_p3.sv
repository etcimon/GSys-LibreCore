// Functional miter: g6lc_ai_gemm_fp32_add (comb reference) vs
// g6lc_ai_gemm_fp32_add_p3 (pipelined). Finds the exact pipeline delay D
// then verifies bit-identical result_o === comb_result delayed by D.
`timescale 1ns/1ps
module tb_fp32_p3;
  logic clk = 0, rst_n = 0;
  logic [31:0] a_i, b_i;
  logic en = 1'b1;
  logic [36:0] res_comb, res_p3;
  always #5 clk = ~clk;

  g6lc_ai_gemm_fp32_add i_ref (.a_i(a_i), .b_i(b_i), .result_o(res_comb));
  g6lc_ai_gemm_fp32_add_p3 i_p3 (.clk_i(clk), .rst_ni(rst_n), .en_i(en),
                                 .a_i(a_i), .b_i(b_i), .result_o(res_p3));

  logic [36:0] comb_hist [0:7];
  int errcnt [1:6];
  int cyc = 0;
  always @(posedge clk) begin
    comb_hist[0] <= res_comb; comb_hist[1] <= comb_hist[0];
    comb_hist[2] <= comb_hist[1]; comb_hist[3] <= comb_hist[2];
    comb_hist[4] <= comb_hist[3]; comb_hist[5] <= comb_hist[4];
    comb_hist[6] <= comb_hist[5]; comb_hist[7] <= comb_hist[6];
  end

  logic [31:0] pat [0:15];
  initial begin
    pat[0]=32'h00000000; pat[1]=32'h80000000; pat[2]=32'h7f800000; pat[3]=32'hff800000;
    pat[4]=32'h7fc00000; pat[5]=32'h7fc00001; pat[6]=32'h7f800001; pat[7]=32'h00000001;
    pat[8]=32'h00800000; pat[9]=32'h807fffff; pat[10]=32'h3f800000; pat[11]=32'hbf800000;
    pat[12]=32'h7f7fffff; pat[13]=32'hff7fffff; pat[14]=32'h00400000; pat[15]=32'h7f000000;
    repeat (4) @(posedge clk);
    rst_n = 1'b1;
  end
  always @(posedge clk) begin
    if (cyc < 16) begin a_i = pat[cyc[3:0]]; b_i = pat[(cyc+5)&15]; end
    else begin a_i = $random; b_i = $random; end
    cyc <= cyc + 1;
  end

  integer d;
  always @(posedge clk) begin
    if (cyc > 60 && cyc < 30000) begin
      for (d = 1; d <= 6; d = d + 1)
        if (res_p3 !== comb_hist[d]) errcnt[d] = errcnt[d] + 1;
    end
    if (cyc == 30000) begin
      $display("errcnt[1..6]: %0d %0d %0d %0d %0d %0d", errcnt[1],errcnt[2],errcnt[3],errcnt[4],errcnt[5],errcnt[6]);
      // find clean delay
      for (d = 1; d <= 6; d = d + 1)
        if (errcnt[d] == 0) $display("CLEAN DELAY D=%0d (bit-identical)", d);
      $finish;
    end
  end
endmodule

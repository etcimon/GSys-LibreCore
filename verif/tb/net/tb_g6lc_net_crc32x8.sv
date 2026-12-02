// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps

module tb_g6lc_net_crc32x8;
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  logic start = 1'b0;
  logic valid = 1'b0;
  logic [63:0] data = '0;
  logic [3:0] len = '0;
  logic [31:0] crc, fcs;

  always #5 clk = ~clk;

  g6lc_net_crc32x8 dut (
    .clk_i(clk), .rst_ni(rst_n), .start_i(start), .valid_i(valid),
    .data_i(data), .len_i(len), .crc_o(crc), .fcs_o(fcs)
  );

  function automatic logic [31:0] ref_crc8(input logic [31:0] c_in,
                                           input logic [7:0] d);
    logic [31:0] c;
    logic fb;
    begin
      c = c_in;
      for (int i = 0; i < 8; i++) begin
        fb = c[0] ^ d[i];
        c = {1'b0, c[31:1]};
        if (fb) c = c ^ 32'hEDB8_8320;
      end
      return c;
    end
  endfunction

  task automatic drive_beat(input logic [63:0] value, input logic [3:0] n);
    begin
      @(negedge clk);
      data = value;
      len = n;
      valid = 1'b1;
      @(negedge clk);
      valid = 1'b0;
    end
  endtask

  integer errors = 0;
  reg [31:0] refcrc;
  reg [63:0] beat;
  integer pos, n, b;

  task automatic run_frame(input integer nbytes, input integer seed);
    begin
      refcrc = 32'hFFFF_FFFF;
      @(negedge clk);
      start = 1'b1;
      @(negedge clk);
      start = 1'b0;
      pos = 0;
      while (pos < nbytes) begin
        n = (nbytes - pos) >= 8 ? 8 : (nbytes - pos);
        beat = 64'h0;
        for (b = 0; b < n; b++) begin
          beat[b*8 +: 8] = 8'((pos + b) * 8'h29 + (seed & 255) + 8'h13);
          refcrc = ref_crc8(refcrc, beat[b*8 +: 8]);
        end
        drive_beat(beat, 4'(n));
        pos = pos + n;
      end
      @(posedge clk);
      #1;
      if (crc !== refcrc) begin
        $display("FAIL crcx8 len=%0d seed=%0d got=%h exp=%h", nbytes, seed, crc, refcrc);
        errors = errors + 1;
      end
      if (fcs !== ~refcrc) begin
        $display("FAIL fcsx8 len=%0d got=%h exp=%h", nbytes, fcs, ~refcrc);
        errors = errors + 1;
      end
    end
  endtask

  initial begin
    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    repeat (2) @(negedge clk);
    for (int l = 1; l <= 33; l++) run_frame(l, l * 7);
    run_frame(60, 8'h41);
    run_frame(512, 8'h93);
    if (errors != 0) begin
      $display("FAIL tb_g6lc_net_crc32x8 errors=%0d", errors);
      $finish(1);
    end
    $display("PASS tb_g6lc_net_crc32x8");
    $finish(0);
  end
endmodule

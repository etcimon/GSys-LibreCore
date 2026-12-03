// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps

module tb_g6lc_net_csum16x8;
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  logic valid = 1'b0, first = 1'b0, last = 1'b0;
  logic [63:0] data = '0;
  logic [3:0] len = '0;
  logic [15:0] sum, checksum;
  logic done;
  integer errors = 0;

  g6lc_net_csum16x8 dut (
    .clk_i(clk), .rst_ni(rst_n), .valid_i(valid), .first_i(first), .last_i(last),
    .data_i(data), .len_i(len), .sum_o(sum), .checksum_o(checksum), .done_o(done)
  );

  task automatic beat(input logic [63:0] d, input logic [3:0] l,
                      input logic f, input logic e);
    begin
      @(negedge clk);
      valid = 1'b1; data = d; len = l; first = f; last = e;
      @(negedge clk);
      valid = 1'b0; first = 1'b0; last = 1'b0;
    end
  endtask

  task automatic check(input logic [15:0] exp_sum, input logic [15:0] exp_chk,
                       input string name);
    begin
      wait(done);
      @(negedge clk);
      if (sum !== exp_sum || checksum !== exp_chk) begin
        $display("ERROR %s sum=%04x exp=%04x chk=%04x exp=%04x", name, sum, exp_sum, checksum, exp_chk);
        errors++;
      end
    end
  endtask

  initial begin
    repeat (3) @(posedge clk);
    rst_n = 1'b1;
    repeat (2) @(posedge clk);

    // IPv4 header bytes 45 00 00 54 a6 f2 40 00 40 06 00 00 c0 a8 00 01 c0 a8 00 c7.
    // With the checksum field zero the raw sum is ee66 and the checksum is 1199.
    beat(64'h0040f2a654000045, 4'd8, 1'b1, 1'b0);
    beat(64'h0100a8c000000640, 4'd8, 1'b0, 1'b0);
    beat(64'h00000000c700a8c0, 4'd4, 1'b0, 1'b1);
    check(16'hee66, 16'h1199, "ipv4");

    // Bytes 00..0e split 5/8/2, forcing byte pairing to cross an odd beat.
    beat(64'h0000000403020100, 4'd5, 1'b1, 1'b0);
    beat(64'h0c0b0a0908070605, 4'd8, 1'b0, 1'b0);
    beat(64'h0000000000000e0d, 4'd2, 1'b0, 1'b1);
    check(16'h3831, 16'hc7ce, "odd-split");

    // A lone byte is the high half of a zero-padded checksum word.
    beat(64'h0000000000000001, 4'd1, 1'b1, 1'b1);
    check(16'h0100, 16'hfeff, "single");

    if (errors == 0) $display("PASS tb_g6lc_net_csum16x8");
    else $display("FAIL tb_g6lc_net_csum16x8 errors=%0d", errors);
    $finish(errors != 0);
  end
endmodule

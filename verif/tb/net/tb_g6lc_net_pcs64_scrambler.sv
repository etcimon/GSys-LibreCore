// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps

module tb_g6lc_net_pcs64_scrambler;
  logic clk = 1'b0;
  logic rst_n;
  always #5 clk = ~clk;

  logic [63:0] tx_in;
  logic [1:0]  hdr_in;
  logic [63:0] scr_data;
  logic [1:0]  scr_hdr;
  logic [63:0] rx_out;
  logic [1:0]  rx_hdr;
  logic [63:0] rx_misaligned_out;
  integer errors = 0;

  g6lc_net_pcs64_scrambler #(.Descramble(1'b0)) tx_scr (
    .clk_i(clk), .rst_ni(rst_n), .data_i(tx_in), .hdr_i(hdr_in), .en_i(1'b1),
    .data_o(scr_data), .hdr_o(scr_hdr)
  );

  g6lc_net_pcs64_scrambler #(.Descramble(1'b1)) rx_scr (
    .clk_i(clk), .rst_ni(rst_n), .data_i(scr_data), .hdr_i(scr_hdr), .en_i(1'b1),
    .data_o(rx_out), .hdr_o(rx_hdr)
  );

  g6lc_net_pcs64_scrambler #(
    .Descramble(1'b1), .ResetState(58'h155555555555555)
  ) rx_scr_misaligned (
    .clk_i(clk), .rst_ni(rst_n), .data_i(scr_data), .hdr_i(scr_hdr), .en_i(1'b1),
    .data_o(rx_misaligned_out), .hdr_o()
  );

  task automatic send_block(input logic [63:0] data, input logic [1:0] hdr,
                            input logic [63:0] exp_scr, input bit check_vector,
                            input integer block_idx);
    logic [63:0] exp_roundtrip;
    begin
      exp_roundtrip = data;
      @(negedge clk);
      tx_in = data;
      hdr_in = hdr;
      @(posedge clk); #1;
      if (check_vector && scr_data !== exp_scr) begin
        $display("ERROR scramble vector got=%h exp=%h", scr_data, exp_scr);
        errors = errors + 1;
      end
      if (scr_hdr !== hdr) begin
        $display("ERROR hdr bypass got=%b exp=%b", scr_hdr, hdr);
        errors = errors + 1;
      end
      if (scr_data === data && data !== 64'h0) begin
        $display("ERROR scrambler left nonzero block unchanged data=%h", data);
        errors = errors + 1;
      end
      @(posedge clk); #1;
      if (rx_out !== exp_roundtrip || rx_hdr !== hdr) begin
        $display("ERROR roundtrip block %0d data=%h/%b got=%h/%b", block_idx, data, hdr, rx_out, rx_hdr);
        errors = errors + 1;
      end
      if (block_idx >= 1 && rx_misaligned_out !== exp_roundtrip) begin
        $display("ERROR self-sync convergence block %0d data=%h got=%h", block_idx, data, rx_misaligned_out);
        errors = errors + 1;
      end
    end
  endtask

  initial begin
    rst_n = 1'b1;
    #1 rst_n = 1'b0;
    tx_in = 64'h000000000000001e;
    hdr_in = 2'b01;
    repeat (4) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    @(posedge clk); #1;
    if (scr_data !== 64'h7bfff0800000001e || scr_hdr !== 2'b01) begin
      $display("ERROR scramble vector got=%h/%b exp=%h/%b", scr_data, scr_hdr, 64'h7bfff0800000001e, 2'b01);
      errors = errors + 1;
    end

    @(negedge clk);
    tx_in = 64'hd555555555555578;
    hdr_in = 2'b01;
    @(posedge clk); #1;
    if (scr_data !== 64'h623016aaaaad1578 || scr_hdr !== 2'b01) begin
      $display("ERROR ieee start scramble vector got=%h/%b exp=%h/%b", scr_data, scr_hdr, 64'h623016aaaaad1578, 2'b01);
      errors = errors + 1;
    end

    send_block(64'hff00aa55deadbeef, 2'b01, 64'h0, 1'b0, 1);
    send_block(64'h55aa33cc0ff01e2d, 2'b10, 64'h0, 1'b0, 2);
    send_block(64'h0000000000000000, 2'b01, 64'h0, 1'b0, 3);

    repeat (3) @(posedge clk);
    if (errors == 0) $display("PASS tb_g6lc_net_pcs64_scrambler");
    else $display("FAIL tb_g6lc_net_pcs64_scrambler errors=%0d", errors);
    $finish;
  end
endmodule

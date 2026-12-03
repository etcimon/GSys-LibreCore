// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps

module tb_g6lc_net_pcs64_gearbox_tx;
  logic blk_clk = 1'b0;
  logic pma_clk = 1'b0;
  logic rst_n = 1'b0;
  always #33 blk_clk = ~blk_clk;
  always #8 pma_clk = ~pma_clk;

  logic [63:0] payload = '0;
  logic [1:0] hdr = 2'b01;
  logic valid = 1'b0;
  logic ready, overflow;
  logic [15:0] pma_data;
  logic pma_valid, underflow;
  integer errors = 0;
  integer out_idx = 0;
  integer block_idx = 0;

  g6lc_net_pcs64_gearbox_tx dut (
    .blk_clk_i(blk_clk), .blk_rst_ni(rst_n),
    .payload_i(payload), .hdr_i(hdr), .valid_i(valid), .ready_o(ready), .overflow_o(overflow),
    .pma_clk_i(pma_clk), .pma_rst_ni(rst_n),
    .pma_data_o(pma_data), .pma_valid_o(pma_valid), .underflow_o(underflow)
  );

  function automatic logic [63:0] block_data(input integer idx);
    begin
      unique case (idx & 3)
        0: block_data = 64'h7bfff0800000001e;
        1: block_data = 64'h623016aaaaad1578;
        2: block_data = 64'hdeadbeefcafe1234;
        default: block_data = 64'h0123456789abcdef;
      endcase
    end
  endfunction

  function automatic logic [1:0] block_hdr(input integer idx);
    begin
      block_hdr = (idx & 2) ? 2'b10 : 2'b01;
    end
  endfunction

  function automatic logic [15:0] exp_word(input integer idx);
    begin
      unique case (idx)
        0: exp_word = 16'h0079;  1: exp_word = 16'h0000;
        2: exp_word = 16'hc200;  3: exp_word = 16'hefff;
        4: exp_word = 16'h5785;  5: exp_word = 16'haad1;
        6: exp_word = 16'h6aaa;  7: exp_word = 16'h2301;
        8: exp_word = 16'h8d26;  9: exp_word = 16'hbf84;
        10: exp_word = 16'hbbf2; 11: exp_word = 16'hab6f;
        12: exp_word = 16'hefb7; 13: exp_word = 16'habcd;
        14: exp_word = 16'h6789; 15: exp_word = 16'h2345;
        16: exp_word = 16'h7901; 17: exp_word = 16'h0000;
        18: exp_word = 16'h0000; 19: exp_word = 16'hffc2;
        20: exp_word = 16'h85ef; 21: exp_word = 16'hd157;
        22: exp_word = 16'haaaa; default: exp_word = 16'h016a;
      endcase
    end
  endfunction

  always @(posedge pma_clk) begin
    if (rst_n && pma_valid) begin
      if (out_idx < 24 && pma_data !== exp_word(out_idx)) begin
        $display("ERROR gearbox word %0d got=%h exp=%h", out_idx, pma_data, exp_word(out_idx));
        errors = errors + 1;
      end
      out_idx = out_idx + 1;
    end
  end

  initial begin
    repeat (5) @(posedge blk_clk);
    @(negedge blk_clk);
    rst_n = 1'b1;
    valid = 1'b1;
    payload = block_data(0);
    hdr = block_hdr(0);
    forever begin
      @(negedge blk_clk);
      block_idx = block_idx + 1;
      payload = block_data(block_idx);
      hdr = block_hdr(block_idx);
    end
  end

  initial begin
    wait (out_idx >= 24);
    repeat (4) @(posedge pma_clk);
    if (overflow) begin
      $display("ERROR gearbox tx overflow");
      errors = errors + 1;
    end
    if (underflow) begin
      $display("ERROR gearbox tx underflow");
      errors = errors + 1;
    end
    if (errors == 0) $display("PASS tb_g6lc_net_pcs64_gearbox_tx");
    else $display("FAIL tb_g6lc_net_pcs64_gearbox_tx errors=%0d out=%0d", errors, out_idx);
    $finish(errors != 0);
  end

  initial begin
    #20000;
    $display("FAIL tb_g6lc_net_pcs64_gearbox_tx timeout out=%0d", out_idx);
    $finish(1);
  end
endmodule

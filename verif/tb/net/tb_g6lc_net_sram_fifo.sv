// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Etienne Cimon
`timescale 1ns/1ps
module tb_g6lc_net_sram_fifo;
  logic clk = 0;
  logic rst_n = 0;
  always #5 clk = ~clk;

  logic push_valid, push_ready, pop_valid, pop_ready;
  logic [63:0] push_data, pop_data;
  logic [4:0] level;

  g6lc_net_sram_fifo #(.Depth(16), .DataWidth(64)) dut (
    .clk_i(clk), .rst_ni(rst_n),
    .push_valid_i(push_valid), .push_ready_o(push_ready), .push_data_i(push_data),
    .pop_valid_o(pop_valid), .pop_ready_i(pop_ready), .pop_data_o(pop_data),
    .level_o(level)
  );

  task tick; begin @(negedge clk); @(posedge clk); #1; end endtask
  task push(input logic [63:0] data);
    begin
      @(negedge clk); push_valid = 1; push_data = data;
      @(posedge clk); #1;
      if (!push_ready) begin $display("FAIL push not ready"); $finish; end
      @(negedge clk); push_valid = 0; push_data = 0;
    end
  endtask

  integer i;
  logic [63:0] expmem [0:63];

  initial begin
    push_valid = 0; pop_ready = 0; push_data = 0;
    repeat (3) @(posedge clk);
    rst_n = 1;
    repeat (2) @(posedge clk);

    // Single-entry write/read synchronization.
    push(64'h1122_3344_5566_7788);
    repeat (2) begin
      @(negedge clk);
      if (!pop_valid) begin @(negedge clk); end
    end
    @(negedge clk);
    if (!pop_valid || pop_data != 64'h1122_3344_5566_7788) begin
      $display("FAIL single pop valid=%0b data=%h", pop_valid, pop_data); $finish;
    end
    pop_ready = 1;
    @(posedge clk); #1;
    @(negedge clk); pop_ready = 0;
    if (level != 0) begin $display("FAIL level after single pop %0d", level); $finish; end

    // Back-to-back pops must not bubble once readahead is established.
    for (i = 0; i < 8; i++) begin
      expmem[i] = 64'h1000 + i;
      push(expmem[i]);
    end
    @(negedge clk);
    if (!pop_valid) @(negedge clk);
    pop_ready = 1;
    for (i = 0; i < 8; i++) begin
      if (!pop_valid || pop_data != expmem[i]) begin
        $display("FAIL continuous pop %0d valid=%0b data=%h expmem=%h", i, pop_valid, pop_data, expmem[i]); $finish;
      end
      @(posedge clk); #1;
      @(negedge clk);
    end
    pop_ready = 0;
    if (level != 0) begin $display("FAIL level after continuous drain %0d", level); $finish; end

    // Fill completely and drain in order.
    @(negedge clk); push_valid = 1;
    for (i = 0; i < 16; i++) begin
      push_data = 64'h2000 + i;
      if (!push_ready) begin $display("FAIL fill not ready at %0d", i); $finish; end
      @(posedge clk); #1;
      @(negedge clk);
    end
    push_valid = 0;
    if (level != 16) begin $display("FAIL full level %0d", level); $finish; end
    if (!pop_valid) @(negedge clk);
    pop_ready = 1;
    for (i = 0; i < 16; i++) begin
      if (!pop_valid || pop_data != 64'h2000 + i) begin
        $display("FAIL full drain %0d valid=%0b data=%h", i, pop_valid, pop_data); $finish;
      end
      @(posedge clk); #1;
      @(negedge clk);
    end
    pop_ready = 0;
    if (level != 0) begin $display("FAIL final level %0d", level); $finish; end

    $display("PASS tb_g6lc_net_sram_fifo");
    $finish;
  end
endmodule

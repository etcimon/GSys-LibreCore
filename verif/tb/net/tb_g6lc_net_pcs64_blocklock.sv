// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps

module tb_g6lc_net_pcs64_blocklock;
  logic clk = 1'b0;
  logic rst_n;
  always #5 clk = ~clk;

  logic [1:0] hdr = 2'b00;
  logic lock, slip;
  logic [6:0] invcnt;
  integer errors = 0;
  integer i;

  g6lc_net_pcs64_blocklock dut (
    .clk_i(clk), .rst_ni(rst_n), .hdr_i(hdr), .test_en_i(1'b1),
    .block_lock_o(lock), .slip_o(slip), .invalid_window_count_o(invcnt)
  );

  task automatic step(input logic [1:0] value);
    begin
      @(negedge clk);
      hdr = value;
      @(posedge clk); #1;
    end
  endtask

  initial begin
    rst_n = 1'b1;
    #1 rst_n = 1'b0;
    repeat (4) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    for (i = 0; i < 20; i++) step(2'b01);
    if (lock) begin
      $display("ERROR lock asserted before reset acquisition sequence");
      errors = errors + 1;
    end

    // A single invalid header must restart the 64-consecutive-valid count.
    step(2'b00);
    for (i = 0; i < 63; i++) step(2'b01);
    if (lock) begin
      $display("ERROR lock asserted after only 63 replacement valid headers");
      errors = errors + 1;
    end
    step(2'b01);
    if (!lock) begin
      $display("ERROR lock missing after 64 consecutive valid headers");
      errors = errors + 1;
    end

    // Isolated invalid headers are tolerated while locked.
    for (i = 0; i < 15; i++) begin
      step(2'b11);
      step(2'b01);
      if (!lock) begin
        $display("ERROR lock lost on isolated invalid pair %0d", i);
        errors = errors + 1;
      end
    end

    // Sixteen invalid headers inside the sliding window must drop lock and
    // request a slip. The preceding loop already left fifteen invalid bits in
    // the 64-header window, so one further invalid header crosses the limit.
    if (!lock) begin
      $display("ERROR precondition lock missing before unlock test");
      errors = errors + 1;
    end
    step(2'b00);
    if (lock || !slip) begin
      $display("ERROR unlock/slip missing lock=%b slip=%b inv=%0d", lock, slip, invcnt);
      errors = errors + 1;
    end

    // Reacquire after the unlock.
    for (i = 0; i < 64; i++) step(2'b10);
    if (!lock) begin
      $display("ERROR lock did not reacquire after 64 valid headers");
      errors = errors + 1;
    end

    if (errors == 0) $display("PASS tb_g6lc_net_pcs64_blocklock");
    else $display("FAIL tb_g6lc_net_pcs64_blocklock errors=%0d", errors);
    $finish(errors != 0);
  end
endmodule

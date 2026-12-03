// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps

module tb_g6lc_net_pcs64_bermon;
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;
  logic [1:0] hdr = 2'b01;
  logic lock = 1'b0;
  logic hi;
  logic ten = 1'b0;
  logic [5:0] inv;
  logic [15:0] win;
  integer errors = 0;

  g6lc_net_pcs64_bermon #(
    .WindowBlocks(8), .HiBerThreshold(3)
  ) dut (
    .clk_i(clk), .rst_ni(rst_n), .hdr_i(hdr),
    .block_lock_i(lock), .test_en_i(ten), .hi_ber_o(hi), .invalid_count_o(inv), .window_count_o(win)
  );

  task automatic step(input logic [1:0] h);
    begin
      @(negedge clk); hdr = h;
      @(posedge clk); #1;
    end
  endtask

  initial begin
    repeat (3) @(posedge clk);
    @(negedge clk); rst_n = 1'b1; ten = 1'b1;

    // Errors before block lock are outside the BER measurement window.
    lock = 1'b0;
    step(2'b00); step(2'b11);
    if (hi || inv != 0) begin
      $display("ERROR pre-lock ber state hi=%b inv=%0d", hi, inv);
      errors = errors + 1;
    end

    // The first posedge after this negedge is block one of the measurement
    // window. Seven subsequent steps complete the scaled eight-block window.
    @(negedge clk); lock = 1'b1; hdr = 2'b01;
    step(2'b00); step(2'b01); step(2'b11); step(2'b10);
    if (hi) begin
      $display("ERROR early hi_ber inv=%0d", inv);
      errors = errors + 1;
    end
    step(2'b01); step(2'b10); step(2'b01);
    if (hi || inv != 0 || win != 0) begin
      $display("ERROR clean window completion hi=%b inv=%0d win=%0d", hi, inv, win);
      errors = errors + 1;
    end

    // Three invalid headers assert hi_ber immediately in this scaled test.
    step(2'b00); step(2'b01); step(2'b11); step(2'b10); step(2'b00);
    if (!hi) begin
      $display("ERROR hi_ber missing after threshold inv=%0d", inv);
      errors = errors + 1;
    end

    // It is sticky through the rest of the bad window. Three more valid
    // headers complete that eight-block window.
    step(2'b01); step(2'b01); step(2'b01);
    if (!hi) begin
      $display("ERROR hi_ber not sticky through bad window");
      errors = errors + 1;
    end

    // A complete following inside-budget window is required before recovery.
    step(2'b01); step(2'b01); step(2'b01); step(2'b01);
    if (!hi) begin
      $display("ERROR hi_ber cleared before complete clean window");
      errors = errors + 1;
    end
    step(2'b01); step(2'b01); step(2'b01); step(2'b01);
    if (hi) begin
      $display("ERROR hi_ber survived complete clean window");
      errors = errors + 1;
    end

    if (errors == 0) $display("PASS tb_g6lc_net_pcs64_bermon");
    else $display("FAIL tb_g6lc_net_pcs64_bermon errors=%0d", errors);
    $finish(errors != 0);
  end

endmodule

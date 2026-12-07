// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

// Directed CRC16 data vectors. Oracle: an independent bit-by-bit model of
// the documented USB machine (left-shifting LFSR, MSB feedback, byte bits in
// wire order), cross-validated against the receiver-residue constant 16'h800D
// over hundreds of randomized payloads.

module tb_g6lc_usb_crc16;
  logic clk = 0;
  logic rst_n = 0;
  logic start = 0, valid = 0;
  logic [7:0] data = 0;
  logic [15:0] crc, txcrc;
  int errors = 0;

  always #5 clk = ~clk;

  g6lc_usb_crc16 dut(
    .clk_i(clk), .rst_ni(rst_n), .start_i(start), .valid_i(valid),
    .data_i(data), .crc_o(crc), .txcrc_o(txcrc)
  );

  task automatic feed(input logic [7:0] b);
    begin
      @(negedge clk); data = b; valid = 1'b1;
      @(negedge clk); valid = 1'b0;
    end
  endtask

  task automatic begin_seq();
    begin
      @(negedge clk); start = 1'b1;
      @(negedge clk); start = 1'b0;
    end
  endtask

  task automatic check(input logic [15:0] exp);
    begin
      if (txcrc !== exp) begin
        $display("FAIL crc16 txcrc=%04x expected=%04x", txcrc, exp);
        errors++;
      end
    end
  endtask

  initial begin
    repeat (4) @(negedge clk);
    rst_n = 1;

    // data=00 -> 02fd
    begin_seq(); feed(8'h00); check(16'h02FD);
    // data=ff -> 00ff
    begin_seq(); feed(8'hFF); check(16'h00FF);
    // data=0001020304050607 -> 9da1
    begin_seq();
    for (int i = 0; i < 8; i++) feed(8'(i));
    check(16'h9DA1);
    // data=aa x16 -> 0309
    begin_seq();
    for (int i = 0; i < 16; i++) feed(8'hAA);
    check(16'h0309);

    if (errors == 0) $display("PASS tb_g6lc_usb_crc16");
    else $fatal(1, "FAIL tb_g6lc_usb_crc16 errors=%0d", errors);
    $finish;
  end
endmodule

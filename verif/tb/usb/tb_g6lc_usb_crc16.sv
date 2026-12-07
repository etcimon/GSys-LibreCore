// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

// Directed CRC16 data vectors. Oracle: an independent bit-by-bit long-division
// model matching the published CRC-16/USB catalog check value 0xB4C8 for the
// string "123456789".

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

    // data=00 -> bf40
    begin_seq(); feed(8'h00); check(16'hBF40);
    // data=ff -> ff00
    begin_seq(); feed(8'hFF); check(16'hFF00);
    // data=0001020304050607 -> 85b9
    begin_seq();
    for (int i = 0; i < 8; i++) feed(8'(i));
    check(16'h85B9);
    // data=aa x16 -> 90c0
    begin_seq();
    for (int i = 0; i < 16; i++) feed(8'hAA);
    check(16'h90C0);
    // data=c33c69960180fe7f -> 024f
    begin_seq();
    feed(8'hC3); feed(8'h3C); feed(8'h69); feed(8'h96);
    feed(8'h01); feed(8'h80); feed(8'hFE); feed(8'h7F);
    check(16'h024F);

    if (errors == 0) $display("PASS tb_g6lc_usb_crc16");
    else $fatal(1, "FAIL tb_g6lc_usb_crc16 errors=%0d", errors);
    $finish;
  end
endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

// Directed CRC32 data vectors. Oracle: an independent bit-by-bit long-division
// model matching the published CRC-32/ISO-HDLC catalog check value 0xCBF43926
// for the string "123456789".

module tb_g6lc_usb_crc32;
  logic clk = 0;
  logic rst_n = 0;
  logic start = 0, valid = 0;
  logic [7:0] data = 0;
  logic [31:0] crc, txcrc;
  int errors = 0;

  always #5 clk = ~clk;

  g6lc_usb_crc32 dut(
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

  task automatic check(input logic [31:0] exp);
    begin
      if (txcrc !== exp) begin
        $display("FAIL crc32 txcrc=%08x expected=%08x", txcrc, exp);
        errors++;
      end
    end
  endtask

  initial begin
    repeat (4) @(negedge clk);
    rst_n = 1;

    // data=00 -> d202ef8d
    begin_seq(); feed(8'h00); check(32'hD202_EF8D);
    // data=0001020304050607 -> 88aa689f
    begin_seq();
    for (int i = 0; i < 8; i++) feed(8'(i));
    check(32'h88AA_689F);
    // data=aa x16 -> c79b40e0
    begin_seq();
    for (int i = 0; i < 16; i++) feed(8'hAA);
    check(32'hC79B_40E0);
    // data=112233445566778899aabbcc -> d177f7fd
    begin_seq();
    feed(8'h11); feed(8'h22); feed(8'h33); feed(8'h44);
    feed(8'h55); feed(8'h66); feed(8'h77); feed(8'h88);
    feed(8'h99); feed(8'hAA); feed(8'hBB); feed(8'hCC);
    check(32'hD177_F7FD);

    if (errors == 0) $display("PASS tb_g6lc_usb_crc32");
    else $fatal(1, "FAIL tb_g6lc_usb_crc32 errors=%0d", errors);
    $finish;
  end
endmodule

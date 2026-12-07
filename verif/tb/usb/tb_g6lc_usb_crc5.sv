// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

// Directed CRC5 token vectors, including the USB 2.0 specification's own
// worked example. Oracle: an independent bit-by-bit model of the documented
// USB machine (left-shifting LFSR, MSB feedback, bits in wire order),
// cross-validated against the receiver-residue constant 5'b01100 over
// hundreds of randomized tokens; vectors below are the complemented
// transmit form over the 11 token bits (addr[6:0], endp[3:0]).

module tb_g6lc_usb_crc5;
  logic clk = 0;
  logic rst_n = 0;
  logic start = 0, valid = 0, bitin = 0;
  logic [4:0] crc, txcrc;
  int errors = 0;

  always #5 clk = ~clk;

  g6lc_usb_crc5 dut(
    .clk_i(clk), .rst_ni(rst_n), .start_i(start), .valid_i(valid),
    .bit_i(bitin), .crc_o(crc), .txcrc_o(txcrc)
  );

  task automatic check_token(input logic [6:0] addr, input logic [3:0] endp, input logic [4:0] exp);
    logic [10:0] tok;
    begin
      tok = {endp, addr};
      @(negedge clk); start = 1'b1;
      @(negedge clk); start = 1'b0;
      for (int i = 0; i < 11; i++) begin
        bitin = tok[i];
        valid = 1'b1;
        @(negedge clk);
      end
      valid = 1'b0;
      if (txcrc !== exp) begin
        $display("FAIL crc5 addr=%02x endp=%x txcrc=%02x expected=%02x",
                 addr, endp, txcrc, exp);
        errors++;
      end
    end
  endtask

  initial begin
    repeat (4) @(negedge clk);
    rst_n = 1;
    // USB 2.0 spec worked example: addr 0x15 endp 0xE -> CRC5 0x17
    check_token(7'h15, 4'hE, 5'h17);
    check_token(7'h00, 4'h0, 5'h08);
    check_token(7'h01, 4'h0, 5'h17);
    check_token(7'h3A, 4'h5, 5'h0A);
    check_token(7'h7F, 4'hF, 5'h02);
    check_token(7'h55, 4'hA, 5'h07);
    if (errors == 0) $display("PASS tb_g6lc_usb_crc5");
    else $fatal(1, "FAIL tb_g6lc_usb_crc5 errors=%0d", errors);
    $finish;
  end
endmodule

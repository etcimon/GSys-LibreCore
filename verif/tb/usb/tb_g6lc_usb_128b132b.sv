// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

// 128b/132b framing bench: round-trip identity for data and control
// blocks, header bit layout against the published framing, single-bit
// header error correction in every position, double-bit error detection.

module tb_g6lc_usb_128b132b;
  logic clk = 0;
  logic rst_n = 0;
  int errors = 0;

  logic en = 0;
  logic [127:0] payload = 0;
  logic ctrl = 0;
  logic [131:0] blk;
  logic enc_valid;

  logic [131:0] rxblk = 0;
  logic [127:0] decpayload;
  logic dec_ctrl, dec_corrected, dec_err, dec_valid;

  always #5 clk = ~clk;

  g6lc_usb_128b132b_enc enc(
    .en_i(en), .payload_i(payload), .ctrl_i(ctrl),
    .block_o(blk), .valid_o(enc_valid)
  );

  g6lc_usb_128b132b_dec dec(
    .en_i(en), .block_i(rxblk),
    .payload_o(decpayload), .ctrl_o(dec_ctrl),
    .corrected_o(dec_corrected), .err_o(dec_err), .valid_o(dec_valid)
  );

  task automatic check_roundtrip(input logic [127:0] p, input logic c);
    begin
      @(negedge clk);
      payload = p;
      ctrl = c;
      en = 1'b1;
      #1 rxblk = blk;
      @(negedge clk);
      #1;
      if (dec_err) begin
        $display("FAIL roundtrip err payload=%h ctrl=%0d", p, c);
        errors++;
      end
      if (dec_corrected) begin
        $display("FAIL roundtrip spurious correction payload=%h ctrl=%0d", p, c);
        errors++;
      end
      if (decpayload !== p || dec_ctrl !== c) begin
        $display("FAIL roundtrip mismatch got=%h ctrl=%0d exp=%h ctrl=%0d",
                 decpayload, dec_ctrl, p, c);
        errors++;
      end
      en = 1'b0;
    end
  endtask

  initial begin
    repeat (4) @(negedge clk);
    rst_n = 1;
    repeat (2) @(negedge clk);

    // ----------------------------------------------------------
    // Header layout: data block header is 0011, control is 1100,
    // in the low nibble of the block.
    // ----------------------------------------------------------
    @(negedge clk);
    payload = 128'hDEAD_BEEF;
    ctrl = 1'b0;
    en = 1'b1;
    #1;
    if (blk[3:0] !== 4'b0011) begin
      $display("FAIL data block header=%b expected=0011", blk[3:0]);
      errors++;
    end
    if (blk[131:4] !== 128'hDEAD_BEEF) begin
      $display("FAIL payload placement");
      errors++;
    end
    ctrl = 1'b1;
    #1;
    if (blk[3:0] !== 4'b1100) begin
      $display("FAIL control block header=%b expected=1100", blk[3:0]);
      errors++;
    end
    en = 1'b0;

    // ----------------------------------------------------------
    // Round trips.
    // ----------------------------------------------------------
    check_roundtrip(128'h0, 1'b0);
    check_roundtrip(128'hFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF, 1'b0);
    check_roundtrip(128'h0123_4567_89AB_CDEF_0123_4567_89AB_CDEF, 1'b0);
    check_roundtrip(128'hFEED_FACE_CAFE_BABE_1122_3344_5566_7788, 1'b1);

    // ----------------------------------------------------------
    // Single-bit header correction in every position, both types.
    // ----------------------------------------------------------
    for (int c = 0; c < 2; c++) begin
      for (int b = 0; b < 4; b++) begin
        @(negedge clk);
        payload = 128'hAA55_AA55_AA55_AA55_AA55_AA55_AA55_AA55;
        ctrl = c[0];
        en = 1'b1;
        #1 rxblk = blk ^ (132'h1 << b);
        @(negedge clk);
        #1;
        if (dec_err) begin
          $display("FAIL single-bit hdr err bit=%0d ctrl=%0d flagged error", b, c);
          errors++;
        end
        if (!dec_corrected) begin
          $display("FAIL single-bit hdr err bit=%0d ctrl=%0d not corrected", b, c);
          errors++;
        end
        if (dec_ctrl !== c[0]) begin
          $display("FAIL single-bit hdr err bit=%0d wrong class", b);
          errors++;
        end
        if (decpayload !== 128'hAA55_AA55_AA55_AA55_AA55_AA55_AA55_AA55) begin
          $display("FAIL single-bit hdr err bit=%0d payload corrupted", b);
          errors++;
        end
        en = 1'b0;
      end
    end

    // ----------------------------------------------------------
    // Double-bit header corruption must be flagged.
    // ----------------------------------------------------------
    @(negedge clk);
    payload = 128'h0;
    ctrl = 1'b0;
    en = 1'b1;
    #1 rxblk = blk ^ (132'h1 << 0) ^ (132'h1 << 1);
    @(negedge clk);
    #1;
    if (!dec_err) begin
      $display("FAIL double-bit hdr err not detected");
      errors++;
    end
    en = 1'b0;

    if (errors == 0) $display("PASS tb_g6lc_usb_128b132b");
    else $fatal(1, "FAIL tb_g6lc_usb_128b132b errors=%0d", errors);
    $finish;
  end
endmodule

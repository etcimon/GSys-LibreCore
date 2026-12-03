// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps

module tb_g6lc_net_pma16_serdes;
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #1 clk = ~clk;

  logic [15:0] tx_data = '0;
  logic tx_valid = 1'b0;
  logic tx_ready, tx_serial, tx_overrun;
  logic [15:0] rx_data;
  logic rx_valid;
  logic rx_align;
  logic rx_aligned_q = 1'b0;
  integer errors = 0;
  integer sent = 0;
  integer received = 0;

  g6lc_net_pma16_serializer dut_tx (
    .bit_clk_i(clk), .rst_ni(rst_n), .data_i(tx_data), .valid_i(tx_valid),
    .ready_o(tx_ready), .serial_o(tx_serial), .overrun_o(tx_overrun)
  );

  g6lc_net_pma16_deserializer dut_rx (
    .bit_clk_i(clk), .rst_ni(rst_n), .serial_i(tx_serial), .align_i(rx_align),
    .data_o(rx_data), .valid_o(rx_valid)
  );

  // Align the free-running reference deserializer once, at the bit-clock edge
  // on which the serializer accepts the first unit. The first serialized bit
  // is therefore the first bit shifted in on the following edge; subsequent
  // units must remain contiguous without further alignment help.
  assign rx_align = tx_valid && tx_ready && !rx_aligned_q;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) rx_aligned_q <= 1'b0;
    else if (rx_align) rx_aligned_q <= 1'b1;
  end

  function automatic logic [15:0] pattern(input integer idx);
    begin
      // Include asymmetric edge bits so any reversal or one-bit rotation is
      // immediately visible, then vary the interior pseudo-randomly.
      pattern = 16'h8001 ^ (16'(idx) * 16'h2451) ^ (16'(idx) << 7);
    end
  endfunction

  // Drive during the low half-cycle so valid/data are stable before the
  // serializer samples ready/valid at the bit-clock rising edge. This models
  // a synchronous producer rather than adding a one-bit reaction bubble.
  always @(negedge clk) begin
    if (!rst_n) begin
      tx_valid = 1'b0;
      tx_data = '0;
      sent = 0;
    end else begin
      tx_valid = 1'b0;
      if (tx_ready && sent < 32) begin
        tx_data = pattern(sent);
        tx_valid = 1'b1;
        sent = sent + 1;
      end
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      received <= 0;
    end else if (rx_valid) begin
      if (received < 32 && rx_data !== pattern(received)) begin
        $display("ERROR serdes unit %0d got=%04x exp=%04x", received, rx_data, pattern(received));
        errors <= errors + 1;
      end
      received <= received + 1;
    end
  end

  initial begin
    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    wait (received == 32);
    repeat (3) @(posedge clk);
    if (sent != 32 || tx_overrun) begin
      $display("ERROR serdes send state sent=%0d overrun=%b", sent, tx_overrun);
      errors = errors + 1;
    end
    $display("INFO pma16 serdes units=%0d errors=%0d", received, errors);
    if (errors == 0) $display("PASS tb_g6lc_net_pma16_serdes");
    else $display("FAIL tb_g6lc_net_pma16_serdes errors=%0d", errors);
    $finish(errors != 0);
  end

  initial begin
    #2000;
    $display("FAIL tb_g6lc_net_pma16_serdes timeout sent=%0d received=%0d errors=%0d", sent, received, errors);
    $finish(1);
  end
endmodule

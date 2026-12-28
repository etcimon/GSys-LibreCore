// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

// USB3 link leaf bench: build a header packet on the TX side, feed the
// serialized bytes into the RX side, check the parsed header, type bits,
// and CRC validation; corrupt one byte as a negative test; exercise the
// credit counters.

module tb_g6lc_usb3_link;
  logic clk = 0;
  logic rst_n = 0;
  int errors = 0;

  logic [31:0] hdr_word = 0;
  logic hdr_we = 0, build = 0;
  logic [7:0] tx_data;
  logic tx_valid, tx_busy;
  logic tx_ready = 1;

  logic [7:0] rx_data = 0;
  logic rx_valid = 0, rx_sop = 0;
  logic rx_done, rx_crcok;
  logic [4:0] rx_type;
  logic [95:0] rx_hdr;

  logic credit_ret = 0, credit_use = 0;
  logic credit_avail;
  logic [7:0] credit_cnt;

  always #5 clk = ~clk;

  g6lc_usb3_link #(.CREDIT_MAX(4)) dut(
    .clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .hdr_word_i(hdr_word), .hdr_we_i(hdr_we), .build_i(build),
    .tx_data_o(tx_data), .tx_valid_o(tx_valid), .tx_ready_i(tx_ready), .tx_busy_o(tx_busy),
    .rx_data_i(rx_data), .rx_valid_i(rx_valid), .rx_sop_i(rx_sop),
    .rx_done_o(rx_done), .rx_crcok_o(rx_crcok), .rx_type_o(rx_type), .rx_hdr_o(rx_hdr),
    .credit_ret_i(credit_ret), .credit_use_i(credit_use),
    .credit_avail_o(credit_avail), .credit_cnt_o(credit_cnt)
  );

  // capture TX bytes into a buffer as they appear
  logic [7:0] cap [0:15];
  int capn = 0;
  logic [95:0] exp_hdr;
  always @(posedge clk) begin
    if (tx_valid && tx_ready && capn < 16) begin
      cap[capn] = tx_data;
      capn = capn + 1;
    end
  end

  task automatic feed_rx(input bit corrupt);
    logic [7:0] b;
    begin
      for (int i = 0; i < 16; i++) begin
        @(negedge clk);
        b = cap[i];
        if (corrupt && i == 5) b = b ^ 8'h01;
        rx_data = b;
        rx_valid = 1;
        rx_sop = (i == 0);
      end
      @(negedge clk);
      rx_valid = 0;
      rx_sop = 0;
    end
  endtask

  logic done_seen;
  logic crcok_seen;
  logic [95:0] hdr_seen;
  logic [4:0] type_seen;
  always @(posedge clk) begin
    if (rx_done) begin
      done_seen <= 1'b1;
      crcok_seen <= rx_crcok;
      hdr_seen <= rx_hdr;
      type_seen <= rx_type;
    end
  end

  initial begin
    repeat (4) @(negedge clk);
    rst_n = 1;
    repeat (2) @(negedge clk);

    // initial credits
    if (credit_cnt !== 8'd4 || !credit_avail) begin
      $display("FAIL usb3link: init credits cnt=%0d avail=%0d", credit_cnt, credit_avail);
      errors++;
    end

    // write header words: byte0=type field 0x04 (TP class), rest pattern
    @(negedge clk);
    hdr_word = 32'hAABBCC04; hdr_we = 1;
    @(negedge clk);
    hdr_word = 32'h11223344;
    @(negedge clk);
    hdr_word = 32'h55667788;
    @(negedge clk);
    hdr_we = 0;

    build = 1;
    @(negedge clk);
    build = 0;
    // wait for transmission to complete (16 bytes)
    repeat (25) @(negedge clk);
    if (capn != 16) begin
      $display("FAIL usb3link: captured %0d bytes != 16", capn);
      errors++;
    end else begin
      if (cap[0] !== 8'h04 || cap[1] !== 8'hCC || cap[2] !== 8'hBB || cap[3] !== 8'hAA) begin
        $display("FAIL usb3link: header byte order %02x %02x %02x %02x", cap[0], cap[1], cap[2], cap[3]);
        errors++;
      end
      exp_hdr = 96'h55667788_11223344_AABBCC04;
    end

    // feed back through RX
    done_seen = 0;
    feed_rx(1'b0);
    repeat (8) begin
      if (!done_seen) @(negedge clk);
    end
    if (!done_seen) $fatal(1, "USB3 clean header did not complete");
    repeat (2) @(negedge clk);
    if (!crcok_seen) begin
      $display("FAIL usb3link: crc not ok on clean packet");
      errors++;
    end
    if (hdr_seen !== exp_hdr) begin
      $display("FAIL usb3link: hdr mismatch got %h exp %h", hdr_seen, exp_hdr);
      errors++;
    end
    if (type_seen !== 5'h04) begin
      $display("FAIL usb3link: type %h != 04", type_seen);
      errors++;
    end

    // negative: corrupted byte 5
    done_seen = 0;
    feed_rx(1'b1);
    repeat (8) begin
      if (!done_seen) @(negedge clk);
    end
    if (!done_seen) $fatal(1, "USB3 corrupt header did not complete");
    repeat (2) @(negedge clk);
    if (crcok_seen) begin
      $display("FAIL usb3link: corrupted packet passed crc");
      errors++;
    end

    // credits: consume all, check avail drops, return one
    repeat (4) begin
      @(negedge clk);
      credit_use = 1;
      @(negedge clk);
      credit_use = 0;
    end
    if (credit_avail || credit_cnt !== 8'd0) begin
      $display("FAIL usb3link: credits not exhausted cnt=%0d avail=%0d", credit_cnt, credit_avail);
      errors++;
    end
    @(negedge clk);
    credit_ret = 1;
    @(negedge clk);
    credit_ret = 0;
    if (!credit_avail || credit_cnt !== 8'd1) begin
      $display("FAIL usb3link: credit not returned cnt=%0d", credit_cnt);
      errors++;
    end

    if (errors == 0) $display("PASS tb_g6lc_usb3_link");
    else $fatal(1, "FAIL tb_g6lc_usb3_link errors=%0d", errors);
    $finish;
  end
endmodule

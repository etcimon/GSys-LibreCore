// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

// NRZI leaf bench: directed encode vectors from an independent oracle model,
// a capture-then-replay encode->decode loopback over pseudo-random data, and
// bit-stuff error injection. Encode oracle: data 0 toggles the line, data 1
// holds; after six consecutive data ones a stuff 0 is inserted.

module tb_g6lc_usb_nrzi;
  logic clk = 0;
  logic rst_n = 0;
  int errors = 0;

  logic enc_active = 0, enc_valid = 0, enc_bit = 0;
  logic enc_ready, enc_ovalid, enc_obit;
  logic dec_active = 0, dec_valid = 0, dec_bit_in = 0;
  logic dec_ovalid, dec_obit, dec_stuff_err;

  logic cap_bits [0:511];
  integer cap_len;
  logic rx_bits [0:511];
  integer rx_len;

  always #5 clk = ~clk;

  g6lc_usb_nrzi dut(
    .clk_i(clk), .rst_ni(rst_n),
    .enc_active_i(enc_active), .enc_valid_i(enc_valid), .enc_bit_i(enc_bit),
    .enc_ready_o(enc_ready), .enc_out_valid_o(enc_ovalid), .enc_out_bit_o(enc_obit),
    .dec_active_i(dec_active), .dec_valid_i(dec_valid), .dec_bit_i(dec_bit_in),
    .dec_out_valid_o(dec_ovalid), .dec_out_bit_o(dec_obit),
    .dec_stuff_err_o(dec_stuff_err)
  );

  // Encoder output capture, sampled on the clock edge where it is valid.
  always @(posedge clk) begin
    if (enc_ovalid && cap_len < 512) begin
      cap_bits[cap_len] = enc_obit;
      cap_len <= cap_len + 1;
    end
  end

  // Decoder output capture.
  always @(posedge clk) begin
    if (dec_ovalid && rx_len < 512) begin
      rx_bits[rx_len] = dec_obit;
      rx_len <= rx_len + 1;
    end
  end

  // Push one data bit into the encoder, honoring ready backpressure.
  task automatic push_bit(input logic b);
    begin
      @(negedge clk);
      enc_bit = b;
      enc_valid = 1'b1;
      while (!enc_ready) @(negedge clk);
      @(negedge clk);
      enc_valid = 1'b0;
    end
  endtask

  // Run a full encode: data bits in wire order, trailing flush for a
  // pending stuff bit, then packet end.
  task automatic encode_seq(input integer nbits);
    begin
      @(negedge clk); enc_active = 1'b1;
      for (int i = 0; i < nbits; i++) push_bit(tx_data[i]);
      // flush: give the encoder two idle cycles to emit a pending stuff bit
      repeat (2) @(negedge clk);
      enc_active = 1'b0;
    end
  endtask

  // Replay the captured stream into the decoder, capturing data outputs.
  task automatic decode_replay(input integer nbits);
    begin
      rx_len = 0;
      @(negedge clk); dec_active = 1'b1;
      for (int i = 0; i < nbits; i++) begin
        dec_bit_in = cap_bits[i];
        dec_valid = 1'b1;
        @(negedge clk);
      end
      dec_valid = 1'b0;
      dec_active = 1'b0;
      @(negedge clk);
    end
  endtask

  logic tx_data [0:511];

  initial begin
    repeat (4) @(negedge clk);
    rst_n = 1;
    repeat (2) @(negedge clk);

    // ----------------------------------------------------------
    // Directed vector 1: data 1111111101010001111111 (22 bits)
    // oracle stream:       111111000110010111111100 (24 bits, 2 stuffs)
    // ----------------------------------------------------------
    begin
      logic oracle [0:23];
      integer mm;
      oracle[0]=1; oracle[1]=1; oracle[2]=1; oracle[3]=1;
      oracle[4]=1; oracle[5]=1; oracle[6]=0; oracle[7]=0;
      oracle[8]=0; oracle[9]=1; oracle[10]=1; oracle[11]=0;
      oracle[12]=0; oracle[13]=1; oracle[14]=0; oracle[15]=1;
      oracle[16]=1; oracle[17]=1; oracle[18]=1; oracle[19]=1;
      oracle[20]=1; oracle[21]=1; oracle[22]=0; oracle[23]=0;
      tx_data[0]=1; tx_data[1]=1; tx_data[2]=1; tx_data[3]=1;
      tx_data[4]=1; tx_data[5]=1; tx_data[6]=1; tx_data[7]=1;
      tx_data[8]=0; tx_data[9]=1; tx_data[10]=0; tx_data[11]=1;
      tx_data[12]=0; tx_data[13]=0; tx_data[14]=0; tx_data[15]=1;
      tx_data[16]=1; tx_data[17]=1; tx_data[18]=1; tx_data[19]=1;
      tx_data[20]=1; tx_data[21]=1;
      cap_len = 0;
      encode_seq(22);
      if (cap_len != 24) begin
        $display("FAIL nrzi encode len=%0d expected=24", cap_len);
        errors++;
      end else begin
        mm = 0;
        for (int i = 0; i < 24; i++) if (cap_bits[i] !== oracle[i]) mm++;
        if (mm != 0) begin
          $display("FAIL nrzi encode stream mismatch bits=%0d", mm);
          errors++;
        end
      end

      // round-trip the same capture through the decoder
      decode_replay(cap_len);
      if (rx_len != 22) begin
        $display("FAIL nrzi decode len=%0d expected=22", rx_len);
        errors++;
      end else begin
        mm = 0;
        for (int i = 0; i < 22; i++) if (rx_bits[i] !== tx_data[i]) mm++;
        if (mm != 0) begin
          $display("FAIL nrzi roundtrip mismatch bits=%0d", mm);
          errors++;
        end
      end
    end

    // ----------------------------------------------------------
    // Directed vector 2: 8 zeros -> stream 01010101
    // ----------------------------------------------------------
    begin
      integer mm;
      for (int i = 0; i < 8; i++) tx_data[i] = 0;
      cap_len = 0;
      encode_seq(8);
      if (cap_len != 8) begin
        $display("FAIL nrzi zeros len=%0d expected=8", cap_len);
        errors++;
      end else begin
        mm = 0;
        for (int i = 0; i < 8; i++) if (cap_bits[i] !== (i % 2)) mm++;
        if (mm != 0) begin
          $display("FAIL nrzi zeros stream mismatch");
          errors++;
        end
      end
    end

    // ----------------------------------------------------------
    // Pseudo-random round-trip with a forced long one-run.
    // ----------------------------------------------------------
    begin
      logic [31:0] lfsr;
      integer mm;
      lfsr = 32'h1ACE_B00C;
      for (int i = 0; i < 200; i++) begin
        lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
        tx_data[i] = lfsr[0] | ((i > 90) && (i < 110));
      end
      cap_len = 0;
      encode_seq(200);
      decode_replay(cap_len);
      if (rx_len != 200) begin
        $display("FAIL nrzi random roundtrip len rx=%0d tx=200", rx_len);
        errors++;
      end else begin
        mm = 0;
        for (int i = 0; i < 200; i++) if (rx_bits[i] !== tx_data[i]) mm++;
        if (mm != 0) begin
          $display("FAIL nrzi random roundtrip mismatches=%0d", mm);
          errors++;
        end
      end
    end

    // ----------------------------------------------------------
    // Bit-stuff error injection: seven consecutive ones on the wire.
    // ----------------------------------------------------------
    begin
      integer errcnt;
      errcnt = 0;
      @(negedge clk); dec_active = 1'b1;
      for (int i = 0; i < 8; i++) begin
        // eight line-high bits decode as data ones (no transitions)
        dec_bit_in = 1'b1;
        dec_valid = 1'b1;
        @(posedge clk);
        #1;
        if (dec_stuff_err) errcnt++;
        @(negedge clk);
      end
      dec_valid = 1'b0;
      dec_active = 1'b0;
      if (errcnt == 0) begin
        $display("FAIL nrzi bitstuff error never flagged");
        errors++;
      end
    end

    if (errors == 0) $display("PASS tb_g6lc_usb_nrzi");
    else $fatal(1, "FAIL tb_g6lc_usb_nrzi errors=%0d", errors);
    $finish;
  end
endmodule

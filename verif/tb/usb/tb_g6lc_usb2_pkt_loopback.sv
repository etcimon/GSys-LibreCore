// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

// USB2 packet layer loopback composition: packet transmitter -> NRZI
// encoder -> NRZI decoder -> packet receiver. Token, data and handshake
// packets round-trip with CRC validation through the constant-residue
// check; a bit-corruption negative test confirms the residue check
// actually rejects damage.

module tb_g6lc_usb2_pkt_loopback;
  logic clk = 0;
  logic rst_n = 0;
  int errors = 0;

  logic start = 0;
  logic [3:0] pid = 0;
  logic [10:0] field = 0;
  logic [9:0] plen = 0;
  logic [7:0] pdata = 0;
  logic pvalid = 0;
  logic pready;
  logic txbit, txvalid, txready, txeop, txbusy;

  logic enc_active = 0;
  logic enc_ovalid, enc_obit;
  logic dec_ovalid, dec_obit, dec_stufferr;

  logic rxactive = 0;
  logic rxeop = 0;
  logic [3:0] rxpid;
  logic rxend, rxcrcok, rxpidok;
  logic [10:0] rxfield;
  logic rxistok, rxisdata, rxishs;
  logic [7:0] rxpdata;
  logic rxpvalid;

  logic corrupt_inject = 0;  // bench-side corruption knob

  always #5 clk = ~clk;

  g6lc_usb2_pkt_tx tx(
    .clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .start_i(start), .pid_i(pid), .field_i(field), .plen_i(plen),
    .pdata_i(pdata), .pvalid_i(pvalid), .pready_o(pready),
    .obit_o(txbit), .ovalid_o(txvalid), .oready_i(txready),
    .eop_o(txeop), .busy_o(txbusy)
  );

  logic enc_bit_mux;
  assign enc_bit_mux = corrupt_inject ? !txbit : txbit;

  g6lc_usb_nrzi nrzi(
    .clk_i(clk), .rst_ni(rst_n),
    .enc_active_i(enc_active), .enc_valid_i(txvalid), .enc_bit_i(enc_bit_mux),
    .enc_ready_o(txready), .enc_out_valid_o(enc_ovalid), .enc_out_bit_o(enc_obit),
    .dec_active_i(enc_active), .dec_valid_i(enc_ovalid), .dec_bit_i(enc_obit),
    .dec_out_valid_o(dec_ovalid), .dec_out_bit_o(dec_obit),
    .dec_stuff_err_o(dec_stufferr)
  );

  g6lc_usb2_pkt_rx rx(
    .clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .active_i(rxactive), .ibit_i(dec_obit), .ivalid_i(dec_ovalid), .eop_i(rxeop),
    .pid_o(rxpid), .pkt_end_o(rxend), .crc_ok_o(rxcrcok), .pid_ok_o(rxpidok),
    .field_o(rxfield), .is_token_o(rxistok), .is_data_o(rxisdata),
    .is_handshake_o(rxishs), .pdata_o(rxpdata), .pvalid_o(rxpvalid)
  );

  // captured payload bytes
  logic [7:0] rxpay [0:1023];
  integer rxpaylen;
  always @(posedge clk) begin
    if (rxpvalid) begin
      rxpay[rxpaylen] = rxpdata;
      rxpaylen <= rxpaylen + 1;
    end
  end

  // sticky capture of the single-cycle packet-end pulse and its verdicts
  logic got_end = 0, got_crcok = 0, got_pidok = 0;
  logic [3:0] got_pid = 0;
  logic [10:0] got_field = 0;
  logic got_istok = 0, got_isdata = 0, got_ishs = 0;
  always @(posedge clk) begin
    if (rxend) begin
      got_end <= 1'b1;
      got_crcok <= rxcrcok;
      got_pidok <= rxpidok;
      got_pid <= rxpid;
      got_field <= rxfield;
      got_istok <= rxistok;
      got_isdata <= rxisdata;
      got_ishs <= rxishs;
    end
  end

  task automatic clear_end();
    begin
      got_end = 1'b0;
      got_crcok = 1'b0;
      got_pidok = 1'b0;
      got_pid = 4'h0;
      got_field = 11'h0;
      got_istok = 1'b0;
      got_isdata = 1'b0;
      got_ishs = 1'b0;
    end
  endtask

  // packet epilogue: after the transmitter finishes, give the pipeline a
  // few cycles to flush, then pulse EOP into the receiver and drop the
  // activity framing.
  task automatic finish_packet();
    begin
      wait (txeop === 1'b1);
      @(negedge clk);
      repeat (6) @(negedge clk);
      rxeop = 1'b1;
      @(negedge clk);
      rxeop = 1'b0;
      // wait for the receiver to evaluate the end of packet; bound the
      // wait so a genuine failure cannot hang the bench.
      begin
        integer n;
        n = 0;
        while (!got_end && n < 20) begin
          @(negedge clk);
          n = n + 1;
        end
      end
      rxactive = 1'b0;
      enc_active = 1'b0;
      repeat (2) @(negedge clk);
    end
  endtask

  task automatic begin_packet();
    begin
      clear_end();
      rxactive = 1'b1;
      enc_active = 1'b1;
      @(negedge clk);
    end
  endtask

  // supply payload bytes on demand
  logic [7:0] txpay [0:1023];
  integer txpaypos, txpaycount;
  always @(negedge clk) begin
    if (pready && txpaypos < txpaycount) begin
      pdata <= txpay[txpaypos];
      pvalid <= 1'b1;
      txpaypos <= txpaypos + 1;
    end else begin
      pvalid <= 1'b0;
    end
  end

  initial begin
    txpaypos = 0;
    txpaycount = 0;
    rxpaylen = 0;
    repeat (4) @(negedge clk);
    rst_n = 1;
    repeat (2) @(negedge clk);

    // ----------------------------------------------------------
    // Token: IN to address 0x15 endpoint 0xE (the spec example
    // token whose CRC5 is 0x17).
    // ----------------------------------------------------------
    begin_packet();
    pid = 4'h9;
    field = {4'hE, 7'h15};
    plen = 10'd0;
    @(negedge clk); start = 1'b1;
    @(negedge clk); start = 1'b0;
    finish_packet();
    if (!got_end) begin
      $display("FAIL token: no pkt_end");
      errors++;
    end else begin
      if (!got_crcok) begin
        $display("FAIL token: crc not ok");
        errors++;
      end
      if (!got_istok || got_pid !== 4'h9) begin
        $display("FAIL token: class/pid pid=%h tok=%0d data=%0d hs=%0d", got_pid, got_istok, got_isdata, got_ishs);
        errors++;
      end
      if (got_field !== {4'hE, 7'h15}) begin
        $display("FAIL token: field=%h expected=%h", got_field, {4'hE, 7'h15});
        errors++;
      end
      if (!got_pidok) begin
        $display("FAIL token: pid complement bad");
        errors++;
      end
    end

    // ----------------------------------------------------------
    // Data: DATA0 with a 12-byte payload.
    // ----------------------------------------------------------
    begin
      logic [7:0] exp [0:11];
      exp[0]=8'h31; exp[1]=8'h32; exp[2]=8'h33; exp[3]=8'h34;
      exp[4]=8'h35; exp[5]=8'h36; exp[6]=8'h37; exp[7]=8'h38;
      exp[8]=8'h39; exp[9]=8'h61; exp[10]=8'h62; exp[11]=8'h63;
      for (int i = 0; i < 12; i++) txpay[i] = exp[i];
      txpaypos = 0; txpaycount = 12; rxpaylen = 0;
      begin_packet();
      pid = 4'h3;
      field = 11'h0;
      plen = 10'd12;
      @(negedge clk); start = 1'b1;
      @(negedge clk); start = 1'b0;
      finish_packet();
      if (!got_end || !got_crcok) begin
        $display("FAIL data: end=%0d crc=%0d", got_end, got_crcok);
        errors++;
      end
      if (!got_isdata) begin
        $display("FAIL data: wrong class");
        errors++;
      end
      if (rxpaylen != 12) begin
        $display("FAIL data: payload len=%0d expected=12", rxpaylen);
        errors++;
      end else begin
        begin
          integer mm;
          mm = 0;
          for (int i = 0; i < 12; i++) if (rxpay[i] !== exp[i]) mm++;
          if (mm != 0) begin
            $display("FAIL data: payload mismatches=%0d", mm);
            errors++;
          end
        end
      end
      repeat (4) @(negedge clk);
    end

    // ----------------------------------------------------------
    // Data with a long all-ones run inside (bit-stuff stress).
    // ----------------------------------------------------------
    begin
      integer mm;
      for (int i = 0; i < 8; i++) txpay[i] = 8'hFF;
      txpay[8] = 8'hFE; txpay[9] = 8'h7F;
      txpaypos = 0; txpaycount = 10; rxpaylen = 0;
      begin_packet();
      pid = 4'hB;  // DATA1
      plen = 10'd10;
      @(negedge clk); start = 1'b1;
      @(negedge clk); start = 1'b0;
      finish_packet();
      if (!got_end || !got_crcok) begin
        $display("FAIL stuff data: end=%0d crc=%0d", got_end, got_crcok);
        errors++;
      end
      if (rxpaylen != 10) begin
        $display("FAIL stuff data: payload len=%0d expected=10", rxpaylen);
        errors++;
      end else begin
        mm = 0;
        for (int i = 0; i < 8; i++) if (rxpay[i] !== 8'hFF) mm++;
        if (rxpay[8] !== 8'hFE || rxpay[9] !== 8'h7F) mm++;
        if (mm != 0) begin
          $display("FAIL stuff data: payload mismatches=%0d", mm);
          errors++;
        end
      end
      repeat (4) @(negedge clk);
    end

    // ----------------------------------------------------------
    // Handshake: ACK.
    // ----------------------------------------------------------
    begin_packet();
    pid = 4'h2;
    plen = 10'd0;
    @(negedge clk); start = 1'b1;
    @(negedge clk); start = 1'b0;
    finish_packet();
    if (!got_end || !got_ishs || got_pid !== 4'h2) begin
      $display("FAIL handshake: end=%0d hs=%0d pid=%h", got_end, got_ishs, got_pid);
      errors++;
    end

    // ----------------------------------------------------------
    // Negative test: corrupt one bit in flight; CRC must fail.
    // ----------------------------------------------------------
    begin
      for (int i = 0; i < 4; i++) txpay[i] = 8'hA5 + i;
      txpaypos = 0; txpaycount = 4; rxpaylen = 0;
      begin_packet();
      pid = 4'h3;
      plen = 10'd4;
      @(negedge clk); start = 1'b1;
      @(negedge clk); start = 1'b0;
      // inject corruption in the middle of the packet
      repeat (30) @(negedge clk);
      corrupt_inject = 1'b1;
      @(negedge clk);
      corrupt_inject = 1'b0;
      finish_packet();
      if (got_end && got_crcok) begin
        $display("FAIL negative: corrupted packet passed crc");
        errors++;
      end
    end

    if (errors == 0) $display("PASS tb_g6lc_usb2_pkt_loopback");
    else $fatal(1, "FAIL tb_g6lc_usb2_pkt_loopback errors=%0d", errors);
    $finish;
  end
endmodule

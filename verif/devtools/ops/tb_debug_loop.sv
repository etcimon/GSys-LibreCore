// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps

module tb_g6lc_net_mac64_loopback;
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  logic s_valid = 1'b0;
  logic s_ready_txin;
  logic [63:0] s_data = '0;
  logic [3:0] s_len = '0;
  logic s_last = 1'b0;

  logic wire_valid, wire_ready;
  logic [63:0] wire_data;
  logic [3:0] wire_len;
  logic wire_sof, wire_eof;
  logic tx_proto, rx_proto;

  logic out_valid, out_ready = 1'b1;
  logic [63:0] out_data;
  logic [3:0] out_len;
  logic out_last, out_error;

  g6lc_net_mac_tx64 #(
    .DataDepthBeats(256), .MetaDepth(8), .IfgBeats(2), .MaxFrameBytes(2048)
  ) txdut (
    .clk_i(clk), .rst_ni(rst_n),
    .s_valid_i(s_valid), .s_ready_o(s_ready_txin), .s_data_i(s_data),
    .s_len_i(s_len), .s_last_i(s_last),
    .m_valid_o(wire_valid), .m_ready_i(wire_ready), .m_data_o(wire_data),
    .m_len_o(wire_len), .m_sof_o(wire_sof), .m_eof_o(wire_eof),
    .protocol_error_o(tx_proto)
  );

  g6lc_net_mac_rx64 #(
    .DataDepthBeats(256), .MetaDepth(8), .MaxFrameBytes(2048)
  ) rxdut (
    .clk_i(clk), .rst_ni(rst_n),
    .s_valid_i(wire_valid), .s_ready_o(wire_ready), .s_data_i(wire_data),
    .s_len_i(wire_len), .s_sof_i(wire_sof), .s_eof_i(wire_eof),
    .m_valid_o(out_valid), .m_ready_i(out_ready), .m_data_o(out_data),
    .m_len_o(out_len), .m_last_o(out_last), .m_error_o(out_error),
    .protocol_error_o(rx_proto)
  );

  function automatic logic [7:0] frame_byte(input integer pos, input integer seed);
    begin
      frame_byte = 8'((pos * 37 + seed * 11 + 19) & 255);
    end
  endfunction

  reg [7:0] expected [0:4095];
  reg expected_end [0:4095];
  integer exp_total = 0;
  integer mon_idx = 0;
  integer errors = 0;
  integer bi, pos, n;

  task automatic add_expected(input integer flen, input integer seed);
    integer outlen;
    begin
      outlen = flen < 60 ? 60 : flen;
      for (pos = 0; pos < outlen; pos++) begin
        expected[exp_total] = pos < flen ? frame_byte(pos, seed) : 8'h00;
        expected_end[exp_total] = (pos == outlen-1);
        exp_total = exp_total + 1;
      end
    end
  endtask

  task automatic send_frame(input integer flen, input integer seed);
    begin
      pos = 0;
      while (pos < flen) begin
        n = ((flen - pos) >= 8) ? 8 : (flen - pos);
        s_data = 64'h0;
        for (bi = 0; bi < n; bi++) s_data[bi*8 +: 8] = frame_byte(pos + bi, seed);
        @(negedge clk);
        s_len = 4'(n);
        s_last = (pos + n == flen);
        s_valid = 1'b1;
        @(posedge clk);
        while (!s_ready_txin) @(posedge clk);
        @(negedge clk);
        s_valid = 1'b0;
        s_last = 1'b0;
        pos = pos + n;
      end
    end
  endtask

  integer lane;
  always_ff @(posedge clk) begin
    if (out_valid && out_ready) begin
      for (lane = 0; lane < 8; lane++) begin
        if (lane < out_len) begin
          if (mon_idx >= exp_total) begin
            $display("FAIL mac64 extra byte %h", out_data[lane*8 +: 8]);
            errors = errors + 1;
          end else begin
            if (out_data[lane*8 +: 8] !== expected[mon_idx]) begin
              $display("FAIL mac64 byte %0d got=%h exp=%h", mon_idx,
                       out_data[lane*8 +: 8], expected[mon_idx]);
              errors = errors + 1;
            end
            if (lane == out_len-1 && out_last != expected_end[mon_idx]) begin
              $display("FAIL mac64 last byte %0d got=%b exp=%b", mon_idx, out_last, expected_end[mon_idx]);
              errors = errors + 1;
            end
            if (lane == out_len-1 && expected_end[mon_idx] && out_error) begin
              $display("FAIL mac64 unexpected rx error at byte %0d", mon_idx);
              errors = errors + 1;
            end
            mon_idx = mon_idx + 1;
          end
        end
      end
    end
  end

  initial begin
    exp_total = 0;
    add_expected(14, 3);
    add_expected(60, 4);
    add_expected(61, 5);
    add_expected(64, 6);
    add_expected(65, 7);
    add_expected(128, 8);
    add_expected(256, 9);

    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    repeat (2) @(negedge clk);

    send_frame(14, 3);
    send_frame(60, 4);
    send_frame(61, 5);
    send_frame(64, 6);
    send_frame(65, 7);
    send_frame(128, 8);
    send_frame(256, 9);

    wait (mon_idx == exp_total);
    repeat (8) @(posedge clk);
    if (errors != 0 || tx_proto || rx_proto) begin
      $display("FAIL tb_g6lc_net_mac64_loopback errors=%0d txproto=%b rxproto=%b mon=%0d exp=%0d",
               errors, tx_proto, rx_proto, mon_idx, exp_total);
      $finish(1);
    end
    $display("PASS tb_g6lc_net_mac64_loopback");
    $finish(0);
  end

  initial begin
    #500000;
    $display("FAIL tb_g6lc_net_mac64_loopback timeout mon=%0d exp=%0d errors=%0d", mon_idx, exp_total, errors);
    $display("DBG tx state=%0d metac=%0d use=%0d lev=%0d pv=%0b pr=%0b wirev=%0b wirer=%0b rxstate=%0d rxout=%0d rxmeta=%0d rxlev=%0d rxpv=%0b", txdut.state_q, txdut.meta_count_q, txdut.frames_in_use_q, txdut.fifo_level, txdut.fifo_pop_valid, txdut.fifo_push_ready, wire_valid, wire_ready, rxdut.rx_state_q, rxdut.out_state_q, rxdut.meta_count_q, rxdut.fifo_level, rxdut.fifo_pop_valid);
    $finish(1);
  end
endmodule

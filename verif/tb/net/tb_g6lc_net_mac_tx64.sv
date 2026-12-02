// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps

module tb_g6lc_net_mac_tx64;
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  logic s_valid = 1'b0;
  logic s_ready;
  logic [63:0] s_data = '0;
  logic [3:0] s_len = '0;
  logic s_last = 1'b0;
  logic m_valid;
  logic m_ready = 1'b0;
  logic [63:0] m_data;
  logic [3:0] m_len;
  logic m_sof, m_eof, protocol_error;

  always #5 clk = ~clk;

  g6lc_net_mac_tx64 #(
    .DataDepthBeats(256), .MetaDepth(8), .IfgBeats(2), .MaxFrameBytes(2048)
  ) dut (
    .clk_i(clk), .rst_ni(rst_n),
    .s_valid_i(s_valid), .s_ready_o(s_ready), .s_data_i(s_data),
    .s_len_i(s_len), .s_last_i(s_last),
    .m_valid_o(m_valid), .m_ready_i(m_ready), .m_data_o(m_data),
    .m_len_o(m_len), .m_sof_o(m_sof), .m_eof_o(m_eof),
    .protocol_error_o(protocol_error)
  );

  function automatic logic [31:0] ref_crc8(input logic [31:0] c_in,
                                           input logic [7:0] d);
    logic [31:0] c;
    logic fb;
    begin
      c = c_in;
      for (int i = 0; i < 8; i++) begin
        fb = c[0] ^ d[i];
        c = {1'b0, c[31:1]};
        if (fb) c = c ^ 32'hEDB8_8320;
      end
      return c;
    end
  endfunction

  function automatic logic [7:0] frame_byte(input integer pos, input integer seed);
    begin
      frame_byte = 8'((pos * 37 + seed * 11 + 19) & 255);
    end
  endfunction

  reg [7:0] expected [0:4095];
  reg expected_end [0:4095];
  reg expected_start [0:4095];
  integer exp_total = 0;
  integer mon_idx = 0;
  integer errors = 0;
  reg [31:0] crcwork;
  integer bi, pos, n, seed_g, len_g;

  task automatic add_expected(input integer flen, input integer seed);
    begin
      for (bi = 0; bi < 7; bi++) begin
        expected[exp_total] = 8'h55;
        expected_end[exp_total] = 0;
        expected_start[exp_total] = (bi == 0);
        exp_total = exp_total + 1;
      end
      expected[exp_total] = 8'hd5;
      expected_end[exp_total] = 0;
      expected_start[exp_total] = 0;
      exp_total = exp_total + 1;

      crcwork = 32'hFFFF_FFFF;
      for (pos = 0; pos < flen; pos++) begin
        expected[exp_total] = frame_byte(pos, seed);
        expected_end[exp_total] = 0;
        expected_start[exp_total] = 0;
        crcwork = ref_crc8(crcwork, expected[exp_total]);
        exp_total = exp_total + 1;
      end
      for (pos = flen; pos < 60; pos++) begin
        expected[exp_total] = 8'h00;
        expected_end[exp_total] = 0;
        expected_start[exp_total] = 0;
        crcwork = ref_crc8(crcwork, 8'h00);
        exp_total = exp_total + 1;
      end
      crcwork = ~crcwork;
      for (bi = 0; bi < 4; bi++) begin
        expected[exp_total] = crcwork[bi*8 +: 8];
        expected_end[exp_total] = (bi == 3);
        expected_start[exp_total] = 0;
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
        while (!s_ready) @(posedge clk);
        @(negedge clk);
        s_valid = 1'b0;
        s_last = 1'b0;
        pos = pos + n;
      end
    end
  endtask

  integer lane;
  always_ff @(posedge clk) begin
    if (m_valid && m_ready) begin
      for (lane = 0; lane < 8; lane++) begin
        if (lane < m_len) begin
          if (mon_idx >= exp_total) begin
            $display("FAIL tx64 extra byte %h", m_data[lane*8 +: 8]);
            errors = errors + 1;
          end else begin
            if (m_data[lane*8 +: 8] !== expected[mon_idx]) begin
              $display("FAIL tx64 byte %0d got=%h exp=%h", mon_idx,
                       m_data[lane*8 +: 8], expected[mon_idx]);
              errors = errors + 1;
            end
            if (lane == 0 && m_sof != expected_start[mon_idx]) begin
              $display("FAIL tx64 sof byte %0d got=%b exp=%b", mon_idx, m_sof, expected_start[mon_idx]);
              errors = errors + 1;
            end
            if (lane == m_len-1 && m_eof != expected_end[mon_idx]) begin
              $display("FAIL tx64 eof byte %0d got=%b exp=%b", mon_idx, m_eof, expected_end[mon_idx]);
              errors = errors + 1;
            end
            mon_idx = mon_idx + 1;
          end
        end
      end
    end
  end

  integer start_errors = 0;
  integer beat_start_idx = 0;
  always_ff @(posedge clk) begin
    if (m_valid && m_ready && m_sof) begin
      if (m_data[7:0] !== 8'h55) begin
        $display("FAIL tx64 sof lane0 %h", m_data[7:0]);
        start_errors <= start_errors + 1;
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

    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    repeat (2) @(negedge clk);

    fork
      begin
        send_frame(14, 3);
        send_frame(60, 4);
        send_frame(61, 5);
        send_frame(64, 6);
        send_frame(65, 7);
      end
      begin
        forever begin
          @(negedge clk);
          m_ready = (($urandom & 3) != 0);
        end
      end
    join_any

    wait (mon_idx == exp_total);
    repeat (8) @(posedge clk);
    if (errors != 0 || start_errors != 0 || protocol_error) begin
      $display("FAIL tb_g6lc_net_mac_tx64 errors=%0d start=%0d proto=%b mon=%0d exp=%0d",
               errors, start_errors, protocol_error, mon_idx, exp_total);
      $finish(1);
    end
    $display("PASS tb_g6lc_net_mac_tx64");
    $finish(0);
  end

  initial begin
    #300000;
    $display("FAIL tb_g6lc_net_mac_tx64 timeout mon=%0d exp=%0d errors=%0d", mon_idx, exp_total, errors);
    $finish(1);
  end
endmodule

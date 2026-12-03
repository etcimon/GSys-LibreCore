// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps

module tb_g6lc_net_xgmii_rx_lane4;
  logic xclk = 1'b0;
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 xclk = ~xclk;
  always #4 clk = ~clk;

  logic [63:0] rxd = {8{8'h07}};
  logic [7:0] rxc = 8'hff;
  logic m_valid, m_ready = 1'b1;
  logic [63:0] m_data;
  logic [3:0] m_len;
  logic m_sof, m_eof;
  logic overflow, proto;
  logic [7:0] level;

  g6lc_net_xgmii_rx #(.LogDepth(7)) dut (
    .xgmii_clk_i(xclk), .xgmii_rst_ni(rst_n), .xgmii_rxd_i(rxd), .xgmii_rxc_i(rxc),
    .sys_clk_i(clk), .sys_rst_ni(rst_n), .m_valid_o(m_valid), .m_ready_i(m_ready),
    .m_data_o(m_data), .m_len_o(m_len), .m_sof_o(m_sof), .m_eof_o(m_eof),
    .overflow_o(overflow), .protocol_error_o(proto), .level_o(level)
  );

  function automatic logic [7:0] wb(input integer pos);
    return 8'(pos + 8'h55);
  endfunction

  task automatic drive_beat(input logic [7:0] ctrl, input logic [63:0] data);
    begin
      @(negedge xclk);
      rxc = ctrl;
      rxd = data;
    end
  endtask

  task automatic idle_beat;
    drive_beat(8'hff, {8{8'h07}});
  endtask

  integer pos;
  integer lane;
  integer term_emitted;
  logic [63:0] datav;
  logic [7:0] ctrlv;

  task automatic send_lane4_frame72;
    begin
      // Wire bytes 0..71 start in lane 4. Byte 0 is represented by START.
      datav = {8{8'h07}};
      ctrlv = 8'hff;
      for (lane = 4; lane < 8; lane++) begin
        ctrlv[lane] = (lane == 4);
        datav[lane*8 +: 8] = (lane == 4) ? 8'hfb : wb(lane - 4);
      end
      for (lane = 0; lane < 4; lane++) begin
        ctrlv[lane] = 1'b1;
        datav[lane*8 +: 8] = 8'h07;
      end
      drive_beat(ctrlv, datav);

      pos = 4;
      term_emitted = 0;
      while (pos < 72) begin
        datav = '0;
        ctrlv = '0;
        for (lane = 0; lane < 8; lane++) begin
          if (pos < 72) begin
            datav[lane*8 +: 8] = wb(pos);
            pos = pos + 1;
          end else begin
            ctrlv[lane] = 1'b1;
            datav[lane*8 +: 8] = term_emitted ? 8'h07 : 8'hfd;
            term_emitted = 1;
          end
        end
        drive_beat(ctrlv, datav);
      end

      // For a 72-byte frame starting in lane 4 the final data byte lands in
      // lane 3 and TERMINATE in lane 4 of the same beat. If the loop above
      // ended exactly on a lane boundary, terminate in lane 0 of the next beat.
      if ((72 - 4) % 8 == 0) begin
        datav = {8{8'h07}};
        ctrlv = 8'hff;
        ctrlv[0] = 1'b1;
        datav[7:0] = 8'hfd;
        drive_beat(ctrlv, datav);
      end
      idle_beat();
      idle_beat();
    end
  endtask

  integer beat_count = 0;
  integer errors = 0;
  integer byte_index;
  always @(posedge clk) if (rst_n && m_valid && m_ready) begin
    if (m_len != 8) begin
      $display("FAIL rx lane4 beat %0d len=%0d exp=8", beat_count, m_len);
      errors = errors + 1;
    end
    if (m_sof != (beat_count == 0)) begin
      $display("FAIL rx lane4 beat %0d sof=%b", beat_count, m_sof);
      errors = errors + 1;
    end
    if (m_eof != (beat_count == 8)) begin
      $display("FAIL rx lane4 beat %0d eof=%b", beat_count, m_eof);
      errors = errors + 1;
    end
    for (lane = 0; lane < 8; lane++) begin
      byte_index = beat_count * 8 + lane;
      if (m_data[lane*8 +: 8] !== wb(byte_index)) begin
        $display("FAIL rx lane4 byte %0d got=%h exp=%h", byte_index,
                 m_data[lane*8 +: 8], wb(byte_index));
        errors = errors + 1;
      end
    end
    beat_count = beat_count + 1;
  end

  initial begin
    repeat (4) @(negedge xclk);
    rst_n = 1'b1;
    idle_beat();
    send_lane4_frame72();
    repeat (30) @(posedge clk);
    if (errors != 0 || beat_count != 9 || overflow || proto) begin
      $display("FAIL tb_g6lc_net_xgmii_rx_lane4 errors=%0d beats=%0d overflow=%b proto=%b",
               errors, beat_count, overflow, proto);
      $finish(1);
    end
    $display("PASS tb_g6lc_net_xgmii_rx_lane4");
    $finish(0);
  end

  initial begin
    #100000;
    $display("FAIL tb_g6lc_net_xgmii_rx_lane4 timeout beats=%0d errors=%0d", beat_count, errors);
    $finish(1);
  end
endmodule

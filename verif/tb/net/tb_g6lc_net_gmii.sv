// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps

module tb_g6lc_net_gmii;
  logic sys_clk = 1'b0;
  logic gmii_clk = 1'b0;
  logic sys_rst_n = 1'b0;
  logic gmii_rst_n = 1'b0;

  always #3.5 sys_clk = ~sys_clk;
  always #5 gmii_clk = ~gmii_clk;

  logic tx_s_valid = 1'b0;
  logic tx_s_ready;
  logic [7:0] tx_s_data = '0;
  logic tx_s_eof = 1'b0;
  logic [7:0] gmii_txd;
  logic gmii_tx_en, gmii_tx_er, tx_underflow;
  logic [7:0] tx_level;

  logic [7:0] rx_dly_data = '0;
  logic rx_dly_dv = 1'b0;
  logic rx_m_valid, rx_m_ready = 1'b1;
  logic [7:0] rx_m_data;
  logic rx_m_last, rx_overflow;
  logic [8:0] rx_level;

  g6lc_net_gmii_tx #(.LogDepth(7), .Watermark(16), .IfgBytes(12)) txdut (
    .sys_clk_i(sys_clk), .sys_rst_ni(sys_rst_n),
    .s_valid_i(tx_s_valid), .s_ready_o(tx_s_ready), .s_data_i(tx_s_data), .s_eof_i(tx_s_eof),
    .gmii_clk_i(gmii_clk), .gmii_rst_ni(gmii_rst_n),
    .gmii_txd_o(gmii_txd), .gmii_tx_en_o(gmii_tx_en), .gmii_tx_er_o(gmii_tx_er),
    .underflow_o(tx_underflow), .level_o(tx_level)
  );

  // Zero-delay same-edge loopback would be a simulation race. Retard the RX
  // sampling inputs by half a GMII cycle, as a real synchronous receiver sees
  // launched data after clock-to-out delay.
  always_ff @(negedge gmii_clk) begin
    rx_dly_data <= gmii_txd;
    rx_dly_dv   <= gmii_tx_en;
  end

  g6lc_net_gmii_rx #(.LogDepth(8)) rxdut (
    .gmii_clk_i(gmii_clk), .gmii_rst_ni(gmii_rst_n),
    .gmii_rxd_i(rx_dly_data), .gmii_rx_dv_i(rx_dly_dv), .gmii_rx_er_i(1'b0),
    .sys_clk_i(sys_clk), .sys_rst_ni(sys_rst_n),
    .m_valid_o(rx_m_valid), .m_ready_i(rx_m_ready), .m_data_o(rx_m_data),
    .m_last_o(rx_m_last), .overflow_o(rx_overflow), .level_o(rx_level)
  );

  localparam integer FrameLen = 72;
  logic [7:0] frame [0:FrameLen-1];
  integer read_count = 0;
  integer errors = 0;

  initial begin
    for (int i = 0; i < 7; i++) frame[i] = 8'h55;
    frame[7] = 8'hd5;
    for (int i = 8; i < FrameLen; i++) frame[i] = 8'(i * 8'h31 + 8'h17);
  end

  task automatic send_frame();
    begin
      for (int i = 0; i < FrameLen; i++) begin
        @(negedge sys_clk);
        tx_s_data = frame[i];
        tx_s_eof = (i == FrameLen-1);
        tx_s_valid = 1'b1;
        @(posedge sys_clk);
        while (!tx_s_ready) @(posedge sys_clk);
      end
      @(negedge sys_clk);
      tx_s_valid = 1'b0;
      tx_s_eof = 1'b0;
      repeat (4) @(negedge sys_clk);
    end
  endtask

  always_ff @(posedge sys_clk) begin
    if (rx_m_valid && rx_m_ready) begin
      if (rx_m_data != frame[read_count % FrameLen]) begin
        $display("FAIL gmii byte %0d got=%h exp=%h", read_count, rx_m_data, frame[read_count % FrameLen]);
        errors <= errors + 1;
      end
      if (rx_m_last != ((read_count % FrameLen) == FrameLen-1)) begin
        $display("FAIL gmii last byte %0d last=%b", read_count, rx_m_last);
        errors <= errors + 1;
      end
      read_count <= read_count + 1;
    end
  end

  initial begin
    repeat (5) @(posedge sys_clk);
    repeat (3) @(posedge gmii_clk);
    sys_rst_n = 1'b1;
    gmii_rst_n = 1'b1;
    repeat (4) @(negedge sys_clk);
    send_frame();
    send_frame();

    wait (read_count == 2*FrameLen);
    repeat (10) @(posedge sys_clk);
    if (errors != 0 || tx_underflow || rx_overflow) begin
      $display("FAIL tb_g6lc_net_gmii errors=%0d underflow=%b overflow=%b", errors, tx_underflow, rx_overflow);
      $finish(1);
    end
    $display("PASS tb_g6lc_net_gmii");
    $finish(0);
  end

  initial begin
    #200000;
    $display("FAIL tb_g6lc_net_gmii timeout read=%0d", read_count);
    $finish(1);
  end
endmodule

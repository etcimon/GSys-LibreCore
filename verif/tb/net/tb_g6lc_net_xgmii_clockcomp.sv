// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps

// Clock-compensation evidence for the frame-based XGMII CDC architecture.
// The XGMII/recovered domain runs at a nominal 100 MHz while the receiving
// system domain runs 1000 ppm slowly. Back-to-back minimum-size wire frames
// are driven continuously. Idle characters never enter the frame CDC: only
// assembled frame beats cross it, so the protocol IFG supplies the slack that
// prevents a small positive recovered-clock frequency offset from becoming
// persistent FIFO growth.

module tb_g6lc_net_xgmii_clockcomp;
  logic phy_clk = 1'b0;
  logic sys_clk = 1'b0;
  logic rst_n = 1'b0;
  always #5.000 phy_clk = ~phy_clk;
  always #5.005 sys_clk = ~sys_clk;

  logic s_valid = 1'b0;
  logic s_ready;
  logic [63:0] s_data = '0;
  logic [3:0] s_len = '0;
  logic s_sof = 1'b0;
  logic s_eof = 1'b0;
  logic [4:0] tx_beat_q = '0;
  logic [7:0] tx_frame_q = '0;

  logic [63:0] xgmii_d;
  logic [7:0] xgmii_c;
  logic tx_underflow, tx_proto;
  logic [7:0] tx_level;

  logic m_valid;
  logic m_ready = 1'b1;
  logic [63:0] m_data;
  logic [3:0] m_len;
  logic m_sof, m_eof;
  logic rx_overflow, rx_proto;
  logic [7:0] rx_level;

  integer errors = 0;
  integer byte_index = 0;
  integer frames_done = 0;
  integer final_bytes = -1;
  integer max_rx_level = 0;
  localparam integer FramesToCheck = 100;
  localparam integer FrameBytes = 256;
  localparam integer BeatsPerFrame = FrameBytes/8;

  function automatic logic [7:0] frame_byte(input integer frame, input integer pos);
    begin
      if (pos < 7) frame_byte = 8'h55;
      else if (pos == 7) frame_byte = 8'hd5;
      else if (pos >= FrameBytes-4) frame_byte = 8'(8'h30 + pos - (FrameBytes-4));
      else frame_byte = 8'(pos + frame*8'h25);
    end
  endfunction

  function automatic logic [63:0] beat_bytes(input integer frame, input integer beat);
    logic [63:0] v;
    begin
      v = '0;
      for (int i = 0; i < 8; i++) v[i*8 +: 8] = frame_byte(frame, beat*8+i);
      beat_bytes = v;
    end
  endfunction

  // Continuous minimum-size wire-frame source in the recovered/XGMII clock
  // domain. The transmit adapter itself inserts the standards-derived IFG.
  always_ff @(posedge phy_clk or negedge rst_n) begin
    if (!rst_n) begin
      s_valid <= 1'b0;
      s_data <= '0;
      s_len <= '0;
      s_sof <= 1'b0;
      s_eof <= 1'b0;
      tx_beat_q <= '0;
      tx_frame_q <= '0;
    end else if (!s_valid || s_ready) begin
      s_valid <= 1'b1;
      s_data <= beat_bytes(tx_frame_q, tx_beat_q);
      s_len <= 4'd8;
      s_sof <= (tx_beat_q == 5'd0);
      s_eof <= (tx_beat_q == 5'(BeatsPerFrame-1));
      if (tx_beat_q == 5'(BeatsPerFrame-1)) begin
        tx_beat_q <= 5'd0;
        tx_frame_q <= tx_frame_q + 8'd1;
      end else begin
        tx_beat_q <= tx_beat_q + 5'd1;
      end
    end
  end

  g6lc_net_xgmii_tx #(
    .LogDepth(7), .WatermarkBeats(2)
  ) i_xgmii_tx (
    .sys_clk_i(phy_clk), .sys_rst_ni(rst_n),
    .s_valid_i(s_valid), .s_ready_o(s_ready), .s_data_i(s_data),
    .s_len_i(s_len), .s_sof_i(s_sof), .s_eof_i(s_eof),
    .xgmii_clk_i(phy_clk), .xgmii_rst_ni(rst_n),
    .xgmii_txd_o(xgmii_d), .xgmii_txc_o(xgmii_c),
    .underflow_o(tx_underflow), .protocol_error_o(tx_proto), .level_o(tx_level)
  );

  g6lc_net_xgmii_rx #(
    .LogDepth(7)
  ) i_xgmii_rx (
    .xgmii_clk_i(phy_clk), .xgmii_rst_ni(rst_n),
    .xgmii_rxd_i(xgmii_d), .xgmii_rxc_i(xgmii_c),
    .sys_clk_i(sys_clk), .sys_rst_ni(rst_n),
    .m_valid_o(m_valid), .m_ready_i(m_ready), .m_data_o(m_data),
    .m_len_o(m_len), .m_sof_o(m_sof), .m_eof_o(m_eof),
    .overflow_o(rx_overflow), .protocol_error_o(rx_proto), .level_o(rx_level)
  );

  // Byte-exact checker in the slow system clock domain. Blocking testbench
  // bookkeeping intentionally walks every byte within the accepted beat.
  always @(posedge sys_clk) begin
    if (!rst_n) begin
      byte_index = 0;
      frames_done = 0;
      final_bytes = -1;
      max_rx_level = 0;
    end else begin
      if (32'(rx_level) > 32'(max_rx_level)) max_rx_level = 32'(rx_level);
      if (m_valid && m_ready) begin
        if (m_sof && (byte_index % FrameBytes) != 0) begin
          $display("ERROR unaligned sof byte_index=%0d", byte_index);
          errors = errors + 1;
        end
        for (int i = 0; i < 8; i++) begin
          if (i < m_len) begin
            logic [7:0] exp;
            exp = frame_byte(byte_index / FrameBytes, byte_index % FrameBytes);
            if (m_data[i*8 +: 8] !== exp) begin
              $display("ERROR byte %0d got=%02x exp=%02x", byte_index, m_data[i*8 +: 8], exp);
              errors = errors + 1;
            end
            byte_index = byte_index + 1;
          end
        end
        if (m_eof) begin
          frames_done = frames_done + 1;
          if (frames_done == FramesToCheck) final_bytes = byte_index;
        end
      end
    end
  end

  initial begin
    repeat (6) @(posedge phy_clk);
    rst_n = 1'b1;
    wait (frames_done == FramesToCheck);
    repeat (8) @(posedge sys_clk);
    if (final_bytes != FramesToCheck*FrameBytes) begin
      $display("ERROR byte count got=%0d exp=%0d", final_bytes, FramesToCheck*FrameBytes);
      errors = errors + 1;
    end
    if (tx_underflow || tx_proto || rx_overflow || rx_proto) begin
      $display("ERROR adapter flags txuf=%b txproto=%b rxovf=%b rxproto=%b", tx_underflow, tx_proto, rx_overflow, rx_proto);
      errors = errors + 1;
    end
    $display("INFO clockcomp frames=%0d bytes=%0d max_rx_level=%0d sys_slow_ppm=1000", frames_done, final_bytes, max_rx_level);
    if (errors == 0) $display("PASS tb_g6lc_net_xgmii_clockcomp");
    else $display("FAIL tb_g6lc_net_xgmii_clockcomp errors=%0d", errors);
    $finish(errors != 0);
  end

  initial begin
    #200000;
    $display("FAIL tb_g6lc_net_xgmii_clockcomp timeout frames=%0d bytes=%0d errors=%0d flags=%b%b%b%b", frames_done, byte_index, errors, tx_underflow, tx_proto, rx_overflow, rx_proto);
    $finish(1);
  end
endmodule

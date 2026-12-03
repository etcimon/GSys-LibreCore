// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps

module tb_g6lc_net_pcs64_gearbox_rx;
  localparam int SkewBits = 5;
  logic blk_clk = 1'b0;
  logic pma_clk = 1'b0;
  logic rst_n = 1'b0;
  always #33 blk_clk = ~blk_clk;
  always #8 pma_clk = ~pma_clk;

  logic [63:0] tx_payload = '0;
  logic [1:0] tx_hdr = 2'b01;
  logic tx_valid = 1'b0;
  logic tx_ready, tx_overflow;
  logic [15:0] tx_pma_data;
  logic tx_pma_valid, tx_underflow;

  logic [15:0] rx_pma_data = '0;
  logic rx_pma_valid = 1'b0;
  logic bit_overflow;
  logic [63:0] rx_payload;
  logic [1:0] rx_hdr;
  logic rx_valid;
  logic rx_ready = 1'b1;
  logic block_overflow;
  logic lock;
  logic [6:0] invcnt = '0;
  integer errors = 0;
  integer tx_idx = 0;
  integer locked_blocks = 0;
  integer seq_pos = -1;
  integer total_blocks = 0;
  integer valid_hdrs = 0;
  integer slip_count = 0;

  g6lc_net_pcs64_gearbox_tx txgb (
    .blk_clk_i(blk_clk), .blk_rst_ni(rst_n),
    .payload_i(tx_payload), .hdr_i(tx_hdr), .valid_i(tx_valid), .ready_o(tx_ready), .overflow_o(tx_overflow),
    .pma_clk_i(pma_clk), .pma_rst_ni(rst_n),
    .pma_data_o(tx_pma_data), .pma_valid_o(tx_pma_valid), .underflow_o(tx_underflow)
  );

  // Bit-exact constant-skew channel. bit 0 of each 16-bit unit is first in;
  // 16+SkewBits zero prefix bits make the initial alignment incorrect by a
  // non-multiple-of-16 bit count while keeping the stream continuous.
  logic [127:0] skew_bits = '0;
  integer skew_count = 66 + SkewBits;
  integer si;
  always @(negedge pma_clk) begin
    if (!rst_n) begin
      skew_bits = '0;
      skew_count = 66 + SkewBits;
      rx_pma_data = '0;
      rx_pma_valid = 1'b0;
    end else begin
      if (tx_pma_valid) begin
        for (si = 0; si < 16; si = si + 1) begin
          skew_bits[skew_count + si] = tx_pma_data[si];
        end
        skew_count = skew_count + 16;
      end
      if (skew_count >= 16) begin
        rx_pma_data = skew_bits[15:0];
        rx_pma_valid = 1'b1;
        skew_bits = skew_bits >> 16;
        skew_count = skew_count - 16;
      end else begin
        rx_pma_data = '0;
        rx_pma_valid = 1'b0;
      end
    end
  end

  g6lc_net_pcs64_gearbox_rx #(.ClockCompEn(1'b0), .DescrambleEn(1'b0)) rxgb (
    .pma_clk_i(pma_clk), .pma_rst_ni(rst_n),
    .pma_data_i(rx_pma_data), .pma_valid_i(rx_pma_valid), .bit_overflow_o(bit_overflow),
    .blk_clk_i(blk_clk), .blk_rst_ni(rst_n), .block_lock_o(lock),
    .payload_o(rx_payload), .hdr_o(rx_hdr), .valid_o(rx_valid), .ready_i(rx_ready),
    .block_overflow_o(block_overflow), .clockcomp_drop_o(), .clockcomp_insert_o(), .clockcomp_underflow_o()
  );

  function automatic logic [63:0] block_data(input integer idx);
    logic [63:0] x;
    begin
      // Strongly varying deterministic payload stream. Fixed/periodic payload
      // patterns can create false block lock at offsets close to one block,
      // so this mixer is deliberate validation structure rather than noise.
      x = 64'h9e3779b97f4a7c15 + 64'(idx & 255) * 64'hbf58476d1ce4e5b9;
      x = x ^ (x >> 29);
      x = x * 64'h94d049bb133111eb;
      x = x ^ (x >> 32);
      block_data = {x[63:8], idx[7:0]};
    end
  endfunction

  function automatic logic [1:0] block_hdr(input integer idx);
    begin
      block_hdr = (idx & 2) ? 2'b10 : 2'b01;
    end
  endfunction

  initial begin
    repeat (5) @(posedge blk_clk);
    @(negedge blk_clk);
    rst_n = 1'b1;
    tx_valid = 1'b1;
    tx_payload = block_data(0);
    tx_hdr = block_hdr(0);
    forever begin
      @(negedge blk_clk);
      tx_idx = tx_idx + 1;
      tx_payload = block_data(tx_idx);
      tx_hdr = block_hdr(tx_idx);
    end
  end

  always @(posedge blk_clk) begin
    if (rst_n && rx_valid && rx_ready) begin
      total_blocks = total_blocks + 1;
      if (rx_hdr == 2'b01 || rx_hdr == 2'b10) valid_hdrs = valid_hdrs + 1;
    end
    if (rst_n && lock && rx_valid && rx_ready) begin
      if (seq_pos < 0) begin
        for (int k = 0; k < 256; k++) begin
          if (rx_payload == block_data(k) && rx_hdr == block_hdr(k)) seq_pos = k;
        end
        if (seq_pos < 0) begin
          $display("ERROR no sequence match at lock payload=%h hdr=%b", rx_payload, rx_hdr);
          errors = errors + 1;
        end
      end else begin
        if (rx_payload !== block_data(seq_pos) || rx_hdr !== block_hdr(seq_pos)) begin
          $display("ERROR locked block %0d pos=%0d payload=%h exp=%h hdr=%b exp=%b",
                   locked_blocks, seq_pos, rx_payload, block_data(seq_pos), rx_hdr, block_hdr(seq_pos));
          errors = errors + 1;
        end
      end
      if (seq_pos >= 0) begin
        seq_pos = (seq_pos + 1) & 255;
        locked_blocks = locked_blocks + 1;
      end
    end
  end

  initial begin
    wait (locked_blocks >= 96);
    repeat (4) @(posedge blk_clk);
    if (tx_overflow || tx_underflow) begin
      $display("ERROR tx gearbox flags ovf=%b unf=%b", tx_overflow, tx_underflow);
      errors = errors + 1;
    end
    if (bit_overflow || block_overflow) begin
      $display("ERROR rx gearbox flags bitovf=%b blockovf=%b", bit_overflow, block_overflow);
      errors = errors + 1;
    end
    if (errors == 0) begin
      $display("INFO gearbox rx aligned skew=%0d locked_blocks=%0d invcnt=%0d", SkewBits, locked_blocks, invcnt);
      $display("PASS tb_g6lc_net_pcs64_gearbox_rx");
    end else begin
      $display("FAIL tb_g6lc_net_pcs64_gearbox_rx errors=%0d locked_blocks=%0d", errors, locked_blocks);
    end
    $finish(errors != 0);
  end

  initial begin
    #200000;
    $display("FAIL tb_g6lc_net_pcs64_gearbox_rx timeout lock=%b locked_blocks=%0d seq_pos=%0d invcnt=%0d total=%0d validhdr=%0d rxv=%b",
             lock, locked_blocks, seq_pos, invcnt, total_blocks, valid_hdrs, rx_valid);
    $finish(1);
  end
endmodule

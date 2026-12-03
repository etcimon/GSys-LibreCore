// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// 10GBASE-R 16-bit PMA-data-unit to 66-bit-block receive gearbox. PMA bit 0
// is first in. The aligner keeps the serial bit order in a small shift buffer
// whose bit 0 is the oldest unconsumed bit. Candidate blocks are extracted in
// the PMA clock domain and cross to the receive block clock through the
// network gray-pointer CDC FIFO. Block lock is evaluated at the extraction
// point, and its slip output discards one serial bit in the same domain.
// Entries carry a lock tag across the CDC so stale pre-alignment blocks are
// consumed internally rather than presented to the PCS.

module g6lc_net_pcs64_gearbox_rx (
  input  logic        pma_clk_i,
  input  logic        pma_rst_ni,
  input  logic [15:0] pma_data_i,
  input  logic        pma_valid_i,
  output logic        bit_overflow_o,

  input  logic        blk_clk_i,
  input  logic        blk_rst_ni,
  output logic        block_lock_o,
  output logic [63:0] payload_o,
  output logic [1:0]  hdr_o,
  output logic        valid_o,
  input  logic        ready_i,
  output logic        block_overflow_o
);

  localparam int BitBufWidth = 128;
  localparam int UnitBits = 16;
  localparam int BlockBits = 66;

  // Block lock is evaluated in the PMA/recovered-clock domain at the exact
  // extraction point. This avoids the false realignment feedback created by
  // monitoring blocks after a CDC FIFO: pre-slip blocks would otherwise still
  // be visible to the state machine after the aligner had already moved.
  logic slip_pma;
  logic lock_pma;
  logic [1:0] lock_sync_q;

  g6lc_net_pcs64_blocklock i_blocklock (
    .clk_i(pma_clk_i), .rst_ni(pma_rst_ni),
    .hdr_i(extracted_block[1:0]), .test_en_i(extract_v),
    .block_lock_o(lock_pma), .slip_o(slip_pma),
    .invalid_window_count_o()
  );


  // Lock is consumed by the receive PCS in the block clock domain. It is a
  // slow status indication rather than a bit-rate control signal, so a
  // two-flop synchronizer is sufficient.
  always_ff @(posedge blk_clk_i or negedge blk_rst_ni) begin
    if (!blk_rst_ni) begin
      lock_sync_q <= '0;
    end else begin
      lock_sync_q <= {lock_sync_q[0], lock_pma};
    end
  end
  assign block_lock_o = lock_sync_q[1];

  logic [BitBufWidth-1:0] bits_q;
  logic [7:0] count_q;
  logic [BitBufWidth-1:0] bits_v;
  logic [7:0] count_v;
  logic [65:0] extracted_block;
  logic extract_v;
  logic bit_overflow_v;

  always_comb begin
    bits_v = bits_q;
    count_v = count_q;
    extracted_block = '0;
    extract_v = 1'b0;
    bit_overflow_v = 1'b0;

    if (pma_valid_i) begin
      if (count_v > (BitBufWidth-UnitBits)) begin
        bit_overflow_v = 1'b1;
      end else begin
        // Bits beyond count_q are invariantly zero, so OR-appending the
        // shifted data unit is equivalent to a parallel read-modify-write
        // but has a much smaller write cone.
        bits_v = bits_v | (BitBufWidth'(pma_data_i) << count_v);
        count_v = count_v + 8'(UnitBits);
      end
    end

    if (slip_pma && (count_v != 0)) begin
      bits_v = bits_v >> 1;
      count_v = count_v - 8'd1;
    end else if (count_v >= BlockBits) begin
      extracted_block = bits_v[BlockBits-1:0];
      bits_v = bits_v >> BlockBits;
      count_v = count_v - 8'(BlockBits);
      extract_v = 1'b1;
    end
  end

  always_ff @(posedge pma_clk_i or negedge pma_rst_ni) begin
    if (!pma_rst_ni) begin
      bits_q <= '0;
      count_q <= '0;
    end else begin
      bits_q <= bits_v;
      count_q <= count_v;
    end
  end

  assign bit_overflow_o = bit_overflow_v;

  logic [66:0] fifo_data;
  logic fifo_valid;
  logic fifo_src_ready;
  logic fifo_dst_ready;

  assign block_overflow_o = extract_v && !fifo_src_ready;

  g6lc_net_async_fifo #(
    .Width(67), .LogDepth(3), .SyncStages(2)
  ) i_block_cdc (
    .src_clk_i(pma_clk_i), .src_rst_ni(pma_rst_ni),
    .src_data_i({lock_pma, extracted_block}), .src_valid_i(extract_v), .src_ready_o(fifo_src_ready),
    .dst_clk_i(blk_clk_i), .dst_rst_ni(blk_rst_ni),
    .dst_data_o(fifo_data), .dst_valid_o(fifo_valid), .dst_ready_i(fifo_dst_ready),
    .dst_level_o()
  );

  // Entries extracted before lock are consumed internally. Only entries that
  // were already known-locked in the extraction domain are presented to the
  // PCS, preventing stale pre-slip blocks from crossing the clock boundary.
  assign fifo_dst_ready = ready_i || !fifo_data[66] || !block_lock_o;
  assign valid_o = fifo_valid && fifo_data[66] && block_lock_o;
  assign hdr_o = fifo_data[1:0];
  assign payload_o = fifo_data[65:2];

endmodule

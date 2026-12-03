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
// consumed internally rather than presented to the PCS. In the production
// descrambling configuration the CDC carries plaintext blocks: clock
// compensation may delete idle blocks only after descrambling, because a
// downstream self-synchronizing descrambler cannot skip scrambled wire blocks.

module g6lc_net_pcs64_gearbox_rx #(
  parameter bit ClockCompEn = 1'b1,
  parameter bit DescrambleEn = 1'b1,
  parameter integer ClockCompHigh = 4,
  parameter integer ClockCompLow = 4
) (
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
  output logic        block_overflow_o,
  output logic        clockcomp_drop_o,
  output logic        clockcomp_insert_o,
  output logic        clockcomp_underflow_o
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
      if (32'(count_v) > (BitBufWidth-UnitBits)) begin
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
    end else if (32'(count_v) >= BlockBits) begin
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

  // Clock compensation must occur before the extracted-block CDC FIFO but
  // after descrambling. Deleting scrambled blocks would remove feedback state
  // needed by a downstream self-synchronizing descrambler; deleting recovered
  // plaintext idle blocks does not have that problem. DescrambleEn may be
  // disabled in block-aligned aligner tests that intentionally inject raw
  // plaintext blocks rather than a scrambled wire stream.
  logic [63:0] cc_desc_data;
  logic [1:0]  cc_desc_hdr;
  logic        cc_valid_q;
  logic [65:0] cc_block_q;
  logic        cc_lock_q;
  logic        cc_idle;
  logic        cc_drop;
  logic        cc_push;
  logic [65:0] cc_out_block;
  logic [3:0]  fifo_src_level;
  logic [3:0]  fifo_dst_level;
  logic        cc_prev_ends_idle_q;
  logic        cc_ends_idle;

  g6lc_net_pcs64_scrambler #(
    .Descramble(1'b1)
  ) i_clockcomp_descrambler (
    .clk_i(pma_clk_i), .rst_ni(pma_rst_ni),
    .data_i(extracted_block[65:2]), .hdr_i(extracted_block[1:0]), .en_i(extract_v),
    .data_o(cc_desc_data), .hdr_o(cc_desc_hdr)
  );

  // Continuous PMA input extracts a block no more often than once every four
  // PMA16 cycles. One pipeline stage is therefore sufficient to align the
  // original block with the monitor descrambler's one-cycle output latency.
  always_ff @(posedge pma_clk_i or negedge pma_rst_ni) begin
    if (!pma_rst_ni) begin
      cc_valid_q <= 1'b0;
      cc_block_q <= '0;
      cc_lock_q <= 1'b0;
    end else begin
      if (extract_v) begin
        cc_valid_q <= 1'b1;
        cc_block_q <= extracted_block;
        cc_lock_q <= lock_pma;
      end else begin
        cc_valid_q <= 1'b0;
      end
    end
  end

  // A pure idle control block is sync 01, block type 1e and all-zero control
  // codes. Such blocks may be deleted only when the preceding stream block
  // already ends with at least one idle character. This preserves the IEEE
  // clock-compensation invariant that deletion never removes the final idle
  // of the inter-packet gap. Data blocks are never deleted. If the local
  // block clock is faster, downstream valid gaps are decoded as inserted idle
  // characters by the PCS decoder.
  assign cc_out_block = DescrambleEn ? {cc_desc_data, cc_desc_hdr} : cc_block_q;
  assign cc_idle = DescrambleEn && (cc_desc_hdr == 2'b01) && (cc_desc_data == 64'h0000_0000_0000_001e);
  assign cc_ends_idle = DescrambleEn && (cc_desc_hdr == 2'b01) &&
    (cc_desc_data[63:57] == 7'h00) &&
    ((cc_desc_data[7:0] == 8'h1e) || (cc_desc_data[7:0] == 8'h4b) ||
     ((cc_desc_data[7:0] >= 8'h87) && (cc_desc_data[7:0] <= 8'he1)));
  assign cc_drop = ClockCompEn && cc_valid_q && cc_idle && cc_prev_ends_idle_q &&
    (fifo_src_level >= 4'(ClockCompHigh));
  assign cc_push = cc_valid_q && !cc_drop;
  assign clockcomp_drop_o = cc_drop;

  always_ff @(posedge pma_clk_i or negedge pma_rst_ni) begin
    if (!pma_rst_ni) begin
      cc_prev_ends_idle_q <= 1'b0;
    end else if (cc_valid_q) begin
      cc_prev_ends_idle_q <= cc_ends_idle;
    end
  end

  logic [66:0] fifo_data;
  logic fifo_valid;
  logic fifo_src_ready;
  logic fifo_dst_ready;

  assign block_overflow_o = cc_push && !fifo_src_ready;

  g6lc_net_async_fifo #(
    .Width(67), .LogDepth(3), .SyncStages(2)
  ) i_block_cdc (
    .src_clk_i(pma_clk_i), .src_rst_ni(pma_rst_ni),
    .src_data_i({cc_lock_q, cc_out_block}), .src_valid_i(cc_push), .src_ready_o(fifo_src_ready),
    .dst_clk_i(blk_clk_i), .dst_rst_ni(blk_rst_ni),
    .dst_data_o(fifo_data), .dst_valid_o(fifo_valid), .dst_ready_i(fifo_dst_ready),
    .dst_level_o(fifo_dst_level), .src_level_o(fifo_src_level)
  );

  // Entries extracted before lock are consumed internally. Only entries that
  // were already known-locked in the extraction domain are presented to the
  // PCS, preventing stale pre-slip blocks from crossing the clock boundary.
  // Once locked, clock compensation inserts plaintext idle blocks when the
  // CDC is empty outside a frame. A permanent transmit gap therefore becomes
  // continuous receive idles rather than repeated/stale decoder output. If
  // the FIFO empties inside a frame, no legal idle insertion exists; the
  // stream remains continuous but clockcomp_underflow_o marks the corrupted
  // frame. At Ethernet ppm tolerances the buffer drift across a maximum-size
  // frame is far below one block, so this condition represents a clocking or
  // integration fault rather than normal operation.
  function automatic logic is_start_block(input logic [65:0] blk);
    begin
      is_start_block = (blk[1:0] == 2'b01) &&
        ((blk[9:2] == 8'h78) || (blk[9:2] == 8'h33));
    end
  endfunction

  function automatic logic is_term_block(input logic [65:0] blk);
    begin
      unique case (blk[9:2])
        8'h87, 8'h99, 8'haa, 8'hb4, 8'hcc, 8'hd2, 8'he1, 8'hff:
          is_term_block = (blk[1:0] == 2'b01);
        default: is_term_block = 1'b0;
      endcase
    end
  endfunction

  logic fifo_locked_valid;
  logic fifo_start_block;
  logic hold_start;
  logic fifo_out_valid;
  logic discard_fifo;
  logic consume_fifo;
  logic cc_output_empty;
  logic cc_output_valid;
  logic cc_output_fire;
  logic [65:0] cc_output_block;
  logic in_frame_q;

  assign fifo_locked_valid = fifo_valid && fifo_data[66] && block_lock_o;
  assign fifo_start_block = fifo_locked_valid && is_start_block(fifo_data[65:0]);
  // Do not release a new frame with an almost-empty elastic buffer. While
  // the START block is held, the continuing wire stream naturally centers
  // the FIFO and the output inserts legal inter-frame idles. This prevents
  // the first frame data block from being consumed with zero phase margin.
  assign hold_start = ClockCompEn && !in_frame_q && fifo_start_block &&
    (fifo_dst_level < 4'(ClockCompLow));
  assign fifo_out_valid = fifo_locked_valid && !hold_start;
  assign discard_fifo = fifo_valid && (!fifo_data[66] || !block_lock_o);
  assign cc_output_empty = !fifo_out_valid;
  assign cc_output_valid = fifo_out_valid ||
    (ClockCompEn && block_lock_o && cc_output_empty);
  assign valid_o = cc_output_valid;
  assign cc_output_block = fifo_out_valid ? fifo_data[65:0] : {64'h0000_0000_0000_001e, 2'b01};
  assign hdr_o = cc_output_block[1:0];
  assign payload_o = cc_output_block[65:2];
  assign cc_output_fire = cc_output_valid && ready_i;
  assign consume_fifo = fifo_out_valid && cc_output_fire;
  assign fifo_dst_ready = consume_fifo || discard_fifo;
  assign clockcomp_insert_o = ClockCompEn && cc_output_fire && cc_output_empty && !in_frame_q;
  assign clockcomp_underflow_o = ClockCompEn && cc_output_fire && cc_output_empty && in_frame_q;

  always_ff @(posedge blk_clk_i or negedge blk_rst_ni) begin
    if (!blk_rst_ni) begin
      in_frame_q <= 1'b0;
    end else if (cc_output_fire) begin
      if (is_start_block(cc_output_block)) begin
        in_frame_q <= 1'b1;
      end else if (is_term_block(cc_output_block)) begin
        in_frame_q <= 1'b0;
      end
    end
  end

endmodule

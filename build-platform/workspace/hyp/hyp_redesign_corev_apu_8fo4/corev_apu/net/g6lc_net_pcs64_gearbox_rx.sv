// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// 10GBASE-R 16-bit PMA-data-unit to 66-bit-block receive gearbox.
// Logarithmic 2-stage constant-shift network + H-PT1/A146 byte-sliced datapath:
//   - Decouples `count_q`, `extract_v`, `bit_overflow_o` from 128-bit `bits_q`!
//   - Replaces 128-bit variable `<< count_v` -> `>> 1 / >> 66` serial barrel-shift
//     chain with an explicit 3-bit fine shift + 16-byte lane-aligned OR + byte-sliced
//     3-way shift select!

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
  localparam int UnitBits    = 16;
  localparam int BlockBits   = 66;

  logic slip_pma, lock_pma;
  logic [1:0] lock_sync_q;

  logic [BitBufWidth-1:0] bits_q;
  logic [7:0]             count_q;
  logic [65:0]            extracted_block;
  logic                   extract_v;

  // Standalone count/control precomputes directly off `count_q`!
  wire pma_ovf     = (count_q > 8'(BitBufWidth - UnitBits));
  wire do_append   = pma_valid_i && !pma_ovf;
  assign bit_overflow_o = pma_valid_i && pma_ovf;

  wire [7:0] cnt_p16    = count_q + 8'd16;
  wire [7:0] count_mid  = do_append ? cnt_p16 : count_q;
  wire       mid_nz     = do_append ? 1'b1    : (count_q != 8'd0);
  wire       mid_ge66   = do_append ? (count_q >= 8'd50) : (count_q >= 8'd66);
  wire       do_slip    = slip_pma && mid_nz;
  wire       do_extract = !do_slip && mid_ge66;
  assign extract_v      = do_extract;

  wire [7:0] cnt_m1     = count_q - 8'd1;
  wire [7:0] cnt_p15    = count_q + 8'd15;
  wire [7:0] cnt_m66    = count_q - 8'd66;
  wire [7:0] cnt_m50    = count_q - 8'd50;
  logic [7:0] count_next;
  always_comb begin : p_cnt_next
    if (do_slip)         count_next = do_append ? cnt_p15 : cnt_m1;
    else if (do_extract) count_next = do_append ? cnt_m50 : cnt_m66;
    else                 count_next = count_mid;
  end

  // Logarithmic 2-level shift for 16-bit `pma_data_i << count_q` (count_q <= 112):
  //   Level 1: 3-bit fine shift `count_q[2:0]` -> 24-bit `pma_fine` (3 bytes!)
  //   Level 2: 4-bit byte-lane place `count_q[6:3]` -> per-byte OR into `bits_mid`!
  logic [23:0] pma_fine;
  always_comb begin : p_pma_fine
    unique case (count_q[2:0])
      3'd0: pma_fine = {8'h00, pma_data_i};
      3'd1: pma_fine = {7'h00, pma_data_i, 1'b0};
      3'd2: pma_fine = {6'h00, pma_data_i, 2'b0};
      3'd3: pma_fine = {5'h00, pma_data_i, 3'b0};
      3'd4: pma_fine = {4'h0,  pma_data_i, 4'h0};
      3'd5: pma_fine = {3'b0,  pma_data_i, 5'b0};
      3'd6: pma_fine = {2'b0,  pma_data_i, 6'b0};
      3'd7: pma_fine = {1'b0,  pma_data_i, 7'b0};
    endcase
  end

  logic [127:0] bits_mid;
  for (genvar b = 0; b < 16; b++) begin : gen_append_byte
    wire hit_b0 = do_append && (count_q[6:3] == 4'(b));
    wire hit_b1 = do_append && (b >= 1) && (count_q[6:3] == 4'(b - 1));
    wire hit_b2 = do_append && (b >= 2) && (count_q[6:3] == 4'(b - 2));
    wire [7:0] app_byte = ({8{hit_b0}} & pma_fine[7:0])   |
                          ({8{hit_b1}} & pma_fine[15:8])  |
                          ({8{hit_b2}} & pma_fine[23:16]);
    assign bits_mid[b*8 +: 8] = bits_q[b*8 +: 8] | app_byte;
  end

  // Extracted block directly from low 66 bits of `bits_mid` (before slip/extract shift!).
  for (genvar bg = 0; bg < 9; bg++) begin : gen_ext_blk
    localparam int LO = bg * 8;
    localparam int HI = ((LO + 7) < 66) ? (LO + 7) : 65;
    logic ex_b;
    assign ex_b = do_extract;
    assign extracted_block[HI:LO] = ex_b ? bits_mid[HI:LO] : '0;
  end

  // Byte-sliced next-state `bits_q` (`>> 1`, `>> 66`, or hold `bits_mid`, <=8 loads per select!)
  wire [127:0] bits_shr1  = {1'b0,  bits_mid[127:1]};
  wire [127:0] bits_shr66 = {66'h0, bits_mid[127:66]};
  for (genvar b = 0; b < 16; b++) begin : gen_bits_ff
    logic ds_b, de_b, dk_b;
    assign ds_b = do_slip;
    assign de_b = do_extract;
    assign dk_b = !do_slip && !do_extract;
    wire [7:0] nxt_b = ({8{ds_b}} & bits_shr1[b*8 +: 8])  |
                       ({8{de_b}} & bits_shr66[b*8 +: 8]) |
                       ({8{dk_b}} & bits_mid[b*8 +: 8]);
    always_ff @(posedge pma_clk_i or negedge pma_rst_ni) begin : p_bq
      if (!pma_rst_ni) bits_q[b*8 +: 8] <= '0;
      else             bits_q[b*8 +: 8] <= nxt_b;
    end
  end

  always_ff @(posedge pma_clk_i or negedge pma_rst_ni) begin : p_cnt_ff
    if (!pma_rst_ni) count_q <= '0;
    else             count_q <= count_next;
  end

  g6lc_net_pcs64_blocklock i_blocklock (
    .clk_i(pma_clk_i), .rst_ni(pma_rst_ni),
    .hdr_i(extracted_block[1:0]), .test_en_i(extract_v),
    .block_lock_o(lock_pma), .slip_o(slip_pma),
    .invalid_window_count_o()
  );

  always_ff @(posedge blk_clk_i or negedge blk_rst_ni) begin
    if (!blk_rst_ni) lock_sync_q <= '0;
    else             lock_sync_q <= {lock_sync_q[0], lock_pma};
  end
  assign block_lock_o = lock_sync_q[1];

  logic [63:0] cc_desc_data;
  logic [1:0]  cc_desc_hdr;
  logic        cc_valid_q, cc_lock_q, cc_prev_ends_idle_q;
  logic [65:0] cc_block_q, cc_out_block;
  logic [3:0]  fifo_src_level, fifo_dst_level;

  g6lc_net_pcs64_scrambler #(
    .Descramble(1'b1)
  ) i_clockcomp_descrambler (
    .clk_i(pma_clk_i), .rst_ni(pma_rst_ni),
    .data_i(extracted_block[65:2]), .hdr_i(extracted_block[1:0]), .en_i(extract_v),
    .data_o(cc_desc_data), .hdr_o(cc_desc_hdr)
  );

  always_ff @(posedge pma_clk_i or negedge pma_rst_ni) begin : p_cc_meta
    if (!pma_rst_ni) begin
      cc_valid_q <= 1'b0;
      cc_lock_q  <= 1'b0;
    end else begin
      cc_valid_q <= extract_v;
      if (extract_v) cc_lock_q <= lock_pma;
    end
  end
  for (genvar bg = 0; bg < 9; bg++) begin : gen_cc_blk_b
    localparam int LO = bg * 8;
    localparam int HI = ((LO + 7) < 66) ? (LO + 7) : 65;
    logic ex_b;
    assign ex_b = extract_v;
    always_ff @(posedge pma_clk_i or negedge pma_rst_ni) begin : p_cb
      if (!pma_rst_ni) cc_block_q[HI:LO] <= '0;
      else if (ex_b)   cc_block_q[HI:LO] <= extracted_block[HI:LO];
    end
  end

  assign cc_out_block = DescrambleEn ? {cc_desc_data, cc_desc_hdr} : cc_block_q;
  // 16-bit chunked idle detection (<6 FO4!)
  wire desc_hi_zero = (cc_desc_data[23:8]  == 16'h0) && (cc_desc_data[39:24] == 16'h0) &&
                      (cc_desc_data[55:40] == 16'h0) && (cc_desc_data[63:56] == 8'h0);
  wire cc_idle      = DescrambleEn && (cc_desc_hdr == 2'b01) && (cc_desc_data[7:0] == 8'h1e) && desc_hi_zero;
  wire cc_ends_idle = DescrambleEn && (cc_desc_hdr == 2'b01) && (cc_desc_data[63:57] == 7'h00) &&
                      ((cc_desc_data[7:0] == 8'h1e) || (cc_desc_data[7:0] == 8'h4b) ||
                       ((cc_desc_data[7:0] >= 8'h87) && (cc_desc_data[7:0] <= 8'he1)));
  wire cc_drop = ClockCompEn && cc_valid_q && cc_idle && cc_prev_ends_idle_q &&
                 (fifo_src_level >= 4'(ClockCompHigh));
  wire cc_push = cc_valid_q && !cc_drop;
  assign clockcomp_drop_o = cc_drop;

  always_ff @(posedge pma_clk_i or negedge pma_rst_ni) begin
    if (!pma_rst_ni)     cc_prev_ends_idle_q <= 1'b0;
    else if (cc_valid_q) cc_prev_ends_idle_q <= cc_ends_idle;
  end

  logic [66:0] fifo_data;
  logic fifo_valid, fifo_src_ready, fifo_dst_ready;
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

  // Inline start/term decode on `fifo_data[9:0]` (idle block 0x1e is neither start nor term!).
  wire fd_hdr_ctrl  = (fifo_data[1:0] == 2'b01);
  wire fd_is_start  = fd_hdr_ctrl && ((fifo_data[9:2] == 8'h78) || (fifo_data[9:2] == 8'h33));
  logic fd_is_term;
  always_comb begin : p_fd_term
    unique case (fifo_data[9:2])
      8'h87, 8'h99, 8'haa, 8'hb4, 8'hcc, 8'hd2, 8'he1, 8'hff: fd_is_term = fd_hdr_ctrl;
      default: fd_is_term = 1'b0;
    endcase
  end

  logic in_frame_q;
  wire fifo_locked_valid = fifo_valid && fifo_data[66] && block_lock_o;
  wire hold_start        = ClockCompEn && !in_frame_q && fifo_locked_valid && fd_is_start &&
                           (fifo_dst_level < 4'(ClockCompLow));
  wire fifo_out_valid    = fifo_locked_valid && !hold_start;
  wire discard_fifo      = fifo_valid && (!fifo_data[66] || !block_lock_o);
  wire cc_output_empty   = !fifo_out_valid;
  wire cc_output_valid   = fifo_out_valid || (ClockCompEn && block_lock_o);
  wire cc_output_fire    = cc_output_valid && ready_i;

  assign valid_o               = cc_output_valid;
  assign hdr_o                 = fifo_out_valid ? fifo_data[1:0] : 2'b01;
  assign fifo_dst_ready        = (fifo_out_valid && cc_output_fire) || discard_fifo;
  assign clockcomp_insert_o    = ClockCompEn && cc_output_fire && cc_output_empty && !in_frame_q;
  assign clockcomp_underflow_o = ClockCompEn && cc_output_fire && cc_output_empty &&  in_frame_q;

  // A146 per-byte replicated `fifo_out_valid` select on 64-bit `payload_o` (fixes 21.35 FO4 at L261!)
  localparam logic [63:0] IDLE_PAY = 64'h0000_0000_0000_001e;
  for (genvar b = 0; b < 8; b++) begin : gen_pay_b
    logic fov_b;
    assign fov_b = fifo_out_valid;
    assign payload_o[b*8 +: 8] = fov_b ? fifo_data[2 + b*8 +: 8] : IDLE_PAY[b*8 +: 8];
  end

  // Note: when `!fifo_out_valid`, the emitted idle block (0x1e) is neither start nor term!
  always_ff @(posedge blk_clk_i or negedge blk_rst_ni) begin : p_in_frame
    if (!blk_rst_ni) begin
      in_frame_q <= 1'b0;
    end else if (cc_output_fire && fifo_out_valid) begin
      if (fd_is_start)     in_frame_q <= 1'b1;
      else if (fd_is_term) in_frame_q <= 1'b0;
    end
  end

endmodule

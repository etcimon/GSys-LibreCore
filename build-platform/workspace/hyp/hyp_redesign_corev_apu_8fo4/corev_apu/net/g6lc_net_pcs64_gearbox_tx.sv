// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// 10GBASE-R 66-bit-block to 16-bit PMA-data-unit gearbox.
// Stationary H-PT2 LCM(66, 16) = 528-bit slice architecture:
//   - Write pointer takes ONLY 8 discrete 66-bit slot positions (0..7).
//   - Read pointer takes ONLY 33 discrete 16-bit unit positions (0..32).
//   - Eliminates both 528-bit dynamic indexed `[wr_ptr_q +: 66]` write mux
//     and `[rd_ptr_q +: 16]` read mux, plus A118 parallel count candidates!

module g6lc_net_pcs64_gearbox_tx (
  input  logic        blk_clk_i,
  input  logic        blk_rst_ni,
  input  logic [63:0] payload_i,
  input  logic [1:0]  hdr_i,
  input  logic        valid_i,
  output logic        ready_o,
  output logic        overflow_o,

  input  logic        pma_clk_i,
  input  logic        pma_rst_ni,
  output logic [15:0] pma_data_o,
  output logic        pma_valid_o,
  output logic        underflow_o
);

  localparam int BufBits   = 528;
  localparam int BlockBits = 66;
  localparam int UnitBits  = 16;
  localparam int PrimeBits = 132;
  localparam int PtrW      = 10;
  localparam logic [PtrW-1:0] UnitBitsW     = PtrW'(UnitBits);
  localparam logic [PtrW-1:0] AppendMaxNoC  = PtrW'(BufBits - BlockBits);
  localparam logic [PtrW-1:0] AppendMaxWithC= PtrW'(BufBits - BlockBits + UnitBits);
  localparam logic [PtrW:0]   PrimeBitsXW   = (PtrW+1)'(PrimeBits);

  logic [65:0] fifo_data;
  logic        fifo_valid;
  logic        fifo_ready;
  logic        fifo_src_ready;

  assign ready_o    = fifo_src_ready;
  assign overflow_o = valid_i && !fifo_src_ready;

  g6lc_net_async_fifo #(
    .Width(66), .LogDepth(3), .SyncStages(2)
  ) i_block_cdc (
    .src_clk_i(blk_clk_i), .src_rst_ni(blk_rst_ni),
    .src_data_i({payload_i, hdr_i}), .src_valid_i(valid_i), .src_ready_o(fifo_src_ready),
    .dst_clk_i(pma_clk_i), .dst_rst_ni(pma_rst_ni),
    .dst_data_o(fifo_data), .dst_valid_o(fifo_valid), .dst_ready_i(fifo_ready),
    .dst_level_o(), .src_level_o()
  );

  logic [BufBits-1:0] bits_q;
  logic [5:0]         rd_idx_q;   // 0..32 (528 / 16 = 33 units)
  logic [2:0]         wr_idx_q;   // 0..7  (528 / 66 = 8 blocks)
  logic [PtrW-1:0]    count_q;
  logic               primed_q, ge_unit_q;

  // A134 + A118 PushSelect: `consume` is a 2-input gate off flops, and all four
  // count candidates (`-16`, `+66`, `+50`, `+0`) compute in parallel off `count_q`!
  wire consume = primed_q && ge_unit_q;
  wire room_no_cons   = (count_q <= AppendMaxNoC);
  wire room_with_cons = (count_q <= AppendMaxWithC);
  assign fifo_ready = fifo_valid && (consume ? room_with_cons : room_no_cons);
  wire append = fifo_ready;

  wire [PtrW:0] cnt_m16 = {1'b0, count_q} - (PtrW+1)'(UnitBits);
  wire [PtrW:0] cnt_p66 = {1'b0, count_q} + (PtrW+1)'(BlockBits);
  wire [PtrW:0] cnt_p50 = {1'b0, count_q} + (PtrW+1)'(BlockBits - UnitBits);
  logic [PtrW:0] count_next;
  always_comb begin : p_cnt_mux
    unique case ({consume, append})
      2'b10: count_next = cnt_m16;
      2'b01: count_next = cnt_p66;
      2'b11: count_next = cnt_p50;
      default: count_next = {1'b0, count_q};
    endcase
  end

  // Stationary 33:1 one-hot gather over 16-bit unit slices (`H-PT2`: zero 528-bit dynamic index!)
  logic [32:0] rd_oh;
  for (genvar u = 0; u < 33; u++) begin : gen_rd_oh
    assign rd_oh[u] = consume && (rd_idx_q == 6'(u));
  end
  for (genvar b = 0; b < 16; b++) begin : gen_pma_col
    logic [32:0] col;
    for (genvar u = 0; u < 33; u++) begin : gen_u
      assign col[u] = rd_oh[u] & bits_q[u*16 + b];
    end
    assign pma_data_o[b] = |col;
  end

  assign pma_valid_o = consume;
  assign underflow_o = primed_q && !ge_unit_q;

  // Stationary 8-slot 66-bit block writes (`H-PT2`: each 66-bit slot has its own 1-bit enable!)
  for (genvar s = 0; s < 8; s++) begin : gen_wr_slot
    wire slot_we = append && (wr_idx_q == 3'(s));
    for (genvar bg = 0; bg < 9; bg++) begin : gen_slot_b
      localparam int LO = bg * 8;
      localparam int HI = ((LO + 7) < 66) ? (LO + 7) : 65;
      logic we_b;
      assign we_b = slot_we;
      always_ff @(posedge pma_clk_i or negedge pma_rst_ni) begin : p_bits_s
        if (!pma_rst_ni) bits_q[s*66 + LO +: (HI - LO + 1)] <= '0;
        else if (we_b)   bits_q[s*66 + LO +: (HI - LO + 1)] <= fifo_data[HI:LO];
      end
    end
  end

  always_ff @(posedge pma_clk_i or negedge pma_rst_ni) begin : p_ptrs
    if (!pma_rst_ni) begin
      rd_idx_q  <= 6'd0;
      wr_idx_q  <= 3'd0;
      count_q   <= '0;
      primed_q  <= 1'b0;
      ge_unit_q <= 1'b0;
    end else begin
      if (consume) rd_idx_q <= (rd_idx_q == 6'd32) ? 6'd0 : (rd_idx_q + 6'd1);
      if (append)  wr_idx_q <= wr_idx_q + 3'd1;
      count_q   <= count_next[PtrW-1:0];
      ge_unit_q <= (count_next[PtrW-1:0] >= UnitBitsW);
      if (!primed_q && (count_next >= PrimeBitsXW)) primed_q <= 1'b1;
    end
  end

endmodule

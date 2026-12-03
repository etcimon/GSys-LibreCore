// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// 10GBASE-R 66-bit-block to 16-bit PMA-data-unit gearbox. The PMA vector is
// transmitted bit 0 first. Each input block is packed as synchronization
// header bit 0, synchronization header bit 1, then payload bits 0..63; this
// matches the Clause-49 first-bit-out ordering for the internal block-aligned
// representation used by the PCS channel. The implementation uses a 528-bit
// circular bit register (the least common multiple of 66 and 16), so neither
// a block append nor a 16-bit read ever wraps across the end of the register.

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

  localparam int BufBits = 528;
  localparam int BlockBits = 66;
  localparam int UnitBits = 16;
  localparam int PrimeBits = 132;
  localparam int PtrW = 10;
  localparam logic [PtrW-1:0] UnitBitsW = PtrW'(UnitBits);
  localparam logic [PtrW:0] AppendSpaceXW = (PtrW+1)'(BufBits-BlockBits);
  localparam logic [PtrW:0] PrimeBitsXW = (PtrW+1)'(PrimeBits);

  logic [65:0] fifo_data;
  logic        fifo_valid;
  logic        fifo_ready;
  logic        fifo_src_ready;

  assign ready_o = fifo_src_ready;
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
  logic [PtrW-1:0]   rd_ptr_q;
  logic [PtrW-1:0]   wr_ptr_q;
  logic [PtrW-1:0]   count_q;
  logic              primed_q;

  logic consume;
  logic append;
  logic [PtrW:0] count_after_consume;
  logic [PtrW:0] count_after_append;

  assign consume = primed_q && (count_q >= UnitBitsW);
  assign count_after_consume = {1'b0, count_q} - (consume ? (PtrW+1)'(UnitBits) : (PtrW+1)'(0));
  assign fifo_ready = fifo_valid && (count_after_consume <= AppendSpaceXW);
  assign append = fifo_ready;
  assign count_after_append = count_after_consume + (append ? (PtrW+1)'(BlockBits) : (PtrW+1)'(0));

  assign pma_valid_o = consume;
  assign pma_data_o = consume ? bits_q[rd_ptr_q +: UnitBits] : '0;
  assign underflow_o = primed_q && (count_q < UnitBitsW);

  function automatic logic [PtrW-1:0] inc_rd(input logic [PtrW-1:0] ptr);
    begin
      inc_rd = (ptr == PtrW'(BufBits-UnitBits)) ? '0 : ptr + PtrW'(UnitBits);
    end
  endfunction

  function automatic logic [PtrW-1:0] inc_wr(input logic [PtrW-1:0] ptr);
    begin
      inc_wr = (ptr == PtrW'(BufBits-BlockBits)) ? '0 : ptr + PtrW'(BlockBits);
    end
  endfunction

  always_ff @(posedge pma_clk_i or negedge pma_rst_ni) begin
    if (!pma_rst_ni) begin
      bits_q <= '0;
      rd_ptr_q <= '0;
      wr_ptr_q <= '0;
      count_q <= '0;
      primed_q <= 1'b0;
    end else begin
      if (consume) begin
        rd_ptr_q <= inc_rd(rd_ptr_q);
      end
      if (append) begin
        bits_q[wr_ptr_q +: BlockBits] <= fifo_data;
        wr_ptr_q <= inc_wr(wr_ptr_q);
      end
      count_q <= count_after_append[PtrW-1:0];
      if (!primed_q && (count_after_append >= PrimeBitsXW)) begin
        primed_q <= 1'b1;
      end
    end
  end

  initial begin
    if ((BufBits % BlockBits) != 0 || (BufBits % UnitBits) != 0) begin
      $fatal(1, "gearbox buffer must be an integer multiple of block and unit widths");
    end
  end

endmodule

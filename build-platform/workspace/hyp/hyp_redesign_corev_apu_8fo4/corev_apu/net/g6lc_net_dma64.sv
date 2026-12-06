// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Adapter from the network leaf exact-length memory abstraction to the
// first-party single-beat 64-bit DMA seam used by the SoC integration.
// Reads may be pipelined: their low-address-bit shifts are retained in a
// small in-order FIFO because the fixed-ID AXI adapter returns read data in
// request order. Write acceptance may pipeline while completion responses are
// counted in order; the downstream AXI adapter remains the read/write ordering
// barrier that preserves virtio publication and cache-invalidation ordering.
// Unaligned reads are aligned down and right-shifted; queue engines never
// request a read crossing an eight-byte boundary.

module g6lc_net_dma64 #(
  parameter integer ReadDepth = 8
) (
    input  logic        clk_i,
    input  logic        rst_ni,

    input  logic        mem_req_valid_i,
    output logic        mem_req_ready_o,
    input  logic        mem_req_write_i,
    input  logic [63:0] mem_addr_i,
    input  logic [2:0]  mem_len_i,
    input  logic [63:0] mem_wdata_i,
    input  logic [7:0]  mem_wstrb_i,
    output logic        mem_rsp_valid_o,
    output logic [63:0] mem_rdata_o,

    output logic        dma_req_o,
    input  logic        dma_gnt_i,
    output logic        dma_we_o,
    output logic [63:0] dma_addr_o,
    output logic [63:0] dma_wdata_o,
    output logic [7:0]  dma_be_o,
    input  logic        dma_rvalid_i,
    input  logic [63:0] dma_rdata_i,
    input  logic        dma_err_i
);

  localparam integer PtrW = (ReadDepth > 1) ? $clog2(ReadDepth) : 1;
  localparam logic [PtrW:0] ReadDepthCount = (PtrW+1)'(ReadDepth);

  logic [2:0] rd_shift_q [ReadDepth];
  logic [PtrW-1:0] rd_wptr_q, rd_rptr_q;
  logic [PtrW:0] rd_count_q;
  logic [PtrW:0] wr_count_q;
  logic read_full, write_full, req_fire, read_fire, write_fire, read_rsp, write_rsp;

  assign read_full = rd_count_q == ReadDepthCount;
  assign write_full = wr_count_q == ReadDepthCount;
  assign dma_req_o = mem_req_valid_i &&
                     (!mem_req_write_i || ((rd_count_q == 0) && !write_full)) &&
                     (mem_req_write_i  || ((wr_count_q == 0) && !read_full));
  assign dma_we_o = mem_req_write_i;
  assign dma_addr_o = mem_req_write_i ? mem_addr_i : (mem_addr_i & ~64'h7);
  assign dma_wdata_o = mem_wdata_i;
  assign dma_be_o = mem_wstrb_i;
  assign mem_req_ready_o = dma_gnt_i &&
                           (!mem_req_write_i || ((rd_count_q == 0) && !write_full)) &&
                           (mem_req_write_i  || ((wr_count_q == 0) && !read_full));
  assign req_fire = mem_req_valid_i && mem_req_ready_o;
  assign read_fire = req_fire && !mem_req_write_i;
  assign write_fire = req_fire && mem_req_write_i;
  assign write_rsp = dma_rvalid_i && (wr_count_q != 0);
  assign read_rsp = dma_rvalid_i && (wr_count_q == 0);

  function automatic logic [PtrW-1:0] ptr_next(input logic [PtrW-1:0] ptr);
    if (ptr == PtrW'(ReadDepth-1)) return '0;
    return ptr + 1'b1;
  endfunction

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rd_wptr_q <= '0;
      rd_rptr_q <= '0;
      rd_count_q <= '0;
      wr_count_q <= '0;
      mem_rsp_valid_o <= 1'b0;
      mem_rdata_o <= 64'h0;
    end else begin
      mem_rsp_valid_o <= 1'b0;

      if (write_rsp) begin
        mem_rsp_valid_o <= 1'b1;
        mem_rdata_o <= 64'h0;
      end

      if (read_fire) begin
        rd_shift_q[rd_wptr_q] <= mem_addr_i[2:0];
        rd_wptr_q <= ptr_next(rd_wptr_q);
      end
      if (read_rsp) begin
        mem_rsp_valid_o <= 1'b1;
        mem_rdata_o <= dma_rdata_i >> ({29'h0, rd_shift_q[rd_rptr_q], 3'b000});
        rd_rptr_q <= ptr_next(rd_rptr_q);
      end

      unique case ({read_fire, read_rsp})
        2'b10: rd_count_q <= rd_count_q + 1'b1;
        2'b01: rd_count_q <= rd_count_q - 1'b1;
        default: rd_count_q <= rd_count_q;
      endcase
      unique case ({write_fire, write_rsp})
        2'b10: wr_count_q <= wr_count_q + 1'b1;
        2'b01: wr_count_q <= wr_count_q - 1'b1;
        default: wr_count_q <= wr_count_q;
      endcase
    end
  end

  logic unused;
  assign unused = dma_err_i | (|mem_len_i);

endmodule

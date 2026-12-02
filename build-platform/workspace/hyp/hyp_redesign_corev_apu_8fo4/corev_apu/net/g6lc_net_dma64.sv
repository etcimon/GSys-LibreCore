// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Adapter from the network leaf exact-length memory abstraction to the
// first-party single-beat 64-bit DMA seam used by the SoC integration.
// Requests are serialized until completion, preserving virtio used-ring
// publication ordering. Unaligned reads are aligned down and right-shifted;
// queue engines never request a read crossing an eight-byte boundary.

module g6lc_net_dma64 (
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

  logic active_q, active_read_q;
  logic [2:0] rd_shift_q;
  logic fire;

  assign fire = mem_req_valid_i && mem_req_ready_o;
  assign dma_req_o = !active_q && mem_req_valid_i;
  assign dma_we_o = mem_req_write_i;
  assign dma_addr_o = mem_req_write_i ? mem_addr_i : (mem_addr_i & ~64'h7);
  assign dma_wdata_o = mem_wdata_i;
  assign dma_be_o = mem_wstrb_i;
  assign mem_req_ready_o = !active_q && dma_gnt_i;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      active_q <= 1'b0;
      active_read_q <= 1'b0;
      rd_shift_q <= 3'h0;
      mem_rsp_valid_o <= 1'b0;
      mem_rdata_o <= 64'h0;
    end else begin
      mem_rsp_valid_o <= 1'b0;
      if (fire) begin
        active_q <= 1'b1;
        active_read_q <= !mem_req_write_i;
        rd_shift_q <= mem_addr_i[2:0];
      end
      if (dma_rvalid_i) begin
        active_q <= 1'b0;
        if (active_read_q) begin
          mem_rsp_valid_o <= 1'b1;
          mem_rdata_o <= dma_rdata_i >> ({29'h0, rd_shift_q, 3'b000});
        end
      end
    end
  end

  logic unused;
  assign unused = dma_err_i | (|mem_len_i);

endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Two-client arbiter for the leaf-level exact-length network memory port.
// Read data returns in request order on the fixed-ID downstream DMA port.
// Small owner FIFOs therefore permit multiple pipelined reads and writes.
// Completion responses return in request order on the serialized downstream
// DMA path and are routed back to the requesting client. Round-robin turns
// prevent permanent starvation.

module g6lc_net_mem_arb #(
  parameter integer ReadDepth = 8
) (
    input  logic        clk_i,
    input  logic        rst_ni,

    input  logic        a_req_valid_i,
    output logic        a_req_ready_o,
    input  logic        a_req_write_i,
    input  logic [63:0] a_addr_i,
    input  logic [2:0]  a_len_i,
    input  logic [63:0] a_wdata_i,
    input  logic [7:0]  a_wstrb_i,
    output logic        a_rsp_valid_o,
    output logic [63:0] a_rsp_data_o,

    input  logic        b_req_valid_i,
    output logic        b_req_ready_o,
    input  logic        b_req_write_i,
    input  logic [63:0] b_addr_i,
    input  logic [2:0]  b_len_i,
    input  logic [63:0] b_wdata_i,
    input  logic [7:0]  b_wstrb_i,
    output logic        b_rsp_valid_o,
    output logic [63:0] b_rsp_data_o,

    output logic        mem_req_valid_o,
    input  logic        mem_req_ready_i,
    output logic        mem_req_write_o,
    output logic [63:0] mem_addr_o,
    output logic [2:0]  mem_len_o,
    output logic [63:0] mem_wdata_o,
    output logic [7:0]  mem_wstrb_o,
    input  logic        mem_rsp_valid_i,
    input  logic [63:0] mem_rdata_i
);

  localparam integer PtrW = (ReadDepth > 1) ? $clog2(ReadDepth) : 1;
  localparam logic [PtrW:0] ReadDepthCount = (PtrW+1)'(ReadDepth);

  logic turn_q;
  logic owner_q [ReadDepth];
  logic [PtrW-1:0] rd_wptr_q, rd_rptr_q;
  logic [PtrW:0] rd_count_q;
  logic read_full, write_full, select_a, req_is_read, req_fire, read_fire, write_fire, read_rsp, write_rsp;
  logic wr_owner_q [ReadDepth];
  logic [PtrW-1:0] wr_wptr_q, wr_rptr_q;
  logic [PtrW:0] wr_count_q;

  assign read_full = rd_count_q == ReadDepthCount;
  assign write_full = wr_count_q == ReadDepthCount;
  assign select_a = a_req_valid_i && (!b_req_valid_i || turn_q);
  assign req_is_read = select_a ? !a_req_write_i : !b_req_write_i;
  assign mem_req_valid_o = (select_a ? a_req_valid_i : b_req_valid_i) &&
                           (!req_is_read || !read_full) &&
                           (req_is_read || !write_full);
  assign mem_req_write_o = select_a ? a_req_write_i : b_req_write_i;
  assign mem_addr_o = select_a ? a_addr_i : b_addr_i;
  assign mem_len_o = select_a ? a_len_i : b_len_i;
  assign mem_wdata_o = select_a ? a_wdata_i : b_wdata_i;
  assign mem_wstrb_o = select_a ? a_wstrb_i : b_wstrb_i;

  assign a_req_ready_o = mem_req_ready_i && select_a && mem_req_valid_o;
  assign b_req_ready_o = mem_req_ready_i && !select_a && mem_req_valid_o;
  assign req_fire = mem_req_valid_o && mem_req_ready_i;
  assign read_fire = req_fire && !mem_req_write_o;
  assign write_fire = req_fire && mem_req_write_o;
  assign write_rsp = mem_rsp_valid_i && (wr_count_q != 0);
  assign read_rsp = mem_rsp_valid_i && (wr_count_q == 0) && (rd_count_q != 0);

  assign a_rsp_valid_o = (read_rsp && !owner_q[rd_rptr_q]) || (write_rsp && !wr_owner_q[wr_rptr_q]);
  assign b_rsp_valid_o = (read_rsp && owner_q[rd_rptr_q]) || (write_rsp && wr_owner_q[wr_rptr_q]);
  assign a_rsp_data_o = mem_rdata_i;
  assign b_rsp_data_o = mem_rdata_i;

  function automatic logic [PtrW-1:0] ptr_next(input logic [PtrW-1:0] ptr);
    if (ptr == PtrW'(ReadDepth-1)) return '0;
    return ptr + 1'b1;
  endfunction

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      turn_q <= 1'b1;
      rd_wptr_q <= '0;
      rd_rptr_q <= '0;
      rd_count_q <= '0;
      wr_wptr_q <= '0;
      wr_rptr_q <= '0;
      wr_count_q <= '0;
    end else begin
      if (req_fire) turn_q <= !select_a;
      if (read_fire) begin
        owner_q[rd_wptr_q] <= !select_a;
        rd_wptr_q <= ptr_next(rd_wptr_q);
      end
      if (write_fire) begin
        wr_owner_q[wr_wptr_q] <= !select_a;
        wr_wptr_q <= ptr_next(wr_wptr_q);
      end
      if (write_rsp) wr_rptr_q <= ptr_next(wr_rptr_q);
      if (read_rsp) rd_rptr_q <= ptr_next(rd_rptr_q);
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

endmodule

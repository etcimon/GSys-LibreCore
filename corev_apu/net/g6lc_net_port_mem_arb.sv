// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Round-robin N-port arbiter for the exact-length network memory protocol.
// Read data returns in request order on the fixed-ID downstream DMA port.
// Small owner FIFOs permit multiple pipelined reads and writes. Completion
// responses return in request order on the serialized downstream DMA path and
// are routed back to the requesting port. The turn pointer prevents
// permanent starvation.

module g6lc_net_port_mem_arb #(
  parameter integer NumPorts = 1,
  parameter integer ReadDepth = 8
) (
  input  logic clk_i,
  input  logic rst_ni,

  input  logic [NumPorts-1:0] req_valid_i,
  output logic [NumPorts-1:0] req_ready_o,
  input  logic [NumPorts-1:0] req_write_i,
  input  logic [NumPorts*64-1:0] addr_i,
  input  logic [NumPorts*3-1:0] len_i,
  input  logic [NumPorts*64-1:0] wdata_i,
  input  logic [NumPorts*8-1:0] wstrb_i,
  output logic [NumPorts-1:0] rsp_valid_o,
  output logic [NumPorts*64-1:0] rsp_data_o,

  output logic mem_req_valid_o,
  input  logic mem_req_ready_i,
  output logic mem_req_write_o,
  output logic [63:0] mem_addr_o,
  output logic [2:0] mem_len_o,
  output logic [63:0] mem_wdata_o,
  output logic [7:0] mem_wstrb_o,
  input  logic mem_rsp_valid_i,
  input  logic [63:0] mem_rdata_i
);

  localparam integer Sw = (NumPorts > 1) ? $clog2(NumPorts) : 1;
  localparam integer PtrW = (ReadDepth > 1) ? $clog2(ReadDepth) : 1;
  localparam logic [PtrW:0] ReadDepthCount = (PtrW+1)'(ReadDepth);

  logic [Sw-1:0] turn_q;
  logic [Sw-1:0] owner_q [ReadDepth];
  logic [PtrW-1:0] rd_wptr_q, rd_rptr_q;
  logic [PtrW:0] rd_count_q;
  logic [Sw-1:0] sel;
  logic sel_valid, sel_write, fire, read_fire, write_fire, read_rsp, write_rsp, read_full, write_full;
  logic [Sw-1:0] wr_owner_q [ReadDepth];
  logic [PtrW-1:0] wr_wptr_q, wr_rptr_q;
  logic [PtrW:0] wr_count_q;

  always_comb begin
    sel = '0;
    sel_valid = 1'b0;
    sel_write = 1'b0;
    for (int off = 0; off < NumPorts; off++) begin
      int idx;
      idx = (int'(turn_q) + off) % NumPorts;
      if (!sel_valid && req_valid_i[idx] &&
          ((req_write_i[idx] && !write_full) ||
           (!req_write_i[idx] && !read_full))) begin
        sel = Sw'(idx);
        sel_valid = 1'b1;
        sel_write = req_write_i[idx];
      end
    end
  end

  assign read_full = rd_count_q == ReadDepthCount;
  assign write_full = wr_count_q == ReadDepthCount;
  assign mem_req_valid_o = sel_valid;
  assign mem_req_write_o = sel_write;
  assign mem_addr_o = addr_i[sel*64 +: 64];
  assign mem_len_o = len_i[sel*3 +: 3];
  assign mem_wdata_o = wdata_i[sel*64 +: 64];
  assign mem_wstrb_o = wstrb_i[sel*8 +: 8];
  assign fire = mem_req_valid_o && mem_req_ready_i;
  assign read_fire = fire && !sel_write;
  assign write_fire = fire && sel_write;
  assign write_rsp = mem_rsp_valid_i && (wr_count_q != 0);
  assign read_rsp = mem_rsp_valid_i && (wr_count_q == 0) && (rd_count_q != 0);

  always_comb begin
    req_ready_o = '0;
    rsp_valid_o = '0;
    rsp_data_o = '0;
    if (sel_valid) req_ready_o[sel] = mem_req_ready_i;
    if (read_rsp) begin
      rsp_valid_o[owner_q[rd_rptr_q]] = 1'b1;
      rsp_data_o[owner_q[rd_rptr_q]*64 +: 64] = mem_rdata_i;
    end
    if (write_rsp) begin
      rsp_valid_o[wr_owner_q[wr_rptr_q]] = 1'b1;
      rsp_data_o[wr_owner_q[wr_rptr_q]*64 +: 64] = 64'h0;
    end
  end

  function automatic logic [PtrW-1:0] ptr_next(input logic [PtrW-1:0] ptr);
    if (ptr == PtrW'(ReadDepth-1)) return '0;
    return ptr + 1'b1;
  endfunction

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      turn_q <= '0;
      rd_wptr_q <= '0;
      rd_rptr_q <= '0;
      rd_count_q <= '0;
      wr_wptr_q <= '0;
      wr_rptr_q <= '0;
      wr_count_q <= '0;
    end else begin
      if (fire) begin
        turn_q <= (sel == Sw'(NumPorts-1)) ? '0 : sel + 1'b1;
      end
      if (read_fire) begin
        owner_q[rd_wptr_q] <= sel;
        rd_wptr_q <= ptr_next(rd_wptr_q);
      end
      if (write_fire) begin
        wr_owner_q[wr_wptr_q] <= sel;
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

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Round-robin N-port arbiter for the exact-length network memory protocol.
// Read responses are untagged, so at most one read is outstanding. Writes
// complete at acceptance and may be interleaved while a read response is
// pending. The turn pointer prevents permanent starvation.

module g6lc_net_port_mem_arb #(
  parameter integer NumPorts = 1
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
  logic [Sw-1:0] turn_q, read_owner_q;
  logic read_busy_q;
  logic [Sw-1:0] sel;
  logic sel_valid, sel_write, fire;

  always_comb begin
    sel = '0;
    sel_valid = 1'b0;
    sel_write = 1'b0;
    for (int off = 0; off < NumPorts; off++) begin
      int idx;
      idx = (int'(turn_q) + off) % NumPorts;
      if (!sel_valid && req_valid_i[idx] &&
          (req_write_i[idx] || !read_busy_q)) begin
        sel = Sw'(idx);
        sel_valid = 1'b1;
        sel_write = req_write_i[idx];
      end
    end
  end

  assign mem_req_valid_o = sel_valid;
  assign mem_req_write_o = sel_write;
  assign mem_addr_o = addr_i[sel*64 +: 64];
  assign mem_len_o = len_i[sel*3 +: 3];
  assign mem_wdata_o = wdata_i[sel*64 +: 64];
  assign mem_wstrb_o = wstrb_i[sel*8 +: 8];
  assign fire = mem_req_valid_o && mem_req_ready_i;

  always_comb begin
    req_ready_o = '0;
    rsp_valid_o = '0;
    rsp_data_o = '0;
    if (sel_valid) req_ready_o[sel] = mem_req_ready_i;
    if (mem_rsp_valid_i && read_busy_q) begin
      rsp_valid_o[read_owner_q] = 1'b1;
      rsp_data_o[read_owner_q*64 +: 64] = mem_rdata_i;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      turn_q <= '0;
      read_busy_q <= 1'b0;
      read_owner_q <= '0;
    end else begin
      if (fire) begin
        turn_q <= (sel == NumPorts-1) ? '0 : sel + 1'b1;
        if (!sel_write) begin
          read_busy_q <= 1'b1;
          read_owner_q <= sel;
        end
      end
      if (mem_rsp_valid_i) read_busy_q <= 1'b0;
    end
  end

endmodule

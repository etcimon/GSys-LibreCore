// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Two-client arbiter for the leaf-level exact-length network memory port.
// Read responses are untagged, so only one read may be outstanding. Writes
// complete at acceptance. Round-robin turns prevent permanent starvation.

module g6lc_net_mem_arb (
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

  logic turn_q, read_busy_q, read_owner_q;
  logic select_a, req_is_read, req_fire;

  assign select_a = a_req_valid_i && (!b_req_valid_i || turn_q);
  assign req_is_read = select_a ? !a_req_write_i : !b_req_write_i;
  assign mem_req_valid_o = (select_a ? a_req_valid_i : b_req_valid_i) &&
                           (!req_is_read || !read_busy_q);
  assign mem_req_write_o = select_a ? a_req_write_i : b_req_write_i;
  assign mem_addr_o = select_a ? a_addr_i : b_addr_i;
  assign mem_len_o = select_a ? a_len_i : b_len_i;
  assign mem_wdata_o = select_a ? a_wdata_i : b_wdata_i;
  assign mem_wstrb_o = select_a ? a_wstrb_i : b_wstrb_i;

  assign a_req_ready_o = mem_req_ready_i && select_a && mem_req_valid_o;
  assign b_req_ready_o = mem_req_ready_i && !select_a && mem_req_valid_o;
  assign req_fire = mem_req_valid_o && mem_req_ready_i;

  assign a_rsp_valid_o = mem_rsp_valid_i && read_busy_q && !read_owner_q;
  assign b_rsp_valid_o = mem_rsp_valid_i && read_busy_q && read_owner_q;
  assign a_rsp_data_o = mem_rdata_i;
  assign b_rsp_data_o = mem_rdata_i;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      turn_q <= 1'b1;
      read_busy_q <= 1'b0;
      read_owner_q <= 1'b0;
    end else begin
      if (req_fire) begin
        turn_q <= !select_a;
        if (!mem_req_write_o) begin
          read_busy_q <= 1'b1;
          read_owner_q <= !select_a;
        end
      end
      if (mem_rsp_valid_i) read_busy_q <= 1'b0;
    end
  end

endmodule

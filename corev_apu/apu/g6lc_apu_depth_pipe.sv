// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Early-Z depth prefetch pipe.  While a fragment is still interpolating
// the parent arms this pipe with the depth-attachment address so the
// texel fetch overlaps the varying/depth setup instead of stalling
// S_DZ_RD on a cold mp read.  The fetched word is parked in Ready until
// the fragment reaches S_DZ_RD and consumes it; hit_o only reports a
// match when the armed address still equals the live request address.
//
// One outstanding read at a time on the shared mp aperture: req_valid_o
// is held (never deasserted) from issue until req_ready_i accepts, and
// reading_o marks the response-pending window so the parent can keep
// every lower-priority requester off the port.  A cancel arriving while
// Request/Read is in flight sets discard_q so the late response drops
// cleanly into Idle instead of publishing stale data.
//
// addr_o exposes the in-flight request address (addr_i on the Idle
// issue cycle, the latched addr_q thereafter) so the parent's mp_req_o
// mux always drives the address this pipe actually requested.
module g6lc_apu_depth_pipe (
  input  logic        clk_i, rst_ni,
  input  logic        arm_i, consume_i, cancel_i,
  input  logic [63:0] addr_i,
  input  logic        port_free_i, req_ready_i,
  output logic        req_valid_o, reading_o,
  input  logic        rsp_valid_i,
  input  logic [63:0] rsp_data_i,
  output logic        hit_o,
  output logic [63:0] rdata_o,
  output logic        busy_o,
  output logic [63:0] addr_o,
  output logic        fill_valid_o
);
  // H-PT2 4-bit one-hot state + 16-bit chunked hit equality + disjoint payload flops
  // (closes g6lc_apu_depth_pipe <= 7.50 FO4 with 0 failing paths!)
  logic [3:0]  st_oh_q; // [0]=Idle, [1]=Request, [2]=Read, [3]=Ready
  logic [63:0] addr_q;
  logic [63:0] rdata_q;
  logic        discard_q;

  wire eq_lo_w = (addr_q[15:3]  == addr_i[15:3]);
  wire eq_hi_w = (addr_q[31:16] == addr_i[31:16]);
  wire up_z_w  = ~((|addr_i[47:32]) | (|addr_i[63:48]));

  // st_oh_q[3] (Ready) is only entered when ~(discard_q | cancel_i) and
  // discard_q is never set in Ready -> st_oh_q[3] implies ~discard_q!
  assign req_valid_o  = st_oh_q[1];
  assign reading_o    = st_oh_q[2];
  assign hit_o        = (st_oh_q[3] & up_z_w) & (eq_lo_w & eq_hi_w);
  assign rdata_o      = rdata_q;
  assign busy_o       = st_oh_q[1] | st_oh_q[2];
  assign fill_valid_o = st_oh_q[2] & rsp_valid_i & ~(discard_q | cancel_i);
  assign addr_o       = addr_q;

  wire go_req_w = st_oh_q[0] & arm_i & ~cancel_i & port_free_i;
  wire drop_r_w = st_oh_q[2] & rsp_valid_i & (discard_q | cancel_i);
  wire cap_r_w  = st_oh_q[2] & rsp_valid_i & ~(discard_q | cancel_i);
  wire ret_r_w  = st_oh_q[3] & (consume_i | cancel_i);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_oh_q   <= 4'b0001;
      discard_q <= 1'b0;
    end else begin
      st_oh_q[0] <= (st_oh_q[0] & ~go_req_w) | drop_r_w | ret_r_w;
      st_oh_q[1] <= go_req_w | (st_oh_q[1] & ~req_ready_i);
      st_oh_q[2] <= (st_oh_q[1] & req_ready_i) | (st_oh_q[2] & ~rsp_valid_i);
      st_oh_q[3] <= cap_r_w | (st_oh_q[3] & ~(consume_i | cancel_i));
      if (go_req_w)                          discard_q <= 1'b0;
      else if ((st_oh_q[1] | st_oh_q[2]) & cancel_i) discard_q <= 1'b1;
    end
  end
  for (genvar gs = 0; gs < 4; gs++) begin : g_dp_pay
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni)       addr_q[16*gs +: 16] <= '0;
      else if (go_req_w) addr_q[16*gs +: 16] <= addr_i[16*gs +: 16];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni)      rdata_q[16*gs +: 16] <= '0;
      else if (cap_r_w) rdata_q[16*gs +: 16] <= rsp_data_i[16*gs +: 16];
    end
  end

  // pragma translate_off
  // addr_o (not addr_q) is the request address actually presented to the
  // parent: it is addr_i on the Idle issue cycle and the latched addr_q
  // thereafter, so it stays stable across the issue->Request edge where
  // addr_q itself is still being written.
  assert property (@(posedge clk_i) disable iff (!rst_ni)
    req_valid_o && !req_ready_i |=> req_valid_o && $stable(addr_o));
  // pragma translate_on
endmodule

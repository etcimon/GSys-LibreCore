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
  typedef enum logic [1:0] {Idle, Request, Read, Ready} state_t;
  state_t      state_q;
  logic [63:0] addr_q;
  logic [63:0] rdata_q;
  logic        discard_q;

  assign req_valid_o  = (state_q == Request) ||
                        (state_q == Idle && arm_i && !cancel_i && port_free_i);
  assign reading_o    = (state_q == Read);
  assign hit_o        = (state_q == Ready) && !discard_q && (addr_q == addr_i);
  assign rdata_o      = rdata_q;
  assign busy_o       = (state_q == Request) || (state_q == Read);
  assign fill_valid_o = (state_q == Read) && rsp_valid_i && !(discard_q || cancel_i);
  // Idle only raises req_valid_o on the arm-issue cycle, where addr_i is
  // the value addr_q is about to latch; later states hold the latched
  // addr_q stable for the whole request/response window.
  assign addr_o      = (state_q == Idle) ? addr_i : addr_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q   <= Idle;
      addr_q    <= '0;
      rdata_q   <= '0;
      discard_q <= 1'b0;
    end else begin
      unique case (state_q)
        Idle: if (arm_i && !cancel_i && port_free_i) begin
          addr_q    <= addr_i;
          discard_q <= 1'b0;
          // issue immediately: accepted this cycle -> Read, else park
          // the request in Request (req_valid_o stays high until
          // req_ready_i, per the one-outstanding aperture contract).
          state_q <= req_ready_i ? Read : Request;
        end
        Request: begin
          // NEVER deassert req_valid_o before req_ready_i: a cancel only
          // marks the response for discard, it does not retract a
          // request the aperture may already have accepted.
          if (req_ready_i)
            state_q <= Read;
          if (cancel_i)
            discard_q <= 1'b1;
        end
        Read: begin
          if (cancel_i)
            discard_q <= 1'b1;
          if (rsp_valid_i) begin
            if (discard_q || cancel_i)
              state_q <= Idle;
            else begin
              rdata_q <= rsp_data_i;
              state_q <= Ready;
            end
          end
        end
        Ready: if (consume_i || cancel_i)
          state_q <= Idle;
        default: state_q <= Idle;
      endcase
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

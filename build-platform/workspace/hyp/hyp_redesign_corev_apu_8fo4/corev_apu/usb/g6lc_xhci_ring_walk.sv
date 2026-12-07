// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// xHCI transfer-ring walker. Implements the xHCI producer/consumer ring
// semantics at the heart of every transfer, command, and event ring: TRBs
// are fixed 16-byte slots in a host-memory ring; ownership is passed with
// the cycle bit, which matches a ring-wide cycle state until the ring wraps,
// at which point the state toggles. The consumer (controller side of a
// transfer ring, host side of an event ring) dequeues TRBs whose cycle bit
// equals the consumer cycle state; the link TRB at the end redirects the
// dequeue pointer to the ring base (and toggles cycle when its Toggle Cycle
// flag is set).
//
// This leaf walks one ring: given the dequeue pointer and consumer cycle
// state it issues TRB fetch addresses on a small synchronous memory
// interface, decodes the cycle bit and link-TRB type, and advances. It is
// used identically by the command ring and per-endpoint transfer rings.

module g6lc_xhci_ring_walk #(
    parameter integer TRB_COUNT = 8   // ring capacity in TRBs, power of two
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic [63:0] ring_base_i,   // 16-byte aligned base
    input  logic        start_i,       // (re)start walking at base, ccs=1
    input  logic        advance_i,     // consume current TRB, step forward

    // TRB fetch port: present address, data returns next cycle
    output logic [63:0] mem_addr_o,
    output logic        mem_req_o,
    input  logic [127:0] mem_data_i,
    input  logic        mem_valid_i,

    // decoded TRB
    output logic        trb_valid_o,   // a cycle-matching TRB is present
    output logic [3:0]  trb_type_o,    // TRB type field bits [15:10] of dword3 -> [13:10]
    output logic        trb_cycle_o,
    output logic        trb_is_link_o,
    output logic        trb_link_tc_o, // link TRB toggle-cycle flag
    output logic [127:0] trb_data_o,

    output logic [63:0] dq_ptr_o,      // current dequeue pointer
    output logic        ccs_o,         // consumer cycle state
    output logic        stopped_o      // cycle mismatch: producer has not posted
);

  typedef enum logic [1:0] {W_IDLE, W_FETCH, W_PRESENT} wst_e;
  wst_e st_q;
  logic [63:0] ptr_q;
  logic ccs_q;

  assign dq_ptr_o = ptr_q;
  assign ccs_o = ccs_q;
  assign mem_addr_o = ptr_q;
  assign mem_req_o = (st_q == W_FETCH);

  logic [127:0] trb_q;
  assign trb_data_o = trb_q;
  // xHCI TRB layout: dword3 bits [15:10] hold the TRB type (bits [111:106]
  // of the 128-bit TRB); bit 0 of dword3 (bit 96) is the cycle bit.
  logic [5:0] type6;
  assign type6 = trb_q[111:106];
  assign trb_type_o = trb_q[109:106];
  assign trb_cycle_o = trb_q[96];
  assign trb_is_link_o = (type6 == 6'd6);
  assign trb_link_tc_o = trb_q[97];  // bit 1 of dword3: toggle cycle

  logic cycle_match;
  assign cycle_match = (trb_q[96] == ccs_q);
  assign trb_valid_o = (st_q == W_PRESENT) && cycle_match && !trb_is_link_o;
  assign stopped_o = (st_q == W_PRESENT) && !cycle_match;

  wire [63:0] ring_end = ring_base_i + (TRB_COUNT * 16) - 16;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q <= W_IDLE;
      ptr_q <= 64'd0;
      ccs_q <= 1'b1;
      trb_q <= 128'd0;
    end else begin
      case (st_q)
        W_IDLE: begin
          if (start_i) begin
            ptr_q <= ring_base_i;
            ccs_q <= 1'b1;
            st_q <= W_FETCH;
          end
        end
        W_FETCH: begin
          if (mem_valid_i) begin
            trb_q <= mem_data_i;
            st_q <= W_PRESENT;
          end
        end
        W_PRESENT: begin
          if (!cycle_match) begin
            // producer has not posted; poll again on demand
            if (advance_i) st_q <= W_FETCH;
          end else if (trb_is_link_o) begin
            // follow link immediately when consumed
            if (advance_i) begin
              ptr_q <= ring_base_i;
              if (trb_link_tc_o) ccs_q <= ~ccs_q;
              st_q <= W_FETCH;
            end
          end else if (advance_i) begin
            ptr_q <= (ptr_q == ring_end) ? ring_base_i : ptr_q + 64'd16;
            if (ptr_q == ring_end) ccs_q <= ccs_q; // wrap handled by link TRB in spec-compliant rings
            st_q <= W_FETCH;
          end
        end
        default: st_q <= W_IDLE;
      endcase
    end
  end

  logic unused;
  assign unused = test_en_i & trb_valid_o;

endmodule

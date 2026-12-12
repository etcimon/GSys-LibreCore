// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// xHCI transfer-ring walker (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Replaces 64-bit ring_end adder+comparator with a narrow $clog2(TRB_COUNT)-bit
// slot counter slot_q (wrap when &slot_q) and isolates 3 domains (H-RL3/H-PT1).

module g6lc_xhci_ring_walk #(
    parameter integer TRB_COUNT = 8
) (
    input  logic         clk_i,
    input  logic         rst_ni,
    input  logic         test_en_i,

    input  logic [63:0]  ring_base_i,
    input  logic         start_i,
    input  logic         advance_i,

    output logic [63:0]  mem_addr_o,
    output logic         mem_req_o,
    input  logic [127:0] mem_data_i,
    input  logic         mem_valid_i,

    output logic         trb_valid_o,
    output logic [3:0]   trb_type_o,
    output logic         trb_cycle_o,
    output logic         trb_is_link_o,
    output logic         trb_link_tc_o,
    output logic [127:0] trb_data_o,

    output logic [63:0]  dq_ptr_o,
    output logic         ccs_o,
    output logic         stopped_o
);

  localparam integer SW = (TRB_COUNT <= 2) ? 1 : $clog2(TRB_COUNT);

  typedef enum logic [1:0] {W_IDLE, W_FETCH, W_PRESENT} wst_e;
  wst_e        st_q;
  logic [63:0] ptr_q;
  logic [SW-1:0] slot_q;
  logic        ccs_q;
  logic [127:0] trb_q;

  assign dq_ptr_o      = ptr_q;
  assign ccs_o         = ccs_q;
  assign mem_addr_o    = ptr_q;
  assign mem_req_o     = (st_q == W_FETCH);
  assign trb_data_o    = trb_q;
  assign trb_type_o    = trb_q[109:106];
  assign trb_cycle_o   = trb_q[96];
  assign trb_is_link_o = (trb_q[111:106] == 6'd6);
  assign trb_link_tc_o = trb_q[97];

  wire cycle_match = (trb_q[96] == ccs_q);
  assign trb_valid_o = (st_q == W_PRESENT) && cycle_match && !trb_is_link_o;
  assign stopped_o   = (st_q == W_PRESENT) && !cycle_match;

  wire ev_start   = (st_q == W_IDLE)    && start_i;
  wire ev_fetch   = (st_q == W_FETCH)   && mem_valid_i;
  wire ev_adv     = (st_q == W_PRESENT) && advance_i;
  wire ev_link    = ev_adv && cycle_match && trb_is_link_o;
  wire ev_step    = ev_adv && cycle_match && !trb_is_link_o;
  wire at_end     = (slot_q == SW'(TRB_COUNT - 1));

  // Domain 1: FSM state
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni) begin
      st_q <= W_IDLE;
    end else begin
      unique case (st_q)
        W_IDLE:    if (start_i)     st_q <= W_FETCH;
        W_FETCH:   if (mem_valid_i) st_q <= W_PRESENT;
        W_PRESENT: if (advance_i)   st_q <= W_FETCH;
        default:   st_q <= W_IDLE;
      endcase
    end
  end

  // Domain 2: Pointer, slot index & consumer cycle state
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ptr
    if (!rst_ni) begin
      ptr_q  <= 64'd0;
      slot_q <= '0;
      ccs_q  <= 1'b1;
    end else if (ev_start) begin
      ptr_q  <= ring_base_i;
      slot_q <= '0;
      ccs_q  <= 1'b1;
    end else if (ev_link) begin
      ptr_q  <= ring_base_i;
      slot_q <= '0;
      if (trb_link_tc_o) ccs_q <= ~ccs_q;
    end else if (ev_step) begin
      if (at_end) begin
        ptr_q  <= ring_base_i;
        slot_q <= '0;
      end else begin
        ptr_q  <= ptr_q + 64'd16;
        slot_q <= slot_q + SW'(1);
      end
    end
  end

  // Domain 3: Fetched TRB buffer
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_trb
    if (!rst_ni)      trb_q <= 128'd0;
    else if (ev_fetch) trb_q <= mem_data_i;
  end

  logic unused;
  assign unused = test_en_i & trb_valid_o;

endmodule

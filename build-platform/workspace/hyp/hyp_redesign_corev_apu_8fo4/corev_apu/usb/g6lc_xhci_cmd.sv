// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// xHCI command-ring executor leaf (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Replaces the serial reverse for-loop slot scan inside always_ff with a flat
// prefix-OR lowest-free-slot isolate + one-hot encoder, and isolates 4
// independent always_ff domains (H-PT1 / H-PT2 / A104).

module g6lc_xhci_cmd #(
    parameter integer MAX_SLOTS = 8
) (
    input  logic                 clk_i,
    input  logic                 rst_ni,
    input  logic                 test_en_i,

    input  logic [MAX_SLOTS-1:0] slots_enabled_i,
    input  logic                 trb_valid_i,
    input  logic [3:0]           trb_type_i,
    input  logic [127:0]         trb_data_i,
    input  logic [63:0]          trb_ptr_i,
    output logic                 trb_advance_o,

    output logic                 slot_enable_o,
    output logic                 slot_disable_o,
    output logic                 slot_address_o,
    output logic                 slot_config_o,
    output logic [7:0]           slot_id_o,

    output logic                 evt_post_o,
    output logic [127:0]         evt_trb_o,
    input  logic                 evt_ready_i,

    input  logic                 run_i
);

  typedef enum logic [1:0] {C_IDLE, C_EXEC, C_EVENT} cst_e;
  cst_e        st_q;
  logic [5:0]  ctype_q;
  logic [7:0]  slot_q;
  logic [63:0] ptr_q;

  assign trb_advance_o = (st_q == C_IDLE) && trb_valid_i && run_i;
  assign slot_id_o     = slot_q;
  assign evt_trb_o     = {slot_q, 8'd0, 6'd33, 10'd0, 8'd1, 24'd0, ptr_q};

  // Flat prefix-OR lowest-free slot isolate over 1..MAX_SLOTS-1 (slot 0 reserved)
  wire [MAX_SLOTS-1:0] free_mask = {~slots_enabled_i[MAX_SLOTS-1:1], 1'b0};
  logic [MAX_SLOTS-1:0] free_pfx, free_oh;
  for (genvar gs = 0; gs < MAX_SLOTS; gs++) begin : gen_slot_iso
    if (gs == 0) begin : gen_s0
      assign free_pfx[0] = 1'b0;
      assign free_oh[0]  = 1'b0;
    end else begin : gen_sn
      assign free_pfx[gs] = free_pfx[gs-1] | free_mask[gs];
      assign free_oh[gs]  = free_mask[gs] & ~free_pfx[gs-1];
    end
  end

  logic [7:0] alloc_slot_w;
  always_comb begin
    alloc_slot_w = 8'd0;
    for (int si = 1; si < MAX_SLOTS; si++) begin
      if (free_oh[si]) alloc_slot_w = alloc_slot_w | si[7:0];
    end
  end

  wire ev_cap  = (st_q == C_IDLE)  && trb_valid_i && run_i;
  wire ev_exec = (st_q == C_EXEC);
  wire ev_post = (st_q == C_EVENT) && evt_ready_i;

  // Domain 1: FSM state
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni) begin
      st_q <= C_IDLE;
    end else begin
      unique case (st_q)
        C_IDLE:  if (trb_valid_i && run_i) st_q <= C_EXEC;
        C_EXEC:  st_q <= C_EVENT;
        C_EVENT: if (evt_ready_i)          st_q <= C_IDLE;
        default: st_q <= C_IDLE;
      endcase
    end
  end

  // Domain 2: Write-once command metadata
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_meta
    if (!rst_ni) begin
      ctype_q <= 6'd0;
      ptr_q   <= 64'd0;
    end else if (ev_cap) begin
      ctype_q <= trb_data_i[111:106];
      ptr_q   <= trb_ptr_i;
    end
  end

  // Domain 3: Slot ID register
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_slot
    if (!rst_ni) begin
      slot_q <= 8'd0;
    end else if (ev_cap) begin
      slot_q <= trb_data_i[127:120];
    end else if (ev_exec && (ctype_q == 6'd9)) begin
      slot_q <= alloc_slot_w;
    end
  end

  // Domain 4: Command effect & event pulses
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_pulses
    if (!rst_ni) begin
      slot_enable_o  <= 1'b0;
      slot_disable_o <= 1'b0;
      slot_address_o <= 1'b0;
      slot_config_o  <= 1'b0;
      evt_post_o     <= 1'b0;
    end else begin
      slot_enable_o  <= ev_exec && (ctype_q == 6'd9);
      slot_disable_o <= ev_exec && (ctype_q == 6'd10);
      slot_address_o <= ev_exec && (ctype_q == 6'd11);
      slot_config_o  <= ev_exec && (ctype_q == 6'd12);
      evt_post_o     <= ev_post;
    end
  end

  logic unused_type;
  assign unused_type = ^trb_type_i;
  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

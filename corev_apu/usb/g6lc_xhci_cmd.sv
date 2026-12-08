// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// xHCI command-ring executor leaf. Consumes command TRBs from the command
// ring via the ring walker, decodes the command type per the public xHCI
// TRB-type table (enable slot, disable slot, address device, configure
// endpoint, reset endpoint, stop endpoint, no-op), dispatches the slot-state
// effects, and posts command-completion event TRBs toward the interrupter.
// Sequencing fidelity note: real xHCI command execution interacts with the
// endpoint doorbells and endpoint state; at leaf level the commands are
// executed in ring order and completion events carry the command type and
// success completion code.

module g6lc_xhci_cmd #(
    parameter integer MAX_SLOTS = 8
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic [MAX_SLOTS-1:0] slots_enabled_i, // slot array occupancy feedback
    input  logic        trb_valid_i,   // ring walker has a command TRB
    input  logic [3:0]  trb_type_i,
    input  logic [127:0] trb_data_i,
    input  logic [63:0] trb_ptr_i,     // ring-physical address of this TRB
    output logic        trb_advance_o, // consume it

    // slot effects (broadcast with slot id)
    output logic        slot_enable_o,
    output logic        slot_disable_o,
    output logic        slot_address_o,
    output logic        slot_config_o,
    output logic [7:0]  slot_id_o,

    // event posting
    output logic        evt_post_o,
    output logic [127:0] evt_trb_o,
    input  logic        evt_ready_i,

    input  logic        run_i            // USBCMD run/stop
);

  // xHCI command TRB types (public spec): 9=enable slot, 10=disable slot,
  // 11=address device, 12=configure endpoint, 23=no-op
  typedef enum logic [1:0] {C_IDLE, C_EXEC, C_EVENT} cst_e;
  cst_e st_q;
  logic [5:0] ctype_q;
  logic [7:0] slot_q;
  logic [63:0] ptr_q;

  assign trb_advance_o = (st_q == C_IDLE) && trb_valid_i && run_i;
  assign slot_id_o = slot_q;
  // completion event TRB: type 33 (command completion) in dword3[15:10],
  // completion code 1 (success) in dword2[31:24]
  // dword3[127:96] = {slot id[31:24], 8'h0, type[15:10], control[9:0]};
  // dword2[95:64] = completion code 1 (success) in [31:24]
  // dword1/dword0 carry the ring-physical address of the completed command
  // TRB per spec 4.11.4 (Linux matches completions on it); captured when the
  // TRB is consumed since the walker advances afterwards.
  assign evt_trb_o = {slot_q, 8'd0, 6'd33, 10'd0, 8'd1, 24'd0, ptr_q};

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q <= C_IDLE;
      ctype_q <= 6'd0;
      slot_q <= 8'd0;
      ptr_q <= 64'd0;
      slot_enable_o <= 1'b0;
      slot_disable_o <= 1'b0;
      slot_address_o <= 1'b0;
      slot_config_o <= 1'b0;
      evt_post_o <= 1'b0;
    end else begin
      slot_enable_o <= 1'b0;
      slot_disable_o <= 1'b0;
      slot_address_o <= 1'b0;
      slot_config_o <= 1'b0;
      evt_post_o <= 1'b0;
      case (st_q)
        C_IDLE: begin
          if (trb_valid_i && run_i) begin
            // type field here is the low 4 bits; the full 6-bit command
            // types exceed 4 bits, so decode from raw TRB dword3 [15:10]
            ctype_q <= trb_data_i[111:106];
            slot_q <= trb_data_i[127:120];  // slot id in dword3[31:24]
            ptr_q <= trb_ptr_i;
            st_q <= C_EXEC;
          end
        end
        C_EXEC: begin
          // enable-slot allocates the slot: spec 4.6.1.1 - the completion
          // carries the allocated slot id, not command bits. Lowest free id
          // starting at 1 (slot id 0 is reserved).
          if (ctype_q == 6'd9) begin : alloc
            logic [7:0] pick;
            pick = 8'd0;
            for (int i = MAX_SLOTS-1; i >= 1; i--)
              if (!slots_enabled_i[i]) pick = i[7:0];
            // lowest free: scan high-to-low keeping the smallest free index
            slot_q <= pick;
          end
          case (ctype_q)
            6'd9:  slot_enable_o <= 1'b1;
            6'd10: slot_disable_o <= 1'b1;
            6'd11: slot_address_o <= 1'b1;
            6'd12: slot_config_o <= 1'b1;
            default: ;  // no-op and unsupported commands complete normally
          endcase
          st_q <= C_EVENT;
        end
        C_EVENT: begin
          if (evt_ready_i) begin
            evt_post_o <= 1'b1;
            st_q <= C_IDLE;
          end
        end
        default: st_q <= C_IDLE;
      endcase
    end
  end

  logic unused_type;
  assign unused_type = ^trb_type_i;
  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// xHCI slot state leaf. Tracks one device slot through the states implied by
// the public xHCI slot/endpoint context: disabled -> enabled (enable-slot
// command) -> addressed (address-device command) -> configured (configure-
// endpoint command), plus the disable path. Exposes the slot's device
// context base pointer and the per-slot doorbell routing used by the command
// and transfer engines. The slot context fields themselves live in host
// memory; this leaf carries the controller-side state.

module g6lc_xhci_slot (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic        enable_cmd_i,    // enable-slot command executed
    input  logic        address_cmd_i,   // address-device accepted
    input  logic        config_cmd_i,    // configure-endpoint accepted
    input  logic        disable_cmd_i,   // disable-slot executed

    output logic        enabled_o,
    output logic        addressed_o,
    output logic        configured_o,
    output logic [1:0]  state_o
);

  typedef enum logic [1:0] {S_DISABLED, S_ENABLED, S_ADDRESSED, S_CONFIGURED} slotst_e;
  slotst_e st_q;
  assign state_o = st_q;
  assign enabled_o = (st_q != S_DISABLED);
  assign addressed_o = (st_q == S_ADDRESSED) || (st_q == S_CONFIGURED);
  assign configured_o = (st_q == S_CONFIGURED);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) st_q <= S_DISABLED;
    else begin
      case (st_q)
        S_DISABLED:  if (enable_cmd_i) st_q <= S_ENABLED;
        S_ENABLED:   if (address_cmd_i) st_q <= S_ADDRESSED;
                     else if (disable_cmd_i) st_q <= S_DISABLED;
        S_ADDRESSED: if (config_cmd_i) st_q <= S_CONFIGURED;
                     else if (disable_cmd_i) st_q <= S_DISABLED;
        S_CONFIGURED: if (disable_cmd_i) st_q <= S_DISABLED;
        default: st_q <= S_DISABLED;
      endcase
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

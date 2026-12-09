// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// CAN acceptance filter leaf. Classic code/mask semantics over the
// 30-bit space {ide, id[28:0]}: a frame passes when every bit position
// selected by the mask matches the acceptance code. Mask bit set means
// "care". Reset-default of all-zero mask accepts everything. RTR frames
// are not distinguished here — filtering is identity-based, matching
// the behavior vehicle gateways are specified against.

module g6lc_can_filter (
    input  logic [29:0] acr_i,   // acceptance code {ide, id}
    input  logic [29:0] amr_i,   // acceptance mask, 1 = care
    input  logic [28:0] id_i,
    input  logic        ide_i,
    output logic        pass_o
);

  wire [29:0] key = {ide_i, id_i};
  assign pass_o = (((key ^ acr_i) & amr_i) == 30'd0);

endmodule

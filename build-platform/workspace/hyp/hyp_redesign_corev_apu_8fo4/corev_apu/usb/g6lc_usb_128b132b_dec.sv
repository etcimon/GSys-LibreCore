// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// USB 3.1 Gen2 128b/132b block deframer (hyp8 8-FO4 redesign: Rank-0 exact).
// Replaces two 32-bit int Hamming-distance adder trees + comparators with a
// flat 16-entry 4-bit header LUT (H-RL3).

module g6lc_usb_128b132b_dec (
    input  logic         en_i,
    input  logic [131:0] block_i,
    output logic [127:0] payload_o,
    output logic         ctrl_o,
    output logic         corrected_o,
    output logic         err_o,
    output logic         valid_o
);

  wire [3:0] hdr = block_i[3:0];

  assign payload_o = block_i[131:4];
  assign valid_o   = en_i;

  always_comb begin
    ctrl_o      = 1'b0;
    corrected_o = 1'b0;
    err_o       = 1'b0;
    unique case (hdr)
      4'b0011: begin ctrl_o = 1'b0; corrected_o = 1'b0; err_o = 1'b0; end // exact data
      4'b0010,
      4'b0001,
      4'b0111,
      4'b1011: begin ctrl_o = 1'b0; corrected_o = 1'b1; err_o = 1'b0; end // dist-1 data
      4'b1100: begin ctrl_o = 1'b1; corrected_o = 1'b0; err_o = 1'b0; end // exact ctrl
      4'b1101,
      4'b1110,
      4'b1000,
      4'b0100: begin ctrl_o = 1'b1; corrected_o = 1'b1; err_o = 1'b0; end // dist-1 ctrl
      default: begin ctrl_o = 1'b0; corrected_o = 1'b0; err_o = 1'b1; end // equidistant
    endcase
  end

endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// USB 3.1 Gen2 128b/132b block deframer (decode direction), inverse of
// g6lc_usb_128b132b_enc. The two legal headers 0011 (data) and 1100
// (control) differ in all four bit positions, so a header within Hamming
// distance one of a codeword is corrected to it (corrected_o) and a
// header equidistant from both is an uncorrectable error (err_o).
// Purely combinational: the link layer registers as needed.

module g6lc_usb_128b132b_dec (
    input  logic         en_i,
    input  logic [131:0] block_i,
    output logic [127:0] payload_o,
    output logic         ctrl_o,
    output logic         corrected_o,
    output logic         err_o,
    output logic         valid_o
);

  logic [3:0] hdr;
  int         dist_data, dist_ctrl;

  assign hdr = block_i[3:0];

  // Hamming distances to the two codewords.
  always_comb begin
    dist_data = (hdr[0] ^ 1'b1) + (hdr[1] ^ 1'b1) + (hdr[2] ^ 1'b0) + (hdr[3] ^ 1'b0);
    dist_ctrl = (hdr[0] ^ 1'b0) + (hdr[1] ^ 1'b0) + (hdr[2] ^ 1'b1) + (hdr[3] ^ 1'b1);
  end

  always_comb begin
    payload_o   = block_i[131:4];
    ctrl_o      = 1'b0;
    corrected_o = 1'b0;
    err_o       = 1'b0;
    valid_o     = en_i;
    if (dist_data == 0) begin
      ctrl_o = 1'b0;
    end else if (dist_ctrl == 0) begin
      ctrl_o = 1'b1;
    end else if (dist_data == 1 && dist_ctrl == 3) begin
      ctrl_o      = 1'b0;
      corrected_o = 1'b1;
    end else if (dist_ctrl == 1 && dist_data == 3) begin
      ctrl_o      = 1'b1;
      corrected_o = 1'b1;
    end else begin
      err_o = 1'b1;
    end
  end

endmodule

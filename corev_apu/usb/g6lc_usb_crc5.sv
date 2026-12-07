// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Bit-serial USB token CRC5 tracker. Polynomial x^5 + x^2 + 1 in the
// reflected (wire-order, LSB-first) implementation, initialized to all
// ones; the transmit form is the ones' complement of the residue. This
// leaf is the correctness oracle for token checksums; wider or pipelined
// variants are derived against it rather than replacing its semantics.

module g6lc_usb_crc5 (
    input  logic       clk_i,
    input  logic       rst_ni,
    input  logic       start_i,  // initialize to all ones for a new token
    input  logic       valid_i,  // consume bit_i this cycle
    input  logic       bit_i,    // token bits in wire order (LSB first)
    output logic [4:0] crc_o,    // running residue, not inverted
    output logic [4:0] txcrc_o   // complemented final-transmit form
);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      crc_o <= 5'h1F;
    end else if (start_i) begin
      crc_o <= 5'h1F;
    end else if (valid_i) begin
      if (bit_i ^ crc_o[0]) crc_o <= {1'b0, crc_o[4:1]} ^ 5'h14;
      else                  crc_o <= {1'b0, crc_o[4:1]};
    end
  end

  assign txcrc_o = ~crc_o;

endmodule

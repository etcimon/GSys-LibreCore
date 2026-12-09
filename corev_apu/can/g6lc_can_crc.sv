// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// CAN CRC15 tracker. Polynomial x^15 + x^14 + x^10 + x^8 + x^7 + x^4 +
// x^3 + 1 (0x4599) in the ISO 11898-1 machine orientation: a
// left-shifting LFSR processing frame bits in wire order (MSB of every
// field first), initialized to zero, with no final complement. The
// transmitter emits the 15-bit register MSB first after the data
// field; a receiver comparing the shifted-in check field against the
// register accumulated over SOF..data-end accepts undamaged frames.
// The bit step itself is the shared g6lc_can_pkg::can_crc15_next
// function so this leaf can never drift from the in-machine feed logic.

module g6lc_can_crc (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        start_i,  // clear the register for a new frame
    input  logic        valid_i,  // consume bit_i this cycle
    input  logic        bit_i,    // destuffed frame bits in wire order
    output logic [14:0] crc_o     // running register
);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      crc_o <= 15'h0000;
    end else if (start_i) begin
      crc_o <= 15'h0000;
    end else if (valid_i) begin
      crc_o <= g6lc_can_pkg::can_crc15_next(crc_o, bit_i);
    end
  end

endmodule

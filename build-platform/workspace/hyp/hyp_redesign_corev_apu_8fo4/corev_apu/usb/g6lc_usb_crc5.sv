// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Bit-serial USB token CRC5 tracker. Polynomial x^5 + x^2 + 1 in the
// USB machine orientation: a left-shifting LFSR with feedback from the
// register MSB, processing token bits in wire arrival order (address
// bit 0 first). The transmitted check field is the ones' complement of
// the final register, sent MSB first; a receiver feeding token bits
// then the received check bits through the same machine lands on the
// constant residue 5'b01100 for every undamaged token. Anchors: the
// USB 2.0 specification worked example (address 0x15 endpoint 0xE ->
// CRC5 0x17) and the documented receiver residue.

module g6lc_usb_crc5 (
    input  logic       clk_i,
    input  logic       rst_ni,
    input  logic       start_i,  // initialize to all ones for a new token
    input  logic       valid_i,  // consume bit_i this cycle
    input  logic       bit_i,    // token bits in wire order (LSB first)
    output logic [4:0] crc_o,    // running register
    output logic [4:0] txcrc_o   // complemented final-transmit form (MSB first on wire)
);

  logic fb;
  assign fb = bit_i ^ crc_o[4];

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      crc_o <= 5'h1F;
    end else if (start_i) begin
      crc_o <= 5'h1F;
    end else if (valid_i) begin
      if (fb) crc_o <= {crc_o[3:0], 1'b0} ^ 5'b00101;
      else    crc_o <= {crc_o[3:0], 1'b0};
    end
  end

  assign txcrc_o = ~crc_o;

endmodule

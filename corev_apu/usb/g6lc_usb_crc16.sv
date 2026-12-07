// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Byte-at-a-time USB data packet CRC16 tracker. Polynomial
// x^16 + x^15 + x^2 + 1 in the USB machine orientation: a left-shifting
// LFSR with feedback from the register MSB. Input bytes carry payload in
// wire order; within each byte the wire sends bit 0 first, which is the
// order the bits are clocked through the machine. The transmitted check
// field is the ones' complement of the final register, sent MSB first;
// a receiver feeding payload then the received check bits through the
// same machine lands on the constant residue 16'h800D for every
// undamaged packet.

module g6lc_usb_crc16 (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        start_i,  // initialize to all ones for a new packet
    input  logic        valid_i,  // consume data_i this cycle
    input  logic [7:0]  data_i,   // payload bytes in wire order
    output logic [15:0] crc_o,    // running register
    output logic [15:0] txcrc_o   // complemented final-transmit form (MSB first on wire)
);

  function automatic logic [15:0] next_crc8(input logic [15:0] crc,
                                            input logic [7:0] data);
    logic [15:0] c;
    logic fb;
    begin
      c = crc;
      for (int i = 0; i < 8; i++) begin
        fb = c[15] ^ data[i];
        c  = {c[14:0], 1'b0};
        if (fb) c = c ^ 16'h8005;
      end
      return c;
    end
  endfunction

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      crc_o <= 16'hFFFF;
    end else if (start_i) begin
      crc_o <= 16'hFFFF;
    end else if (valid_i) begin
      crc_o <= next_crc8(crc_o, data_i);
    end
  end

  assign txcrc_o = ~crc_o;

endmodule

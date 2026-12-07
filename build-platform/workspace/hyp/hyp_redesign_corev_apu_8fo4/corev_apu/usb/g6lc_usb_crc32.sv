// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Byte-at-a-time USB SuperSpeed data-payload CRC32 tracker. This is the
// same reflected ISO-HDLC construction used for Ethernet FCS: polynomial
// 0x04C11DB7 reflected, initialized to all ones, transmit form ones'
// complemented. Shared semantics with g6lc_net_crc32 are deliberate —
// the leaf is re-implemented inside the USB subsystem so each tier-R
// subsystem remains independently owned.

module g6lc_usb_crc32 (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        start_i,  // initialize to all ones for a new payload
    input  logic        valid_i,  // consume data_i this cycle
    input  logic [7:0]  data_i,
    output logic [31:0] crc_o,    // running residue, not inverted
    output logic [31:0] txcrc_o   // complemented final-transmit form
);

  function automatic logic [31:0] next_crc8(input logic [31:0] crc,
                                            input logic [7:0] data);
    logic [31:0] c;
    logic fb;
    begin
      c = crc;
      for (int i = 0; i < 8; i++) begin
        fb = c[0] ^ data[i];
        c  = {1'b0, c[31:1]};
        if (fb) c = c ^ 32'hEDB8_8320;
      end
      return c;
    end
  endfunction

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      crc_o <= 32'hFFFF_FFFF;
    end else if (start_i) begin
      crc_o <= 32'hFFFF_FFFF;
    end else if (valid_i) begin
      crc_o <= next_crc8(crc_o, data_i);
    end
  end

  assign txcrc_o = ~crc_o;

endmodule

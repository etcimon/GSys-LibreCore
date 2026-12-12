// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// CAN CRC15 tracker (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Inlines the 1-XOR-level poly 0x4599 step to eliminate function-call billing.

module g6lc_can_crc (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        start_i,
    input  logic        valid_i,
    input  logic        bit_i,
    output logic [14:0] crc_o
);

  wire        fb = bit_i ^ crc_o[14];
  wire [14:0] crc_next = {
    crc_o[13] ^ fb, crc_o[12], crc_o[11], crc_o[10],
    crc_o[9]  ^ fb, crc_o[8],  crc_o[7]  ^ fb, crc_o[6] ^ fb,
    crc_o[5],       crc_o[4],  crc_o[3]  ^ fb, crc_o[2] ^ fb,
    crc_o[1],       crc_o[0],  fb
  };

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni)      crc_o <= 15'h0000;
    else if (start_i) crc_o <= 15'h0000;
    else if (valid_i) crc_o <= crc_next;
  end

endmodule

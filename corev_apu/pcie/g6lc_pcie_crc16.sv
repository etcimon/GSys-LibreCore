// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe DLLP CRC-16 leaf. Per the PCIe Base Specification data-link rules:
// the polynomial coefficient is expressed as 100Bh, the seed is FFFFh,
// calculation starts with bit 0 of byte 0 and proceeds bit 0 to bit 7 of
// each byte across all DLLP bytes (including reserved fields), and the
// result is complemented with the bits reversed within each byte when
// placed into the CRC field. Left-shifting MSB-feedback machine processing
// bits in wire arrival order. Anchoring note: no public worked vectors
// exist; the bench validates internal consistency and documented placement.

module g6lc_pcie_crc16 (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,
    input  logic        init_i,
    input  logic        bit_i,
    input  logic        shift_i,
    output logic [15:0] crc_o,
    output logic [15:0] crc_tx_o
);

  logic [15:0] crc_q;

  function automatic logic [7:0] bitrev(input logic [7:0] b);
    logic [7:0] r;
    begin
      for (int i = 0; i < 8; i++) r[i] = b[7-i];
      return r;
    end
  endfunction

  always_comb begin
    logic [15:0] comp;
    comp = ~crc_q;
    crc_tx_o = {bitrev(comp[15:8]), bitrev(comp[7:0])};
  end
  assign crc_o = crc_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) crc_q <= 16'hFFFF;
    else if (init_i) crc_q <= 16'hFFFF;
    else if (shift_i) begin
      if (crc_q[15] ^ bit_i) crc_q <= (crc_q << 1) ^ 16'h100B;
      else crc_q <= crc_q << 1;
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Transmit half of the block-aligned 10GBASE-R PCS channel: XGMII block
// encoding followed by self-synchronizing payload scrambling. The output is
// the scrambled block-aligned representation presented to the future gearbox
// and serializer.

module g6lc_net_pcs64_tx_channel (
  input  logic        clk_i,
  input  logic        rst_ni,
  input  logic [63:0] xgmii_txd_i,
  input  logic [7:0]  xgmii_txc_i,
  output logic [63:0] tx_data_o,
  output logic [1:0]  tx_hdr_o,
  output logic        bad_block_o
);

  logic [63:0] encoded_data;
  logic [1:0]  encoded_hdr;

  g6lc_net_pcs64_tx i_encoder (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .xgmii_txd_i(xgmii_txd_i), .xgmii_txc_i(xgmii_txc_i),
    .encoded_data_o(encoded_data), .encoded_hdr_o(encoded_hdr),
    .bad_block_o(bad_block_o)
  );

  g6lc_net_pcs64_scrambler #(.Descramble(1'b0)) i_scrambler (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .data_i(encoded_data), .hdr_i(encoded_hdr), .en_i(1'b1),
    .data_o(tx_data_o), .hdr_o(tx_hdr_o)
  );

endmodule

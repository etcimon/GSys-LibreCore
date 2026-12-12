// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe TLP LCRC-32 leaf (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Inlines the 1-XOR-level poly 0x04C11DB7 step and direct wire bit-reversal
// (eliminating for-loop function overhead and branch mux on << 1, H-RL3).

module g6lc_pcie_lcrc32 (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,
    input  logic        init_i,
    input  logic        bit_i,
    input  logic        shift_i,
    output logic [31:0] crc_o,
    output logic [31:0] crc_tx_o
);

  logic [31:0] crc_q;

  wire [31:0] comp = ~crc_q;
  assign crc_tx_o = {
    comp[24], comp[25], comp[26], comp[27], comp[28], comp[29], comp[30], comp[31],
    comp[16], comp[17], comp[18], comp[19], comp[20], comp[21], comp[22], comp[23],
    comp[8],  comp[9],  comp[10], comp[11], comp[12], comp[13], comp[14], comp[15],
    comp[0],  comp[1],  comp[2],  comp[3],  comp[4],  comp[5],  comp[6],  comp[7]
  };
  assign crc_o = crc_q;

  wire        fb = crc_q[31] ^ bit_i;
  wire [31:0] crc_next = {crc_q[30:0], 1'b0} ^ ({32{fb}} & 32'h04C11DB7);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni)      crc_q <= 32'hFFFFFFFF;
    else if (init_i)  crc_q <= 32'hFFFFFFFF;
    else if (shift_i) crc_q <= crc_next;
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

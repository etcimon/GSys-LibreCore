// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe scrambler leaf (hyp8 8-FO4 redesign v2: Rank-0 cycle-exact).
// Balanced binary-tree GF(2) packed-vector XOR expressions (max 3 XOR levels)
// and isolated lfsr16_q / lfsr23_q domains (H-RL3 / H-PT1).

module g6lc_pcie_scrambler (
    input  logic       clk_i,
    input  logic       rst_ni,
    input  logic       test_en_i,
    input  logic       gen12_i,
    input  logic       init_i,
    input  logic       advance_i,
    input  logic [7:0] data_i,
    input  logic       bypass_i,
    output logic [7:0] data_o
);

  logic [15:0] lfsr16_q;
  logic [22:0] lfsr23_q;

  // Balanced binary-tree GF(2) 8-step advance for LFSR16 (poly 0x0039)
  wire [15:0] adv16_w = {
    lfsr16_q[7],
    lfsr16_q[6],
    lfsr16_q[5],
    lfsr16_q[4]  ^ lfsr16_q[15],
    lfsr16_q[3]  ^ (lfsr16_q[14] ^ lfsr16_q[15]),
    (lfsr16_q[2] ^ lfsr16_q[13]) ^ (lfsr16_q[14] ^ lfsr16_q[15]),
    (lfsr16_q[1] ^ lfsr16_q[12]) ^ (lfsr16_q[13] ^ lfsr16_q[14]),
    (lfsr16_q[0] ^ lfsr16_q[11]) ^ (lfsr16_q[12] ^ lfsr16_q[13]),
    (lfsr16_q[10] ^ lfsr16_q[11]) ^ (lfsr16_q[12] ^ lfsr16_q[15]),
    (lfsr16_q[9]  ^ lfsr16_q[10]) ^ (lfsr16_q[11] ^ lfsr16_q[14]),
    (lfsr16_q[8]  ^ lfsr16_q[9])  ^ (lfsr16_q[10] ^ lfsr16_q[13]),
    (lfsr16_q[8]  ^ lfsr16_q[9])  ^ lfsr16_q[12],
    lfsr16_q[8]  ^ lfsr16_q[11],
    lfsr16_q[10],
    lfsr16_q[9],
    lfsr16_q[8]
  };
  wire [7:0] ks16_w = {
    lfsr16_q[8], lfsr16_q[9], lfsr16_q[10], lfsr16_q[11],
    lfsr16_q[12], lfsr16_q[13], lfsr16_q[14], lfsr16_q[15]
  };

  // Balanced binary-tree GF(2) 8-step advance for LFSR23 (P23)
  wire p23_a = lfsr23_q[15] ^ lfsr23_q[18];
  wire p23_b = lfsr23_q[16] ^ lfsr23_q[19];
  wire p23_c = lfsr23_q[17] ^ lfsr23_q[20];
  wire [22:0] adv23_w = {
    (lfsr23_q[14] ^ p23_c) ^ lfsr23_q[22],
    (lfsr23_q[13] ^ p23_b) ^ (lfsr23_q[21] ^ lfsr23_q[22]),
    (lfsr23_q[12] ^ p23_a) ^ (lfsr23_q[20] ^ lfsr23_q[21]),
    (lfsr23_q[11] ^ lfsr23_q[19]) ^ lfsr23_q[22],
    (lfsr23_q[10] ^ lfsr23_q[18]) ^ lfsr23_q[21],
    (lfsr23_q[9]  ^ lfsr23_q[17]) ^ lfsr23_q[20],
    (lfsr23_q[8]  ^ p23_b) ^ lfsr23_q[22],
    (lfsr23_q[7]  ^ p23_a) ^ (lfsr23_q[21] ^ lfsr23_q[22]),
    lfsr23_q[6]   ^ lfsr23_q[21],
    lfsr23_q[5]   ^ lfsr23_q[20],
    lfsr23_q[4]   ^ lfsr23_q[19],
    lfsr23_q[3]   ^ lfsr23_q[18],
    lfsr23_q[2]   ^ lfsr23_q[17],
    (lfsr23_q[1]  ^ lfsr23_q[16]) ^ lfsr23_q[22],
    (lfsr23_q[0]  ^ lfsr23_q[15]) ^ lfsr23_q[21],
    lfsr23_q[17]  ^ lfsr23_q[22],
    lfsr23_q[16]  ^ lfsr23_q[21],
    lfsr23_q[15]  ^ lfsr23_q[20],
    (lfsr23_q[17] ^ lfsr23_q[19]) ^ (lfsr23_q[20] ^ lfsr23_q[22]),
    (p23_b ^ lfsr23_q[18]) ^ (lfsr23_q[21] ^ lfsr23_q[22]),
    (p23_a ^ lfsr23_q[17]) ^ (lfsr23_q[20] ^ lfsr23_q[21]),
    p23_b ^ lfsr23_q[22],
    p23_a ^ lfsr23_q[21]
  };
  wire [7:0] ks23_w = {
    p23_a ^ lfsr23_q[21],
    p23_b ^ lfsr23_q[22],
    lfsr23_q[17] ^ lfsr23_q[20],
    lfsr23_q[18] ^ lfsr23_q[21],
    lfsr23_q[19] ^ lfsr23_q[22],
    lfsr23_q[20],
    lfsr23_q[21],
    lfsr23_q[22]
  };

  wire [7:0] ks_w = gen12_i ? ks16_w : ks23_w;
  assign data_o   = bypass_i ? data_i : (data_i ^ ks_w);

  wire step_en = advance_i && !bypass_i;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_lfsr16
    if (!rst_ni)      lfsr16_q <= 16'hFFFF;
    else if (init_i)  lfsr16_q <= 16'hFFFF;
    else if (step_en) lfsr16_q <= adv16_w;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_lfsr23
    if (!rst_ni)      lfsr23_q <= 23'h1DBFBC;
    else if (init_i)  lfsr23_q <= 23'h1DBFBC;
    else if (step_en) lfsr23_q <= adv23_w;
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Self-synchronizing 10GBASE-R payload scrambler/descrambler for a
// block-aligned 64-bit PCS interface. Bit 0 of each payload block is the
// first serial payload bit after the two synchronization bits; the sync
// header bypasses the scrambler unchanged. The polynomial is x^58+x^39+1.
// The TX feedback bit is the scrambled output bit; the RX feedback bit is
// the scrambled input bit, giving the standard self-synchronizing inverse.

module g6lc_net_pcs64_scrambler #(
  parameter bit Descramble = 1'b0,
  parameter logic [57:0] ResetState = {58{1'b1}}
) (
  input  logic        clk_i,
  input  logic        rst_ni,
  input  logic [63:0] data_i,
  input  logic [1:0]  hdr_i,
  input  logic        en_i,
  output logic [63:0] data_o,
  output logic [1:0]  hdr_o
);

  logic [57:0] state_q;
  logic [57:0] state_v;
  logic [63:0] data_v;

  // The bit-serial scrambler recurrence is linear over GF(2). These
  // parallel equations are the exact 64-bit unrolling of that recurrence.
  // They keep the longest scramble-path cone to a five-input XOR rather
  // than creating a 64-deep combinational feedback chain.
  if (!Descramble) begin : gen_scramble_equations
      assign data_v[0] = data_i[0] ^ state_q[38] ^ state_q[57];
      assign data_v[1] = data_i[1] ^ state_q[37] ^ state_q[56];
      assign data_v[2] = data_i[2] ^ state_q[36] ^ state_q[55];
      assign data_v[3] = data_i[3] ^ state_q[35] ^ state_q[54];
      assign data_v[4] = data_i[4] ^ state_q[34] ^ state_q[53];
      assign data_v[5] = data_i[5] ^ state_q[33] ^ state_q[52];
      assign data_v[6] = data_i[6] ^ state_q[32] ^ state_q[51];
      assign data_v[7] = data_i[7] ^ state_q[31] ^ state_q[50];
      assign data_v[8] = data_i[8] ^ state_q[30] ^ state_q[49];
      assign data_v[9] = data_i[9] ^ state_q[29] ^ state_q[48];
      assign data_v[10] = data_i[10] ^ state_q[28] ^ state_q[47];
      assign data_v[11] = data_i[11] ^ state_q[27] ^ state_q[46];
      assign data_v[12] = data_i[12] ^ state_q[26] ^ state_q[45];
      assign data_v[13] = data_i[13] ^ state_q[25] ^ state_q[44];
      assign data_v[14] = data_i[14] ^ state_q[24] ^ state_q[43];
      assign data_v[15] = data_i[15] ^ state_q[23] ^ state_q[42];
      assign data_v[16] = data_i[16] ^ state_q[22] ^ state_q[41];
      assign data_v[17] = data_i[17] ^ state_q[21] ^ state_q[40];
      assign data_v[18] = data_i[18] ^ state_q[20] ^ state_q[39];
      assign data_v[19] = data_i[19] ^ state_q[19] ^ state_q[38];
      assign data_v[20] = data_i[20] ^ state_q[18] ^ state_q[37];
      assign data_v[21] = data_i[21] ^ state_q[17] ^ state_q[36];
      assign data_v[22] = data_i[22] ^ state_q[16] ^ state_q[35];
      assign data_v[23] = data_i[23] ^ state_q[15] ^ state_q[34];
      assign data_v[24] = data_i[24] ^ state_q[14] ^ state_q[33];
      assign data_v[25] = data_i[25] ^ state_q[13] ^ state_q[32];
      assign data_v[26] = data_i[26] ^ state_q[12] ^ state_q[31];
      assign data_v[27] = data_i[27] ^ state_q[11] ^ state_q[30];
      assign data_v[28] = data_i[28] ^ state_q[10] ^ state_q[29];
      assign data_v[29] = data_i[29] ^ state_q[9] ^ state_q[28];
      assign data_v[30] = data_i[30] ^ state_q[8] ^ state_q[27];
      assign data_v[31] = data_i[31] ^ state_q[7] ^ state_q[26];
      assign data_v[32] = data_i[32] ^ state_q[6] ^ state_q[25];
      assign data_v[33] = data_i[33] ^ state_q[5] ^ state_q[24];
      assign data_v[34] = data_i[34] ^ state_q[4] ^ state_q[23];
      assign data_v[35] = data_i[35] ^ state_q[3] ^ state_q[22];
      assign data_v[36] = data_i[36] ^ state_q[2] ^ state_q[21];
      assign data_v[37] = data_i[37] ^ state_q[1] ^ state_q[20];
      assign data_v[38] = data_i[38] ^ state_q[0] ^ state_q[19];
      assign data_v[39] = data_i[0] ^ data_i[39] ^ state_q[18] ^ state_q[38] ^ state_q[57];
      assign data_v[40] = data_i[1] ^ data_i[40] ^ state_q[17] ^ state_q[37] ^ state_q[56];
      assign data_v[41] = data_i[2] ^ data_i[41] ^ state_q[16] ^ state_q[36] ^ state_q[55];
      assign data_v[42] = data_i[3] ^ data_i[42] ^ state_q[15] ^ state_q[35] ^ state_q[54];
      assign data_v[43] = data_i[4] ^ data_i[43] ^ state_q[14] ^ state_q[34] ^ state_q[53];
      assign data_v[44] = data_i[5] ^ data_i[44] ^ state_q[13] ^ state_q[33] ^ state_q[52];
      assign data_v[45] = data_i[6] ^ data_i[45] ^ state_q[12] ^ state_q[32] ^ state_q[51];
      assign data_v[46] = data_i[7] ^ data_i[46] ^ state_q[11] ^ state_q[31] ^ state_q[50];
      assign data_v[47] = data_i[8] ^ data_i[47] ^ state_q[10] ^ state_q[30] ^ state_q[49];
      assign data_v[48] = data_i[9] ^ data_i[48] ^ state_q[9] ^ state_q[29] ^ state_q[48];
      assign data_v[49] = data_i[10] ^ data_i[49] ^ state_q[8] ^ state_q[28] ^ state_q[47];
      assign data_v[50] = data_i[11] ^ data_i[50] ^ state_q[7] ^ state_q[27] ^ state_q[46];
      assign data_v[51] = data_i[12] ^ data_i[51] ^ state_q[6] ^ state_q[26] ^ state_q[45];
      assign data_v[52] = data_i[13] ^ data_i[52] ^ state_q[5] ^ state_q[25] ^ state_q[44];
      assign data_v[53] = data_i[14] ^ data_i[53] ^ state_q[4] ^ state_q[24] ^ state_q[43];
      assign data_v[54] = data_i[15] ^ data_i[54] ^ state_q[3] ^ state_q[23] ^ state_q[42];
      assign data_v[55] = data_i[16] ^ data_i[55] ^ state_q[2] ^ state_q[22] ^ state_q[41];
      assign data_v[56] = data_i[17] ^ data_i[56] ^ state_q[1] ^ state_q[21] ^ state_q[40];
      assign data_v[57] = data_i[18] ^ data_i[57] ^ state_q[0] ^ state_q[20] ^ state_q[39];
      assign data_v[58] = data_i[0] ^ data_i[19] ^ data_i[58] ^ state_q[19] ^ state_q[57];
      assign data_v[59] = data_i[1] ^ data_i[20] ^ data_i[59] ^ state_q[18] ^ state_q[56];
      assign data_v[60] = data_i[2] ^ data_i[21] ^ data_i[60] ^ state_q[17] ^ state_q[55];
      assign data_v[61] = data_i[3] ^ data_i[22] ^ data_i[61] ^ state_q[16] ^ state_q[54];
      assign data_v[62] = data_i[4] ^ data_i[23] ^ data_i[62] ^ state_q[15] ^ state_q[53];
      assign data_v[63] = data_i[5] ^ data_i[24] ^ data_i[63] ^ state_q[14] ^ state_q[52];
      assign state_v[0] = data_i[5] ^ data_i[24] ^ data_i[63] ^ state_q[14] ^ state_q[52];
      assign state_v[1] = data_i[4] ^ data_i[23] ^ data_i[62] ^ state_q[15] ^ state_q[53];
      assign state_v[2] = data_i[3] ^ data_i[22] ^ data_i[61] ^ state_q[16] ^ state_q[54];
      assign state_v[3] = data_i[2] ^ data_i[21] ^ data_i[60] ^ state_q[17] ^ state_q[55];
      assign state_v[4] = data_i[1] ^ data_i[20] ^ data_i[59] ^ state_q[18] ^ state_q[56];
      assign state_v[5] = data_i[0] ^ data_i[19] ^ data_i[58] ^ state_q[19] ^ state_q[57];
      assign state_v[6] = data_i[18] ^ data_i[57] ^ state_q[0] ^ state_q[20] ^ state_q[39];
      assign state_v[7] = data_i[17] ^ data_i[56] ^ state_q[1] ^ state_q[21] ^ state_q[40];
      assign state_v[8] = data_i[16] ^ data_i[55] ^ state_q[2] ^ state_q[22] ^ state_q[41];
      assign state_v[9] = data_i[15] ^ data_i[54] ^ state_q[3] ^ state_q[23] ^ state_q[42];
      assign state_v[10] = data_i[14] ^ data_i[53] ^ state_q[4] ^ state_q[24] ^ state_q[43];
      assign state_v[11] = data_i[13] ^ data_i[52] ^ state_q[5] ^ state_q[25] ^ state_q[44];
      assign state_v[12] = data_i[12] ^ data_i[51] ^ state_q[6] ^ state_q[26] ^ state_q[45];
      assign state_v[13] = data_i[11] ^ data_i[50] ^ state_q[7] ^ state_q[27] ^ state_q[46];
      assign state_v[14] = data_i[10] ^ data_i[49] ^ state_q[8] ^ state_q[28] ^ state_q[47];
      assign state_v[15] = data_i[9] ^ data_i[48] ^ state_q[9] ^ state_q[29] ^ state_q[48];
      assign state_v[16] = data_i[8] ^ data_i[47] ^ state_q[10] ^ state_q[30] ^ state_q[49];
      assign state_v[17] = data_i[7] ^ data_i[46] ^ state_q[11] ^ state_q[31] ^ state_q[50];
      assign state_v[18] = data_i[6] ^ data_i[45] ^ state_q[12] ^ state_q[32] ^ state_q[51];
      assign state_v[19] = data_i[5] ^ data_i[44] ^ state_q[13] ^ state_q[33] ^ state_q[52];
      assign state_v[20] = data_i[4] ^ data_i[43] ^ state_q[14] ^ state_q[34] ^ state_q[53];
      assign state_v[21] = data_i[3] ^ data_i[42] ^ state_q[15] ^ state_q[35] ^ state_q[54];
      assign state_v[22] = data_i[2] ^ data_i[41] ^ state_q[16] ^ state_q[36] ^ state_q[55];
      assign state_v[23] = data_i[1] ^ data_i[40] ^ state_q[17] ^ state_q[37] ^ state_q[56];
      assign state_v[24] = data_i[0] ^ data_i[39] ^ state_q[18] ^ state_q[38] ^ state_q[57];
      assign state_v[25] = data_i[38] ^ state_q[0] ^ state_q[19];
      assign state_v[26] = data_i[37] ^ state_q[1] ^ state_q[20];
      assign state_v[27] = data_i[36] ^ state_q[2] ^ state_q[21];
      assign state_v[28] = data_i[35] ^ state_q[3] ^ state_q[22];
      assign state_v[29] = data_i[34] ^ state_q[4] ^ state_q[23];
      assign state_v[30] = data_i[33] ^ state_q[5] ^ state_q[24];
      assign state_v[31] = data_i[32] ^ state_q[6] ^ state_q[25];
      assign state_v[32] = data_i[31] ^ state_q[7] ^ state_q[26];
      assign state_v[33] = data_i[30] ^ state_q[8] ^ state_q[27];
      assign state_v[34] = data_i[29] ^ state_q[9] ^ state_q[28];
      assign state_v[35] = data_i[28] ^ state_q[10] ^ state_q[29];
      assign state_v[36] = data_i[27] ^ state_q[11] ^ state_q[30];
      assign state_v[37] = data_i[26] ^ state_q[12] ^ state_q[31];
      assign state_v[38] = data_i[25] ^ state_q[13] ^ state_q[32];
      assign state_v[39] = data_i[24] ^ state_q[14] ^ state_q[33];
      assign state_v[40] = data_i[23] ^ state_q[15] ^ state_q[34];
      assign state_v[41] = data_i[22] ^ state_q[16] ^ state_q[35];
      assign state_v[42] = data_i[21] ^ state_q[17] ^ state_q[36];
      assign state_v[43] = data_i[20] ^ state_q[18] ^ state_q[37];
      assign state_v[44] = data_i[19] ^ state_q[19] ^ state_q[38];
      assign state_v[45] = data_i[18] ^ state_q[20] ^ state_q[39];
      assign state_v[46] = data_i[17] ^ state_q[21] ^ state_q[40];
      assign state_v[47] = data_i[16] ^ state_q[22] ^ state_q[41];
      assign state_v[48] = data_i[15] ^ state_q[23] ^ state_q[42];
      assign state_v[49] = data_i[14] ^ state_q[24] ^ state_q[43];
      assign state_v[50] = data_i[13] ^ state_q[25] ^ state_q[44];
      assign state_v[51] = data_i[12] ^ state_q[26] ^ state_q[45];
      assign state_v[52] = data_i[11] ^ state_q[27] ^ state_q[46];
      assign state_v[53] = data_i[10] ^ state_q[28] ^ state_q[47];
      assign state_v[54] = data_i[9] ^ state_q[29] ^ state_q[48];
      assign state_v[55] = data_i[8] ^ state_q[30] ^ state_q[49];
      assign state_v[56] = data_i[7] ^ state_q[31] ^ state_q[50];
      assign state_v[57] = data_i[6] ^ state_q[32] ^ state_q[51];
  end else begin : gen_descramble_equations
      assign data_v[0] = data_i[0] ^ state_q[38] ^ state_q[57];
      assign data_v[1] = data_i[1] ^ state_q[37] ^ state_q[56];
      assign data_v[2] = data_i[2] ^ state_q[36] ^ state_q[55];
      assign data_v[3] = data_i[3] ^ state_q[35] ^ state_q[54];
      assign data_v[4] = data_i[4] ^ state_q[34] ^ state_q[53];
      assign data_v[5] = data_i[5] ^ state_q[33] ^ state_q[52];
      assign data_v[6] = data_i[6] ^ state_q[32] ^ state_q[51];
      assign data_v[7] = data_i[7] ^ state_q[31] ^ state_q[50];
      assign data_v[8] = data_i[8] ^ state_q[30] ^ state_q[49];
      assign data_v[9] = data_i[9] ^ state_q[29] ^ state_q[48];
      assign data_v[10] = data_i[10] ^ state_q[28] ^ state_q[47];
      assign data_v[11] = data_i[11] ^ state_q[27] ^ state_q[46];
      assign data_v[12] = data_i[12] ^ state_q[26] ^ state_q[45];
      assign data_v[13] = data_i[13] ^ state_q[25] ^ state_q[44];
      assign data_v[14] = data_i[14] ^ state_q[24] ^ state_q[43];
      assign data_v[15] = data_i[15] ^ state_q[23] ^ state_q[42];
      assign data_v[16] = data_i[16] ^ state_q[22] ^ state_q[41];
      assign data_v[17] = data_i[17] ^ state_q[21] ^ state_q[40];
      assign data_v[18] = data_i[18] ^ state_q[20] ^ state_q[39];
      assign data_v[19] = data_i[19] ^ state_q[19] ^ state_q[38];
      assign data_v[20] = data_i[20] ^ state_q[18] ^ state_q[37];
      assign data_v[21] = data_i[21] ^ state_q[17] ^ state_q[36];
      assign data_v[22] = data_i[22] ^ state_q[16] ^ state_q[35];
      assign data_v[23] = data_i[23] ^ state_q[15] ^ state_q[34];
      assign data_v[24] = data_i[24] ^ state_q[14] ^ state_q[33];
      assign data_v[25] = data_i[25] ^ state_q[13] ^ state_q[32];
      assign data_v[26] = data_i[26] ^ state_q[12] ^ state_q[31];
      assign data_v[27] = data_i[27] ^ state_q[11] ^ state_q[30];
      assign data_v[28] = data_i[28] ^ state_q[10] ^ state_q[29];
      assign data_v[29] = data_i[29] ^ state_q[9] ^ state_q[28];
      assign data_v[30] = data_i[30] ^ state_q[8] ^ state_q[27];
      assign data_v[31] = data_i[31] ^ state_q[7] ^ state_q[26];
      assign data_v[32] = data_i[32] ^ state_q[6] ^ state_q[25];
      assign data_v[33] = data_i[33] ^ state_q[5] ^ state_q[24];
      assign data_v[34] = data_i[34] ^ state_q[4] ^ state_q[23];
      assign data_v[35] = data_i[35] ^ state_q[3] ^ state_q[22];
      assign data_v[36] = data_i[36] ^ state_q[2] ^ state_q[21];
      assign data_v[37] = data_i[37] ^ state_q[1] ^ state_q[20];
      assign data_v[38] = data_i[38] ^ state_q[0] ^ state_q[19];
      assign data_v[39] = data_i[0] ^ data_i[39] ^ state_q[18];
      assign data_v[40] = data_i[1] ^ data_i[40] ^ state_q[17];
      assign data_v[41] = data_i[2] ^ data_i[41] ^ state_q[16];
      assign data_v[42] = data_i[3] ^ data_i[42] ^ state_q[15];
      assign data_v[43] = data_i[4] ^ data_i[43] ^ state_q[14];
      assign data_v[44] = data_i[5] ^ data_i[44] ^ state_q[13];
      assign data_v[45] = data_i[6] ^ data_i[45] ^ state_q[12];
      assign data_v[46] = data_i[7] ^ data_i[46] ^ state_q[11];
      assign data_v[47] = data_i[8] ^ data_i[47] ^ state_q[10];
      assign data_v[48] = data_i[9] ^ data_i[48] ^ state_q[9];
      assign data_v[49] = data_i[10] ^ data_i[49] ^ state_q[8];
      assign data_v[50] = data_i[11] ^ data_i[50] ^ state_q[7];
      assign data_v[51] = data_i[12] ^ data_i[51] ^ state_q[6];
      assign data_v[52] = data_i[13] ^ data_i[52] ^ state_q[5];
      assign data_v[53] = data_i[14] ^ data_i[53] ^ state_q[4];
      assign data_v[54] = data_i[15] ^ data_i[54] ^ state_q[3];
      assign data_v[55] = data_i[16] ^ data_i[55] ^ state_q[2];
      assign data_v[56] = data_i[17] ^ data_i[56] ^ state_q[1];
      assign data_v[57] = data_i[18] ^ data_i[57] ^ state_q[0];
      assign data_v[58] = data_i[0] ^ data_i[19] ^ data_i[58];
      assign data_v[59] = data_i[1] ^ data_i[20] ^ data_i[59];
      assign data_v[60] = data_i[2] ^ data_i[21] ^ data_i[60];
      assign data_v[61] = data_i[3] ^ data_i[22] ^ data_i[61];
      assign data_v[62] = data_i[4] ^ data_i[23] ^ data_i[62];
      assign data_v[63] = data_i[5] ^ data_i[24] ^ data_i[63];
      assign state_v[0] = data_i[63];
      assign state_v[1] = data_i[62];
      assign state_v[2] = data_i[61];
      assign state_v[3] = data_i[60];
      assign state_v[4] = data_i[59];
      assign state_v[5] = data_i[58];
      assign state_v[6] = data_i[57];
      assign state_v[7] = data_i[56];
      assign state_v[8] = data_i[55];
      assign state_v[9] = data_i[54];
      assign state_v[10] = data_i[53];
      assign state_v[11] = data_i[52];
      assign state_v[12] = data_i[51];
      assign state_v[13] = data_i[50];
      assign state_v[14] = data_i[49];
      assign state_v[15] = data_i[48];
      assign state_v[16] = data_i[47];
      assign state_v[17] = data_i[46];
      assign state_v[18] = data_i[45];
      assign state_v[19] = data_i[44];
      assign state_v[20] = data_i[43];
      assign state_v[21] = data_i[42];
      assign state_v[22] = data_i[41];
      assign state_v[23] = data_i[40];
      assign state_v[24] = data_i[39];
      assign state_v[25] = data_i[38];
      assign state_v[26] = data_i[37];
      assign state_v[27] = data_i[36];
      assign state_v[28] = data_i[35];
      assign state_v[29] = data_i[34];
      assign state_v[30] = data_i[33];
      assign state_v[31] = data_i[32];
      assign state_v[32] = data_i[31];
      assign state_v[33] = data_i[30];
      assign state_v[34] = data_i[29];
      assign state_v[35] = data_i[28];
      assign state_v[36] = data_i[27];
      assign state_v[37] = data_i[26];
      assign state_v[38] = data_i[25];
      assign state_v[39] = data_i[24];
      assign state_v[40] = data_i[23];
      assign state_v[41] = data_i[22];
      assign state_v[42] = data_i[21];
      assign state_v[43] = data_i[20];
      assign state_v[44] = data_i[19];
      assign state_v[45] = data_i[18];
      assign state_v[46] = data_i[17];
      assign state_v[47] = data_i[16];
      assign state_v[48] = data_i[15];
      assign state_v[49] = data_i[14];
      assign state_v[50] = data_i[13];
      assign state_v[51] = data_i[12];
      assign state_v[52] = data_i[11];
      assign state_v[53] = data_i[10];
      assign state_v[54] = data_i[9];
      assign state_v[55] = data_i[8];
      assign state_v[56] = data_i[7];
      assign state_v[57] = data_i[6];
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= ResetState;
      data_o <= '0;
      hdr_o <= '0;
    end else if (en_i) begin
      state_q <= state_v;
      data_o <= data_v;
      hdr_o <= hdr_i;
    end
  end

endmodule

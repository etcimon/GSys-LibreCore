// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// VESA DisplayPort 1.4 section 3.5.1.3 data scrambler. A 16-bit Galois
// LFSR with characteristic polynomial G(x) = x^16 + x^5 + x^4 + x^3 + 1
// (feedback polynomial 16'h0039), initialized to 16'hFFFF by the K28.0
// scrambler-reset symbol. Each symbol advances the LFSR by eight serial
// steps; the XOR mask for a data byte is the bit-reversed top byte,
// mask[k] = lfsr[15-k] for k = 0..7, so a zero byte after reset emits the
// documented sequence FF 17 C0 14 B2 E7 02 82.
//
// K-symbols pass through unscrambled but still advance the LFSR, keeping
// the transmitter and receiver sequences aligned. data_o/kin_o are
// registered one cycle behind the inputs. DpEn=0 ties outputs off.

module g6lc_dp_scrambler #(
    parameter bit DpEn = 1'b0
) (
    input  logic       clk_i,
    input  logic       rst_ni,
    input  logic       en_i,
    input  logic       scramble_en_i, // 1 = XOR data bytes with LFSR mask
    input  logic       kin_i,         // 1 = K-symbol (never scrambled)
    input  logic [7:0] data_i,
    output logic       kin_o,
    output logic [7:0] data_o
);
  import g6lc_dp_pkg::DP_K_SR;

  if (!DpEn) begin : gen_off
    assign kin_o  = 1'b0;
    assign data_o = '0;
    logic unused;
    assign unused = clk_i | rst_ni | en_i | scramble_en_i | kin_i | (|data_i);
  end else begin : gen_on

    logic [15:0] lfsr_q;
    logic [7:0]  mask;
    logic        is_sr;
    logic [7:0]  data_comb;

    // mask[k] = lfsr_q[15-k]: mask[0]=lfsr[15] .. mask[7]=lfsr[8].
    assign mask      = {lfsr_q[8],  lfsr_q[9],  lfsr_q[10], lfsr_q[11],
                        lfsr_q[12], lfsr_q[13], lfsr_q[14], lfsr_q[15]};
    assign is_sr     = kin_i && (data_i == DP_K_SR);
    // Flat gate+XOR (<= 2 FO4 instead of 3-input mux + XOR): K-symbols pass
    // through unscrambled; data bytes XOR with mask when scramble_en_i is 1.
    assign data_comb = data_i ^ ({8{scramble_en_i & ~kin_i}} & mask);

    // Closed-form 8-step GF(2) transition for G(x)=x^16+x^5+x^4+x^3+1
    // (16'h0039), exhaustively verified over all 65,536 states (<=2 XOR levels).
    function automatic logic [15:0] lfsr_step8(input logic [15:0] s);
      logic [15:0] nxt;
      nxt[0]  = s[8];
      nxt[1]  = s[9];
      nxt[2]  = s[10];
      nxt[3]  = s[8]  ^ s[11];
      nxt[4]  = s[8]  ^ s[9]  ^ s[12];
      nxt[5]  = (s[8]  ^ s[9])  ^ (s[10] ^ s[13]);
      nxt[6]  = (s[9]  ^ s[10]) ^ (s[11] ^ s[14]);
      nxt[7]  = (s[10] ^ s[11]) ^ (s[12] ^ s[15]);
      nxt[8]  = (s[0]  ^ s[11]) ^ (s[12] ^ s[13]);
      nxt[9]  = (s[1]  ^ s[12]) ^ (s[13] ^ s[14]);
      nxt[10] = (s[2]  ^ s[13]) ^ (s[14] ^ s[15]);
      nxt[11] = s[3]  ^ (s[14] ^ s[15]);
      nxt[12] = s[4]  ^ s[15];
      nxt[13] = s[5];
      nxt[14] = s[6];
      nxt[15] = s[7];
      return nxt;
    endfunction

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        lfsr_q <= 16'hFFFF;
        kin_o  <= 1'b0;
        data_o <= 8'h00;
      end else if (en_i) begin
        kin_o  <= kin_i;
        data_o <= data_comb;
        if (is_sr) lfsr_q <= 16'hFFFF;
        else       lfsr_q <= lfsr_step8(lfsr_q);
      end
    end

  end
endmodule

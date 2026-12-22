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
    // K-symbols and the SR symbol itself pass through unscrambled; only
    // data bytes with scrambling enabled are XORed with the LFSR mask.
    assign data_comb = (scramble_en_i && !kin_i) ? (data_i ^ mask) : data_i;

    // Eight unrolled Galois steps: t = t[15] ? ({t[14:0],0} ^ 16'h0039)
    // : {t[14:0],0}. Linear, so it synthesizes to a fixed XOR network.
    function automatic logic [15:0] lfsr_step8(input logic [15:0] s);
      logic [15:0] t;
      begin
        t = s;
        for (int i = 0; i < 8; i++) begin
          t = t[15] ? ({t[14:0], 1'b0} ^ 16'h0039) : {t[14:0], 1'b0};
        end
        return t;
      end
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

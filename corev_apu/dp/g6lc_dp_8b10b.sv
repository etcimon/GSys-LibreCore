// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// DisplayPort 8b/10b encoder (ANSI X3.230-1994 / IEEE 802.3). Covers every
// data byte D0.0..D31.7 and every valid K-symbol used by the SST link:
// K28.0..K28.7 plus K23.7, K27.7, K29.7, K30.7. The data/control table is the
// published IBM 8b/10b scheme shared with the repo's USB 3.x / PCIe Gen1
// leaves, including the D.x.7 alternate (A7) rule: {17,18,20}.7 select A7 at
// RD- and {11,13,14}.7 select A7 at RD+ to avoid run length five.
//
// Bit ordering: data_i[7:0] = HGFEDCBA (bit 0 = A, bit 7 = H); the low five
// bits feed the 5b/6b (abcdei) sub-block and the high three feed the 3b/4b
// (fghj) sub-block. sym_o[9:0] = {j,h,g,f,i,e,d,c,b,a} so bit 0 is `a`, the
// first bit on the wire, matching the LSB-first g6lc_hdmi_ser convention.
// sym_o, rd_o and kerr_o are registered one cycle behind the presented
// inputs; rd_o reports the running disparity in effect for the symbol on
// sym_o (0 = negative, 1 = positive). disp_rst_i forces the running
// disparity back to negative (RD-) for resync. DpEn=0 ties outputs off.

module g6lc_dp_8b10b #(
    parameter bit DpEn = 1'b0
) (
    input  logic       clk_i,
    input  logic       rst_ni,
    input  logic       en_i,       // encode data_i/kin_i this cycle
    input  logic       kin_i,      // 1 = control symbol K.x.y
    input  logic [7:0] data_i,     // HGFEDCBA (bit 0 = A, bit 7 = H)
    input  logic       disp_rst_i, // force running disparity to RD-
    output logic [9:0] sym_o,      // {j,h,g,f,i,e,d,c,b,a}; bit0=a first
    output logic       rd_o,       // RD in effect for sym_o (1 = positive)
    output logic       kerr_o      // invalid control symbol requested
);

  if (!DpEn) begin : gen_off
    assign sym_o  = '0;
    assign rd_o   = 1'b0;
    assign kerr_o = 1'b0;
    logic unused;
    assign unused = clk_i | rst_ni | en_i | kin_i | (|data_i) | disp_rst_i;
  end else begin : gen_on

    logic rd_q;  // 0 = negative, 1 = positive

    logic [4:0] x;   // EDCBA
    logic [2:0] y;   // HGF
    assign x = data_i[4:0];
    assign y = data_i[7:5];

    // ---------------------------------------------------------------
    // Speculative dual-disparity 8b/10b encode (<= 8 FO4 R2R):
    // Both RD- (rd_q=0) and RD+ (rd_q=1) 10-bit symbols plus the symbol's
    // total disparity-flip parity (flip6 ^ flip4) depend solely on
    // {kin_i, data_i}.  rd_q only drives a final 2:1 symbol select and a
    // single 1-bit XOR (rd_next = rd_q ^ flip_sym), eliminating both the
    // 6-bit/4-bit popcount trees and the six_emit->rd_mid->four_emit chain.
    // Exhaustively verified over all 1,024 (rd_q, kin_i, data_i) tuples.
    // ---------------------------------------------------------------
    logic [5:0] six_rdm, six_rd0, six_rd1;
    logic       comp6, flip6, k28sel;
    assign k28sel = kin_i && (x == 5'd28);

    always_comb begin
      six_rdm = 6'b100111;
      comp6   = 1'b1;
      if (k28sel) begin
        six_rdm = 6'b001111;
        comp6   = 1'b1;
      end else begin
        unique case (x)
          5'd0:    begin six_rdm = 6'b100111; comp6 = 1'b1; end
          5'd1:    begin six_rdm = 6'b011101; comp6 = 1'b1; end
          5'd2:    begin six_rdm = 6'b101101; comp6 = 1'b1; end
          5'd3:    begin six_rdm = 6'b110001; comp6 = 1'b0; end
          5'd4:    begin six_rdm = 6'b110101; comp6 = 1'b1; end
          5'd5:    begin six_rdm = 6'b101001; comp6 = 1'b0; end
          5'd6:    begin six_rdm = 6'b011001; comp6 = 1'b0; end
          5'd7:    begin six_rdm = 6'b111000; comp6 = 1'b1; end
          5'd8:    begin six_rdm = 6'b111001; comp6 = 1'b1; end
          5'd9:    begin six_rdm = 6'b100101; comp6 = 1'b0; end
          5'd10:   begin six_rdm = 6'b010101; comp6 = 1'b0; end
          5'd11:   begin six_rdm = 6'b110100; comp6 = 1'b0; end
          5'd12:   begin six_rdm = 6'b001101; comp6 = 1'b0; end
          5'd13:   begin six_rdm = 6'b101100; comp6 = 1'b0; end
          5'd14:   begin six_rdm = 6'b011100; comp6 = 1'b0; end
          5'd15:   begin six_rdm = 6'b010111; comp6 = 1'b1; end
          5'd16:   begin six_rdm = 6'b011011; comp6 = 1'b1; end
          5'd17:   begin six_rdm = 6'b100011; comp6 = 1'b0; end
          5'd18:   begin six_rdm = 6'b010011; comp6 = 1'b0; end
          5'd19:   begin six_rdm = 6'b110010; comp6 = 1'b0; end
          5'd20:   begin six_rdm = 6'b001011; comp6 = 1'b0; end
          5'd21:   begin six_rdm = 6'b101010; comp6 = 1'b0; end
          5'd22:   begin six_rdm = 6'b011010; comp6 = 1'b0; end
          5'd23:   begin six_rdm = 6'b111010; comp6 = 1'b1; end
          5'd24:   begin six_rdm = 6'b110011; comp6 = 1'b1; end
          5'd25:   begin six_rdm = 6'b100110; comp6 = 1'b0; end
          5'd26:   begin six_rdm = 6'b010110; comp6 = 1'b0; end
          5'd27:   begin six_rdm = 6'b110110; comp6 = 1'b1; end
          5'd28:   begin six_rdm = 6'b001110; comp6 = 1'b0; end
          5'd29:   begin six_rdm = 6'b101110; comp6 = 1'b1; end
          5'd30:   begin six_rdm = 6'b011110; comp6 = 1'b1; end
          default: begin six_rdm = 6'b101011; comp6 = 1'b1; end  // x=31
        endcase
      end
    end

    // D.7 (111000 / 000111) is balanced and preserves RD; every other
    // comp6==1 entry (including K28) has +/-2 disparity and flips RD.
    assign flip6   = comp6 & (k28sel | (x != 5'd7));
    assign six_rd0 = six_rdm;
    assign six_rd1 = comp6 ? ~six_rdm : six_rdm;

    wire kvalid = kin_i & ((x == 5'd28) |
                           ((y == 3'd7) & ((x == 5'd23) | (x == 5'd27) |
                                           (x == 5'd29) | (x == 5'd30))));
    wire a7_rd0 = ~kin_i & (y == 3'd7) &
                  ((x == 5'd17) | (x == 5'd18) | (x == 5'd20));
    wire a7_rd1 = ~kin_i & (y == 3'd7) &
                  ((x == 5'd11) | (x == 5'd13) | (x == 5'd14));

    logic [3:0] four_base;
    logic       comp4_base;
    always_comb begin
      if (kin_i) begin
        comp4_base = 1'b1;
        unique case (y)
          3'd0:    four_base = 4'b1011;
          3'd1:    four_base = 4'b0110;
          3'd2:    four_base = 4'b1010;
          3'd3:    four_base = 4'b1100;
          3'd4:    four_base = 4'b1101;
          3'd5:    four_base = 4'b0101;
          3'd6:    four_base = 4'b1001;
          default: four_base = 4'b0111;
        endcase
      end else begin
        unique case (y)
          3'd0:    begin four_base = 4'b1011; comp4_base = 1'b1; end
          3'd1:    begin four_base = 4'b1001; comp4_base = 1'b0; end
          3'd2:    begin four_base = 4'b0101; comp4_base = 1'b0; end
          3'd3:    begin four_base = 4'b1100; comp4_base = 1'b1; end
          3'd4:    begin four_base = 4'b1101; comp4_base = 1'b1; end
          3'd5:    begin four_base = 4'b1010; comp4_base = 1'b0; end
          3'd6:    begin four_base = 4'b0110; comp4_base = 1'b0; end
          default: begin four_base = 4'b1110; comp4_base = 1'b1; end
        endcase
      end
    end

    // Note: for x in {11,13,14,17,18,20}, flip6==0, so rd_mid==0 when rd_q==0
    // (four_a7_rd0 = 4'b0111) and rd_mid==1 when rd_q==1 (four_a7_rd1 = ~4'b0111 = 4'b1000).
    wire [3:0] four_rd0 = a7_rd0 ? 4'b0111
                        : ((comp4_base & flip6) ? ~four_base : four_base);
    wire [3:0] four_rd1 = a7_rd1 ? 4'b1000
                        : ((comp4_base & ~flip6) ? ~four_base : four_base);

    wire [9:0] sym_rd0 = {four_rd0[0], four_rd0[1], four_rd0[2], four_rd0[3],
                          six_rd0[0],  six_rd0[1],  six_rd0[2],  six_rd0[3],
                          six_rd0[4],  six_rd0[5]};
    wire [9:0] sym_rd1 = {four_rd1[0], four_rd1[1], four_rd1[2], four_rd1[3],
                          six_rd1[0],  six_rd1[1],  six_rd1[2],  six_rd1[3],
                          six_rd1[4],  six_rd1[5]};
    wire [9:0] sym_comb = rd_q ? sym_rd1 : sym_rd0;

    // 3b/4b flips disparity iff y in {0, 4, 7} for BOTH K and D tables
    // (y==3 emits balanced 1100/0011 which preserves rd_mid).
    wire flip4    = (y == 3'd0) | (y == 3'd4) | (y == 3'd7);
    wire flip_sym = flip6 ^ flip4;
    wire rd_next  = rd_q ^ flip_sym;

    // Registered outputs: sym_o/rd_o/kerr_o describe the symbol encoded
    // from this cycle's inputs; rd_q is the RD in effect for that symbol.
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        rd_q   <= 1'b0;
        sym_o  <= '0;
        rd_o   <= 1'b0;
        kerr_o <= 1'b0;
      end else begin
        if (en_i) begin
          sym_o  <= sym_comb;
          rd_o   <= rd_q;
          kerr_o <= kin_i && !kvalid;
        end
        if (disp_rst_i) rd_q <= 1'b0;
        else if (en_i)   rd_q <= rd_next;
      end
    end

  end
endmodule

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
    // 5b/6b sub-encoding. Patterns below are in published transmission
    // order: six[5]=a, six[4]=b, six[3]=c, six[2]=d, six[1]=e, six[0]=i.
    // comp6 marks entries with two columns; the RD+ column is the bitwise
    // complement of the RD- column for every such entry.
    // ---------------------------------------------------------------
    logic [5:0] six_rdm;
    logic       comp6;
    logic       k28sel;

    // K28 uses a distinct row; K23/27/29/30.7 reuse the rows of
    // D23/D27/D29/D30 per the published dagger footnote.
    assign k28sel = kin_i && (x == 5'd28);

    always_comb begin
      six_rdm = 6'b100111;
      comp6   = 1'b1;
      if (k28sel) begin
        six_rdm = 6'b001111;
        comp6   = 1'b1;
      end else begin
        case (x)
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

    logic [5:0] six_emit;
    assign six_emit = (comp6 && rd_q) ? ~six_rdm : six_rdm;

    // ---------------------------------------------------------------
    // 3b/4b sub-encoding. four[3]=f, four[2]=g, four[1]=h, four[0]=j.
    // D.x.7 uses the alternate encoding A7 when required to avoid a run
    // of five: at RD- for x in {17,18,20}, at RD+ for x in {11,13,14}.
    // ---------------------------------------------------------------
    logic [3:0] four_rdm;
    logic       comp4;
    logic       use_a7;
    logic       kvalid;

    always_comb begin
      kvalid = 1'b0;
      if (kin_i) begin
        // valid control symbols: K28.0..7 and K23/27/29/30.7
        if (x == 5'd28) kvalid = 1'b1;
        else if ((y == 3'd7) && (x == 5'd23 || x == 5'd27 || x == 5'd29 || x == 5'd30))
          kvalid = 1'b1;
      end
    end

    always_comb begin
      use_a7 = 1'b0;
      if (!kin_i && y == 3'd7) begin
        if (!rd_q && (x == 5'd17 || x == 5'd18 || x == 5'd20)) use_a7 = 1'b1;
        if ( rd_q && (x == 5'd11 || x == 5'd13 || x == 5'd14)) use_a7 = 1'b1;
      end
    end

    always_comb begin
      four_rdm = 4'b1011;
      comp4    = 1'b1;
      if (kin_i) begin
        case (y)
          3'd0:    begin four_rdm = 4'b1011; comp4 = 1'b1; end
          3'd1:    begin four_rdm = 4'b0110; comp4 = 1'b1; end
          3'd2:    begin four_rdm = 4'b1010; comp4 = 1'b1; end
          3'd3:    begin four_rdm = 4'b1100; comp4 = 1'b1; end
          3'd4:    begin four_rdm = 4'b1101; comp4 = 1'b1; end
          3'd5:    begin four_rdm = 4'b0101; comp4 = 1'b1; end
          3'd6:    begin four_rdm = 4'b1001; comp4 = 1'b1; end
          default: begin four_rdm = 4'b0111; comp4 = 1'b1; end  // K.x.7
        endcase
      end else if (use_a7) begin
        four_rdm = 4'b0111;
        comp4    = 1'b1;
      end else begin
        case (y)
          3'd0:    begin four_rdm = 4'b1011; comp4 = 1'b1; end
          3'd1:    begin four_rdm = 4'b1001; comp4 = 1'b0; end
          3'd2:    begin four_rdm = 4'b0101; comp4 = 1'b0; end
          3'd3:    begin four_rdm = 4'b1100; comp4 = 1'b1; end
          3'd4:    begin four_rdm = 4'b1101; comp4 = 1'b1; end
          3'd5:    begin four_rdm = 4'b1010; comp4 = 1'b0; end
          3'd6:    begin four_rdm = 4'b0110; comp4 = 1'b0; end
          default: begin four_rdm = 4'b1110; comp4 = 1'b1; end  // D.x.P7
        endcase
      end
    end

    // The 4-bit sub-encoding keys off the disparity after the 6-bit block:
    // an unbalanced 6-bit emission flips the disparity in effect for the
    // trailing bits of the same symbol.
    logic       rd_mid;
    logic [3:0] four_emit;
    assign rd_mid    = rd_after6(rd_q, six_emit);
    assign four_emit = (comp4 && rd_mid) ? ~four_rdm : four_rdm;

    // Map printed transmission order onto output pins: sym_o[0]=a first.
    logic [9:0] sym_comb;
    always_comb begin
      sym_comb[0] = six_emit[5];  // a
      sym_comb[1] = six_emit[4];  // b
      sym_comb[2] = six_emit[3];  // c
      sym_comb[3] = six_emit[2];  // d
      sym_comb[4] = six_emit[1];  // e
      sym_comb[5] = six_emit[0];  // i
      sym_comb[6] = four_emit[3]; // f
      sym_comb[7] = four_emit[2]; // g
      sym_comb[8] = four_emit[1]; // h
      sym_comb[9] = four_emit[0]; // j
    end

    // ---------------------------------------------------------------
    // Running disparity update. A sub-block forces positive RD when it
    // has more ones than zeros, or is the special balanced pattern
    // 000111 (6b) / 0011 (4b); forces negative on more zeros or 111000 /
    // 1100; otherwise RD is unchanged across the sub-block.
    // ---------------------------------------------------------------
    function automatic logic rd_after6(input logic rd, input logic [5:0] s);
      int ones;
      begin
        ones = s[0] + s[1] + s[2] + s[3] + s[4] + s[5];
        if (ones > 3 || s == 6'b000111) return 1'b1;
        if (ones < 3 || s == 6'b111000) return 1'b0;
        return rd;
      end
    endfunction

    function automatic logic rd_after4(input logic rd, input logic [3:0] f);
      int ones;
      begin
        ones = f[0] + f[1] + f[2] + f[3];
        if (ones > 2 || f == 4'b0011) return 1'b1;
        if (ones < 2 || f == 4'b1100) return 1'b0;
        return rd;
      end
    endfunction

    logic rd_next;
    assign rd_next = rd_after4(rd_mid, four_emit);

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

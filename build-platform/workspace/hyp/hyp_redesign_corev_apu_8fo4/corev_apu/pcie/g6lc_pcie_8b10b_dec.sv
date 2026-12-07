// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// PCIe Gen1/2 adaptation: identical public IBM 8b/10b code as the USB 3.x leaf;
// ordered-set usage differs (PCIe COM=K28.5, SKP=K28.0 etc) which is composition-level.
//
// USB SuperSpeed Gen1 8b/10b decoder, inverse of g6lc_pcie_8b10b_enc,
// implemented from the same publicly published tables. sym_i[0]=a (the
// first bit on the wire) .. sym_i[9]=j. Decoding resolves the data/control
// class from the 6-bit sub-block and interprets the 4-bit sub-block in
// the disparity column established by the 6-bit polarity, which is what
// makes K28.y decodings unambiguous. err_o flags bit patterns that are
// not valid code groups; disp_err_o flags running-disparity violations.
// comma_o marks reception of a comma-class symbol (K28.1/5/7 patterns).
// Outputs are combinational for the presented inputs; the running
// disparity register updates on each enabled decode.

module g6lc_pcie_8b10b_dec (
    input  logic       clk_i,
    input  logic       rst_ni,
    input  logic       en_i,
    input  logic [9:0] sym_i,      // bit 0 = a (wire first) .. bit 9 = j
    output logic [7:0] data_o,     // HGFEDCBA (bit 0 = A, bit 7 = H)
    output logic       k_o,
    output logic       err_o,      // invalid code group
    output logic       disp_err_o, // disparity violation
    output logic       comma_o,
    output logic       rd_o
);

  logic rd_q;
  assign rd_o = rd_q;

  // Reassemble printed transmission order: six[5]=a .. six[0]=i,
  // four[3]=f .. four[0]=j.
  logic [5:0] six;
  logic [3:0] four;
  always_comb begin
    six[5]  = sym_i[0];
    six[4]  = sym_i[1];
    six[3]  = sym_i[2];
    six[2]  = sym_i[3];
    six[1]  = sym_i[4];
    six[0]  = sym_i[5];
    four[3] = sym_i[6];
    four[2] = sym_i[7];
    four[1] = sym_i[8];
    four[0] = sym_i[9];
  end

  // ---------------------------------------------------------------
  // 6-bit inverse lookup. col6 reports which printed column the pattern
  // belongs to (0 = negative-disparity column, 1 = positive column);
  // balanced patterns are reported in the negative column arbitrarily.
  // ---------------------------------------------------------------
  logic [4:0] x6;
  logic       valid6, isk28, col6;

  always_comb begin
    x6     = 5'd0;
    valid6 = 1'b1;
    isk28  = 1'b0;
    col6   = 1'b0;
    case (six)
      6'b100111: begin x6 = 5'd0;  col6 = 1'b0; end
      6'b011000: begin x6 = 5'd0;  col6 = 1'b1; end
      6'b011101: begin x6 = 5'd1;  col6 = 1'b0; end
      6'b100010: begin x6 = 5'd1;  col6 = 1'b1; end
      6'b101101: begin x6 = 5'd2;  col6 = 1'b0; end
      6'b010010: begin x6 = 5'd2;  col6 = 1'b1; end
      6'b110001: begin x6 = 5'd3;  col6 = 1'b0; end
      6'b110101: begin x6 = 5'd4;  col6 = 1'b0; end
      6'b001010: begin x6 = 5'd4;  col6 = 1'b1; end
      6'b101001: begin x6 = 5'd5;  col6 = 1'b0; end
      6'b011001: begin x6 = 5'd6;  col6 = 1'b0; end
      6'b111000: begin x6 = 5'd7;  col6 = 1'b0; end
      6'b000111: begin x6 = 5'd7;  col6 = 1'b1; end
      6'b111001: begin x6 = 5'd8;  col6 = 1'b0; end
      6'b000110: begin x6 = 5'd8;  col6 = 1'b1; end
      6'b100101: begin x6 = 5'd9;  col6 = 1'b0; end
      6'b010101: begin x6 = 5'd10; col6 = 1'b0; end
      6'b110100: begin x6 = 5'd11; col6 = 1'b0; end
      6'b001101: begin x6 = 5'd12; col6 = 1'b0; end
      6'b101100: begin x6 = 5'd13; col6 = 1'b0; end
      6'b011100: begin x6 = 5'd14; col6 = 1'b0; end
      6'b010111: begin x6 = 5'd15; col6 = 1'b0; end
      6'b101000: begin x6 = 5'd15; col6 = 1'b1; end
      6'b011011: begin x6 = 5'd16; col6 = 1'b0; end
      6'b100100: begin x6 = 5'd16; col6 = 1'b1; end
      6'b100011: begin x6 = 5'd17; col6 = 1'b0; end
      6'b010011: begin x6 = 5'd18; col6 = 1'b0; end
      6'b110010: begin x6 = 5'd19; col6 = 1'b0; end
      6'b001011: begin x6 = 5'd20; col6 = 1'b0; end
      6'b101010: begin x6 = 5'd21; col6 = 1'b0; end
      6'b011010: begin x6 = 5'd22; col6 = 1'b0; end
      6'b111010: begin x6 = 5'd23; col6 = 1'b0; end
      6'b000101: begin x6 = 5'd23; col6 = 1'b1; end
      6'b110011: begin x6 = 5'd24; col6 = 1'b0; end
      6'b001100: begin x6 = 5'd24; col6 = 1'b1; end
      6'b100110: begin x6 = 5'd25; col6 = 1'b0; end
      6'b010110: begin x6 = 5'd26; col6 = 1'b0; end
      6'b110110: begin x6 = 5'd27; col6 = 1'b0; end
      6'b001001: begin x6 = 5'd27; col6 = 1'b1; end
      6'b001110: begin x6 = 5'd28; col6 = 1'b0; end  // D28 only
      6'b101110: begin x6 = 5'd29; col6 = 1'b0; end
      6'b010001: begin x6 = 5'd29; col6 = 1'b1; end
      6'b011110: begin x6 = 5'd30; col6 = 1'b0; end
      6'b100001: begin x6 = 5'd30; col6 = 1'b1; end
      6'b101011: begin x6 = 5'd31; col6 = 1'b0; end
      6'b010100: begin x6 = 5'd31; col6 = 1'b1; end
      6'b001111: begin x6 = 5'd28; col6 = 1'b0; isk28 = 1'b1; end
      6'b110000: begin x6 = 5'd28; col6 = 1'b1; isk28 = 1'b1; end
      default:   begin valid6 = 1'b0; end
    endcase
  end

  // ---------------------------------------------------------------
  // 4-bit inverse lookup within the class resolved by the 6-bit decode.
  // In K28 context the column is fixed by the polarity of the 6-bit
  // comma prefix, and the emitted patterns are the control-table values.
  // ---------------------------------------------------------------
  logic [2:0] y4;
  logic       valid4;

  always_comb begin
    y4     = 3'd0;
    valid4 = 1'b1;
    if (isk28) begin
      // The K28 prefix is always disparity-signed, so the 4-bit part of
      // a K28.y emission is always encoded in the intermediate disparity
      // column opposite to the prefix polarity. Within each prefix
      // column the eight y patterns are distinct; the inverse map is
      // per-column.
      if (!col6) begin
        case (four)
          4'b0100: y4 = 3'd0;
          4'b1001: y4 = 3'd1;
          4'b0101: y4 = 3'd2;
          4'b0011: y4 = 3'd3;
          4'b0010: y4 = 3'd4;
          4'b1010: y4 = 3'd5;
          4'b0110: y4 = 3'd6;
          4'b1000: y4 = 3'd7;
          default: valid4 = 1'b0;
        endcase
      end else begin
        case (four)
          4'b1011: y4 = 3'd0;
          4'b0110: y4 = 3'd1;
          4'b1010: y4 = 3'd2;
          4'b1100: y4 = 3'd3;
          4'b1101: y4 = 3'd4;
          4'b0101: y4 = 3'd5;
          4'b1001: y4 = 3'd6;
          4'b0111: y4 = 3'd7;
          default: valid4 = 1'b0;
        endcase
      end
    end else begin
      case (four)
        4'b1011: y4 = 3'd0;
        4'b0100: y4 = 3'd0;
        4'b1001: y4 = 3'd1;
        4'b0101: y4 = 3'd2;
        4'b1100: y4 = 3'd3;
        4'b0011: y4 = 3'd3;
        4'b1101: y4 = 3'd4;
        4'b0010: y4 = 3'd4;
        4'b1010: y4 = 3'd5;
        4'b0110: y4 = 3'd6;
        4'b1110: y4 = 3'd7;   // P7
        4'b0001: y4 = 3'd7;
        4'b0111: y4 = 3'd7;   // A7
        4'b1000: y4 = 3'd7;
        default: valid4 = 1'b0;
      endcase
    end
  end

  assign data_o = {y4, x6};
  assign k_o    = valid6 && (isk28 || (y4 == 3'd7 &&
                  (x6 == 5'd23 || x6 == 5'd27 || x6 == 5'd29 || x6 == 5'd30) &&
                  (four == 4'b0111 || four == 4'b1000)));
  assign err_o  = !valid6 || !valid4;

  // Comma: the seven-bit 0011111/1100000 sequence in bits a..g.
  assign comma_o = valid6 && isk28 &&
                   ((six == 6'b001111 && four[3] == 1'b1) ||
                    (six == 6'b110000 && four[3] == 1'b0));

  // ---------------------------------------------------------------
  // Disparity tracking and violation detection.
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

  // A disparity violation occurs when a genuinely unbalanced block
  // arrives leaning the way the running disparity already leans. The
  // special balanced patterns (111000/000111/1100/0011) are legal at
  // either disparity — they only redirect the bookkeeping sign — so
  // violation detection keys strictly off block weight, while the
  // rd_after functions still honor the special cases.
  logic pos6, neg6, pos4, neg4;
  int ones6, ones4;
  always_comb begin
    ones6 = six[0] + six[1] + six[2] + six[3] + six[4] + six[5];
    ones4 = four[0] + four[1] + four[2] + four[3];
    pos6 = (ones6 > 3);
    neg6 = (ones6 < 3);
    pos4 = (ones4 > 2);
    neg4 = (ones4 < 2);
  end

  logic rd_mid;
  assign rd_mid = rd_after6(rd_q, six);

  assign disp_err_o = en_i && !err_o &&
                      ((pos6 && rd_q) || (neg6 && !rd_q) ||
                       (pos4 && rd_mid) || (neg4 && !rd_mid));

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rd_q <= 1'b0;
    end else if (en_i && !err_o) begin
      rd_q <= rd_after4(rd_mid, four);
    end
  end

endmodule

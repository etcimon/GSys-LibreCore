// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe Gen1/2 8b/10b decoder (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Eliminates both 32-bit int popcount chains (ones6 / ones4 / rd_after6 /
// rd_after4) via direct table-driven disparity-polarity and rd-force bits
// computed in parallel with 6b/4b symbol decode (H-RL3 / H-PT1).

module g6lc_pcie_8b10b_dec (
    input  logic       clk_i,
    input  logic       rst_ni,
    input  logic       en_i,
    input  logic [9:0] sym_i,
    output logic [7:0] data_o,
    output logic       k_o,
    output logic       err_o,
    output logic       disp_err_o,
    output logic       comma_o,
    output logic       rd_o
);

  logic rd_q;
  assign rd_o = rd_q;

  wire [5:0] six  = {sym_i[0], sym_i[1], sym_i[2], sym_i[3], sym_i[4], sym_i[5]};
  wire [3:0] four = {sym_i[6], sym_i[7], sym_i[8], sym_i[9]};

  // 6-bit inverse lookup + direct disparity flags:
  //   pos6/neg6: ones > 3 / ones < 3 (for disp_err_o)
  //   fset6/fclr6: force rd_mid=1 (ones>3 or 000111) / force rd_mid=0 (ones<3 or 111000)
  logic [4:0] x6;
  logic       valid6, isk28, col6;
  logic       pos6, neg6, fset6, fclr6;

  always_comb begin
    x6     = 5'd0;
    valid6 = 1'b1;
    isk28  = 1'b0;
    col6   = 1'b0;
    pos6   = 1'b0;
    neg6   = 1'b0;
    fset6  = 1'b0;
    fclr6  = 1'b0;
    case (six)
      6'b100111: begin x6 = 5'd0;  col6 = 1'b0; pos6 = 1'b1; fset6 = 1'b1; end
      6'b011000: begin x6 = 5'd0;  col6 = 1'b1; neg6 = 1'b1; fclr6 = 1'b1; end
      6'b011101: begin x6 = 5'd1;  col6 = 1'b0; pos6 = 1'b1; fset6 = 1'b1; end
      6'b100010: begin x6 = 5'd1;  col6 = 1'b1; neg6 = 1'b1; fclr6 = 1'b1; end
      6'b101101: begin x6 = 5'd2;  col6 = 1'b0; pos6 = 1'b1; fset6 = 1'b1; end
      6'b010010: begin x6 = 5'd2;  col6 = 1'b1; neg6 = 1'b1; fclr6 = 1'b1; end
      6'b110001: begin x6 = 5'd3;  col6 = 1'b0; end
      6'b110101: begin x6 = 5'd4;  col6 = 1'b0; pos6 = 1'b1; fset6 = 1'b1; end
      6'b001010: begin x6 = 5'd4;  col6 = 1'b1; neg6 = 1'b1; fclr6 = 1'b1; end
      6'b101001: begin x6 = 5'd5;  col6 = 1'b0; end
      6'b011001: begin x6 = 5'd6;  col6 = 1'b0; end
      6'b111000: begin x6 = 5'd7;  col6 = 1'b0; fclr6 = 1'b1; end
      6'b000111: begin x6 = 5'd7;  col6 = 1'b1; fset6 = 1'b1; end
      6'b111001: begin x6 = 5'd8;  col6 = 1'b0; pos6 = 1'b1; fset6 = 1'b1; end
      6'b000110: begin x6 = 5'd8;  col6 = 1'b1; neg6 = 1'b1; fclr6 = 1'b1; end
      6'b100101: begin x6 = 5'd9;  col6 = 1'b0; end
      6'b010101: begin x6 = 5'd10; col6 = 1'b0; end
      6'b110100: begin x6 = 5'd11; col6 = 1'b0; end
      6'b001101: begin x6 = 5'd12; col6 = 1'b0; end
      6'b101100: begin x6 = 5'd13; col6 = 1'b0; end
      6'b011100: begin x6 = 5'd14; col6 = 1'b0; end
      6'b010111: begin x6 = 5'd15; col6 = 1'b0; pos6 = 1'b1; fset6 = 1'b1; end
      6'b101000: begin x6 = 5'd15; col6 = 1'b1; neg6 = 1'b1; fclr6 = 1'b1; end
      6'b011011: begin x6 = 5'd16; col6 = 1'b0; pos6 = 1'b1; fset6 = 1'b1; end
      6'b100100: begin x6 = 5'd16; col6 = 1'b1; neg6 = 1'b1; fclr6 = 1'b1; end
      6'b100011: begin x6 = 5'd17; col6 = 1'b0; end
      6'b010011: begin x6 = 5'd18; col6 = 1'b0; end
      6'b110010: begin x6 = 5'd19; col6 = 1'b0; end
      6'b001011: begin x6 = 5'd20; col6 = 1'b0; end
      6'b101010: begin x6 = 5'd21; col6 = 1'b0; end
      6'b011010: begin x6 = 5'd22; col6 = 1'b0; end
      6'b111010: begin x6 = 5'd23; col6 = 1'b0; pos6 = 1'b1; fset6 = 1'b1; end
      6'b000101: begin x6 = 5'd23; col6 = 1'b1; neg6 = 1'b1; fclr6 = 1'b1; end
      6'b110011: begin x6 = 5'd24; col6 = 1'b0; pos6 = 1'b1; fset6 = 1'b1; end
      6'b001100: begin x6 = 5'd24; col6 = 1'b1; neg6 = 1'b1; fclr6 = 1'b1; end
      6'b100110: begin x6 = 5'd25; col6 = 1'b0; end
      6'b010110: begin x6 = 5'd26; col6 = 1'b0; end
      6'b110110: begin x6 = 5'd27; col6 = 1'b0; pos6 = 1'b1; fset6 = 1'b1; end
      6'b001001: begin x6 = 5'd27; col6 = 1'b1; neg6 = 1'b1; fclr6 = 1'b1; end
      6'b001110: begin x6 = 5'd28; col6 = 1'b0; end
      6'b101110: begin x6 = 5'd29; col6 = 1'b0; pos6 = 1'b1; fset6 = 1'b1; end
      6'b010001: begin x6 = 5'd29; col6 = 1'b1; neg6 = 1'b1; fclr6 = 1'b1; end
      6'b011110: begin x6 = 5'd30; col6 = 1'b0; pos6 = 1'b1; fset6 = 1'b1; end
      6'b100001: begin x6 = 5'd30; col6 = 1'b1; neg6 = 1'b1; fclr6 = 1'b1; end
      6'b101011: begin x6 = 5'd31; col6 = 1'b0; pos6 = 1'b1; fset6 = 1'b1; end
      6'b010100: begin x6 = 5'd31; col6 = 1'b1; neg6 = 1'b1; fclr6 = 1'b1; end
      6'b001111: begin x6 = 5'd28; col6 = 1'b0; isk28 = 1'b1; pos6 = 1'b1; fset6 = 1'b1; end
      6'b110000: begin x6 = 5'd28; col6 = 1'b1; isk28 = 1'b1; neg6 = 1'b1; fclr6 = 1'b1; end
      default:   begin valid6 = 1'b0; end
    endcase
  end

  // Parallel 4-bit lookups (K28-neg, K28-pos, Data) + direct 4b disparity flags
  logic [2:0] y4_k0, y4_k1, y4_d;
  logic       v4_k0, v4_k1, v4_d;
  logic       pos4, neg4, fset4, fclr4;

  always_comb begin
    y4_k0 = 3'd0; v4_k0 = 1'b1;
    case (four)
      4'b0100: y4_k0 = 3'd0;
      4'b1001: y4_k0 = 3'd1;
      4'b0101: y4_k0 = 3'd2;
      4'b0011: y4_k0 = 3'd3;
      4'b0010: y4_k0 = 3'd4;
      4'b1010: y4_k0 = 3'd5;
      4'b0110: y4_k0 = 3'd6;
      4'b1000: y4_k0 = 3'd7;
      default: v4_k0 = 1'b0;
    endcase
  end

  always_comb begin
    y4_k1 = 3'd0; v4_k1 = 1'b1;
    case (four)
      4'b1011: y4_k1 = 3'd0;
      4'b0110: y4_k1 = 3'd1;
      4'b1010: y4_k1 = 3'd2;
      4'b1100: y4_k1 = 3'd3;
      4'b1101: y4_k1 = 3'd4;
      4'b0101: y4_k1 = 3'd5;
      4'b1001: y4_k1 = 3'd6;
      4'b0111: y4_k1 = 3'd7;
      default: v4_k1 = 1'b0;
    endcase
  end

  always_comb begin
    y4_d  = 3'd0; v4_d  = 1'b1;
    pos4  = 1'b0; neg4  = 1'b0;
    fset4 = 1'b0; fclr4 = 1'b0;
    case (four)
      4'b1011: begin y4_d = 3'd0; pos4 = 1'b1; fset4 = 1'b1; end
      4'b0100: begin y4_d = 3'd0; neg4 = 1'b1; fclr4 = 1'b1; end
      4'b1001: begin y4_d = 3'd1; end
      4'b0101: begin y4_d = 3'd2; end
      4'b1100: begin y4_d = 3'd3; fclr4 = 1'b1; end
      4'b0011: begin y4_d = 3'd3; fset4 = 1'b1; end
      4'b1101: begin y4_d = 3'd4; pos4 = 1'b1; fset4 = 1'b1; end
      4'b0010: begin y4_d = 3'd4; neg4 = 1'b1; fclr4 = 1'b1; end
      4'b1010: begin y4_d = 3'd5; end
      4'b0110: begin y4_d = 3'd6; end
      4'b1110: begin y4_d = 3'd7; pos4 = 1'b1; fset4 = 1'b1; end
      4'b0001: begin y4_d = 3'd7; neg4 = 1'b1; fclr4 = 1'b1; end
      4'b0111: begin y4_d = 3'd7; pos4 = 1'b1; fset4 = 1'b1; end
      4'b1000: begin y4_d = 3'd7; neg4 = 1'b1; fclr4 = 1'b1; end
      default: begin v4_d = 1'b0; end
    endcase
  end

  wire [2:0] y4     = isk28 ? (col6 ? y4_k1 : y4_k0) : y4_d;
  wire       valid4 = isk28 ? (col6 ? v4_k1 : v4_k0) : v4_d;

  assign data_o = {y4, x6};
  assign k_o    = valid6 && (isk28 || ((y4 == 3'd7) &&
                  ((x6 == 5'd23) || (x6 == 5'd27) || (x6 == 5'd29) || (x6 == 5'd30)) &&
                  ((four == 4'b0111) || (four == 4'b1000))));
  assign err_o  = !valid6 || !valid4;

  assign comma_o = valid6 && isk28 &&
                   ((!col6 && four[3]) || (col6 && !four[3]));

  wire rd_mid  = fset6 ? 1'b1 : (fclr6 ? 1'b0 : rd_q);
  wire rd_next = fset4 ? 1'b1 : (fclr4 ? 1'b0 : rd_mid);

  assign disp_err_o = en_i && !err_o &&
                      ((pos6 && rd_q) || (neg6 && !rd_q) ||
                       (pos4 && rd_mid) || (neg4 && !rd_mid));

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni)            rd_q <= 1'b0;
    else if (en_i && !err_o) rd_q <= rd_next;
  end

endmodule

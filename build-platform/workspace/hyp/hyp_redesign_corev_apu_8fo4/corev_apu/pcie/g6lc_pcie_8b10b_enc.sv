// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe Gen1/2 8b/10b encoder (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Eliminates both 32-bit int popcount adder chains (rd_after6 / rd_after4)
// using the exact IBM 8b/10b disparity-flip algebra:
//   flip6 = comp6 && !( !k28sel && x == 5'd7 )
//   flip4 = (y == 3'd0) || (y == 3'd4) || (y == 3'd7)
//   rd_mid = rd_q ^ flip6;  rd_next = rd_q ^ flip6 ^ flip4.

module g6lc_pcie_8b10b_enc (
    input  logic       clk_i,
    input  logic       rst_ni,
    input  logic       en_i,
    input  logic [7:0] data_i,
    input  logic       k_i,
    output logic [9:0] sym_o,
    output logic       err_o,
    output logic       rd_o
);

  logic rd_q;
  assign rd_o = rd_q;

  wire [4:0] x = data_i[4:0];
  wire [2:0] y = data_i[7:5];

  wire k28sel = k_i && (x == 5'd28);

  logic [5:0] six_rdm_d;
  logic       comp6_d;
  logic       flip6_d;

  always_comb begin
    case (x)
      5'd0:    begin six_rdm_d = 6'b100111; comp6_d = 1'b1; flip6_d = 1'b1; end
      5'd1:    begin six_rdm_d = 6'b011101; comp6_d = 1'b1; flip6_d = 1'b1; end
      5'd2:    begin six_rdm_d = 6'b101101; comp6_d = 1'b1; flip6_d = 1'b1; end
      5'd3:    begin six_rdm_d = 6'b110001; comp6_d = 1'b0; flip6_d = 1'b0; end
      5'd4:    begin six_rdm_d = 6'b110101; comp6_d = 1'b1; flip6_d = 1'b1; end
      5'd5:    begin six_rdm_d = 6'b101001; comp6_d = 1'b0; flip6_d = 1'b0; end
      5'd6:    begin six_rdm_d = 6'b011001; comp6_d = 1'b0; flip6_d = 1'b0; end
      5'd7:    begin six_rdm_d = 6'b111000; comp6_d = 1'b1; flip6_d = 1'b0; end
      5'd8:    begin six_rdm_d = 6'b111001; comp6_d = 1'b1; flip6_d = 1'b1; end
      5'd9:    begin six_rdm_d = 6'b100101; comp6_d = 1'b0; flip6_d = 1'b0; end
      5'd10:   begin six_rdm_d = 6'b010101; comp6_d = 1'b0; flip6_d = 1'b0; end
      5'd11:   begin six_rdm_d = 6'b110100; comp6_d = 1'b0; flip6_d = 1'b0; end
      5'd12:   begin six_rdm_d = 6'b001101; comp6_d = 1'b0; flip6_d = 1'b0; end
      5'd13:   begin six_rdm_d = 6'b101100; comp6_d = 1'b0; flip6_d = 1'b0; end
      5'd14:   begin six_rdm_d = 6'b011100; comp6_d = 1'b0; flip6_d = 1'b0; end
      5'd15:   begin six_rdm_d = 6'b010111; comp6_d = 1'b1; flip6_d = 1'b1; end
      5'd16:   begin six_rdm_d = 6'b011011; comp6_d = 1'b1; flip6_d = 1'b1; end
      5'd17:   begin six_rdm_d = 6'b100011; comp6_d = 1'b0; flip6_d = 1'b0; end
      5'd18:   begin six_rdm_d = 6'b010011; comp6_d = 1'b0; flip6_d = 1'b0; end
      5'd19:   begin six_rdm_d = 6'b110010; comp6_d = 1'b0; flip6_d = 1'b0; end
      5'd20:   begin six_rdm_d = 6'b001011; comp6_d = 1'b0; flip6_d = 1'b0; end
      5'd21:   begin six_rdm_d = 6'b101010; comp6_d = 1'b0; flip6_d = 1'b0; end
      5'd22:   begin six_rdm_d = 6'b011010; comp6_d = 1'b0; flip6_d = 1'b0; end
      5'd23:   begin six_rdm_d = 6'b111010; comp6_d = 1'b1; flip6_d = 1'b1; end
      5'd24:   begin six_rdm_d = 6'b110011; comp6_d = 1'b1; flip6_d = 1'b1; end
      5'd25:   begin six_rdm_d = 6'b100110; comp6_d = 1'b0; flip6_d = 1'b0; end
      5'd26:   begin six_rdm_d = 6'b010110; comp6_d = 1'b0; flip6_d = 1'b0; end
      5'd27:   begin six_rdm_d = 6'b110110; comp6_d = 1'b1; flip6_d = 1'b1; end
      5'd28:   begin six_rdm_d = 6'b001110; comp6_d = 1'b0; flip6_d = 1'b0; end
      5'd29:   begin six_rdm_d = 6'b101110; comp6_d = 1'b1; flip6_d = 1'b1; end
      5'd30:   begin six_rdm_d = 6'b011110; comp6_d = 1'b1; flip6_d = 1'b1; end
      default: begin six_rdm_d = 6'b101011; comp6_d = 1'b1; flip6_d = 1'b1; end
    endcase
  end

  wire [5:0] six_rdm  = k28sel ? 6'b001111 : six_rdm_d;
  wire       comp6    = k28sel ? 1'b1      : comp6_d;
  wire       flip6    = k28sel ? 1'b1      : flip6_d;
  wire [5:0] six_emit = (comp6 && rd_q) ? ~six_rdm : six_rdm;

  // Control symbol validity
  wire x_k7   = (x == 5'd23) || (x == 5'd27) || (x == 5'd29) || (x == 5'd30);
  wire kvalid = (x == 5'd28) || ((y == 3'd7) && x_k7);
  assign err_o = k_i && !kvalid;

  // Alternate D.x.A7 predicate
  wire a7_neg = (x == 5'd17) || (x == 5'd18) || (x == 5'd20);
  wire a7_pos = (x == 5'd11) || (x == 5'd13) || (x == 5'd14);
  wire use_a7 = !k_i && (y == 3'd7) && (rd_q ? a7_pos : a7_neg);

  // Parallel K vs Data 3b/4b LUTs
  logic [3:0] four_k, four_d;
  logic       comp4_d;
  always_comb begin
    case (y)
      3'd0:    four_k = 4'b1011;
      3'd1:    four_k = 4'b0110;
      3'd2:    four_k = 4'b1010;
      3'd3:    four_k = 4'b1100;
      3'd4:    four_k = 4'b1101;
      3'd5:    four_k = 4'b0101;
      3'd6:    four_k = 4'b1001;
      default: four_k = 4'b0111;
    endcase
  end
  always_comb begin
    case (y)
      3'd0:    begin four_d = 4'b1011; comp4_d = 1'b1; end
      3'd1:    begin four_d = 4'b1001; comp4_d = 1'b0; end
      3'd2:    begin four_d = 4'b0101; comp4_d = 1'b0; end
      3'd3:    begin four_d = 4'b1100; comp4_d = 1'b1; end
      3'd4:    begin four_d = 4'b1101; comp4_d = 1'b1; end
      3'd5:    begin four_d = 4'b1010; comp4_d = 1'b0; end
      3'd6:    begin four_d = 4'b0110; comp4_d = 1'b0; end
      default: begin four_d = 4'b1110; comp4_d = 1'b1; end
    endcase
  end

  wire [3:0] four_rdm  = k_i ? four_k : (use_a7 ? 4'b0111 : four_d);
  wire       comp4     = k_i || use_a7 || comp4_d;
  wire       rd_mid    = rd_q ^ flip6;
  wire       flip4     = (y == 3'd0) || (y == 3'd4) || (y == 3'd7);
  wire [3:0] four_emit = (comp4 && rd_mid) ? ~four_rdm : four_rdm;

  assign sym_o = {four_emit[0], four_emit[1], four_emit[2], four_emit[3],
                  six_emit[0], six_emit[1], six_emit[2], six_emit[3], six_emit[4], six_emit[5]};

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni)   rd_q <= 1'b0;
    else if (en_i) rd_q <= rd_mid ^ flip4;
  end

endmodule

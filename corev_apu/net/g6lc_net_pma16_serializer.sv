// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Bit-order reference model for the 16-bit PMA serialization seam. Parallel
// bit 0 is transmitted first, matching the gearbox PMA-data-unit contract.
// The input is synchronous to the serial bit clock and uses valid/ready
// handshaking; a hardened SerDes replacement is expected to present the same
// logical ordering at its parallel interface while owning the high-speed
// clocking and analog/DDR implementation.

module g6lc_net_pma16_serializer (
  input  logic        bit_clk_i,
  input  logic        rst_ni,
  input  logic [15:0] data_i,
  input  logic        valid_i,
  output logic        ready_o,
  output logic        serial_o,
  output logic        overrun_o
);

  logic [15:0] shift_q;
  logic [3:0]  count_q;

  assign ready_o = (count_q == 4'd0);
  assign overrun_o = valid_i && !ready_o;

  always_ff @(posedge bit_clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      shift_q <= '0;
      count_q <= '0;
      serial_o <= 1'b0;
    end else begin
      if (count_q != 4'd0) begin
        serial_o <= shift_q[0];
        shift_q <= {1'b0, shift_q[15:1]};
        count_q <= count_q - 4'd1;
      end else if (valid_i) begin
        serial_o <= data_i[0];
        shift_q <= {1'b0, data_i[15:1]};
        count_q <= 4'd15;
      end else begin
        serial_o <= 1'b0;
      end
    end
  end

endmodule

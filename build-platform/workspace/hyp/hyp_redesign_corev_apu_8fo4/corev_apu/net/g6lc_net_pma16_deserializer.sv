// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Bit-order reference model for the 16-bit PMA deserialization seam. Serial
// bit 0 of a data unit is first in time. The grouping boundary is free-running
// unless align_i restarts it; downstream 64B/66B block lock remains responsible
// for serial bit-slip alignment, while a hardened SerDes replacement may provide
// its own parallel unit boundary.

module g6lc_net_pma16_deserializer (
  input  logic        bit_clk_i,
  input  logic        rst_ni,
  input  logic        serial_i,
  input  logic        align_i,
  output logic [15:0] data_o,
  output logic        valid_o
);

  logic [15:0] shift_q;
  logic [3:0]  count_q;
  logic [15:0] next_shift;

  // The first-received bit enters at bit 15 and reaches bit 0 exactly when
  // the sixteenth bit is shifted in, preserving first-bit-first ordering.
  assign next_shift = {serial_i, shift_q[15:1]};

  always_ff @(posedge bit_clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      shift_q <= '0;
      count_q <= '0;
      data_o <= '0;
      valid_o <= 1'b0;
    end else if (align_i) begin
      shift_q <= '0;
      count_q <= '0;
      valid_o <= 1'b0;
    end else begin
      shift_q <= next_shift;
      valid_o <= (count_q == 4'd15);
      if (count_q == 4'd15) begin
        data_o <= next_shift;
        count_q <= 4'd0;
      end else begin
        count_q <= count_q + 4'd1;
      end
    end
  end

endmodule

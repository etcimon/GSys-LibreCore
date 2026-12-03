// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Clause-49-style 10GBASE-R BER monitor. Once block lock is present, invalid
// synchronization headers are counted over a 125 us nominal block window
// (19531 blocks at the 156.25 MHz block-clock rate). More than sixteen
// invalid headers in the window asserts hi_ber; a complete subsequent window
// within the limit clears it. The window/threshold are parameters so directed
// validation can use a short exact window without changing production logic.

module g6lc_net_pcs64_bermon #(
  parameter integer WindowBlocks = 19531,
  parameter integer HiBerThreshold = 17
) (
  input  logic       clk_i,
  input  logic       rst_ni,
  input  logic [1:0] hdr_i,
  input  logic       test_en_i,
  input  logic       block_lock_i,
  output logic       hi_ber_o,
  output logic [5:0] invalid_count_o,
  output logic [15:0] window_count_o
);

  localparam int WinW = (WindowBlocks > 1) ? $clog2(WindowBlocks) : 1;

  logic [5:0] invalid_count_q;
  logic [WinW-1:0] window_count_q;
  logic hdr_invalid;
  logic [5:0] invalid_count_v;
  logic window_last;

  assign hdr_invalid = test_en_i && (hdr_i == 2'b00 || hdr_i == 2'b11);
  assign invalid_count_v = invalid_count_q + ((hdr_invalid && invalid_count_q != 6'h3f) ? 6'd1 : 6'd0);
  assign window_last = (window_count_q == WinW'(WindowBlocks-1));

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      invalid_count_q <= '0;
      window_count_q <= '0;
      hi_ber_o <= 1'b0;
    end else if (!block_lock_i) begin
      invalid_count_q <= '0;
      window_count_q <= '0;
      hi_ber_o <= 1'b0;
    end else if (test_en_i) begin
      if (!hi_ber_o && invalid_count_v >= 6'(HiBerThreshold)) begin
        hi_ber_o <= 1'b1;
      end

      if (window_last) begin
        window_count_q <= '0;
        invalid_count_q <= '0;
        // hi_ber is sticky for a complete bad window, but a complete window
        // inside the error budget is evidence that the link has recovered.
        if (hi_ber_o && invalid_count_v < 6'(HiBerThreshold)) begin
          hi_ber_o <= 1'b0;
        end
      end else begin
        window_count_q <= window_count_q + {{(WinW-1){1'b0}}, 1'b1};
        invalid_count_q <= invalid_count_v;
      end
    end
  end

  assign invalid_count_o = invalid_count_q;
  assign window_count_o = 16'(window_count_q);

  initial begin
    if (WindowBlocks < 2 || HiBerThreshold < 1 || HiBerThreshold > 63 || WindowBlocks > 65536) begin
      $fatal(1, "g6lc_net_pcs64_bermon: invalid window/threshold geometry");
    end
  end

endmodule

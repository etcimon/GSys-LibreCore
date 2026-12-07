// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe lane multiplexing leaf. Per the base spec bytes of a packet are
// distributed across the lanes of a xN link round-robin starting at lane 0;
// the inverse gathers them on receive. This leaf implements the byte-stripe
// arithmetic for a parameterized lane count at the digital level. Lane
// reversal and lane-to-lane skew are composition/PHY-level; the leaf
// exposes a lane-indexed byte interface.

module g6lc_pcie_lane_mux #(
    parameter integer LANES = 4   // 1,2,4,8,16 per spec-legal widths
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    // transmit: sequential byte stream in, per-lane byte valid/data out
    input  logic [7:0]  tx_byte_i,
    input  logic        tx_valid_i,
    input  logic        tx_start_i,    // first byte of packet -> lane 0
    output logic [LANES*8-1:0] lane_data_o,
    output logic [LANES-1:0]   lane_valid_o,
    output logic [$clog2(LANES+1)-1:0] tx_lane_o,

    // receive: per-lane bytes in, re-assembled sequential stream out
    input  logic [LANES*8-1:0] rx_lane_data_i,
    input  logic [LANES-1:0]   rx_lane_valid_i,
    input  logic               rx_start_i,
    output logic [7:0]         rx_byte_o,
    output logic               rx_valid_o
);

  logic [$clog2(LANES+1)-1:0] txlane_q;
  logic [$clog2(LANES+1)-1:0] rxlane_q;

  assign tx_lane_o = txlane_q;

  // transmit steering
  always_comb begin
    lane_data_o = '0;
    lane_valid_o = '0;
    if (tx_valid_i) begin
      lane_valid_o[txlane_q] = 1'b1;
      lane_data_o[txlane_q*8 +: 8] = tx_byte_i;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      txlane_q <= '0;
      rxlane_q <= '0;
    end else begin
      if (tx_start_i) txlane_q <= '0;
      else if (tx_valid_i) begin
        if (txlane_q == LANES-1) txlane_q <= '0;
        else txlane_q <= txlane_q + 1'b1;
      end
      if (rx_start_i) rxlane_q <= '0;
      else if (|rx_lane_valid_i) begin
        if (rxlane_q == LANES-1) rxlane_q <= '0;
        else rxlane_q <= rxlane_q + 1'b1;
      end
    end
  end

  // receive gathering: present the byte of the current expected lane
  assign rx_byte_o = rx_lane_data_i[rxlane_q*8 +: 8];
  assign rx_valid_o = rx_lane_valid_i[rxlane_q];

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe PIPE-seam leaf: the documentable boundary between the digital link
// stack and the SerDes/hard-IPPHY decision every integration makes (per
// architecture/pcie: open RTL never implements the analog PHY; FPGA targets
// use vendor transceiver wizardry, ASIC targets use licensed SerDes). This
// leaf is a pass-through register stage defining the signal inventory at
// the seam so upper leaves elaborate against a stable interface: parallel
// data, data-valid/K-character flags, power-down states, and rate select.

module g6lc_pcie_pipe #(
    parameter integer WIDTH = 16   // PIPE data width per generation config
) (
    input  logic             clk_i,
    input  logic             rst_ni,
    input  logic             test_en_i,

    // digital side (link layer)
    input  logic [WIDTH-1:0] txdata_i,
    input  logic [(WIDTH/8)-1:0] txdatak_i,
    input  logic             txvalid_i,
    output logic [WIDTH-1:0] rxdata_o,
    output logic [(WIDTH/8)-1:0] rxdatak_o,
    output logic             rxvalid_o,

    // PHY side
    output logic [WIDTH-1:0] pipe_txdata_o,
    output logic [(WIDTH/8)-1:0] pipe_txdatak_o,
    output logic             pipe_txvalid_o,
    input  logic [WIDTH-1:0] pipe_rxdata_i,
    input  logic [(WIDTH/8)-1:0] pipe_rxdatak_i,
    input  logic             pipe_rxvalid_i,

    // management
    output logic [1:0]       powerdown_o,
    input  logic [2:0]       rate_i,
    output logic [2:0]       rate_o,
    input  logic             phy_status_i,
    input  logic             rx_elecidle_i
);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      pipe_txdata_o <= '0;
      pipe_txdatak_o <= '0;
      pipe_txvalid_o <= 1'b0;
      rxdata_o <= '0;
      rxdatak_o <= '0;
      rxvalid_o <= 1'b0;
      powerdown_o <= 2'b00;
      rate_o <= 3'd0;
    end else begin
      pipe_txdata_o <= txdata_i;
      pipe_txdatak_o <= txdatak_i;
      pipe_txvalid_o <= txvalid_i;
      rxdata_o <= pipe_rxdata_i;
      rxdatak_o <= pipe_rxdatak_i;
      rxvalid_o <= pipe_rxvalid_i;
      rate_o <= rate_i;
    end
  end

  logic unused_inputs;
  assign unused_inputs = test_en_i & phy_status_i & rx_elecidle_i;

endmodule

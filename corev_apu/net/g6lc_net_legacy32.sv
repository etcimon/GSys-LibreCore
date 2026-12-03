// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// 32-bit register-transport adapter for the lowRISC-compatible legacy
// personality. The legacy architectural frame buffers are naturally
// 64-bit wide behind eight-byte-spaced addresses, while the SoC virtio/MMIO
// transport is a 32-bit register protocol. This adapter lane-translates each
// 32-bit access into the containing aligned 64-bit legacy access. Writes to
// the upper half of legacy control registers are ignored, matching the
// lowRISC host-visible low-32-bit register contract; upper-half packet-buffer
// writes remain byte-strobe updates.

module g6lc_net_legacy32 (
    input  logic        clk_i,
    input  logic        rst_ni,

    input  logic        req_i,
    input  logic        we_i,
    input  logic [15:0] addr_i,
    input  logic [31:0] wdata_i,
    input  logic [3:0]  wstrb_i,
    output logic [31:0] rdata_o,
    output logic        rvalid_o,
    output logic        error_o,

    output logic        irq_o,
    input  logic        phy_mdio_i,
    output logic        phy_mdio_o,
    output logic        phy_mdio_oe_o,
    output logic        phy_mdc_o,

    output logic        tx_valid_o,
    input  logic        tx_ready_i,
    output logic [7:0]  tx_data_o,
    output logic        tx_last_o,

    input  logic        rx_valid_i,
    output logic        rx_ready_o,
    input  logic [7:0]  rx_data_i,
    input  logic        rx_last_i,
    input  logic        rx_error_i,
    input  logic [15:0] rx_len_i
);

  localparam logic [15:0] TX_BASE = 16'h1000;

  logic lane_hi;
  logic control_hi_write;
  logic legacy_req;
  logic [15:0] legacy_addr;
  logic [63:0] legacy_wdata, legacy_rdata;
  logic [7:0] legacy_wstrb;

  assign lane_hi = addr_i[2];
  assign control_hi_write = we_i && lane_hi && (addr_i < TX_BASE);
  assign legacy_req = req_i && !control_hi_write;
  assign legacy_addr = {addr_i[15:3], 3'b000};
  assign legacy_wdata = lane_hi ? {wdata_i, 32'h0} : {32'h0, wdata_i};
  assign legacy_wstrb = lane_hi ? {wstrb_i, 4'h0} : {4'h0, wstrb_i};
  assign rdata_o = lane_hi ? legacy_rdata[63:32] : legacy_rdata[31:0];

  g6lc_net_legacy i_legacy (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .req_i(legacy_req), .we_i(we_i), .addr_i(legacy_addr),
    .wdata_i(legacy_wdata), .wstrb_i(legacy_wstrb),
    .rdata_o(legacy_rdata), .rvalid_o(rvalid_o), .error_o(error_o),
    .irq_o(irq_o), .phy_mdio_i(phy_mdio_i), .phy_mdio_o(phy_mdio_o),
    .phy_mdio_oe_o(phy_mdio_oe_o), .phy_mdc_o(phy_mdc_o),
    .tx_valid_o(tx_valid_o), .tx_ready_i(tx_ready_i),
    .tx_data_o(tx_data_o), .tx_last_o(tx_last_o),
    .rx_valid_i(rx_valid_i), .rx_ready_o(rx_ready_o), .rx_data_i(rx_data_i),
    .rx_last_i(rx_last_i), .rx_error_i(rx_error_i), .rx_len_i(rx_len_i)
  );

endmodule

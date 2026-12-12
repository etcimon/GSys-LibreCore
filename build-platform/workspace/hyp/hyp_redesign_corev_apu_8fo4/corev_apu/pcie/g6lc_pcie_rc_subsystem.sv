// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe root-complex integration top (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Replaces 28-bit range comparators (< ECAM_TOP, >= MSI_BASE) with zero-adder
// bit-slice tests and separates response domains (H-RL3 / H-PT1).

module g6lc_pcie_rc_subsystem #(
    parameter integer ECAM_BITS = 20,
    parameter integer WIN_BITS  = 28,
    parameter integer MSI_VECTORS = 8
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic        req_i,
    input  logic        we_i,
    input  logic [27:0] addr_i,
    input  logic [31:0] wdata_i,
    output logic [31:0] rdata_o,
    output logic        rvalid_o,
    output logic        error_o,
    output logic        ready_o,

    output logic [MSI_VECTORS-1:0] msi_irq_o,

    output logic [31:0] tx_data_o,
    output logic        tx_valid_o,
    output logic        tx_sop_o,
    output logic        tx_eop_o,
    input  logic [31:0] rx_data_i,
    input  logic        rx_valid_i,
    input  logic        rx_sop_i,
    input  logic        rx_eop_i
);

  localparam logic [27:0] ECAM_TOP = (28'd1 << ECAM_BITS);
  localparam logic [27:0] MSI_BASE = (28'd1 << WIN_BITS) - 28'h1000;

  // Power-of-2 bit-slice region decode (0 comparators)
  wire in_ecam = (addr_i[27:ECAM_BITS] == '0);
  wire in_msi  = (&addr_i[WIN_BITS-1:12]);

  logic [MSI_VECTORS-1:0] msi_lines;
  g6lc_pcie_msi_irq #(
    .DOORBELL_BASE({4'd0, MSI_BASE}), .VECTORS(MSI_VECTORS)
  ) msi (
    .clk_i(clk_i), .rst_ni(rst_ni), .test_en_i(test_en_i),
    .wr_valid_i(req_i && we_i && in_msi),
    .wr_addr_i({4'd0, addr_i}), .wr_data_i(wdata_i),
    .clr_i({MSI_VECTORS{1'b0}}), .irq_o(msi_lines)
  );
  assign msi_irq_o = msi_lines;

  logic        host_req;
  logic        host_we;
  logic [31:0] host_addr;
  logic [31:0] host_wdata;
  logic        host_ready;
  logic [31:0] host_rdata;
  logic        host_rvalid;

  assign host_req   = req_i && !in_msi;
  assign host_we    = we_i;
  assign host_addr  = in_ecam ? {addr_i[27:12], 4'b0000, addr_i[11:2], 2'b00}
                              : {4'd0, addr_i[27:ECAM_BITS] - 8'd1, addr_i[ECAM_BITS-1:0]};
  assign host_wdata = wdata_i;

  g6lc_pcie_rc rc (
    .clk_i(clk_i), .rst_ni(rst_ni), .test_en_i(test_en_i),
    .host_req_i(host_req), .host_we_i(host_we), .host_cfg_i(in_ecam), .host_addr_i(host_addr),
    .host_wdata_i(host_wdata), .host_ready_o(host_ready),
    .host_rdata_o(host_rdata), .host_rvalid_o(host_rvalid),
    .tx_data_o(tx_data_o), .tx_valid_o(tx_valid_o), .tx_sop_o(tx_sop_o),
    .tx_eop_o(tx_eop_o),
    .rx_data_i(rx_data_i), .rx_valid_i(rx_valid_i), .rx_sop_i(rx_sop_i),
    .rx_eop_i(rx_eop_i)
  );

  logic [31:0] rd_q;
  logic        rvld_q;
  wire msi_hit = req_i && in_msi;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rsp
    if (!rst_ni) begin
      rd_q   <= 32'd0;
      rvld_q <= 1'b0;
    end else begin
      rvld_q <= msi_hit || host_rvalid;
      if (msi_hit)          rd_q <= {{(32-MSI_VECTORS){1'b0}}, msi_lines};
      else if (host_rvalid) rd_q <= host_rdata;
    end
  end

  assign rdata_o  = rd_q;
  assign rvalid_o = rvld_q;
  assign error_o  = 1'b0;
  assign ready_o  = in_msi | host_ready;

endmodule

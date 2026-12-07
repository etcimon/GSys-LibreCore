// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe MSI-to-interrupt gateway leaf for the root-complex integration.
// Per the PCIe/MSI architecture an endpoint signals MSI by an ordinary
// memory write to the platform's MSI doorbell window with the vector in
// the low data bits. This leaf decodes writes landing in a parameterized
// doorbell window and raises the corresponding level interrupt lines
// toward the PLIC composition, replacing per-endpoint wired interrupts
// with memory-signaled scalability as documented in architecture/pcie.

module g6lc_pcie_msi_irq #(
    parameter logic [31:0] DOORBELL_BASE = 32'h6000_8000,
    parameter integer      VECTORS = 16
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    // write observation port from the fabric composition
    input  logic        wr_valid_i,
    input  logic [31:0] wr_addr_i,
    input  logic [31:0] wr_data_i,

    input  logic [VECTORS-1:0] clr_i,     // level clear from PLIC claim flow
    output logic [VECTORS-1:0] irq_o
);

  logic [VECTORS-1:0] pend_q;
  assign irq_o = pend_q;

  wire hit = wr_valid_i && (wr_addr_i == DOORBELL_BASE);
  wire [4:0] vec = wr_data_i[4:0];

  integer vi;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      pend_q <= '0;
    end else begin
      if (hit && vec < VECTORS) pend_q[vec] <= 1'b1;
      for (vi = 0; vi < VECTORS; vi++)
        if (clr_i[vi]) pend_q[vi] <= 1'b0;
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe root-complex integration top for one host controller. Decodes the
// three-region window contract from
// architecture/uncore/g6lc-pcie-subsystem.md:
//   +0x0000_0000 .. ECAM_SIZE-1 : ECAM configuration space; accesses are
//                                 translated into CfgRd0/CfgWr0-class host
//                                 requests toward the link partner
//   +ECAM_SIZE .. aperture top  : 32-bit MMIO aperture; accesses pass
//                                 through as MRd/MWr host requests
//   MSI window (top 4K)         : endpoint MSI writes land here and raise
//                                 the PLIC-facing interrupt lines
// ECAM accesses emit CfgRd0/CfgWr0-class TLPs with the folded BDF/register
// DW2; aperture accesses emit MRd32/MWr32. Type-1 (behind-switch) routing is
// the documented next-milestone item.

module g6lc_pcie_rc_subsystem #(
    parameter integer ECAM_BITS = 20,   // 1 MiB ECAM region (16 buses x 32 dev x 8 fn x 4K)
    parameter integer WIN_BITS  = 28,   // total window 256 MiB at leaf level
    parameter integer MSI_VECTORS = 8
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    // window slave port
    input  logic        req_i,
    input  logic        we_i,
    input  logic [27:0] addr_i,
    input  logic [31:0] wdata_i,
    output logic [31:0] rdata_o,
    output logic        rvalid_o,
    output logic        error_o,
    // high when a request presented on req_i can be accepted this cycle:
    // MSI-doorbell writes complete immediately; host transactions need the
    // RC idle. Callers must hold req_i until ready_o.
    output logic        ready_o,

    // MSI-facing irq lines toward PLIC
    output logic [MSI_VECTORS-1:0] msi_irq_o,

    // link-partner serial seam (simulation digital model at this milestone)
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
  // MSI window: final 4K of the window
  localparam logic [27:0] MSI_BASE = (28'd1 << WIN_BITS) - 28'h1000;

  wire in_ecam = (addr_i < ECAM_TOP);
  wire in_msi  = (addr_i >= MSI_BASE);

  // ---------------- MSI gateway ----------------
  // endpoint MSI writes arrive as rx-side completions in the full design;
  // at leaf integration the window write path doubles as the MSI doorbell
  // for bench validation of the interrupt wiring.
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

  // ---------------- host request translation ----------------
  logic        host_req;
  logic        host_we;
  logic [31:0] host_addr;
  logic [31:0] host_wdata;
  logic        host_ready;
  logic [31:0] host_rdata;
  logic        host_rvalid;

  // ECAM translation: bus/dev/fn/reg fields fold into the PCIe config
  // address format [27:20]=bus [19:15]=dev [14:12]=fn [11:0]=reg-offset --
  // the leaf passes the folded address straight through; the type-field
  // selection (Cfg vs Mem) is the documented refinement seam.
  // ECAM folding to the type-0 config DW2 layout: {bus[27:20], dev[19:15],
  // fn[14:12], 4'b0, extreg+reg[11:2], 2'b00} -- contiguous ECAM fields land
  // exactly on the spec bit positions.
  assign host_req   = req_i && !in_msi;
  assign host_we    = we_i;
  assign host_addr  = in_ecam ? {addr_i[27:12], 4'b0000, addr_i[11:2], 2'b00}
                              : {4'd0, addr_i - ECAM_TOP};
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

  // ---------------- response path ----------------
  logic [31:0] rd_q;
  logic        rvld_q, err_q;
  logic        in_msi_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rd_q <= 32'd0;
      rvld_q <= 1'b0;
      err_q <= 1'b0;
      in_msi_q <= 1'b0;
    end else begin
      rvld_q <= 1'b0;
      err_q <= 1'b0;
      if (req_i) in_msi_q <= in_msi;
      if (req_i && in_msi) begin
        // MSI window: writes complete immediately; reads return vector state
        rvld_q <= 1'b1;
        rd_q <= {24'd0, msi_lines};
        if (!we_i) err_q <= 1'b0;
      end else if (host_rvalid) begin
        rd_q <= host_rdata;
        rvld_q <= 1'b1;
      end
    end
  end
  assign rdata_o = rd_q;
  assign rvalid_o = rvld_q;
  assign error_o = err_q;
  assign ready_o = in_msi | host_ready;

endmodule

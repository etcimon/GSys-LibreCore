// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// First-party USB + PCIe attach composition: the durable integration IP
// that the SoC instantiates as one unit, mirroring how the multi-port
// virtio-net subsystem attaches. Structure per
// architecture/uncore/g6lc-usb-subsystem.md and g6lc-pcie-subsystem.md:
//
//   register side : two independent AXI slave ports, one per subsystem
//                   window. USB uses the shared net_axi_slave32 single-
//                   cycle bridge (64K window covers 4 x 16K controllers);
//                   PCIe uses the dedicated single-beat aperture bridge
//                   (28-bit window: ECAM + MMIO aperture + MSI doorbell).
//   DMA side      : xHCI controller DMA ports are width-adapted and
//                   arbitrated by g6lc_usb_dma_adapt onto one shared
//                   g6lc_net_dma_axi master port (the SoC wires this to
//                   the reserved xbar initiator, optionally muxed with
//                   net DMA through g6lc_axi_2to1_mux).
//   interrupts    : contiguous packed vectors for PLIC allocation.
//   PHY seams     : exported flat; board-level wiring at the SoC top.
//
// PCIe endpoint-initiated DMA (the master reversal through the fabric)
// is not part of the leaf-level rc composition; the seam is documented
// in the subsystem contract and joins with the EP-master leaf milestone.

module g6lc_usb_pcie_attach #(
    parameter integer UsbNumCtrl  = 1,
    parameter integer UsbMaxSlots = 8,
    parameter integer UsbMaxPorts = 4,
    parameter integer PcieHosts   = 1,
    parameter integer PcieMsiVectors = 8,
    parameter integer AxiIdWidth  = 4,
    // xbar integration: the slave-facing window carries widened ids
    // (xbar prepends the port index) while the DMA master keeps the
    // narrow initiator width; they are independent parameters.
    parameter integer AxiSlvIdWidth = AxiIdWidth,
    parameter integer AxiUserWidth = 1,
    parameter type axi_req_t  = logic,
    parameter type axi_resp_t = logic
) (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic test_en_i,

    // ---------------- USB subsystem register window (64K) -------------
    input  logic [AxiSlvIdWidth-1:0]   usb_aw_id_i,
    input  logic [63:0]             usb_aw_addr_i,
    input  logic [7:0]              usb_aw_len_i,
    input  logic [2:0]              usb_aw_size_i,
    input  logic                    usb_aw_valid_i,
    output logic                    usb_aw_ready_o,
    input  logic [63:0]             usb_w_data_i,
    input  logic [7:0]              usb_w_strb_i,
    input  logic                    usb_w_last_i,
    input  logic                    usb_w_valid_i,
    output logic                    usb_w_ready_o,
    output logic [AxiSlvIdWidth-1:0]   usb_b_id_o,
    output logic [1:0]              usb_b_resp_o,
    output logic [AxiUserWidth-1:0] usb_b_user_o,
    output logic                    usb_b_valid_o,
    input  logic                    usb_b_ready_i,
    input  logic [AxiSlvIdWidth-1:0]   usb_ar_id_i,
    input  logic [63:0]             usb_ar_addr_i,
    input  logic [7:0]              usb_ar_len_i,
    input  logic [2:0]              usb_ar_size_i,
    input  logic                    usb_ar_valid_i,
    output logic                    usb_ar_ready_o,
    output logic [AxiSlvIdWidth-1:0]   usb_r_id_o,
    output logic [63:0]             usb_r_data_o,
    output logic [1:0]              usb_r_resp_o,
    output logic                    usb_r_last_o,
    output logic [AxiUserWidth-1:0] usb_r_user_o,
    output logic                    usb_r_valid_o,
    input  logic                    usb_r_ready_i,

    // ---------------- interrupt lines --------------------------------
    output logic [UsbNumCtrl-1:0]        usb_irq_o,
    output logic [PcieHosts*PcieMsiVectors-1:0] pcie_irq_o,

    // ---------------- USB DMA master (typed, toward fabric) ----------
    output axi_req_t  dma_mst_req_o,
    input  axi_resp_t dma_mst_resp_i,
    output logic      dma_inflight_o,

    // ---------------- USB PHY seams ----------------------------------
    input  logic [UsbNumCtrl*UsbMaxPorts-1:0] usb_port_connected_i,
    input  logic [UsbNumCtrl*UsbMaxPorts-1:0] usb_port_ls_mode_i,
    output logic [UsbNumCtrl*UsbMaxPorts-1:0] usb_port_reset_o,
    output logic [UsbNumCtrl*UsbMaxPorts-1:0] usb_port_enabled_o,

    // ---------------- PCIe register/aperture window ------------------
    input  logic        pcie_reg_req_i,
    input  logic        pcie_reg_we_i,
    input  logic [27:0] pcie_reg_addr_i,
    input  logic [31:0] pcie_reg_wdata_i,
    output logic [31:0] pcie_reg_rdata_o,
    output logic        pcie_reg_rvalid_o,
    output logic        pcie_reg_error_o,
    output logic        pcie_reg_ready_o,

    // ---------------- PCIe serial seams (per host, digital leaf) -----
    output logic [PcieHosts*32-1:0] pcie_tx_data_o,
    output logic [PcieHosts-1:0]    pcie_tx_valid_o,
    output logic [PcieHosts-1:0]    pcie_tx_sop_o,
    output logic [PcieHosts-1:0]    pcie_tx_eop_o,
    input  logic [PcieHosts*32-1:0] pcie_rx_data_i,
    input  logic [PcieHosts-1:0]    pcie_rx_valid_i,
    input  logic [PcieHosts-1:0]    pcie_rx_sop_i,
    input  logic [PcieHosts-1:0]    pcie_rx_eop_i
);

  // ================= USB register bridge =================
  logic        usb_reg_req;
  logic        usb_reg_we;
  logic [15:0] usb_reg_addr;
  logic [31:0] usb_reg_wdata;
  logic [3:0]  usb_reg_wstrb;
  logic [31:0] usb_reg_rdata;
  logic        usb_reg_error;

  g6lc_net_axi_slave32 #(
    .AxiIdWidth(AxiSlvIdWidth), .AxiUserWidth(AxiUserWidth)
  ) usb_axi2reg (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .aw_id_i(usb_aw_id_i), .aw_addr_i(usb_aw_addr_i), .aw_len_i(usb_aw_len_i),
    .aw_size_i(usb_aw_size_i), .aw_valid_i(usb_aw_valid_i), .aw_ready_o(usb_aw_ready_o),
    .w_data_i(usb_w_data_i), .w_strb_i(usb_w_strb_i), .w_last_i(usb_w_last_i),
    .w_valid_i(usb_w_valid_i), .w_ready_o(usb_w_ready_o),
    .b_id_o(usb_b_id_o), .b_resp_o(usb_b_resp_o), .b_user_o(usb_b_user_o),
    .b_valid_o(usb_b_valid_o), .b_ready_i(usb_b_ready_i),
    .ar_id_i(usb_ar_id_i), .ar_addr_i(usb_ar_addr_i), .ar_len_i(usb_ar_len_i),
    .ar_size_i(usb_ar_size_i), .ar_valid_i(usb_ar_valid_i), .ar_ready_o(usb_ar_ready_o),
    .r_id_o(usb_r_id_o), .r_data_o(usb_r_data_o), .r_resp_o(usb_r_resp_o),
    .r_last_o(usb_r_last_o), .r_user_o(usb_r_user_o), .r_valid_o(usb_r_valid_o),
    .r_ready_i(usb_r_ready_i),
    .reg_req_o(usb_reg_req), .reg_we_o(usb_reg_we), .reg_addr_o(usb_reg_addr),
    .reg_wdata_o(usb_reg_wdata), .reg_wstrb_o(usb_reg_wstrb),
    .reg_rdata_i(usb_reg_rdata), .reg_error_i(usb_reg_error)
  );

  // ================= USB subsystem =================
  logic [UsbNumCtrl-1:0]     udma_reqv, udma_reqr, udma_reqw;
  logic [UsbNumCtrl*64-1:0]  udma_addr;
  logic [UsbNumCtrl*128-1:0] udma_wdata;
  logic [UsbNumCtrl-1:0]     udma_rspv;
  logic [UsbNumCtrl*128-1:0] udma_rdata;
  logic                      usb_reg_rvalid_unused;

  g6lc_usb_subsystem #(
    .NumCtrl(UsbNumCtrl), .MAX_SLOTS(UsbMaxSlots),
    .MAX_PORTS(UsbMaxPorts), .MAX_INTRS(4)
  ) usb (
    .clk_i(clk_i), .rst_ni(rst_ni), .test_en_i(test_en_i),
    .req_i(usb_reg_req), .we_i(usb_reg_we), .addr_i(usb_reg_addr),
    .wdata_i(usb_reg_wdata), .rdata_o(usb_reg_rdata),
    .rvalid_o(usb_reg_rvalid_unused), .error_o(usb_reg_error),
    .irq_o(usb_irq_o),
    .mem_req_valid_o(udma_reqv), .mem_req_ready_i(udma_reqr),
    .mem_req_write_o(udma_reqw), .mem_addr_o(udma_addr),
    .mem_wdata_o(udma_wdata),
    .mem_rsp_valid_i(udma_rspv), .mem_rdata_i(udma_rdata),
    .port_connected_i(usb_port_connected_i), .port_ls_mode_i(usb_port_ls_mode_i),
    .port_reset_o(usb_port_reset_o), .port_enabled_o(usb_port_enabled_o)
  );

  // ================= USB DMA adapt + shared master =================
  logic        dadapt_req, dadapt_gnt, dadapt_we;
  logic [63:0] dadapt_addr, dadapt_wdata;
  logic [7:0]  dadapt_be;
  logic        dadapt_rvalid;
  logic [63:0] dadapt_rdata;

  g6lc_usb_dma_adapt #(.NumCtrl(UsbNumCtrl)) dma_adapt (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .creq_valid_i(udma_reqv), .creq_ready_o(udma_reqr),
    .creq_write_i(udma_reqw), .creq_addr_i(udma_addr), .creq_wdata_i(udma_wdata),
    .crsp_valid_o(udma_rspv), .crsp_rdata_o(udma_rdata),
    .dma_req_o(dadapt_req), .dma_gnt_i(dadapt_gnt), .dma_we_o(dadapt_we),
    .dma_addr_o(dadapt_addr), .dma_wdata_o(dadapt_wdata), .dma_be_o(dadapt_be),
    .dma_rvalid_i(dadapt_rvalid), .dma_rdata_i(dadapt_rdata)
  );

  g6lc_net_dma_axi #(
    .IdWidth(AxiIdWidth), .axi_req_t(axi_req_t), .axi_resp_t(axi_resp_t)
  ) dma_master (
    .clk_i(clk_i), .rst_ni(rst_ni), .inflight_o(dma_inflight_o),
    .dma_req_i(dadapt_req), .dma_gnt_o(dadapt_gnt), .dma_we_i(dadapt_we),
    .dma_addr_i(dadapt_addr), .dma_wdata_i(dadapt_wdata), .dma_be_i(dadapt_be),
    .dma_rvalid_o(dadapt_rvalid), .dma_rdata_o(dadapt_rdata), .dma_err_o(),
    .mst_req_o(dma_mst_req_o), .mst_resp_i(dma_mst_resp_i),
    .inval_valid_o(), .inval_addr_o(), .inval_ready_i(1'b1), .inval_done_i(1'b1)
  );

  // ================= PCIe host(s) =================
  // The window slave port is shared when PcieHosts > 1 by simple range
  // demux: host h occupies [h*2^24, (h+1)*2^24) inside the 28-bit space;
  // leaf-level v1 wires host 0 directly.
  genvar gh;
  generate
    for (gh = 0; gh < PcieHosts; gh++) begin : g_pcie
      if (gh == 0) begin : g_h0
        g6lc_pcie_rc_subsystem #(
          .ECAM_BITS(20), .WIN_BITS(28), .MSI_VECTORS(PcieMsiVectors)
        ) host (
          .clk_i(clk_i), .rst_ni(rst_ni), .test_en_i(test_en_i),
          .req_i(pcie_reg_req_i), .we_i(pcie_reg_we_i),
          .addr_i(pcie_reg_addr_i), .wdata_i(pcie_reg_wdata_i),
          .rdata_o(pcie_reg_rdata_o), .rvalid_o(pcie_reg_rvalid_o),
          .error_o(pcie_reg_error_o), .ready_o(pcie_reg_ready_o),
          .msi_irq_o(pcie_irq_o[PcieMsiVectors-1:0]),
          .tx_data_o(pcie_tx_data_o[31:0]), .tx_valid_o(pcie_tx_valid_o[0]),
          .tx_sop_o(pcie_tx_sop_o[0]), .tx_eop_o(pcie_tx_eop_o[0]),
          .rx_data_i(pcie_rx_data_i[31:0]), .rx_valid_i(pcie_rx_valid_i[0]),
          .rx_sop_i(pcie_rx_sop_i[0]), .rx_eop_i(pcie_rx_eop_i[0])
        );
      end else begin : g_tieoff
        // multi-host demux is the documented next refinement; tie seams
        assign pcie_tx_data_o[gh*32 +: 32] = 32'd0;
        assign pcie_tx_valid_o[gh] = 1'b0;
        assign pcie_tx_sop_o[gh] = 1'b0;
        assign pcie_tx_eop_o[gh] = 1'b0;
        assign pcie_irq_o[gh*PcieMsiVectors +: PcieMsiVectors] = '0;
        logic unused;
        assign unused = &{1'b0, pcie_rx_data_i[gh*32 +: 32], pcie_rx_valid_i[gh],
                          pcie_rx_sop_i[gh], pcie_rx_eop_i[gh]};
      end
    end
  endgenerate

  logic unused;
  assign unused = usb_reg_rvalid_unused & usb_reg_wstrb[0] & dadapt_be[0];

endmodule

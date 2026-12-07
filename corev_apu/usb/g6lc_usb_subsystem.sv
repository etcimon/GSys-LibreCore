// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// USB host subsystem integration wrapper: a count-parameterized array of
// xHCI controllers behind ONE xbar window, mirroring the multi-port
// virtio-net template. Controller i occupies a 16K slot at offset
// i*0x4000 inside the window; the demux is internal so the xbar rule count
// does not scale with controller count. Interrupts are exposed as a packed
// vector for contiguous PLIC allocation at integration time; each
// controller owns one DMA master port and the integration arbitration
// (g6lc_axi_2to1_mux pairing) is the SoC wrapper's documented composition.
//
// Window layout (matching architecture/uncore/g6lc-usb-subsystem.md):
//   base + i*0x4000 .. +0x3FFF : controller i xHCI register space

module g6lc_usb_subsystem #(
    parameter integer NumCtrl = 1,
    parameter integer MAX_SLOTS = 8,
    parameter integer MAX_PORTS = 4,
    parameter integer MAX_INTRS = 4
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    // single xbar-window slave port
    input  logic        req_i,
    input  logic        we_i,
    input  logic [15:0] addr_i,      // byte address within the window (64K max)
    input  logic [31:0] wdata_i,
    output logic [31:0] rdata_o,
    output logic        rvalid_o,
    output logic        error_o,

    // contiguous interrupt vector, one line per controller
    output logic [NumCtrl-1:0] irq_o,

    // per-controller DMA master ports
    output logic [NumCtrl-1:0]    mem_req_valid_o,
    input  logic [NumCtrl-1:0]    mem_req_ready_i,
    output logic [NumCtrl-1:0]    mem_req_write_o,
    output logic [NumCtrl*64-1:0] mem_addr_o,
    output logic [NumCtrl*128-1:0] mem_wdata_o,
    input  logic [NumCtrl-1:0]    mem_rsp_valid_i,
    input  logic [NumCtrl*128-1:0] mem_rdata_i,

    // per-controller PHY seam: ports flattened ctrl-major
    input  logic [NumCtrl*MAX_PORTS-1:0]  port_connected_i,
    input  logic [NumCtrl*MAX_PORTS-1:0]  port_ls_mode_i,
    output logic [NumCtrl*MAX_PORTS-1:0]  port_reset_o,
    output logic [NumCtrl*MAX_PORTS-1:0]  port_enabled_o
);

  localparam integer StrideBits = 14;  // 16K per controller

  // slot decode: high bits above the stride pick the controller
  wire [7:0] slot = addr_i[15:StrideBits];
  wire slot_valid = (slot < NumCtrl);

  logic [31:0] rd_q;
  logic        rvld_q;
  logic        err_q;

  genvar gc;
  logic [NumCtrl-1:0] creq;
  logic [31:0] crdata [NumCtrl];
  logic [NumCtrl-1:0] crvld;

  generate
    for (gc = 0; gc < NumCtrl; gc++) begin : g_ctrl
      assign creq[gc] = req_i && slot_valid && (slot == gc[7:0]);

      g6lc_xhci #(
        .MAX_SLOTS(MAX_SLOTS), .MAX_PORTS(MAX_PORTS), .MAX_INTRS(MAX_INTRS)
      ) ctrl (
        .clk_i(clk_i), .rst_ni(rst_ni), .test_en_i(test_en_i),
        .req_i(creq[gc]), .we_i(we_i), .addr_i(addr_i[13:0]), .wdata_i(wdata_i),
        .rdata_o(crdata[gc]), .rvalid_o(crvld[gc]),
        .mem_req_valid_o(mem_req_valid_o[gc]), .mem_req_ready_i(mem_req_ready_i[gc]),
        .mem_req_write_o(mem_req_write_o[gc]),
        .mem_addr_o(mem_addr_o[gc*64 +: 64]),
        .mem_wdata_o(mem_wdata_o[gc*128 +: 128]),
        .mem_rsp_valid_i(mem_rsp_valid_i[gc]),
        .mem_rdata_i(mem_rdata_i[gc*128 +: 128]),
        .irq_o(irq_o[gc]),
        .port_connected_i(port_connected_i[gc*MAX_PORTS +: MAX_PORTS]),
        .port_ls_mode_i(port_ls_mode_i[gc*MAX_PORTS +: MAX_PORTS]),
        .port_reset_o(port_reset_o[gc*MAX_PORTS +: MAX_PORTS]),
        .port_enabled_o(port_enabled_o[gc*MAX_PORTS +: MAX_PORTS])
      );
    end
  endgenerate

  // read return mux: capture the addressed slot for the response
  logic [7:0] rsp_slot_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rsp_slot_q <= 8'd0;
      rvld_q <= 1'b0;
      rd_q <= 32'd0;
      err_q <= 1'b0;
    end else begin
      rvld_q <= 1'b0;
      err_q <= 1'b0;
      if (req_i) begin
        if (!slot_valid) begin
          err_q <= 1'b1;
          rvld_q <= 1'b1;
          rd_q <= 32'hDEAD_DEAD;
        end
        rsp_slot_q <= slot;
      end
      // controller response arrives one cycle after its req; mux by the
      // captured slot
      for (int c = 0; c < NumCtrl; c++) begin
        if (crvld[c] && rsp_slot_q == c[7:0]) begin
          rd_q <= crdata[c];
          rvld_q <= 1'b1;
        end
      end
    end
  end

  // The integration bridge transport (g6lc_net_axi_slave32) samples read
  // data in the same cycle the register request is presented: mux the
  // addressed controller's combinational read directly. The registered
  // rvalid pipeline remains for the leaf benches.
  logic [31:0] rd_comb;
  always_comb begin
    rd_comb = 32'hDEAD_DEAD;
    for (int c = 0; c < NumCtrl; c++)
      if (slot_valid && slot == c[7:0]) rd_comb = crdata[c];
  end
  assign rdata_o = rd_comb;
  assign rvalid_o = rvld_q;
  assign error_o = err_q;
  logic unused_rd;
  assign unused_rd = ^rd_q;

endmodule

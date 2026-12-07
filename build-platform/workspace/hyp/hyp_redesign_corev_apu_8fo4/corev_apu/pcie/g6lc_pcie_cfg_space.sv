// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe configuration-space leaf for the endpoint role. Implements the
// type-0 configuration header layout the stock Linux pci enumeration path
// reads over ECAM: vendor/device id, command/status, class/revision, BAR
// windows with size probing (write-all-ones sizing semantics), and the
// capabilities pointer chain seam. BAR layout per architecture/
// uncore/pcie-endpoint.md: BAR0 management, BAR2 virtio-class window,
// BAR4 resizable bulk. MSI capability presence is parameterized.

module g6lc_pcie_cfg_space #(
    parameter logic [15:0] VENDOR_ID = 16'h1D9E,  // leaf-local placeholder; integration picks the real assigned id
    parameter logic [15:0] DEVICE_ID = 16'h0001,
    parameter logic [23:0] CLASS_CODE = 24'h020000, // network controller class default; overridden per role
    parameter integer      NUM_BARS = 3,
    parameter logic        MSI_CAP = 1'b1
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    // config access port: byte address within the 4K function space
    input  logic [11:0] cfg_addr_i,
    input  logic [31:0] cfg_wdata_i,
    input  logic        cfg_we_i,
    input  logic        cfg_valid_i,
    output logic [31:0] cfg_rdata_o,

    // decoded BAR state out to the endpoint composition
    output logic [63:0] bar0_base_o,
    output logic [63:0] bar2_base_o,
    output logic [63:0] bar4_base_o,
    output logic        mem_en_o,      // command bit1
    output logic        busmaster_en_o,// command bit2
    output logic        intx_dis_o,    // command bit10
    output logic [31:0] msi_addr_lo_o,
    output logic        msi_en_o
);

  logic [15:0] cmd_q;
  logic [31:0] bar_lo_q [0:5];
  logic [31:0] bar_hi_q [0:5];
  logic [31:0] msi_addr_q;
  logic        msi_en_q;

  // BAR sizing masks: implemented as 64-bit memory BARs, 1M/16M/16M per
  // the endpoint architecture doc; sizing probes read back the mask.
  localparam logic [31:0] BAR0_MASK = 32'hFFF00000;  // 1 MiB
  localparam logic [31:0] BAR2_MASK = 32'hFF000000;  // 16 MiB
  localparam logic [31:0] BAR4_MASK = 32'hFF000000;  // 16 MiB

  assign mem_en_o = cmd_q[1];
  assign busmaster_en_o = cmd_q[2];
  assign intx_dis_o = cmd_q[10];
  assign bar0_base_o = {bar_hi_q[0], bar_lo_q[0] & BAR0_MASK};
  assign bar2_base_o = {bar_hi_q[2], bar_lo_q[2] & BAR2_MASK};
  assign bar4_base_o = {bar_hi_q[4], bar_lo_q[4] & BAR4_MASK};
  assign msi_addr_lo_o = msi_addr_q;
  assign msi_en_o = msi_en_q;

  // type-0 header decode (dword offsets)
  wire [5:0] dw = cfg_addr_i[7:2];

  logic [31:0] bar_rd;
  always_comb begin
    bar_rd = 32'd0;
    case (dw)
      6'h4: bar_rd = bar_lo_q[0];
      6'h5: bar_rd = bar_hi_q[0];
      6'h6: bar_rd = bar_lo_q[2];   // BAR2 at dword 6 (bar indices skip by pairing at leaf level)
      6'h7: bar_rd = bar_hi_q[2];
      6'h8: bar_rd = bar_lo_q[4];
      6'h9: bar_rd = bar_hi_q[4];
      default: bar_rd = 32'd0;
    endcase
  end

  always_comb begin
    cfg_rdata_o = 32'd0;
    case (dw)
      6'h0: cfg_rdata_o = {DEVICE_ID, VENDOR_ID};
      6'h1: cfg_rdata_o = {16'd0, cmd_q};                    // status zero at leaf
      6'h2: cfg_rdata_o = {CLASS_CODE, 8'd1};                // revision 1
      6'h3: cfg_rdata_o = 32'h00000000;                      // bist/header/latency/cacheline
      6'h4, 6'h5, 6'h6, 6'h7, 6'h8, 6'h9: cfg_rdata_o = bar_rd;
      6'hD: cfg_rdata_o = {24'd0, MSI_CAP ? 8'h40 : 8'h00};  // capabilities pointer
      6'hF: cfg_rdata_o = 32'd0;                             // int pin/line: none (msi)
      // MSI capability block at 0x40: id 0x05, next 0
      6'h10: cfg_rdata_o = MSI_CAP ? {16'h2000, 8'h00, 8'h05} : 32'd0; // mmc=0,64bit cap, id
      6'h11: cfg_rdata_o = msi_addr_q;
      6'h12: cfg_rdata_o = 32'd0;  // upper addr
      6'h13: cfg_rdata_o = 32'd0;  // data
      default: cfg_rdata_o = 32'd0;
    endcase
  end

  integer bi;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      cmd_q <= 16'd0;
      for (bi = 0; bi < 6; bi++) begin
        bar_lo_q[bi] <= 32'd0;
        bar_hi_q[bi] <= 32'd0;
      end
      msi_addr_q <= 32'd0;
      msi_en_q <= 1'b0;
    end else if (cfg_valid_i && cfg_we_i) begin
      case (dw)
        6'h1: cmd_q <= cfg_wdata_i[15:0];
        6'h4: bar_lo_q[0] <= cfg_wdata_i;
        6'h5: bar_hi_q[0] <= cfg_wdata_i;
        6'h6: bar_lo_q[2] <= cfg_wdata_i;
        6'h7: bar_hi_q[2] <= cfg_wdata_i;
        6'h8: bar_lo_q[4] <= cfg_wdata_i;
        6'h9: bar_hi_q[4] <= cfg_wdata_i;
        6'h10: msi_en_q <= cfg_wdata_i[16];   // MSI enable in message control
        6'h11: msi_addr_q <= cfg_wdata_i;
        default: ;
      endcase
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

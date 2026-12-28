// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Configurable array of stock-ABI virtio-net ports. Each port owns one
// 0x200-byte virtio-mmio slot above the legacy RX window. The leaf exposes
// one DMA wide stream and DMA port per network port so the SoC integration can choose
// independent DRAM channels or an external width-aware arbitrator.

module g6lc_net_virtio_switch64 #(
    parameter integer NumPorts = 1,
    parameter integer QueueDepth = 256,
    parameter [47:0] MacBase = 48'h02_00_00_00_00_01,
    parameter [63:0] DeviceFeatures = 64'h8000_0101_0001_002b,
    parameter [31:0] SpeedMbps = 1000,
    // Packed per-port Mbit/s table; entry zero inherits scalar SpeedMbps.
    parameter [255:0] PortSpeedMbps = 256'h0,
    parameter [15:0] Mtu = 1500
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        testmode_i,
    input  logic [NumPorts-1:0] link_up_i,

    input  logic        req_i,
    input  logic        we_i,
    input  logic [15:0] addr_i,
    input  logic [31:0] wdata_i,
    input  logic [3:0]  wstrb_i,
    output logic [31:0] rdata_o,
    output logic        rvalid_o,
    output logic        error_o,
    output logic [NumPorts-1:0] irq_o,
    output logic [NumPorts-1:0] rx_used_event_o,
    output logic [NumPorts-1:0] tx_used_event_o,

    output logic [NumPorts-1:0]    mem_req_valid_o,
    input  logic [NumPorts-1:0]    mem_req_ready_i,
    output logic [NumPorts-1:0]    mem_req_write_o,
    output logic [NumPorts*64-1:0] mem_addr_o,
    output logic [NumPorts*3-1:0]  mem_len_o,
    output logic [NumPorts*64-1:0] mem_wdata_o,
    output logic [NumPorts*8-1:0]  mem_wstrb_o,
    input  logic [NumPorts-1:0]    mem_rsp_valid_i,
    input  logic [NumPorts*64-1:0] mem_rdata_i,

    output logic [NumPorts-1:0]    eth_tx_valid_o,
    input  logic [NumPorts-1:0]    eth_tx_ready_i,
    output logic [NumPorts*64-1:0] eth_tx_data_o,
    output logic [NumPorts*4-1:0]  eth_tx_len_o,
    output logic [NumPorts-1:0]    eth_tx_sof_o,
    output logic [NumPorts-1:0]    eth_tx_eof_o,

    input  logic [NumPorts-1:0]    eth_rx_valid_i,
    output logic [NumPorts-1:0]    eth_rx_ready_o,
    input  logic [NumPorts*64-1:0] eth_rx_data_i,
    input  logic [NumPorts*4-1:0]  eth_rx_len_i,
    input  logic [NumPorts-1:0]    eth_rx_sof_i,
    input  logic [NumPorts-1:0]    eth_rx_eof_i
);

  localparam logic [15:0] VirtioBase = 16'h8000;
  localparam integer StrideBytes = 32'h200;

  logic [2:0]  slot;
  logic        slot_valid;
  logic [NumPorts-1:0] port_req, port_rvalid, port_error;
  logic [NumPorts*32-1:0] port_rdata;

  // VirtioBase=0x8000, StrideBytes=0x200 (512B), max 8 ports (0x8000..0x8fff):
  // pure bit-slice decode eliminates the 16-bit subtractor and comparator.
  assign slot = addr_i[11:9];
  assign slot_valid = addr_i[15] && (addr_i[14:12] == 3'b000) &&
                      ({1'b0, slot} < 4'(NumPorts));
  assign rvalid_o = req_i;
  assign error_o = req_i && (!slot_valid || (|port_error));

  // Genvar per-bit column OR gather (replaces A98 loop-carried `rdata_o` -> <=7.5 FO4!)
  logic [NumPorts-1:0] slot_hit_oh;
  for (genvar p = 0; p < NumPorts; p++) begin : gen_sh_oh
    assign slot_hit_oh[p] = slot_valid && (slot == 3'(p));
  end
  for (genvar b = 0; b < 32; b++) begin : gen_sw64_rd_col
    logic [NumPorts-1:0] col;
    for (genvar p = 0; p < NumPorts; p++) begin : gen_p
      assign col[p] = slot_hit_oh[p] & port_rdata[p*32 + b];
    end
    assign rdata_o[b] = |col;
  end

  for (genvar p = 0; p < NumPorts; p++) begin : gen_port
    localparam logic [31:0] PortSpeed =
        (PortSpeedMbps[p*32 +: 32] == 32'd0) ? 32'(SpeedMbps) : PortSpeedMbps[p*32 +: 32];

    assign port_req[p] = req_i && slot_valid && slot == p[2:0];

    g6lc_net_virtio_port64 #(
      .QueueDepth(QueueDepth),
      .MacAddress(MacBase + 48'(p)),
      .DeviceFeatures(DeviceFeatures),
      .SpeedMbps(PortSpeed),
      .Mtu(Mtu)
    ) u_port (
      .clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(testmode_i), .link_up_i(link_up_i[p]),
      .req_i(port_req[p]), .we_i(we_i), .addr_i({7'h0, addr_i[8:0]}),
      .wdata_i(wdata_i), .wstrb_i(wstrb_i),
      .rdata_o(port_rdata[p*32 +: 32]), .rvalid_o(port_rvalid[p]),
      .error_o(port_error[p]), .irq_o(irq_o[p]),
      .rx_used_event_o(rx_used_event_o[p]), .tx_used_event_o(tx_used_event_o[p]),
      .mem_req_valid_o(mem_req_valid_o[p]), .mem_req_ready_i(mem_req_ready_i[p]),
      .mem_req_write_o(mem_req_write_o[p]), .mem_addr_o(mem_addr_o[p*64 +: 64]),
      .mem_len_o(mem_len_o[p*3 +: 3]), .mem_wdata_o(mem_wdata_o[p*64 +: 64]),
      .mem_wstrb_o(mem_wstrb_o[p*8 +: 8]), .mem_rsp_valid_i(mem_rsp_valid_i[p]),
      .mem_rdata_i(mem_rdata_i[p*64 +: 64]),
      .eth_tx_valid_o(eth_tx_valid_o[p]), .eth_tx_ready_i(eth_tx_ready_i[p]),
      .eth_tx_data_o(eth_tx_data_o[p*64 +: 64]), .eth_tx_len_o(eth_tx_len_o[p*4 +: 4]),
      .eth_tx_sof_o(eth_tx_sof_o[p]), .eth_tx_eof_o(eth_tx_eof_o[p]),
      .eth_rx_valid_i(eth_rx_valid_i[p]), .eth_rx_ready_o(eth_rx_ready_o[p]),
      .eth_rx_data_i(eth_rx_data_i[p*64 +: 64]), .eth_rx_len_i(eth_rx_len_i[p*4 +: 4]),
      .eth_rx_sof_i(eth_rx_sof_i[p]), .eth_rx_eof_i(eth_rx_eof_i[p])
    );
  end

  logic unused;
  assign unused = ^{(|port_rvalid), (|port_error), VirtioBase, StrideBytes};

endmodule

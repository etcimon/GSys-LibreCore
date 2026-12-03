// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Shared constants and types for the first-party G6LC network controller.

package g6lc_net_pkg;

  localparam logic [63:0] G6LC_NET_BASE = 64'h0000_0000_3000_0000;
  localparam integer G6LC_NET_APERTURE_BYTES = 64 * 1024;
  localparam integer G6LC_NET_MAX_PORTS = 8;

  // Legacy lowRISC-compatible aperture offsets.
  localparam logic [15:0] G6LC_NET_LEGACY_MACLO   = 16'h0800;
  localparam logic [15:0] G6LC_NET_LEGACY_MACHI   = 16'h0808;
  localparam logic [15:0] G6LC_NET_LEGACY_TPLR    = 16'h0810;
  localparam logic [15:0] G6LC_NET_LEGACY_TFCS    = 16'h0818;
  localparam logic [15:0] G6LC_NET_LEGACY_MDIO    = 16'h0820;
  localparam logic [15:0] G6LC_NET_LEGACY_RFCS    = 16'h0828;
  localparam logic [15:0] G6LC_NET_LEGACY_RSR     = 16'h0830;
  localparam logic [15:0] G6LC_NET_LEGACY_RBAD    = 16'h0838;
  localparam logic [15:0] G6LC_NET_LEGACY_RPLR    = 16'h0840;
  localparam logic [15:0] G6LC_NET_LEGACY_TXBUF   = 16'h1000;
  localparam logic [15:0] G6LC_NET_LEGACY_RXBUF   = 16'h4000;

  // virtio-mmio slots inside the same aperture; each slot is 0x200 bytes.
  // They start above the legacy RX window (0x4000..0x7fff), so the legacy
  // and virtio personalities can coexist without address aliasing.
  localparam logic [15:0] G6LC_NET_VIRTIO_BASE = 16'h8000;
  localparam integer G6LC_NET_VIRTIO_STRIDE = 32'h200;

  // Native control/status region. Stock virtio operation must not depend on it.
  localparam logic [15:0] G6LC_NET_NATIVE_BASE = 16'hf000;

  typedef enum logic [1:0] {
    G6LC_NET_PORT_OFF  = 2'd0,
    G6LC_NET_PORT_1G   = 2'd1,
    G6LC_NET_PORT_10G  = 2'd2
  } g6lc_net_port_kind_e;

  typedef struct packed {
    bit                       NetEn;
    bit                       LegacyAbiEn;
    bit                       VirtioAbiEn;
    bit                       NativeAbiEn;
    logic [2:0]               NumPorts;
    logic [7:0]               Port1GMask;
    logic [7:0]               Port10GMask;
    bit                       Pcs10GEn;
    bit                       DmaEn;
    logic [3:0]               NumTxQueues;
    logic [3:0]               NumRxQueues;
    logic [4:0]               DescEntriesLog2;
    integer              RxFifoKib;
    integer              TxFifoKib;
    integer              NetDataWidth;
    integer              MaxFrameBytes;
    bit                       HwChecksumEn;
    bit                       HwTsoEn;
    bit                       HwLroEn;
    bit                       HwUdpEn;
    bit                       HwTcpEn;
    bit                       HwFlowClassEn;
  } g6lc_net_cfg_t;

  localparam g6lc_net_cfg_t G6LC_NET_CFG_OFF = '{
    NetEn: 1'b0,
    LegacyAbiEn: 1'b0,
    VirtioAbiEn: 1'b0,
    NativeAbiEn: 1'b0,
    NumPorts: 3'd0,
    Port1GMask: 8'h00,
    Port10GMask: 8'h00,
    Pcs10GEn: 1'b0,
    DmaEn: 1'b0,
    NumTxQueues: 4'd0,
    NumRxQueues: 4'd0,
    DescEntriesLog2: 5'd0,
    RxFifoKib: 0,
    TxFifoKib: 0,
    NetDataWidth: 8,
    MaxFrameBytes: 1518,
    HwChecksumEn: 1'b0,
    HwTsoEn: 1'b0,
    HwLroEn: 1'b0,
    HwUdpEn: 1'b0,
    HwTcpEn: 1'b0,
    HwFlowClassEn: 1'b0
  };

endpackage

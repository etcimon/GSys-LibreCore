// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Shared constants and types for the first-party G6LC USB subsystem.
// Packet identifiers, xHCI register/TRB constants and the subsystem
// configuration struct live here so every leaf derives from one source.

package g6lc_usb_pkg;

  // ------------------------------------------------------------------
  // USB 2.0 packet identifiers (4-bit, plus complemented high nibble on
  // the wire). Values per the public USB 2.0 specification.
  // ------------------------------------------------------------------
  typedef enum logic [3:0] {
    USB_PID_OUT     = 4'h1,
    USB_PID_IN      = 4'h9,
    USB_PID_SOF     = 4'h5,
    USB_PID_SETUP   = 4'hD,
    USB_PID_DATA0   = 4'h3,
    USB_PID_DATA1   = 4'hB,
    USB_PID_DATA2   = 4'h7,
    USB_PID_MDATA   = 4'hF,
    USB_PID_ACK     = 4'h2,
    USB_PID_NAK     = 4'hA,
    USB_PID_STALL   = 4'hE,
    USB_PID_NYET    = 4'h6,
    USB_PID_PRE_ERR = 4'hC,
    USB_PID_SPLIT   = 4'h8,
    USB_PID_PING    = 4'h4
  } usb_pid_e;

  // ------------------------------------------------------------------
  // xHCI register offsets (byte offsets within the controller window).
  // Capability block starts at 0; the operational base is published in
  // CAPLENGTH so stock software discovers it rather than assuming it.
  // ------------------------------------------------------------------
  localparam logic [15:0] XHCI_CAPLENGTH   = 16'h0000;
  localparam logic [15:0] XHCI_HCSPARAMS1  = 16'h0004;
  localparam logic [15:0] XHCI_HCSPARAMS2  = 16'h0008;
  localparam logic [15:0] XHCI_HCSPARAMS3  = 16'h000C;
  localparam logic [15:0] XHCI_HCCPARAMS1  = 16'h0010;
  localparam logic [15:0] XHCI_DBOFF       = 16'h0014;
  localparam logic [15:0] XHCI_RTSOFF      = 16'h0018;
  localparam logic [15:0] XHCI_HCCPARAMS2  = 16'h001C;

  // Operational register offsets relative to the operational base.
  localparam logic [15:0] XHCI_OP_USBCMD   = 16'h0000;
  localparam logic [15:0] XHCI_OP_USBSTS   = 16'h0004;
  localparam logic [15:0] XHCI_OP_PAGESIZE = 16'h0008;
  localparam logic [15:0] XHCI_OP_DNCTRL   = 16'h0014;
  localparam logic [15:0] XHCI_OP_CRCR     = 16'h0018;
  localparam logic [15:0] XHCI_OP_DCBAAP   = 16'h0030;
  localparam logic [15:0] XHCI_OP_CONFIG   = 16'h0038;
  // Per-port register sets begin at operational base + 0x0400, stride 0x10.
  localparam logic [15:0] XHCI_OP_PORTSC_BASE = 16'h0400;
  localparam integer XHCI_OP_PORT_STRIDE = 16;

  // TRB type codes (bits 15:10 of the TRB control dword).
  typedef enum logic [5:0] {
    XHCI_TRB_NORMAL         = 6'd1,
    XHCI_TRB_SETUP_STAGE    = 6'd2,
    XHCI_TRB_DATA_STAGE     = 6'd3,
    XHCI_TRB_STATUS_STAGE   = 6'd4,
    XHCI_TRB_ISOCH          = 6'd5,
    XHCI_TRB_LINK           = 6'd6,
    XHCI_TRB_EVENT_DATA     = 6'd7,
    XHCI_TRB_NOOP           = 6'd8,
    XHCI_TRB_ENABLE_SLOT    = 6'd9,
    XHCI_TRB_DISABLE_SLOT   = 6'd10,
    XHCI_TRB_ADDRESS_DEVICE = 6'd11,
    XHCI_TRB_CONFIG_EP      = 6'd12,
    XHCI_TRB_EVALUATE_CTX   = 6'd13,
    XHCI_TRB_RESET_EP       = 6'd14,
    XHCI_TRB_STOP_EP        = 6'd15,
    XHCI_TRB_SET_TR_DEQ     = 6'd16,
    XHCI_TRB_RESET_DEVICE   = 6'd17,
    XHCI_TRB_NOOP_CMD       = 6'd23,
    XHCI_TRB_TRANSFER_EVENT = 6'd32,
    XHCI_TRB_CMD_COMPLETION = 6'd33,
    XHCI_TRB_PORT_STATUS_CH = 6'd34
  } xhci_trb_type_e;

  // ------------------------------------------------------------------
  // Subsystem configuration. Geometry is elaboration-time only; runtime
  // controls never alter it. Nested inside G6LCCfg at integration.
  // ------------------------------------------------------------------
  typedef struct packed {
    logic        UsbEn;
    logic [3:0]  UsbNumPorts2;   // USB 2.0 root-hub ports
    logic [3:0]  UsbNumPorts3;   // USB 3.x root-hub ports (paired or standalone)
    logic        UsbGen2En;      // USB 3.1 Gen2 128b/132b extension
    logic        UsbDrdEn;       // device/dual-role controller present
  } g6lc_usb_cfg_t;

  localparam integer G6LC_USB_MAX_PORTS = 16;

endpackage

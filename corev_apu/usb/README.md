# corev_apu/usb — native USB 2/3/3.1 subsystem leaves

Leaf-level RTL for the USB subsystem, implemented IP-clean from the public
xHCI and USB 2.0/3.2 specifications. Binding contract:
`architecture/uncore/g6lc-usb-subsystem.md`; licensing/positioning rationale:
`architecture/usb/README.md`.

## Inventory

| leaf | role |
|---|---|
| g6lc_usb_pkg.sv | shared package |
| g6lc_usb_crc5/16/32 | USB CRC machines (left-shift LFSR, wire-order bits, MSB-first check bits; spec-anchored) |
| g6lc_usb_nrzi | NRZI encode/decode + bit stuffing |
| g6lc_usb_8b10b_enc/dec | USB3 Gen1 coding (public IBM 8b/10b) |
| g6lc_usb_128b132b_enc/dec | USB3.1 Gen2 block framing |
| g6lc_usb2_pkt_tx/rx | USB2 packet engines (byte content level) |
| g6lc_usb2_link | USB2 port link FSM |
| g6lc_usb3_link | USB3 header framing + credit bookkeeping |
| g6lc_xhci_ring_walk | transfer/command/event ring walker (cycle-bit semantics) |
| g6lc_xhci_regs | xHCI register file (spec-conforming capability geometry) |
| g6lc_xhci_cmd/xfer/slot/irq/portsc | xHCI execution core leaves |
| g6lc_usbd_regs/ep0/xfer | DWC3-device-class device-mode leaves |

## Verification

`../../verif/tb/usb/run-usb-ci.sh` — 13/13 directed self-checking benches
green (Icarus mandatory). Includes the USB2 packet TX→NRZI→RX composition
loopback and the xHCI command-ring→slot→event composition.

Integration seams (xbar window, PLIC allocation, DMA initiator, DTB
generation) are reserved per the architecture contract but are **not** part
of this leaf-level milestone.

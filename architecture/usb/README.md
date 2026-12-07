# architecture/usb — first-party USB 2/3/3.1 host + device subsystem

**Domain:** peripheral interconnect · **Location:** `corev_apu/usb/` (RTL, tier R) ·
`verif/tb/usb/` (leaf verification, tier T) · **Status:** leaf implementation in progress —
milestone 1 is leaf-level RTL with directed self-checking testbenches; SoC integration is a
documented later phase. Detailed subsystem contract: `architecture/uncore/g6lc-usb-subsystem.md`.

> ### Scaffold contract
> Nothing under `architecture/` is compiled. This README is the navigable top-level map; the binding
> engineering contract (register semantics, module inventory, validation gates) lives in
> `architecture/uncore/g6lc-usb-subsystem.md`. Neither file substitutes for leaf-test evidence.

## 1. Intent

Provide the chip's USB host ports and a device/dual-role capability as **original first-party
SystemVerilog**, the way `corev_apu/net/` provides networking:

- **Multi-port host**: one xHCI controller instance covering USB 2.0 (LS/FS/HS) and USB 3.x
  (SuperSpeed Gen1, extensibly Gen2) root-hub ports, parameterized port counts per speed class.
- **Device role (DRD)**: a device-mode controller implementing a DWC3-device-class register
  interface subset (EP0 control + bulk IN/OUT), so the compute card can present itself as a USB
  peripheral.
- **Stock-driver normativity**: correct operation must be achievable with the in-kernel Linux
  drivers already present in an OpenWrt kernel (`xhci-hcd`/`xhci-plat` for host, `dwc3` for device)
  — no bespoke driver, no out-of-tree install. Native G6LC diagnostic registers are additive and
  must never be required for correct stock operation.

## 2. Licensing and dependency boundary

All RTL in `corev_apu/usb/` is original tier-R LibreCore RTL
(`CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial`). The xHCI specification (Intel-published, public)
and the USB 2.0/3.x specifications (USB-IF, public) are the implementation references. QEMU's xHCI
model, the Linux `xhci_hcd`/`dwc3` drivers, and any vendor host-controller RTL are architectural
references only and are never copied. PHY/SerDes hard IP (USB3 PIPE PHY, USB2 UTMI/ULPI PHY or
full-speed transceiver analog front end) is an external production-licensed seam outside the
reusable digital controller — the same split as net's external PHY. USB-IF implementer/patent terms
are a chip-production concern; they do not affect the copyright cleanliness of this RTL.

## 3. Controller vs PHY split (decisive)

- **On-die (this subsystem):** xHCI register file and ring/transfer engines, USB2 packet layer
  (NRZI, bit-stuff, CRC5/CRC16, token/data/handshake), USB3 link layer (header packets, LMP/TP/DP,
  credit flow control, LTSSM digital core), 8b/10b and 128b/132b coding, per-port state machines,
  DMA engines, interrupt machinery.
- **PHY/board:** USB2 — UTMI+ or ULPI digital PHY interface boundary, analog transceiver external;
  USB3 — PIPE-interface boundary, SerDes hard macro external. Never instantiated inside the reusable
  RTL; leaf benches use behavioral link partners.

## 4. Module inventory (elaboration order)

| Layer | Modules | Function |
|---|---|---|
| pkg | `g6lc_usb_pkg` | PIDs, xHCI offsets/TRB types, config struct, shared constants |
| primitive | `g6lc_usb_crc5/16/32`, `g6lc_usb_nrzi`, `g6lc_usb_8b10b_enc/dec`, `g6lc_usb_128b132b_enc/dec` | coding/checksum leaves |
| USB2 protocol | `g6lc_usb2_pkt_tx/rx`, `g6lc_usb2_link` | packet engine, per-port link state |
| USB3 protocol | `g6lc_usb3_link` | link-layer packets, credits, LTSSM digital core |
| xHCI core | `g6lc_xhci_regs`, `g6lc_xhci_ring_walk`, `g6lc_xhci_cmd`, `g6lc_xhci_xfer`, `g6lc_xhci_slot`, `g6lc_xhci_irq`, `g6lc_xhci_portsc` | stock-driver-visible host controller |
| device | `g6lc_usbd_regs`, `g6lc_usbd_ep0`, `g6lc_usbd_xfer` | DWC3-device-class subset |
| integration (later phase) | `g6lc_usb_soc_ep` | xbar window + DMA master + IRQ wrapper, mirroring the net endpoint seam |

## 5. Configuration surface (reserved; integration phase)

`UsbEn`, `UsbNumPorts2`, `UsbNumPorts3`, `UsbGen2En`, `UsbDrdEn`, packed per-port protocol table —
nested in `G6LCCfg` with `check_cfg` legality exactly like `NetNumPorts`/`NetPortSpeedMbps`.
Runtime controls never alter elaboration geometry. Gen2 coding exists as an extension leaf;
unvalidated speed/coding combinations are illegal in `check_cfg` rather than silently exposed —
the same discipline as net's >10G gating.

## 6. Verification shape

`verif/tb/usb/run-usb-ci.sh` clones the net CI runner: Icarus-mandatory, Verilator where applicable,
self-checking deterministic benches printing exactly one `PASS tb_g6lc_<name>` line, organized
primitive → packet/coding → ring/register → host/device composition. System-level acceptance
(later phase): stock `xhci_hcd` probe and enumeration evidence in an OpenWrt hyp8 boot — the
witness kernel provably carries these initcalls built-in, so no kernel modification is normative.

## 7. Honest scope notes

- xHCI is a large specification; the leaf inventory is ordered so coherent artifacts land first
  (coding/CRC → link → rings → registers → transfer execution). Milestone 1 does not claim
  driver-visible completeness.
- USB 3.1 Gen2 (128b/132b) is an extension leaf; Gen1 is the first implementable target.
- Device-mode witness-kernel support (UDC/gadget) is unproven in the current boot assets — recorded
  as a kernel-config note for the integration phase, irrelevant to leaf validation.

## Implementation status

Leaf-level RTL is complete and verified (`verif/tb/usb/run-usb-ci.sh`,
15/15): primitives, USB2/USB3 link leaves, the xHCI leaf inventory, the
DWC3-device-class device leaves, plus two integration milestones:

- `corev_apu/usb/g6lc_xhci.sv` � single-controller composition top:
  register window slave, DMA master port for ring/TRB/event memory access,
  level irq line, per-port PHY seam. Bench `tb_g6lc_xhci` drives
  register-window programming -> command-ring walk through a memory model
  -> slot lifecycle -> event-ring posting -> interrupt assertion end to end.
- `corev_apu/usb/g6lc_usb_subsystem.sv` � count-parameterized integration
  wrapper behind one xbar window with internal 16K-stride demux (the
  multi-port virtio-net template), contiguous irq vector, per-controller
  DMA master ports. Bench `tb_g6lc_usb_subsystem` validates the demux.

Composition simplifications recorded in
`architecture/uncore/g6lc-usb-subsystem.md`: CRCR/ERST base shadowing at
write time, command-walker restart seam, PORTSC reset direct wiring.
Remaining milestones: workspace SoC wiring (xbar window 0x6000_0000, PLIC
16+, DMA initiator merge), witness boot with `G6LC_USB_CTRLS` DTB nodes.

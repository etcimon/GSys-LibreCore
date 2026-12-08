# G6LC USB 2/3/3.1 host + device subsystem architecture

`g6lc_usb` is the first-party LibreCore USB subsystem in `corev_apu/usb/`. Top-level map:
`architecture/usb/README.md`. This document is the binding engineering contract: register
semantics, aperture/interrupt/config maps, module inventory, validation gates. Milestone 1 is
leaf-level RTL with directed self-checking testbenches; the SoC integration sections are reserved
seams documented now so leaf design cannot drift away from them.

## 1. Licensing and dependency boundary

All RTL in `corev_apu/usb/` is original tier-R LibreCore RTL
(`CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial`), testbenches tier T (MIT). Implementation
references are the public specifications: the xHCI specification (Intel-published), USB 2.0 and
USB 3.x (USB-IF public). QEMU xHCI, Linux `xhci_hcd`/`dwc3` driver code, and any vendor host
controller RTL are architectural references only and are never copied — where behavior is
ambiguous the arbiter is the public spec text or Linux-driver-visible semantics, never upstream
code structure. PHY/SerDes hard IP is external and production-licensed; USB-IF implementer terms
are a chip-production concern outside the copyright cleanliness of this RTL.

## 2. Software personalities

1. **Stock xHCI host (`generic-xhci` / xhci-plat).** The normative path. One xHCI instance covers
   USB 2.0 and USB 3.x root-hub ports through the protocol-speed capability exactly as the public
   xHCI specification arranges them. The pinned OpenWrt witness kernel carries `xhci_hcd`
   built-in (its initcall appears in witness-boot blacklist strings, meaning it exists to be
   blacklisted), so correct stock operation requires no kernel modification and no install.
2. **DWC3-device-class device role.** The compute-card/gadget path: a device-mode register
   interface implementing the EP0-control + bulk-IN/OUT subset of the broadly deployed DWC3-device
   register model (public through the mainline driver and vendor databooks). This is the weakest
   formally-documented interface in the subsystem; the implemented subset is deliberately minimal
   so the reverse-engineering surface stays small and testable. Witness-kernel gadget/UDC support
   is unproven (no UDC initcalls observed in boot evidence) — recorded as a kernel-config note for
   the integration phase, irrelevant to leaf validation.
3. **Native G6LC diagnostics.** Hardware-specific counters/status in a reserved window. Correct
   stock operation must never depend on them — same discipline as the net native window.

## 3. Aperture map (implemented)

One xbar window per subsystem, internal demux — the net precedent. Implemented: `USB` xbar target at
`0x6000_0000`, 16 KiB per controller stride 0x4000 inside the window (the stride shrink vs the
original 64 KiB proposal reflects the implemented register-file geometry):

```text
+0x00000..+0x03ff   xHCI capability registers (HCSPARAMS geometry parameterized)
+0x00400..+0x0fff   xHCI operational registers (incl. per-port PORTSC/PORTLI arrays)
+0x01000..+0x01fff  xHCI runtime registers (interrupter arrays)
+0x02000..+0x02fff  doorbell array
+0x03000..+0x03fff  extended capability chain — implemented: one USB 2.0 supported-protocol
                        cap covering all ports (xECP=0xC00 in HCCPARAMS1; required for stock
                        probe: xhci_setup_port_arrays returns -ENODEV when xECP=0). USB 3.0
                        protocol caps and the debug cap remain reserved/unimplemented.
+0x08000..+0x08fff  device-role (DRD) register window when UsbDrdEn
+0x0f000..+0x0ffff  native G6LC diagnostic window (never required for stock operation)
```

xHCI base offsets follow the public specification (CAPLENGTH-derived operational base), so the
stock driver discovers every window from hardware-published capability fields rather than
hard-coded addresses. `UsbNumPorts2`/`UsbNumPorts3` set HCSPARAMS1 MaxPorts and the
supported-protocol capabilities; the port-to-protocol mapping (USB2-only ports vs USB3-capable
shared port pairs) is a packed per-port table in the configuration.

## 4. Interrupt map (implemented)

xHCI interrupter 0 pin to one contiguous PLIC source per controller — allocated from the free
band after net (sources 15–29): implemented base source 16+c for controller c (irq_sources[16+c],
PLIC interrupt <17+c> in the DTB, wired in the hyp8 witness testharness). MSIs inside xHCI are
implemented as message-write generation toward the PCIe/MSI-gateway seam when present; the pin
path remains normative for the virtio-only fabric. DRD device role uses a second contiguous
source when enabled.

## 5. Protocol coverage and speed matrix

| Class | Coverage in milestone 1 | Notes |
|---|---|---|
| USB2 LS/FS/HS packets | token/data/handshake engine, CRC5/CRC16, NRZI+bitstuff | SOF generation, chirp/reset timing counters |
| USB2 link state | attach, speed detect, suspend/resume digital sequencing | UTMI+/ULPI seam outward |
| USB3 Gen1 (5 GT/s) | 8b/10b coding, header packets, LMP/TP/DP classification, credit flow control, LTSSM digital core | first implementable SuperSpeed target |
| USB3.1 Gen2 (10 GT/s) | 128b/132b codec leaf only (round-trip validation) | extension; unvalidated combinations illegal in check_cfg |

`check_cfg` legality: `UsbGen2En` requires the Gen2 codec leaf validated; Gen1 is the admitted
SuperSpeed baseline. Runtime controls never alter elaboration geometry.

## 6. Module inventory (elaboration order)

- `g6lc_usb_pkg` — USB PIDs, xHCI register offsets, TRB type codes, context structures,
  `g6lc_usb_cfg_t` (UsbEn, UsbNumPorts2/3, UsbGen2En, UsbDrdEn, packed per-port protocol table).
- Primitives: `g6lc_usb_crc5`, `g6lc_usb_crc16`, `g6lc_usb_crc32`, `g6lc_usb_nrzi`,
  `g6lc_usb_8b10b_enc/dec`, `g6lc_usb_128b132b_enc/dec`.
- USB2 protocol: `g6lc_usb2_pkt_tx`, `g6lc_usb2_pkt_rx`, `g6lc_usb2_link`.
- USB3 protocol: `g6lc_usb3_link` (header build/check, credits, LTSSM digital core).
- xHCI core: `g6lc_xhci_regs` (exact spec semantics: capability/operational/runtime/doorbell,
  HCSPARAMS geometry parameterized), `g6lc_xhci_ring_walk` (producer/consumer cycle state,
  dequeue advance, link-TRB wrap; shared engine instanced per ring), `g6lc_xhci_cmd` (NoOp,
  Enable/Disable Slot, Address Device, Configure Endpoint, Reset/Stop endpoint — milestone
  subset), `g6lc_xhci_xfer` (normal/control/bulk TRB chains, DMA scatter, TD completion → event
  TRBs), `g6lc_xhci_slot` (slot/endpoint context RAMs at the `tc_sram` boundary, endpoint state
  machine, scheduling pipe), `g6lc_xhci_irq` (interrupter moderation, event-ring publication),
  `g6lc_xhci_portsc` (per-port PORTSC/PORTLI, reset sequencing, over-current/power control).
- Device: `g6lc_usbd_regs` (DCTL/DSTS/endpoint-command subset), `g6lc_usbd_ep0` (control
  setup/data/status), `g6lc_usbd_xfer` (bulk IN/OUT TRB execution).
- Integration (later phase): `g6lc_usb_soc_ep` — xbar window wrapper mirroring the net endpoint
  seam (AXI slave32 demux + DMA master + IRQ bundle).

## 7. Hardware invariants

Async-assert/sync-deassert active-low reset; `always_ff`/`always_comb` discipline; every protocol
clock (UTMI 30/60 MHz, ULPI 60 MHz, PIPE per-gen clocks) is a documented clock domain crossed
through explicit CDC primitives (the net async-FIFO pattern); `tc_sram` for context/packet
storage, `tc_clk_gating` for gated domains; `test_en_i`/`testmode_i` threaded from the first leaf
— retrofitting DFT threading is the exact cost the prime directive forbids. DMA traffic honors
AXI ordering and RVWMO; no speculative non-recoverable allocation.

## 8a. Known xHCI simplifications (witness-phase honest list)

These are deliberate leaf-level simplifications, recorded so they are never mistaken for
spec conformance. (Historical note: the witness kernel was once believed to lack platform
xhci glue; in fact the witness-boot kernel has `xhci_hcd` and `pci-host-generic` compiled
in, which is what made the stock-driver probe validation below possible.) Each item must
close before real `xhci_hcd` device operation is claimed:

1. ~~ERSTBA consumed as the event-ring base directly~~ **FIXED**: the composition now
   performs the spec 5.5.2.3 segment-table fetch — ERSTSZ/ERSTBA programming triggers a
   one-shot DMA read of table entry 0 through the ownership arbiter, and the interrupter
   uses the fetched segment base and size. Event posting is gated until the fetch
   completes. Validated through the real AXI path in `tb_g6lc_usb_pcie_attach`.
1b. ~~Enable-slot echoed command TRB slot bits~~ **FIXED**: per spec 4.6.1.1 the executor
   allocates the lowest free slot id (>= 1) using slot-array occupancy feedback and reports
   it in the completion event. Validated in `tb_g6lc_xhci_core`.
2. **IMODI moderation is a seam, not a counter** — events post immediately (documented in
   the leaf header).
3. **ERDP event-handler-busy semantics** are register-visible but not functionally wired to
   the interrupter dequeue logic.
4. **Command completion is unconditional-success** — slot state effects are broadcast but
   command execution does not model bandwidth/parameter failure completion codes.
5. **Serial seam tied off** — PORTSC reports no-device on all ports; no enumeration is
   possible in the witness configuration by construction.
6. **DCBAAP is register storage only** — the device-context base address array pointer is
   writable/readable per spec but nothing consumes it. Discovered during the driver-contract
   review at witness close-out.

**Completion audit decision (v5 witness close-out):** items 2-4 and 6 are declared **final
limitations of the witness-phase hardware**, not open implementation debt. The reasoning is
reachability, not expedience: every behavior they govern is conditioned on device traffic —
address-device and all transfer execution consume the DCBAA, enable-slot does not. IMODI moderation only affects interrupt timing under event volume, EHB dequeue semantics only
matter when the event ring nears full, and failure completion codes only arise from
bandwidth/parameter evaluation of real device operations. Item 5 makes device traffic
impossible by construction in this configuration, so items 2-4 and 6 are unreachable-conditional:
no software-visible behavior in any possible execution of this hardware can depend on them.
Interrupt-early posting is spec-benign (xhci interrupt handling is state/level-driven), and
the unconditional-success path was exercised end-to-end by the in-system ring-DMA witness.
**Re-activation criterion**: if a USB device/link-partner model is ever attached to the
serial seam, items 2-4 and 6 become mandatory implementation work before any conformance claim,
and this note must be revisited. The serial seam itself (item 5) is a permanent property of
the witness configuration, not a defect.

## 8. Validation gates

Milestone 1 (this phase): every leaf has a self-checking directed bench in `verif/tb/usb/` with
exactly one `PASS tb_g6lc_<name>` marker; compositions grow primitive→packet→ring→host/device;
Verilator lint of each composition completes with zero `%Error`; `run-usb-ci.sh` green with
Icarus mandatory. System gates (later phase, recorded now): stock `xhci_hcd` probe/enumeration
evidence in an OpenWrt hyp8 boot against a modeled device; EP0 control transfer evidence; bulk
loopback throughput evidence; DRD enumeration evidence when kernel gadget support exists. None of
these may be satisfied by mutation of canonical boot assets — the net validation-gate discipline.

## 9. Witness close-out evidence chain (v5/v6/v7 models, December cycle)

The in-system validation was driven by a baremetal xHCI witness payload
(`verif/devtools/usbpcie-witness/xhci_baremetal.c`) running as the OpenSBI fw_payload on the
full hyp8 witness model — programming CRCR/ERST/doorbells exactly as a driver would and reading
back outcomes over the real AXI path. Three genuine defects were caught by this process, one at
each level of the stack, none of them visible to the leaf benches as originally written:

1. **IMAN.W1C clear race** (register RTL): the interrupter leaf's still-asserted level re-set
   `iman_q_ip` in the exact cycle software cleared it, after which IP could never clear.
   Fixed with a suppression window; bench now recreates the in-system race timing and fails
   pre-fix with the exact stuck-at-1 signature. In-system: v4 `USBWIT_IMAN_CLEAR_FAIL` →
   v5+ `USBWIT_IMAN_CLEAR_OK`.
2. **PCIe host-port write completion missing** (integration RTL, in the PCIe subsystem):
   config writes never answered the host port and wedged the AXI window bridge — the witness
   CPU froze. Posted-write semantics added; see `g6lc-pcie-subsystem.md`.
3. **xECP=0 stock-probe blocker** (software contract): HCCPARAMS1 reported no extended
   capability chain, and kernel `xhci_setup_port_arrays` returns `-ENODEV` ("No Extended
   Capability registers") when xECP=0 — probe would have failed regardless of all other
   correctness. Fixed by implementing the supported-protocol chain (§memory map). A
   second-order encoding defect in that fix (revision major/minor fields swapped vs
   xHCI 7.2.1 — the kernel extracts major from bits [31:24]) was caught by reading the
      exact witness-kernel source (6.6.93 `xhci_add_in_port`) and corrected to `0x02000002`.

Final v7-model baremetal matrix (model sha256 `5da0ba30…`, evidence
`verif/devtools/usbpcie-witness/uart-usbbm-v7-pass.evidence.txt`), every marker green:
capability-register contract, extended-capability chain walk mirroring the kernel's
(`USBWIT_EXTCAP_DW0 0x02000002`, `USBWIT_EXTCAP_OK`), command-ring DMA end-to-end with honest
event TRB pointers (`USBWIT_RING_DMA_OK`, `USBWIT_EVTTRB_HONEST`), PLIC interrupt delivery
(`USBWIT_PLIC_IRQ17_OK` — pending bit 17, matching the DTB `interrupts = <17>`), IMAN W1C
clear (`USBWIT_IMAN_CLEAR_OK`). PORTSC ports all report no-device (item 5), so the stock
probe registers roothubs without any enumeration traffic — the maximum validation depth
available in this configuration. Linux `xhci_hcd`/`pci-host-generic` stock-probe evidence on
the v7 model is collected by the witness boot (hours-scale simulation wall clock) and
archived alongside when complete.

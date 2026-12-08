# G6LC PCI Express root complex + endpoint subsystem architecture

`g6lc_pcie` is the first-party LibreCore PCIe subsystem in `corev_apu/pcie/`. Top-level map:
`architecture/pcie/README.md`. Requirement sources: `pcie-root-complex.md` and
`pcie-endpoint.md` in this directory — those remain the intent documents; this file is the
binding engineering contract for the leaf implementation. Milestone 1 is leaf-level RTL with
directed self-checking testbenches capped by a root-complex↔endpoint loopback composition over
the simulation serial seam. SoC integration is **implemented** in the hyp8 witness testharness
(address decode, PLIC injection, DMA mastering) with the contract below; the earlier reserved
multi-rule aperture plan was simplified to one contiguous window per host during integration.

## 1. Licensing and dependency boundary

All RTL in `corev_apu/pcie/` is original tier-R LibreCore RTL
(`CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial`), testbenches tier T (MIT). Implementation
references are publicly documented semantics: ECAM layout and configuration-space behavior (PCI
Firmware Specification, public), TLP/DLLP/ordered-set formats (described in public implementation
literature and vendor product documentation), MSI/MSI-X semantics, and BAR sizing protocol.
verilog-pcie (CERN-OHL-P), litepcie (BSD), QEMU's pcie host models and Linux driver code are
architectural references only, never copied — where behavior is ambiguous the arbiter is the
public semantic, never upstream code structure. SerDes/PHY hard macros are external
production-licensed seams; PCI-SIG implementer terms are a chip-production concern outside the
copyright cleanliness of this RTL. FPGA vendor integrated PCIe blocks (Xilinx XDMA class) remain
an alternative FPGA-instantiation path, not part of this subsystem.

## 2. Roles, both sharing one library

1. **Root complex (`g6lc_pcie_rc`)** — LibreCore enumerates endpoints. `pci-host-ecam-generic`
   compatibility is normative: the witness kernel carries `gen_pci_driver_init` built-in, so stock
   enumeration requires no kernel modification. ECAM window, 32-bit MMIO aperture, 64-bit
   prefetch aperture, INTx/MSI-to-PLIC propagation, and the mandatory address-check seam on all
   inbound endpoint-initiated DMA (the pcie-endpoint §7 requirement applies symmetrically: host
   DMA into the fabric must not bypass PMA/PMP).
2. **Endpoint (`g6lc_pcie_ep`)** — LibreCore is the CPU+AI plug-in card. Type-0 configuration
   space implementing the BAR layout of `pcie-endpoint.md` §4 verbatim: BAR0 64 KiB management,
   BAR2 1 MiB virtio window, BAR4 resizable 256 MB–4 GB bulk aperture. MSI/MSI-X generation per
   §6, power/capability-list skeleton per §5.

## 3. Speed × width matrix and check_cfg legality

| Gen | Signaling | Coding | Status in milestone 1 |
|---|---|---|---|
| 1 (2.5 GT/s) | 8b/10b | `g6lc_pcie_8b10b` | implementable — first admitted |
| 2 (5 GT/s) | 8b/10b | same codec | implementable — same digital path, rate is a PIPE parameter |
| 3 (8 GT/s) | 128b/130b + scrambler | `g6lc_pcie_128b130b` | codec leaf implemented; full-link validation gates admission |
| 4 (16 GT/s) | 128b/130b | same coding | deferred — equalization phases out of scope |

Lane widths `PcieLanes ∈ {x4, x8, x16}` are a striping/de-striping parameter of the same link
layer. 128 GT/s-class aggregate bandwidth is composition: Gen3 × x16 per link (128 GT/s) or
multiple host instances — exactly the net `NumPorts` precedent. `check_cfg` treats unvalidated
combinations as illegal rather than silently exposed. Gen1/Gen2 validation may land first; the
matrix is honest because admission is config-gated, not because all cells are validated at once.

## 4. Aperture map (implemented)

Per host controller h, in the free decode region above `0x5000_4000` (sub-4G) and above 4 GB:

```text
PCIE window[h]  0x6100_0000 + h*0x1000_0000  contiguous 256 MiB per host, one xbar rule:
                  low 16 MiB   ECAM (bus 0-255 x dev x fn x 4 KiB)
                  middle       32-bit MMIO aperture (bus addr = cpu - 0x6200_0000)
                  top 4 KiB    MSI doorbell write-target
```

Each host uses a single xbar target rule for its contiguous window — the integration simplified
the original multi-rule reservation because ECAM/aperture/MSI decode inside the subsystem. The
inbound (endpoint→fabric) direction passes through the mandatory address-check module before the
fabric master port; in the hyp8 witness testharness the xhci DMA master occupies xbar slave port 4
(port 2 is the AI/APU DMA join, port 3 net).

## 5. Interrupt map (implemented)

INTx virtualization: 4 lines per host. MSI/MSI-X: a memory-write decode window feeding a
message-signaled interrupt controller leaf (`g6lc_pcie_msi_irq`) that drives contiguous PLIC
sources per vector group — proposed PLIC allocation from the free band after net+USB. Wired-pin
simplicity per the root-complex outline is the default; MSI-to-PLIC is the scaling path.

## 6. TLP/DLL layer structure

- **Transaction layer**: `g6lc_pcie_tlp_tx/rx` — 3DW/4DW header assembly and parse for
  memory/IO/config/message/completion TLPs, tag management, completion timeout machinery,
  ordering rules (posted/non-posted/completion, relaxed-ordering attribute honored). Byte-enables
  and 4 KiB boundary rules enforced in formation; malformed-TLP and completion-error semantics
  per public behavior.
- **Data-link layer**: `g6lc_pcie_dll_tx/rx` — sequence numbering, LCRC32 append/check, ACK/NAK
  generation and consumption, flow-control credit init/update (P/NP/CPL × header/data per VC0).
  `g6lc_pcie_replay` — retry buffer with ACK/NAK-driven retransmission.
- **Physical layer digital core**: `g6lc_pcie_ltssm` — Detect/Polling/Config/L0/L0s/L1/Recovery
  digital sequencing against a behavioral PIPE partner (in-bench PHY reactor);
  `g6lc_pcie_lane_mux` — width-parameterized striping/de-striping and ordered-set deskew;
  `g6lc_pcie_8b10b_enc/dec` (Gen1/2), `g6lc_pcie_128b130b` + `g6lc_pcie_scramble` (Gen3/4,
  additive LFSR per public polynomial).

## 7. Configuration spaces and capability skeletons

- **RC**: ECAM decode implements the config-read/write routing protocol (Type-0 vs Type-1,
  bus-number forwarding across the root port). Root port implements a Type-1 header with the
  PCIe capability (root port class 06/04), the apertures as its memory windows, and a minimal
  capability list: PCIe cap, MSI cap slot, power-management cap presence. AER cap presence is
  reserved so deferred addition is not a driver-visible redesign.
- **EP**: Type-0 header (class 0xFF/0x00 vendor-device for the compute card), BAR0/BAR2/BAR4
  exactly per `pcie-endpoint.md` §4 — BAR0 64 KiB management + boot-critical virtio-mmio-class
  fallback, BAR2 1 MiB MSI-X virtio window, BAR4 resizable BAR announcing 256 MB with the resize
  capability toward 4 GB. MSI-X table in BAR space per §6 of the endpoint outline; the standard
  BAR sizing protocol (write-all-ones probe) is normative — stock Linux `pci` enumeration reads
  sizes from hardware, never from device-tree hints.

## 8. Module inventory (elaboration order)

- `g6lc_pcie_pkg` — TLP/DLLP/ordered-set formats, config offsets, LTSSM state encoding,
  flow-control constants, `g6lc_pcie_cfg_t` (PcieEn, PcieRcEn, PcieEpEn, PcieNumHosts, PcieGen,
  PcieLanes, packed per-host widths, PcieMsiXTableSize, aperture bases/sizes).
- Primitives: `g6lc_pcie_crc16` (ordered-set/link CRC), `g6lc_pcie_lcrc32` (TLP LCRC),
  `g6lc_pcie_8b10b_enc/dec`, `g6lc_pcie_128b130b`, `g6lc_pcie_scramble`.
- Link layer: `g6lc_pcie_dll_tx`, `g6lc_pcie_dll_rx`, `g6lc_pcie_replay`, `g6lc_pcie_ltssm`,
  `g6lc_pcie_lane_mux`.
- Transaction layer: `g6lc_pcie_tlp_tx`, `g6lc_pcie_tlp_rx`, `g6lc_pcie_cpl_mgmt` (tag lifecycle,
  completion matching, completion-timeout), `g6lc_pcie_cfg_space` (shared Type-0/Type-1 engine),
  `g6lc_pcie_msg` (INTx/PME/error message generation and reception).
- Role wrappers: `g6lc_pcie_rc` (ECAM decode, outbound address translation, inbound
  address-check + AXI master), `g6lc_pcie_ep` (config space + BAR decode + DMA engines).
- Bus interface: `g6lc_pcie_axi_host` (AXI→TLP for RC outbound; TLP→AXI for inbound),
  `g6lc_pcie_axi_dma` (EP DMA engines), `g6lc_pcie_msi_irq` (MSI-write decode → PLIC lines),
  `g6lc_pcie_pipe` (PIPE register/CDC seam outward).
- Simulation only: `g6lc_pcie_serial_loop` — behavioral link interconnect for the RC↔EP
  capstone, fenced with `translate_off` discipline (never an implicit silicon path).

## 8a. Host-port completion contract (as implemented, witness-validated)

The RC leaf terminates every host transaction with exactly one `host_rvalid_o` pulse.
Reads are non-posted: the response carries completion data, or — after the completion
timeout (3000 cycles, spec-mandated machinery) — the all-ones abort value that is the
architected "no device" indication. Writes are terminated with **posted semantics**:
the response fires when the TLP is emitted on the wire. MWr is genuinely posted in
PCIe; extending the same treatment to CfgWr0 is the documented leaf simplification —
a write completion would carry no data and, with the in-system serial seam tied off,
could never arrive anyway. The in-system consequence: no host transaction can ever
wedge the interconnect, which is the contract the AXI window bridge relies on. This
was witness-validated the hard way — the original leaf never answered writes at all,
freezing the cpu on the first ECAM config write (evidence:
`verif/devtools/usbpcie-witness/uart-pciebm-v4-writehang.evidence.txt`); the bench
coverage gap that masked it (`wrreg` never awaiting completion) is closed in
`tb_g6lc_pcie_rc_subsystem`.

## 9. Hardware invariants

Same uncore discipline as net/USB: async-assert/sync-deassert active-low reset;
`always_ff`/`always_comb` separation; PIPE clock domains documented with explicit CDC crossings;
`tc_sram`/`tc_clk_gating` at memory/gating boundaries; `test_en_i` threaded from the first leaf;
no speculative non-recoverable allocation; AXI ordering/RVWMO honored on all DMA paths.

## 10. Validation gates

Milestone 1: leaf benches in `verif/tb/pcie/` with one `PASS tb_g6lc_<name>` each, organized
primitive → link → transaction → role; **capstone `tb_g6lc_pcie_loopback`** — root complex and
endpoint composed over `g6lc_pcie_serial_loop` performing training, enumeration-class config
access, and a memory write→read round trip. Verilator lint of compositions zero-`%Error`;
`run-pcie-ci.sh` green with Icarus mandatory. System gates (later phase, recorded now):
`pci-host-ecam-generic` probe evidence in an OpenWrt hyp8 boot; endpoint class-driver binding;
DMA loopback evidence; INTx/MSI delivery evidence; **the address-check rejection test required
by pcie-endpoint §7** — a deliberate out-of-aperture DMA must be refused, with evidence. None of
these may be satisfied by mutation of canonical boot assets.

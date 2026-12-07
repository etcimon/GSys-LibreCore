# architecture/pcie — first-party PCIe root complex + endpoint subsystem

**Domain:** interconnect · **Location:** `corev_apu/pcie/` (RTL, tier R) ·
`verif/tb/pcie/` (leaf verification, tier T) · **Status:** leaf implementation in progress —
milestone 1 is leaf-level RTL with directed self-checking testbenches capped by a
root-complex↔endpoint loopback composition; SoC integration is a documented later phase.
Detailed subsystem contract: `architecture/uncore/g6lc-pcie-subsystem.md`. Role outlines this
supersedes-as-implementation (they remain the requirement sources):
`architecture/uncore/pcie-root-complex.md`, `architecture/uncore/pcie-endpoint.md`.

> ### Scaffold contract
> Nothing under `architecture/` is compiled. This README is the navigable top-level map; the binding
> engineering contract (TLP/DLL semantics, module inventory, speed×width matrix, validation gates)
> lives in `architecture/uncore/g6lc-pcie-subsystem.md`.

## 1. Intent

Implement PCI Express in original first-party SystemVerilog in **both** directions, sharing one
TLP/DLL/PHY-seam library exactly as the uncore outlines anticipate:

- **Root complex** — LibreCore enumerates endpoints (NVMe, NICs, GPUs): ECAM-generic host bridge,
  memory apertures, INTx/MSI-to-PLIC propagation, mandatory address-check seam on inbound DMA.
- **Endpoint** — LibreCore is the CPU+AI plug-in card: Type-0 config space with the
  BAR0/BAR2/BAR4 layout of `pcie-endpoint.md` §4, MSI/MSI-X generation, DMA engines.
- **Speed × width matrix** — `PcieGen ∈ {1,2,3,4}`, `PcieLanes ∈ {x4,x8,x16}` elaboration
  parameters; 128 GT/s-class aggregate bandwidth is Gen3×16 per link or multi-controller
  composition (an SoC concern, like net's `NumPorts`).
- **Stock-driver normativity**: `pci-host-ecam-generic` (present in the witness kernel as
  `gen_pci_driver_init`) must enumerate the root complex with no bespoke driver; endpoints then
  bind their stock class drivers (nvme, virtio-pci, …). No out-of-tree install is normative.

## 2. Licensing and dependency boundary

All RTL in `corev_apu/pcie/` is original tier-R LibreCore RTL. ECAM, configuration-space layout,
BAR sizing protocol, MSI/MSI-X semantics and TLP/DLLP formats are publicly documented through the
PCI Firmware specification and decades of public implementation literature; verilog-pcie, litepcie
and Linux driver code are architectural references only, never copied — the same discipline net/
applied to verilog-ethernet. The SerDes/PHY hard macro (and on FPGA the vendor integrated block as
an alternative instantiation path) is an external production-licensed seam: open RTL never provides
the SerDes, and PCI-SIG implementer terms are a chip-production concern outside this RTL's
copyright cleanliness.

## 3. Controller vs PHY split (decisive)

- **On-die (this subsystem):** transaction layer (TLP framing/ordering/completion management),
  data-link layer (ACK/NAK, replay, flow-control credits), LTSSM digital core, lane
  striping/de-striping for parameterized width, 8b/10b (Gen1/2) and 128b/130b plus scrambler
  (Gen3/4) coding, configuration spaces, ECAM decode, AXI bridges, interrupt machinery.
- **PHY/board:** PIPE-interface boundary outward — SerDes, equalization, reference clock, lane
  routing are hard IP and board decisions. Leaf benches use behavioral link partners over a
  simulation serial seam; that seam is an explicit composition parameter, never an implicit
  silicon path (the `LoopbackEn` discipline).

## 4. Module inventory (elaboration order)

| Layer | Modules | Function |
|---|---|---|
| pkg | `g6lc_pcie_pkg` | TLP/DLLP formats, config offsets, LTSSM states, credit constants |
| primitive | `g6lc_pcie_crc16/lcrc32`, `g6lc_pcie_8b10b_enc/dec`, `g6lc_pcie_128b130b`, `g6lc_pcie_scramble` | coding/checksum leaves |
| link layer | `g6lc_pcie_dll_tx/rx`, `g6lc_pcie_replay`, `g6lc_pcie_ltssm`, `g6lc_pcie_lane_mux` | ACK/NAK, credits, replay, training, width striping |
| transaction layer | `g6lc_pcie_tlp_tx/rx`, `g6lc_pcie_cpl_mgmt`, `g6lc_pcie_cfg_space`, `g6lc_pcie_msg` | TLP semantics, completions, config space, messages |
| role wrappers | `g6lc_pcie_rc`, `g6lc_pcie_ep` | root complex / endpoint composition |
| bus interface | `g6lc_pcie_axi_host`, `g6lc_pcie_axi_dma`, `g6lc_pcie_msi_irq`, `g6lc_pcie_pipe` | AXI bridges, MSI→PLIC gateway, PIPE seam |
| simulation only | `g6lc_pcie_serial_loop` | behavioral loopback/reactor (translate_off discipline) |

## 5. Configuration surface (reserved; integration phase)

`PcieEn`, `PcieRcEn`, `PcieEpEn`, `PcieNumHosts`, `PcieGen`, `PcieLanes`, packed per-host width
table, `PcieMsiXTableSize`, aperture bases/sizes — nested in `G6LCCfg` with `check_cfg` legality.
The unvalidated matrix cells (initially Gen3/4 pending 128b/130b validation, exactly the net
>10G pattern) are illegal rather than silently exposed. Address-map placement reserved in the
`0x6000_0000`+ free decode region: ECAM window + 32-bit MMIO aperture (≤256 MB/host) + 64-bit
prefetch aperture above 4G per host; see the subsystem contract.

## 6. Verification shape

`verif/tb/pcie/run-pcie-ci.sh` clones the net CI runner. Leaf ordering: primitive codecs → link
layer (credits/replay/LTSSM against scripted link partners) → transaction layer → role compositions
→ **capstone: root-complex↔endpoint loopback transfer** over the simulation serial seam. System-level
acceptance (later phase): `pci-host-ecam-generic` enumeration evidence in an OpenWrt hyp8 boot,
endpoint binding a stock class driver, DMA loopback, and the address-check rejection test required
by `pcie-endpoint.md` §7.

## 7. Honest scope notes

- Milestone 1 validates digital protocol semantics against behavioral link partners — not analog
  timing, equalization, or SerDes behavior. Same epistemic status as net's PCS leaves.
- AER beyond capability presence, hot-plug controller logic, SR-IOV, and Gen4 equalization phases
  are deferred; the capability-list layout reserves their presence so deferred addition is not a
  driver-visible redesign.
- Endpoint peer-to-peer and multi-card topology are host-root-complex properties, explicitly
  optimizations per `pcie-endpoint.md` §5 — not implemented here.

## Implementation status

Leaf-level RTL is complete and verified (`verif/tb/pcie/run-pcie-ci.sh`,
8/8): primitives, link layer, transaction layer, role leaves including the
RC<->EP loopback capstone, plus the integration milestone:

- `corev_apu/pcie/g6lc_pcie_rc_subsystem.sv` � host-controller integration
  top decoding the three-region window contract (ECAM / 32-bit aperture /
  MSI doorbell window), translating host requests into the rc leaf and
  raising PLIC-facing MSI lines. Bench `tb_g6lc_pcie_rc_subsystem`
  validates aperture round-trips through a looped-back endpoint, ECAM
  folding, and MSI vector raising.

Documented leaf-level simplifications: Cfg-vs-Mem TLP type selection in
the ECAM translation path, single MSI-gateway doorbell. Remaining
milestones: workspace SoC wiring (three xbar windows per host, DMA-master
reversal through reserved initiator port 2 with region checking, PLIC bump
to 64 sources), witness boot with `G6LC_PCIE_HOSTS` DTB nodes.

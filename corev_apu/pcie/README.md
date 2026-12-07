# corev_apu/pcie — native PCIe subsystem leaves

Leaf-level RTL for PCIe root-complex and endpoint roles (Gen1–4 width
matrix parameterization), implemented IP-clean from publicly documented
PCIe semantics. Binding contract: `architecture/uncore/g6lc-pcie-subsystem.md`;
rationale: `architecture/pcie/README.md`.

## Inventory

| leaf | role |
|---|---|
| g6lc_pcie_crc16 | DLLP CRC16 (poly coeff 0x100B, seed FFFF, complement + byte-bit-reverse placement) |
| g6lc_pcie_lcrc32 | TLP LCRC32 (0x04C11DB7, seed FFFFFFFF, same placement rules) |
| g6lc_pcie_8b10b_enc/dec | Gen1/2 coding (same public IBM code as USB3) |
| g6lc_pcie_scrambler | both-generation LFSR recurrences |
| g6lc_pcie_128b130b_enc/dec | Gen3/4 sync framing (01 data / 10 control) |
| g6lc_pcie_dll_tx/rx | sequence numbering, LCRC framing, ACK/NAK decisions |
| g6lc_pcie_replay | replay-buffer bookkeeping (cumulative ACK, NAK/timeout replay) |
| g6lc_pcie_ltssm | link training digital core |
| g6lc_pcie_lane_mux | xN byte striping |
| g6lc_pcie_tlp_tx/rx | TLP header format/parse |
| g6lc_pcie_cpl_mgmt | non-posted tag tracking, split completions, timeout |
| g6lc_pcie_cfg_space | type-0 config header, BAR sizing, MSI cap |
| g6lc_pcie_msg | MSI/message emission |
| g6lc_pcie_rc / g6lc_pcie_ep | role compositions |
| g6lc_pcie_axi_host | SoC-facing host bridge seam |
| g6lc_pcie_msi_irq | MSI doorbell → PLIC gateway |
| g6lc_pcie_pipe | PHY/PIPE seam inventory |

## Verification

`../../verif/tb/pcie/run-pcie-ci.sh` — 6/6 directed benches green including
the milestone capstone `tb_g6lc_pcie_loopback` (RC↔EP write/read round trip
over the simulation serial seam) and `tb_g6lc_pcie_roles` (AXI→RC→EP full
path plus MSI doorbell).

SerDes/analog PHY is never open RTL per the architecture contract; the PIPE
seam leaf defines the boundary signal inventory. Leaf-level CRC anchoring
note: PCIe CRC placement rules are implemented per the documented spec
rules; absolute wire-vector validation is a documented residual risk (no
public worked vectors), tracked in the architecture docs.

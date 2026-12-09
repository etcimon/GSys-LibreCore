# Close-out insertion templates — fill [[PLACEHOLDERS]] from uart-linuxprobe-v7.evidence.txt
# Apply to the END of architecture/uncore/g6lc-usb-subsystem.md §9 and
# architecture/uncore/g6lc-pcie-subsystem.md §10 when evidence is archived.

## USB subsystem §9 append (after the final paragraph):

### Linux stock-probe evidence (v7, boot [[BOOTTAG]])

The stock-probe system gate is closed. The witness kernel (Linux 6.6.93,
stock `xhci_hcd`/`xhci-plat` compiled in, zero custom patches) booted on the
v7 model with the rng-seeded USB/PCIe dtb and probed the hardware exactly as
on physical silicon. Archival evidence:
`verif/devtools/usbpcie-witness/uart-linuxprobe-v7.evidence.txt`, extracted
from the reassembled console stream by `extract_linux_probe_evidence.py`.
Decisive lines:

```
[[XHCI_PROBE_LINES]]
```

Campaign footnotes of record: the boot required the entropy fix documented in
`verif/devtools/boot-linux/README.md` (rng-seed + `random.trust_bootloader`,
zero other entropy sources in this dtb) and exposed a layout-sensitive
load-data-integrity defect in the v7 witness model (wrong data returned for
a read-only kernel address; rvfi-proven; full chain in
`verif/devtools/boot-linux/wl_boothang.txt`) — the successful layout dodges
the defect window. Enumeration depth is the documented maximum for this
configuration (roothub registration, no downstream device in the model).

## PCIe subsystem §10 append:

### Linux stock-probe evidence (v7, boot [[BOOTTAG]])

Same boot, same evidence file. `pci-host-generic` against the ecam window:

```
[[PCI_PROBE_LINES]]
```

The probe outcome lines above are the stock `pci-host-generic`/`pci-host-ecam-generic`
driver verdicts on unmodified upstream code — no shim, no patched driver.

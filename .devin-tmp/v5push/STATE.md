# usb/pcie completion state (checkpoint, v6 era)
- CRITICAL v5-era discovery: stock xhci_hcd probe FAILS with -ENODEV when xecp=0
  (kernel xhci_setup_port_arrays: "No Extended Capability registers"). v5 hardware
  has xecp=0 -> guaranteed probe failure. Fixed: implemented supported-protocol
  ext cap chain (usb2, all ports, xecp=0xC00) in g6lc_xhci_regs.sv, bench-covered,
  committed. This was REAL unimplemented design intent, not unreachable-conditional.
- v6 model building (pid 2194439): v5 tree + extcap regs overlay, sha a47f0bcbaa...
  build script /opt/testharness/runs/hyp8-usbpcie-witness-build-v6/build_v6.sh
  log at output/build-harness.log, done marker MODEL_BUILD_DONE
- when v6 completes: (1) relaunch usb bm witness (extcap-extended fw built via
  build_xhci_extcap_fw.py, tag fw-extcap-build) on v6 for USBWIT_EXTCAP_OK evidence
  (2) retire v5 linux boot (pid 2127127, guaranteed ENODEV negative control -
  kernel-source-certain) and launch fresh linux witness boot on v6 for stock
  driver evidence (3) pcie bm revalidation optional (v5 evidence valid, pcie rtl
  unchanged in v6)
- v5 linux boot negative control: will show xhci ENODEV at probe, hours out.
  pci-host-generic evidence from it still useful (independent of xhci).
- watcher pid 2185500 auto-captures pci/xhci lines from v5 boot into
  linux-driver-evidence.txt

# usb/pcie completion state (checkpoint)
- v5 model sha256 a0137245da2ae8194a972b8d4fc5dbf02e711fd005e8c9aca1538567240c2cb1
  at /opt/testharness/runs/hyp8-usbpcie-witness-build-v5/output/model/Variane_testharness
  carries: IMAN clear race fix + pcie host-port write completion fix. results.json written.
- v5 evidence COMPLETE + committed: uart-usbbm-v5-full-pass.evidence.txt (IMAN_CLEAR_OK,
  ring dma reconfirmed), uart-pciebm-v5-pass.evidence.txt (write termination, scan survived,
  MSI vec3). Both are the maximum in-system validation for the hardware.
- IN FLIGHT: PLIC interrupt-delivery validation. Witnesses extended with PLIC pending reads
  (usb bit17 = source17 per dtb interrupts=<17>; pcie msi vec3 -> source24 bit24, pending
  array at 0x0C001000). xhci bm file uses CRLF, pcie uses LF. Transport collapses backslashes
  in heredocs: use chr(92) construction. Rebuild running via py-runner tag bmfw2-rebuild
  (script .devin-tmp/v5push/rebuild_bm_fw2.py). After: relaunch both bm witnesses on v5 with
  launcher pattern from launch_v5witnesses.py (HYP8_INT_TAG=hyp8-usbpcie-witness-build-v5,
  HYP8_TOHOST=0, plusargs same). Expected new markers: USBWIT_PLIC_IRQ17_OK / PCIWIT_PLIC_MSI3_OK.
- linux fleet: witness-boot-v5 pid 2127127 (fw sha 40e178c16f...) booting on v5 for
  pci-host-generic + xhci_hcd stock driver evidence (both compiled in kernel, usbprobe
  kernels blacklist them, witness-boot does NOT). witness-boot v4 pid 1761276 at kernel
  ~1.2s on PRE-FIX hw - pci config writes may wedge it (negative evidence experiment).
  usbprobe2 pid 1891278 on v4 (superseded but harmless). smoke non-regression continues.
- transport: rsync absent, tar crashes; use proxy py-runner with --data payloads for pushes.
  repo corev_apu != build source: model builds from build-platform/workspace/hyp/... tree;
  propagate rtl edits there manually (already done + committed for both fixes).
- fw build: /opt/testharness/smt2pkg/netboot-usbbm/build_fw.sh (usb, payload /tmp/xhci_bm.bin)
  build_fw_pciebm.sh (payload /tmp/pcie_bm.bin). compile: riscv-none-elf-gcc -O2
  -mcmodel=medany -march=rv64imafdc_zicsr_zifencei -mabi=lp64 -nostdlib -nostartfiles
  -T baremetal.ld. xpack toolchain at /opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3

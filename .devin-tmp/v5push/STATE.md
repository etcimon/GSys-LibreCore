# usb/pcie completion state (checkpoint, v7 FINAL era) - read this first after compaction
## critical path: ONLY boot-v7 Linux evidence remains
- boot-v7 RUNNING (pid 2234421): /opt/testharness/runs/hyp8-netwitness-boot-v7/output/
  v7 FINAL conformant hardware (model sha 5da0ba30973b4d709d9eae09b5ff91e52e0ad21599d1b57214d08806b3007412)
  +max-cycles=800000000 confirmed. uart.txt capture working. opensbi boot in progress at ~6M cycles.
  PCI/xhci probe evidence estimated ~100-130M cycles = 6-18h wall clock.
  evidence auto-archiver: evwatch_v7.py running, captures pci|xhci|usb lines from BOTH
  uart.txt and run-hyp8.log into output/linux-driver-evidence.txt (dedupe at archive time).
  EXPECTED: xhci_hcd probe should SUCCEED (extcap chain conformant; kernel 6.6.93
  xhci_add_in_port accepts major<=0x02 as usb2 rhub, ours is exactly 0x02).
  pci-host-generic scan of empty bus completes clean (validated pattern on v5).
## everything else COMPLETE and archived
- v7 bm matrix FULL PASS archived: verif/devtools/usbpcie-witness/uart-usbbm-v7-pass.evidence.txt
  EXTCAP_DW0 0x02000002 (spec conformant), ring dma, plic irq17, iman clear - all green.
- rtl final: corev_apu/usb/g6lc_xhci_regs.sv DW0=32'h0200_0002. 15/15 usb + 8/8 pcie benches green.
  all committed. fo4 workspace copy propagated.
- v6 evidence also archived (uart-usbbm-v6-pass.evidence.txt) - pre-encoding-fix but structurally valid.
## fleet
- running: boot-v7 (critical), net-4p-traced-repro pid 1551921 (separate tangent, ~250M/300M cycles)
- dead/retired: usbbm-v6, usbbm-v7 (done), boot-v6, witness-boot-v5 (hit legacy 40M cycle cap -
  NOT a hang; negative control abandoned as redundant since kernel source analysis is definitive)
## if boot-v7 evidence shows xhci probe success + pci scan clean -> goal COMPLETE:
final steps then: archive linux-driver-evidence.txt locally, update architecture doc witness
section with v7 results, final commit, update_goal complete.
## transport/infra reminders
- proxy py-runner w/ chr(0) instead of backslash-zero, no backslash escapes in transported code
- verilator: fork's verilator_bin direct + VERILATOR_ROOT=<pgo>/share/verilator
- model builds: stage_build_v7.py pattern (clone prior tree cp -al, overlay payload, nohup build)

## CRITICAL UPDATE (kernel rebuild era)
- witness kernel LACKS CONFIG_USB_XHCI_PLATFORM (binary string scan proof: xhci-plat
  match table entries generic-xhci/xhci-platform/marvell/brcm all absent; xhci core
  present via xhci-hcd description string). boot-v7 xhci platform probe can NEVER bind -
  its only remaining value is pci-host-generic evidence (driver confirmed present).
- usbprobe kernels also lack the glue. NO existing kernel asset can probe the usb node.
- kernel rebuild in flight: linux-6.6.93 (exact witness version) extracted at
  /opt/testharness/kbuild/linux-6.6.93. baremetal riscv-none-elf-ld CANNOT -shared (vdso
  unbuildable) -> bootlin riscv64-lp64d musl toolchain downloading to
  /opt/testharness/kbuild/bootlin-riscv64.tar.xz (was 72MB in flight).
- continuation script READY: .devin-tmp/v5push/kernel_pipeline2.py - run it via
  proxy py mode. it extracts toolchain, mrproper+defconfig+enables (USB_XHCI_PLATFORM,
  PCI_HOST_GENERIC etc), builds Image j10, scans for generic-xhci presence, substitutes
  into adapted fw2 build script (hash pin removed) at /opt/testharness/runs/hyp8-usbpcie-fwplat,
  builds firmware with G6LC_USB_CTRLS=1 G6LC_PCIE_HOSTS=1. then LAUNCH on v7 model:
  same run_hyp8_witness.py pattern, HYP8_INT_TAG=hyp8-usbpcie-witness-build-v7,
  elf=/opt/testharness/runs/hyp8-usbpcie-fwplat/output/build-linux-scalar/platform/generic/firmware/fw_payload.elf
  use tag hyp8-netwitness-bootplat-v7. lean kernel+no initramfs should reach probe in
  FAR fewer cycles than the 63MB witness payload.
- firmware build pipeline details: payload embedded raw at 0x80200000, FW_PAYLOAD_OFFSET=0x200000,
  FW_PAYLOAD_FDT_ADDR=0x88000000, opensbi generic platform w/ patches, dtb auto-generated
  with usb@60000000 + pcie@61000000 nodes when env flags set.
- net tangent note: repro crossed 300M window, [ptw-err] signatures visible in trace window.
  separate favor item, NOT usb/pcie goal scope - only pursue if idle.
## decision logic for completion
once bootplat-v7 uart shows xhci probe lines (expect: xhci_hcd, xHCI Host Controller,
hub N-0:1.0 USB hub found / 4 ports detected) AND pci scan lines -> archive evidence,
final doc update, update_goal complete. if probe FAILS -> read exact error, treat as new
in-system defect evidence (the process working as intended) and fix.

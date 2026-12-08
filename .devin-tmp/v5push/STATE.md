# usb/pcie completion state (checkpoint, v6 era) - read this first after compaction
## critical path
- v6 model build RUNNING (pid 2194439): /opt/testharness/runs/hyp8-usbpcie-witness-build-v6/
  log output/build-harness.log, completion marker MODEL_BUILD_DONE. in PGO phase 2 compile.
  v6 = v5 tree + xhci ext-cap fix (sha a47f0bcbaa...). pcie unchanged from v5.
- autolaunch watcher RUNNING (tag v6-autolaunch, script .devin-tmp/v5push/autolaunch_v6.py):
  on MODEL_BUILD_DONE auto-launches (a) usbbm-v6 bm witness w/ extcap firmware
  (fw sha fcdd7c790ddbef45, fw1cpu-usbbm) (b) boot-v6 linux witness boot (same fw as
  witness-boot-v5: /opt/testharness/runs/hyp8-usbpcie-fw2/output/build-linux-scalar/
  platform/generic/firmware/fw_payload.elf sha 40e178c16f714c5c17872d27fb874614721e3f958b1e033962aa919b15f4c437)
  HYP8_INT_TAG=hyp8-usbpcie-witness-build-v6. VERIFY watcher actually fires when build completes!
- expected evidence: USBWIT_EXTCAP_OK + full usb matrix re-pass on v6 (minutes after boot).
  linux boot: xhci_hcd probe should now SUCCEED (hours out).
## key facts
- xECP probe blocker: kernel xhci_setup_port_arrays returns -ENODEV if hccparams1.xecp=0.
  fixed: usb2 protocol cap at +0x3000, xecp=0xC00. commits in repo. 15/15 usb benches green.
  attach bench PASS on extcap rtl (tag attachci-v6rtl).
- v5 linux boot (pid 2127127) still running as negative control: will show xhci ENODEV
  at probe ~6-12h out; pci-host evidence valid for final hw (pcie unchanged). watcher pid
  2185500 auto-captures to linux-driver-evidence.txt in its output dir.
- bm witness boot: opensbi fw_payload, entry 0x80200000, uart 0x10000000, xhci 0x60000000,
  pcie window 0x61000000, scratch 0x81000000, plic pending 0x0C001000. usb irq = plic src 17,
  pcie msi vec3 = src 24. baremetal.ld + compile: xpack riscv gcc -O2 -mcmodel=medany
  -march=rv64imafdc_zicsr_zifencei -nostdlib -T baremetal.ld. fw build scripts in
  /opt/testharness/smt2pkg/netboot-usbbm/ (build_fw.sh usb, build_fw_pciebm.sh pcie).
- witness launcher pattern: .devin-tmp/v5push/relaunch_bm_v5.py + autolaunch_v6.py
- verilator: use verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo/bin/verilator_bin DIRECTLY
  with VERILATOR_ROOT=<pgo>/share/verilator (env pins broken plain v5.008 otherwise)
- transport: proxy py-runner w/ --data payloads. tar crashes, rsync absent. crlf files:
  xhci_baremetal.c + regs leaf are CRLF, most others LF. use chr(92) for backslashes in
  heredoc-transported strings.
## done
- v5 era fully validated+committed: ring dma, iman fix, pcie write fix, plic delivery both
  subsystems, dtb extraction triangulated, simplification audit closed (items 2-4+6 final
  limitations). all evidence in verif/devtools/usbpcie-witness/*.evidence.txt
## remaining
- v6 evidence (above), net tangent trace analysis (repro ~246M/300M but possibly stalled -
  check pid 1551921), then final completion assessment

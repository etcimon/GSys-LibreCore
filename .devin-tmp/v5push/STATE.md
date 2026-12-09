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

## bootplat-v7 decisive run (timeout root-caused, replacement running)
- bootplat-v7 first attempt DEAD: pid 2365269 exited at exactly 40,000,013 cycles with
  `tohost = 2147483647`. Root cause is NOT the autolaunch watcher and NOT the C++
  `+max-cycles` parser: `rvfi_tracer.sv` has an independent `$value$plusargs("time_out")`
  default of 40,000,000. The old launch passed only `+max-cycles=800000000`, so the RVFI
  timeout fired first. Old artifacts retained under `hyp8-netwitness-bootplat-v7`.
- `verif/regress/remote/run_hyp8_witness.py` fixed locally: `HYP8_MAX_CYCLES` now also
  emits `+time_out=<budget>` by default; `HYP8_TIME_OUT` or explicit `+time_out=` in
  `HYP8_PLUSARGS` can override. Unit test: `verif/regress/remote/test_run_hyp8_witness.py`
  (3/3 PASS in WSL).
- Positive control `hyp8-witness-timeout-control-launch` (`HYP8_TIME_OUT=100000`,
  `HYP8_MAX_CYCLES=800000000`) exited at exactly 100013 cycles with the same
  `tohost=2147483647` signature. This confirms the tracer timeout mechanism and
  validates `HYP8_TIME_OUT` end-to-end; it is a control artifact, not a boot failure.
- Replacement launched through proxy py (`hyp8-launch-bootplat-toutfix-r1`, rc=0):
  tag `hyp8-netwitness-bootplat-v7-toutfix-r1`, pid 2858038, model sha
  5da0ba30973b4d709d9eae09b5ff91e52e0ad21599d1b57214d08806b3007412,
  ELF sha 371e6e07262d2032a2002468a55c0705f118329e872bd5b73e26c244df70d48d.
  argv confirms BOTH `+max-cycles=800000000` and `+time_out=800000000`; `+rvfi_notrace`
  and `+core_notrace` are set, so trace files are intentionally empty/zero-length.
- Progress at ~2.3 min wall: ~1.8M cycles, still OpenSBI/low memory addresses. Expected
  40M crossover in roughly 50-60 min wall; do not call the fix verified until the run
  passes 40M without the `tohost=2147483647` tracer timeout.
- Evidence archiver `/tmp/evwatch_bootplat_toutfix.py` pid 2858051 appends pci/xhci/usb/hub
  lines incrementally to `output/linux-driver-evidence.txt` and writes one ARCHIVER_DONE
  after a final banner.
- Remote command transport: prefer the sanctioned `testharness_proxy.py py` path from WSL;
  base64 remains the fallback for manual SSH because heredoc/escapes mangle otherwise.


## BOOT EVIDENCE STATUS (updated 13:28)
- ACTIVE RUN: hyp8-netwitness-bootplat-v7-toutfix-r1, pid 2858038, launched externally (user/parallel session) with CORRECT config, adopted as evidence vehicle.
  argv: +max-cycles=800000000 +time_out=800000000 +core_notrace +rvfi_notrace — model v7 5da0ba30, elf fwplat 371e6e07.
- CRITICAL TRAP SOLVED: rvfi_tracer.sv SIM_FINISH (+time_out plusarg) defaults to 40000000 and force-kills ANY boot at 40M cycles with spurious "(tohost = 0x7fffffff)" verdict, independent of +max-cycles. All three prior boots (v5, boot-v7, bootplat-v7) died to this. Repo master run_hyp8_witness.py already injects +time_out={budget}; the stale remote copy in pciebm/scripts did not.
- RVFI tracing costs ~half the sim rate: 1.3GB dasm per 40M cycles. With +rvfi_notrace rate is ~19.2K cyc/sec vs ~8-9K traced.
- OpenSBI output complete at 2627 uart bytes (MEDELEG is final line) ~20-24M cycles; kernel handoff done; kernel output expected next. Probe evidence ETA 1.8-3.2h from ~27M cycles.
- Evidence archiver: /tmp/evwatch_toutfix.py pid 2907599 captures pci/xhci/usb/hub lines into output/linux-driver-evidence.txt, writes SIM_EXITED on death.
- DUPLICATE LAUNCH HAZARD: rsh retry loops re-executed the non-idempotent launcher spawning 12+ duplicate sims; all killed. Never re-execute launchers in retry loops.
- bm witness evidence complete on v7 (usb+pcie matrices archived, committed).
- Net tangent: repro in/ past 300M trace window; separate.

## TIMELINE CALIBRATION (corrected)
- boot-v7 (witness kernel) at 40M-cycle death had only reached "percpu: Embedded" (~mm_init) — 20M post-handoff cycles barely enter early kernel init. Kernel boot in this sim is glacial: memory-bound ipc 0.15-0.3.
- printk timestamps are all [ 0.000000] until clocksource registration (late) — useless for early calibration.
- toutfix expectation: console registration (first uart output) plausibly 80-150M cycles; driver-probe evidence 120-250M cycles = 2-4.5h wall at ~15K/sec. NOT a wedge — the silent-console window is just long.
- wedge criterion: retirement increments stalling (currently ~+303K/2M cycles steady) or no output by ~200M cycles.
- boot-v7 uart proof: all lines [ 0.000000], final line "percpu: Embedded 17 pages/cpu" at 40M.

## RNG-FIXED DECISIVE BOOT (2026-12-09 ~19:36 UTC-ish, current era)
- Root cause hypothesis (documented in verif/devtools/boot-linux/README.md): CRNG-starvation
  livelock - kernel executes deep but never prints because entropy init blocks the boot.
  Remedy: random.trust_bootloader=on bootarg + DTB /chosen/rng-seed (witness-era dtbs had it).
- fwout-rng2 build: linux-scalar only, hvc kernel payload (sha 137db8b8), dtb 2703 bytes with
  64-byte rng-seed + bootargs "console=ttyS0,115200 console=hvc0 earlycon=sbi maxcpus=1 nokaslr
  rdinit=/init loglevel=7 random.trust_bootloader=on". Compile-time embedded (SAFE - unlike the
  deprecated /tmp/fw_rng.elf in-place patch which overflowed into rodata).
- elf sha 2d069ed05f09d1cb9ad3fc41b0e04fc5e82619745f027b64 staged at
  /opt/testharness/runs/hyp8-usbpcie-fwplat-rng/output/fw_payload.elf
- LAUNCHED: tag hyp8-netwitness-bootplat-v7-rng, pid 3472261, same v7 model sha 5da0ba30,
  argv +max-cycles=800000000 +time_out=800000000 +rvfi_notrace +core_notrace +smt_progress
  +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats
- watcher pid 3472432 (evwatch_universal.py on the run output dir)
- stale sims pid 3307242 (hvc) + 2858038 (toutfix) TERMINATED - oracle value exhausted, compute reclaimed
- VALIDATION CRITERION: kernel printk output within ~5M cycles of handoff (~25M cycles total)
  proves the CRNG root cause. Full boot log + xhci/pci probe lines = goal evidence.
  Silence again = hypothesis wrong, back to forensics (but bootargs/console/dtb all verified).
- builder script local: .devin-tmp/rsh/build_rngfw.py (remote-copy adaption of build_boot_firmware.py)

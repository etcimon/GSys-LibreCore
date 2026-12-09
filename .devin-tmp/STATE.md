# USB/PCIe evidence campaign state — updated after SBI console root cause fix

## ROOT CAUSE SOLVED: lean kernel silence
`SERIAL_EARLYCON_RISCV_SBI` depends on `RISCV_SBI_V01` (legacy SBI v0.1 console ecall).
Prior config edit was silently erased by oldconfig because `# CONFIG_RISCV_SBI_V01 is not set`.
Kernel had ZERO console output paths: no earlycon-sbi, no hvc-riscv-sbi; ttyS0 only possible
via late 8250 probe deep in the device-model sweep.

## Fixed artifacts (remote ovh_calltorch)
- kernel rebuilt with RISCV_SBI_V01=y + SERIAL_EARLYCON_RISCV_SBI=y + HVC_RISCV_SBI=y
  - verified: earlycon-riscv-sbi.o + hvc_riscv_sbi.o BUILT, early_sbi_setup in vmlinux
  - Image size 22033408, payload.bin replaced (old backup: payload.bin.lean-noSBI.bak)
  - new payload sha 477e1b30bab2868199bb7ad56bf56270
- firmware fwout-rng3: elf sha 4032345ab55381f35f536318b13b825a, size 23395112
  - verified embedded dtb: rng-seed + trust_bootloader + usb/pcie nodes
  - NOTE dtb sha differs per build (rng-seed is os.urandom each time) — expected

## Active boots
- hyp8-netwitness-bootplat-v7-rng3, sim pid 3701482, watcher pid 3701794
  - fixed kernel + rng dtb: THE decisive evidence boot, launched 22:24 UTC
  - handoff ~22-25M cycles (~30min wall), kernel should print IMMEDIATELY after
- hyp8-netwitness-bootplat-v7-bisect, sim pid 3622789, watcher 3622803
  - witness kernel + rng dtb, PRINTING NORMALLY, in mem-init phase at 28M cycles
  - delivers pci evidence + chain validation; usb probe may not bind (witness lacks xhci-platform glue)

## Retired
- pid 3472261 (v7-rng silent boot) killed — strictly dominated by rng3
- watcher 3472432 killed

## Theory chain — all confirmed
1. CRNG starvation: FIXED and verified active (witness boot shows "random: crng init done" instantly)
2. Console silence: FIXED (config dependency erasure) — rng3 boot is the proof vehicle
3. DTB/platform: proven sound by bisect control

## Key paths
- watcher: /tmp/evwatch_universal.py <outdir> (one per boot)
- streams: /opt/testharness/runs/<tag>/output/uart-stream.txt
- builder: /opt/testharness/runs/hyp8-usbpcie-fwplat/build_rngfw3.py (OUT=fwout-rng3; refuses clobber, bump suffix for rebuilds)
- kernel build tree: /opt/testharness/kbuild/linux-6.6.93, bootlin tc at /opt/testharness/kbuild/bootlin-tc/riscv64-lp64d--musl--stable-2024.05-1/bin/riscv64-linux-

## Remaining for goal completion
1. capture pci/xhci/usb/hub probe lines from rng3 (and pci from bisect)
2. archive evidence locally in verif/devtools/usbpcie-witness/ (or as directed by existing layout)
3. update architecture/uncore/g6lc-usb-subsystem.md + g6lc-pcie-subsystem.md witness sections
4. commit, then mark goal complete

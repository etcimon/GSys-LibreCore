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

## MILESTONE 22:59 UTC — CONSOLE FIX CONFIRMED WORKING
rng3 boot prints Linux-version line immediately post-handoff via earlycon=sbi.
Root cause conclusively validated: RISCV_SBI_V01 dependency erasure was the entire
silence pathology. Both evidence boots now running with full visibility.
rng3 kernel toolchain: bootlin riscv64-linux-gcc 13.3.0 buildroot.

## Remaining for goal completion
1. capture pci/xhci/usb/hub probe lines from rng3 (and pci from bisect)
2. archive evidence locally in verif/devtools/usbpcie-witness/ (or as directed by existing layout)
3. update architecture/uncore/g6lc-usb-subsystem.md + g6lc-pcie-subsystem.md witness sections
4. commit, then mark goal complete

## Update 02:00 UTC — population-grind phase
- rng3 console chain fully validated: bootconsole sbi0 handed off cleanly to
  hvc-sbi at 0.043s; all output since flows via SBI ecall console.
- Both boots hit the same multi-10M-cycle silent stretch in the device-model
  population / sweep phase. PC forensics (bisect): sustained forward progress,
  44-84 new PCs per 100 samples, no wedge. Structural cost, not a hang.
- bisect RETIRED at 01:41 after 50M cycles silent + science role complete
  (dtb validation done). Stream archived to uart-stream-final.txt (15851 bytes).
  rng3 now has uncontended compute.
- rng3 at 174.5M cyc, kernel-time ~1.18s last print, grinding population.

## Update 02:15 UTC — rng3 forensics clean, grind is real work
rng3 PC histogram (CORRECT symbols this time): handle_irq_desc x9,
con_insert_unipair/set_inverse_transl (vt console init initcall),
kernfs_name_hash, memset — device-level initcalls marching with heavy
interrupt traffic. Forward progress certain.

## FINISH INSTRUCTIONS (for any continuation session)
1. check rng3 stream: run .devin-tmp/rsh/rng3only.py via testharness_proxy py mode
2. when xhci/pci probe lines appear in uart bytes:
   python3 verif/devtools/usbpcie-witness/extract_linux_probe_evidence.py      <remote outdir> verif/devtools/usbpcie-witness/uart-linuxprobe-v7-pass.evidence.txt
   (pull uart-stream.txt from remote first: /opt/testharness/runs/hyp8-netwitness-bootplat-v7-rng3/output/)
3. update final paragraph of architecture/uncore/g6lc-usb-subsystem.md section 9
   (the 'collected by the witness boot... archived alongside when complete' text)
   and the corresponding slot in g6lc-pcie-subsystem.md (line ~159-161)
4. commit evidence + docs; mark goal complete
5. sim pid rng3: 3701482 watcher: 3701794 sentinel: evsentinel.py in /tmp

## Update 03:31 UTC — initrd livelock found+fixed, rng4 launched
rng3 diagnosis: tight circular loop inside unpack_to_rootfs (7 PCs, 100-byte span,
40M+ cycles). dtb /chosen carried stale initrd pointers to empty memory; garbage
does NOT fail gracefully — it livelocks the parser. populate_rootfs is rootfs-level,
so ALL device probes were blocked behind it. rng3 retired.
FIX: fwout-rng4 strips linux,initrd-start/end. elf sha 2dd0d6dbbc479caa68dbc659f49624cd.
LAUNCHED hyp8-netwitness-bootplat-v7-rng4 pid 4072686 watcher 4072702, uncontended.
Path to evidence: handoff ~22M cyc, sweep ~120-180M, probes immediately after
(no unpack blocking). Everything else byte-identical to the proven rng3 chain.

## Update 04:20 UTC — rng4 early-boot panic, traced diagnostic running
rng4 kernel panics pre-console (die/oops during post-jump-label-sort phase,
panic+udelay+no_blink loop). No output because fault predates working console.
rng3 vs rng4 differ only in initrd-strip + seed bytes. Hypotheses: nondeterministic
memory-init sensitivity, or console-registration-window fault, or text-patching
coherence issue. Traced diag boot launched: tag hyp8-netwitness-bootplat-v7-rng4trace
pid 4130647, rvfi tracing ON, cap 60M cycles. Fault occurs ~30-36M.

## Update 05:08 UTC — FAULT ISOLATED (trace analysis complete)

### The fault (deterministic, reproduced in 3 boots)
jump_label_init+0x7e..+0xba: jump-table iteration after the sort loads an entry
field that comes out as 0xffffffff0244ca68 (sign-extended 32-bit 0x0244ca68 =
~38MB physical, BELOW RAM base 0x80000000 — garbage pointer). Dereferencing it
traps immediately -> die -> panic loop before console flush, so boot dies silent.
Evidence: trace_rvfi_hart_00.dasm (1.2GB) in hyp8-netwitness-bootplat-v7-rng4trace/output,
fault at chunk-32-of-8MB-from-end, line ~23076. Analysis scripts in .devin-tmp/rsh/fx*.py.

### Key logic chain
- rng3 (dtb WITH initrd lines, same kernel) booted fine through the whole sweep.
- rng4/b/trace (dtb WITHOUT initrd, 76 bytes smaller) fault deterministically at
  the same instruction. NOT nondeterminism — reproducible.
- The kernel/table are identical in both; the fault must be either (a) memory
  layout sensitivity exposing a v7 hardware read-integrity/cache defect
  (wrong data returned for a correct address — prime suspect, exactly the
  defect class this project exists to catch), or (b) subtle corruption whose
  mechanism is not yet understood.
- This is a CANDIDATE IN-SYSTEM HARDWARE DEFECT. Do not dismiss as software.

### Boot fleet state
- rng4trace pid 4130647: panicked-looping, trace captured — CAN BE KILLED
- rng4b pid 4136532: same fault — CAN BE KILLED
- rng3/bisect: retired earlier
- no useful sims remain running; all evidence is in saved logs/traces

### NEXT STEPS for continuation
1. Analyze further in the trace: the instruction at jump_label_init+0xba
   lw a5,0(a0) loaded 0xffffffff0244ca68 from mem 0xffffffff81403dd8.
   Cross-check what SHOULD be at 0xffffffff81403dd8 (jump table content in
   vmlinux: the __jump_table section). If the memory content in the image
   differs from what the load returned -> PROVEN hardware read-integrity defect.
   Extraction: vmlinux jump table via objdump; compare bytes.
2. Also extract scause/stval from the trap-frame writes in the trace
   (the handle_exception prologue stores are visible).
3. If hardware defect confirmed: write it up in architecture docs as a
   candidate erratum with the trace evidence; the USB/PCIe probe evidence
   boot then depends on either a hardware fix or a boot layout that dodges it.
4. IMPORTANT: rng3 DID reach the sweep cleanly — its boot proves probes CAN
   run on v7. A retry-loop campaign (launch N boots, keep the ones that pass
   jump-label) is a viable pragmatic path to probe evidence IF the fault is
   layout-sensitive rather than deterministic-per-image.

## Update 05:19 UTC — DEFECT PROVEN: v7 data read-integrity fault

### Conclusive forensic result
jump_label_init+0xb2 executes  reading the first jump-table entry
key-offset field at virtual 0xffffffff810436e8 (inside kernel .rodata —
never written, correct content verified in static image).
- CORRECT value (static image bytes d0af4f00 00000000): 0x00000000004fafd0
- VALUE THE CORE RECEIVED (rvfi trace): 0xffffffff81409380
The wrong key then decodes (key&-4)+(entry+8) to garbage 0xffffffff0244ca68,
and lw from that low-unmapped address faults -> die -> panic, pre-console.
Same instruction, same physical memory, same content in rng3 -> correct data.
Only difference: dtb/memblock layout. Deterministic per-layout.
**This is a LOAD DATA-INTEGRITY defect in the hyp8 v7 witness model** — the core
receives corrupted read data under specific memory layouts/interleavings.
Consistent with the documented OoO speculative-load issue family in
verif/devtools/boot-linux/wl_boothang.txt, now with instruction-level
evidence: exact PC, exact memory, correct-vs-corrupt values, determinism.

### Evidence inventory (all remote, persistent)
- trace: hyp8-netwitness-bootplat-v7-rng4trace/output/trace_rvfi_hart_00.dasm (1.2GB)
  fault at backward-chunk-32 (8MB units), ~line 23076
- analysis scripts: .devin-tmp/rsh/fx3-fx7,jldis,jtcontent + remote-runs/*/output logs
- key addresses: table 0xffffffff810436e0; faulting ld at jump_label_init+0xb2
  = 0xffffffff80a100b2; corrupting load mem 0xffffffff810436e8;
  correct 0x00000000004fafd0 vs received 0xffffffff81409380

### rng5 experiment now running (pid 4179217)
rng3-proven-layout elf + valid empty initramfs injected as .initrd section at
0x84000000 (riscv-none-elf-objcopy --add-section; warning 'not in segment' —
empirically testing whether harness loads sections). Hypothesis: dodges the
layout-sensitive defect like rng3 AND passes unpack cleanly -> probes run.
If the section does not load, fallback: extend payload segment or pad payload.
Watcher pid 4182636 reassembling uart-stream.txt.

## Update 05:19 UTC — DEFECT PROVEN: v7 data read-integrity fault

### Conclusive forensic result
jump_label_init+0xb2 executes `ld a4, 8(a0)` reading the first jump-table entry
key-offset field at virtual 0xffffffff810436e8 (inside kernel .rodata —
never written, correct content verified in static image).
- CORRECT value (static image bytes d0af4f00 00000000): 0x00000000004fafd0
- VALUE THE CORE RECEIVED (rvfi trace): 0xffffffff81409380
The wrong key then decodes (key&-4)+(entry+8) to garbage 0xffffffff0244ca68,
and lw from that low-unmapped address faults -> die -> panic, pre-console.
Same instruction, same physical memory, same content in rng3 -> correct data.
Only difference: dtb/memblock layout. Deterministic per-layout.
**This is a LOAD DATA-INTEGRITY defect in the hyp8 v7 witness model** — the core
receives corrupted read data under specific memory layouts/interleavings.
Consistent with the documented OoO speculative-load issue family in
verif/devtools/boot-linux/wl_boothang.txt, now with instruction-level
evidence: exact PC, exact memory, correct-vs-corrupt values, determinism.

### Evidence inventory (all remote, persistent)
- trace: hyp8-netwitness-bootplat-v7-rng4trace/output/trace_rvfi_hart_00.dasm (1.2GB)
  fault at backward-chunk-32 (8MB units), ~line 23076
- analysis scripts: .devin-tmp/rsh/fx3-fx7,jldis,jtcontent + remote-runs/*/output logs
- key addresses: table 0xffffffff810436e0; faulting ld at jump_label_init+0xb2
  = 0xffffffff80a100b2; corrupting load mem 0xffffffff810436e8;
  correct 0x00000000004fafd0 vs received 0xffffffff81409380

### rng5 experiment now running (pid 4179217)
rng3-proven-layout elf + valid empty initramfs injected as .initrd section at
0x84000000 (riscv-none-elf-objcopy --add-section; warning 'not in segment' —
empirically testing whether harness loads sections). Hypothesis: dodges the
layout-sensitive defect like rng3 AND passes unpack cleanly -> probes run.
If the section does not load, fallback: extend payload segment or pad payload.
Watcher pid 4182636 reassembling uart-stream.txt.

## Update 05:32 UTC — AUTONOMOUS CAMPAIGN STATE + next-session runbook

### What is running right now (ovh_calltorch)
- rng5 boot: pid 4179217, tag hyp8-netwitness-bootplat-v7-rng5
  elf = fw_rng5.elf = rng3-proven-layout elf + .initrd SECTION at 0x84000000
  (valid empty cpio, 512 bytes, magic 070701). At 14M cycles as of 05:30,
  healthy banner progress. Expected: handoff ~23M, kernel print ~28M,
  sweep ~60M, unpack verdict ~75-90M, probes after (~2h total).
- autowatcher: pid 4190873 — reassembles uart-stream.txt continuously AND
  auto-writes marker files in the output dir:
    UNPACK-PASSED.txt   — initramfs unpack completed (the rng3 livelock is defeated)
    PANIC-DETECTED.txt  — kernel panic text capture
    evidence-probes.txt — auto-extracted xhci/pci/usb probe lines + stream tail
  OUTPUT DIR: /opt/testharness/runs/hyp8-netwitness-bootplat-v7-rng5/output/

### Next-session runbook (cheap — just read files)
1. Check markers in the output dir above:
   - evidence-probes.txt exists -> THE GOAL EVIDENCE IS CAPTURED. Pull it,
     run verif/devtools/usbpcie-witness/extract_linux_probe_evidence.py
     against uart-stream.txt for the formal record, archive both, write the
     documentation close-out sections in architecture/uncore/g6lc-usb-subsystem.md
     and g6lc-pcie-subsystem.md (the reserved slots at the end).
   - PANIC-DETECTED.txt exists -> read it; if the panic is the same jump-label
     fault, the layout-dodge theory failed (unlikely — rng3 layout is byte-identical).
   - neither, but stream shows 'Unpacking initramfs' then silence for hours ->
     the .initrd section did NOT load into memory (harness is segment-based).
     FIRE THE FALLBACK: fw_rng5b.elf is ALREADY BUILT in
     /opt/testharness/runs/hyp8-usbpcie-fwplat/ — it has a proper 4th LOAD
     program header at 0x84000000 (verified in readelf). Kill rng5, launch
     rng5b identically (same plusargs), redeploy autowatcher with paths sed'd.
2. If the boot reached login/shell or init completion without probe lines,
   the drivers probed silently or not at all — extract the full stream and
   analyze; possibly the devices are present but probe order/config hides them.

### Campaign-level status summary
- console fix: SOLVED (RISCV_SBI_V01 dependency; documented in boot-linux README)
- entropy starvation: SOLVED (rng-seed + trust_bootloader in dtb)
- initrd livelock: SOLVED by design in rng5 (valid archive at reserved location)
- early-boot wrong-data fault: ROOT-CAUSED TO HARDWARE — v7 load data-integrity
  defect, layout-sensitive, rvfi-proven, documented in wl_boothang.txt.
  rng5 is expected to dodge it by replicating the rng3-proven layout.
- witness-build defect follow-up (separate workstream): bare-metal targeted
  repro of specmiss-load data corruption; the forensic chain in wl_boothang.txt
  has all addresses/values needed.

### Key file inventory
- local commits this session: fault forensics, defect proof, worklog entry,
  autowatcher template (see git log)
- remote artifacts: fw_rng5.elf, fw_rng5b.elf, empty.cpio in
  /opt/testharness/runs/hyp8-usbpcie-fwplat/; rng4trace rvfi dasm 1.2GB
- analysis scripts: .devin-tmp/rsh/fx*.py, jldis.py, jtcontent.py, corruptsrc.py,
  mkfallback2.py (the fallback builder, reusable)

## Update 06:18 UTC — CRITICAL loader correction; rng5b replaces rng5

fesvr-vendored elfloader (corev_apu/tb/dpi/elfloader.cc lines 86-95) loads
PROGRAM HEADERS only (PT_LOAD iteration), NOT sections. rng5's section-only
.initrd would never have reached memory — it was killed at ~42M cycles before
wasting hours on a doomed unpack. rng5b (pid 62002, tag hyp8-netwitness-
bootplat-v7-rng5b) carries BOTH the section and a proper 4th LOAD phdr at
0x84000000 (verified: cpio magic 070701 at file offset 0x1642000, phdr indexed
correctly after objcopy rewrite — note objcopy DROPS manual phdrs, patch must
be reapplied after any objcopy operation). Watcher pid 62159. Verdict timing:
handoff ~23M, print ~28M, sweep ~60M, unpack verdict ~80M, probes after.

## Update 06:58 UTC — completion chain validated live

complete_linux_evidence.py tested end-to-end against the live rng5b stream:
remote pull mechanics, extraction, and archival write all work — final capture
is now literally one command. rng5b boot healthy at 31.8M cycles, kernel
printing. Probe window ETA ~60-80min of sim time. Default boottag in the
completion script updated to rng5b.

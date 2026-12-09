# boot-linux — Linux boot-flow debug automation

Tooling from the campaigns that made Linux boot reliably on the hyp8 RTL
sim: the iqkill and sfence boot-blocker series, the entropy pathology
investigation, boot-phase cost analysis, and kmsg/UART extraction.

## Most useful files

- `watch_iqkill_boot.py`, `watch_boot_live.py`, `manage_iqkill_fasttime.py`
  — the boot-watcher pattern: poll a running sim's cycprog records,
  histogram `last_pc` values, and classify boot phase vs livelock. The
  `pc-histogram` technique: resolve `ffffffff80xxxxxx` kernel PCs against
  the witness vmlinux (`nm -n` + bisect) to name the hot functions.
- `nonrandom_function_progress.py` — entropy-pathology discriminator:
  zero random-function samples in the histogram proves the rng-seed fix is
  active; a monolithic `__get_random_u32_below` grind proves the livelock.
- `analyze_iqkill_r68.py`, `auto_validate_*.py` — autonomous validation
  loops for boot fix candidates.
- `read_initramfs_state_remote.py` — read back initramfs state from a
  running sim.

## usb/pcie evidence-campaign tooling (2026-12)

Promoted from `.devin-tmp` after the hyp8 usb/pcie Linux-driver evidence
campaign. Categorized by coverage; ordered by usefulness within each.

### Evidence capture (coverage: output visibility — the highest-value category)

- `evwatch_universal.py` — reassembling uart evidence watcher. **The hyp8
  testbench logs uart output byte-per-line as `[uart] X` tags in
  run-hyp8.log** — contiguous printk lines never appear in the raw log, so
  grep-based evidence capture against the log is structurally blind, and the
  static `uart.txt` file is not live. This watcher reassembles the byte
  stream into `uart-stream.txt` and scans reassembled lines for evidence
  patterns. Deploy one per evidence boot:
  `setsid nohup python3 evwatch_universal.py <run-output-dir> &`
  Duplicated instances corrupt the stream with N-fold repetition — see the
  dedup hazard below.

### Firmware/DTB surgery (coverage: evidence-vehicle construction)

- `patch_fw_dtb.py` — patch the embedded FDT of a `fw_payload.elf` in place:
  bootargs replacement, rng-seed injection. This is how the CRNG-livelock
  remedy (`random.trust_bootloader=on` + `/chosen/rng-seed`) gets into an
  already-built firmware without an opensbi rebuild cycle. Also the escape
  hatch when a built dtb carries a dead console setting (the
  `earlycon=sbi`-without-SBI-console-config trap: the param parses but the
  driver is absent, so the kernel is silent until the probed console — if
  the sweep never completes, forever).

- `build_rngfw.py` � rng-fixed firmware builder. Builds linux-scalar
  fw_payload.elf with the CRNG remedy integrated at the dts source level
  (rng-seed byte string + `random.trust_bootloader=on` bootarg), compiled in
  by the opensbi build system so the embedded dtb is correctly sized.
  **Never patch the embedded dtb in place to grow it**: the FDT region in
  these fw_payload images is followed by opensbi rodata after only a few
  bytes of padding, so a grown dtb silently overwrites adjacent strings �
  the `/tmp/fw_rng.elf` artifact produced exactly this corruption and must
  never be booted. The builder also injects the usb/xhci + pcie host nodes
  and takes the kernel payload from the usbpcie-fwplat staging area.

### Transport/remote execution (coverage: reliable remote ops)

- `rsh_remote.py` — base64-transport wrapper around `testharness_proxy.py`
  shell execution. Eliminates the quoting/`$`-expansion corruption of inline
  heredocs through the proxy. Usage: write the remote script to a file,
  `python rsh_remote.py script.sh`.

## Operational hazards (hard-won, read before launching anything)

- **Transport-retry duplication**: proxy transport retries can re-execute
  non-idempotent remote scripts. Launch scripts MUST be idempotent, and
  fleet counts must be verified after every launch
  (`ps aux | grep [V]ariane | grep <tag>`); keep the witness.json pid, kill
  the rest. Duplicate sims in one output dir also corrupt uart.txt interleave.
- **The `+time_out` trap** (fixed in 79e3ef4bf): `rvfi_tracer.sv` force-
  terminates at `SIM_FINISH` (default exactly 40M cycles) independently of
  `+max-cycles` — every long boot must carry `+time_out` matching its budget.
- **RVFI tracing cost**: full tracing writes ~1.3GB dasm per 40M cycles and
  halves sim throughput (~8-9K vs ~19K cycles/sec). Long evidence boots use
  `+rvfi_notrace`; windowed tracing (separate diagnostic boot) is the way to
  get instruction-level visibility on a budget.
- **Silent-boot discrimination**: kernel executing deep (PC histogram) with
  zero uart output and zero uart register accesses means console engagement
  failure, not a wedge — check in order: earlycon driver presence in config,
  bootargs delivery, CRNG livelock (below), then console probe reachability.
- **Kconfig dependency erasure** (cost multiple sessions): editing `.config`
  directly does NOT survive dependency resolution -- `make olddefconfig`/
  oldconfig silently drops any symbol whose deps are off. Concrete case:
  `SERIAL_EARLYCON_RISCV_SBI` and `HVC_RISCV_SBI` both depend on
  `RISCV_SBI_V01` (they emit the legacy v0.1 CONSOLE_PUTCHAR/GETCHAR ecalls).
  With `# CONFIG_RISCV_SBI_V01 is not set` the two console symbols read back
  `=y` in the hand-edited .config yet the objects never compile and the
  kernel links with zero SBI console paths -- total output silence with an
  otherwise perfect dtb/bootargs/printk config. Verification is never the
  .config text; it is the object files: check
  `drivers/tty/serial/earlycon-riscv-sbi.o` / `drivers/tty/hvc/hvc_riscv_sbi.o`
  exist and `early_sbi_setup` is in `nm vmlinux` BEFORE building firmware.
  Minimum console set for hyp8 evidence boots: `CONFIG_RISCV_SBI_V01=y`
  `CONFIG_SERIAL_EARLYCON_RISCV_SBI=y` `CONFIG_HVC_RISCV_SBI=y`
  (plus the 8250 stack for ttyS0).
- **uart access forensics**: `[uart-axi-ar]`/`[uart-rd]` log lines record
  uart register reads; exactly N=200 identical-position reads across boots
  are OpenSBI's banner phase. Zero post-handoff reads = kernel never touches
  the uart = software-side engagement failure (the hardware mmio32 dword
  path is baremetal-proven).

- **Stale initrd-pointer livelock**: a dtb `/chosen` carrying
  `linux,initrd-start/end` at memory with no valid initramfs does NOT
  fail gracefully in general -- garbage or zero contents can livelock
  `unpack_to_rootfs` in a tight circular parse loop (observed: 7 unique
  PCs in a 100-byte span for 40M+ cycles). Because `populate_rootfs` is
  a rootfs-level initcall, EVERY device-level probe is blocked behind
  it -- the boot looks healthy (interrupts firing, forward PCs inside
  the function) yet the driver sweep never runs. Evidence boots must
  strip initrd properties from `/chosen` unless a real initramfs is
  placed at the pointed region.
## Boot-cost knowledge

- The OpenWrt witness kernel reaches userspace in ~100M RTL cycles with
  the full initcall patch set, much slower without; netprobe-era minimal
  kernels completed entire probe sequences in ~27.5M cycles.
- Post-SMP-boot the dominant cost is kernfs/sysfs device-model population
  (kernfs_name_hash/link_sibling/idr_get_free), not initcalls — it is not
  blacklistable; budget for it.
- `random.trust_bootloader=on` + DTB `/chosen/rng-seed` is the deterministic
  resolution for the CRNG-starvation livelock (SLUB_TINY freelist
  randomization spinning in `__get_random_u32_below`).

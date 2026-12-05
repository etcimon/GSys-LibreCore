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

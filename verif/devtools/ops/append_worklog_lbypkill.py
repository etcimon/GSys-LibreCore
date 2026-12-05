from pathlib import Path
p=Path('/mnt/e/cva6/build-platform/workspace/hyp/hyp_redesign_core_8fo4/analysis/implementation-log.md')
text=p.read_text(errors='replace')
entry='''

## freeze-6 — decisive zicclsm cancelled-split evidence; bypass sb_live kill propagation experiment (lead, 2026-11-30)

- **Freeze shape**: sfencefix boots reproducibly stop retiring at cycle ≈55.82M with the commit head at the prologue store of `pc=ffffffff8065f62e`; `lsu_bypass` is full (`cnt=4`) with head store `tid=6`, `slm=0`; the memory system is idle; the store unit is IDLE and ready. This is not memory backpressure.
- **Decisive window evidence** (`hyp8-bootwitness-sfencefix-freezetrace`): the final bypass sequence is `55,820,861 insert tid6 STORE`, then `tid9 STORE`, `tid11 LOAD`, `tid25 LOAD`; no pop follows. The head store is a wrong-path `sd` at `pc=ffffffff80657e48` (`insn=08b2b423`, operands `rs1=0x403 + imm=0x88 -> vaddr=0x48b`), allocated as `tid=6 gen=452086` at cycle `55,820,849` and commit-dropped one cycle later by the mispredict redirect to `ffffffff8065f62c`. Because `0x48b` is an unaligned doubleword address, the zicclsm splitter owns the store as a two-beat wrapping access.
- **Root cause**: `store_unit` correctly consumes/drops a cancelled store without a writeback. If that store is zicclsm-split, `g6lc_zicclsm` enters a beat-wait state and waits forever for a completion that cannot arrive; the bypass pop is suppressed, so the dead split store pins the ordered bypass head and all younger memory traffic. `lsu_bypass` already sticky-marks cancelled entries in `is_speculative_load_miss`, but only while the transient `cancelled_mask` still names the TID. Here the store was commit-dropped before it reached the bypass, so the mask no longer named it and the trace shows `slm=0` forever.
- **Experiment `lbypkill`**: `lsu_bypass` now also treats `!sb_live_i[tid]` as dead-owner evidence when forming the sticky kill mark. This covers exactly the commit-drop-to-bypass-insertion window while remaining before any possible TID reuse; correct-path memory instructions cannot commit before completion, so live entries are not false-positive. `load_store_unit` passes the already-existing `sb_live_i` mask through. No zicclsm beat ordering or store-unit semantics change.
- **Validation so far**: isolated `tb_g6lc_lsq_bypass` probe confirms an `sb_live`-low head becomes sticky-marked (`[byp-cancel] sb_live-low head sticky-marked tid=40`). Integration build `hyp8-integ-poshead-lbypkill` is in progress; directed regression and an 80M-cycle lean-DT boot witness are queued by `.devin-tmp/auto_validate_lbypkill.py`.
'''
if 'freeze-6 — decisive zicclsm cancelled-split evidence' not in text:
    p.write_text(text.rstrip()+entry+'\n')
    print('appended')
else:
    print('already present')

# Hyp8 APU: intrinsic scaling after cuts Q/R/S

At four port groups and the default memory-model latency, doubling pixel
pipes **slowed the opaque draw at all three widths** with full records.
Omitting unused fragment coordinates reversed the result at every width.
With eight groups the limiting resource changes again: blend still spends
most of its time draining outputs, and the small-triangle workload leaves
most pixel owners lightly loaded. Do not use a single speedup factor for
`RastPipes`.

**Correctness status:** The eight [pre-repair AXI failures](#pre-repair-eight-protocol-violations),
the [shader lane/residency and Venus geometry contract](#p0-shader-lane-indexing-residency-and-venus-geometry),
and the [vertex-cache window alignment](#p1-vertex-cache-window-and-draw-populated-slot-mask)
now pass their directed Hyp8 regressions.
The raster controls passed even before the fixes: that bench uses a shader
stub, a separate memory model, and `VtxCacheEntries=0`, so it cannot validate
the AXI implementation, shader throughput, vertex-cache SRAM routing, Vulkan
scenes, scanout or FPS.

## Correctness gates

### Pre-repair: eight protocol violations

The observations and implementation descriptions in this subsection refer to the original RTL.

Remote `hyp8-qrs-d15bfb43c-owners1`, `output/ownership_probe.log`, Verilator
5.008, assertions enabled. The diagnostic counts violations and finishes;
process exit 0 means it ran, **not** that the contract passed. The archived
`scripts/ownership_probe.py` and `data/ownership_probe.tgz` contain the driver
and unmodified source closure. These are separate leaf tests, not a connected
SoC trace. Reset between cases. Counts are violations of checks, not eight
independent root causes.

| DUT and stimulus | Required | Observed | Failed checks |
| --- | --- | --- | ---: |
| `apmem`, one write, both channels ready together | AW/W accepts 1/1 | 1/1 at both depths | 0 |
| Same, AW ready first, both ready next cycle | 1/1 | 2/1 at both depths | 2 |
| Same, W ready first, both ready next cycle | 1/1 | 1/2 at both depths | 2 |
| `apmem`, stall port 1 AR, then request on port 0 | Hold 0x100 while stalled | 0x100 to 0x80 at both depths | 2 |
| `tdma`, stall B's AR, then present A's AR | Hold 0x100 while stalled | 0x100 to 0x80 | 1 |
| `tdma`, accept A0, A1; return A0; accept B0; return A1 | A sees A1, B does not | A valid 0, B valid 1, ready 1 | 1 |

- [Memory slice](../corev_apu/apu/g6lc_apu_apmem.sv): `Enable=SlotsEn=1`,
  `N=2`, `MemOutstPerPort=1` and `4`, carves disabled at the inputs. Submit
  one aligned, non-carve, single-beat write to port 0 at 0x80; count actual
  handshakes over two cycles starting with both valids high. `S_WR_ISS`
  and `qw_act_q` track partial acceptance, but the AXI drivers still assert
  the completed half. The [existing slave](../verif/tb/apu/tb_g6lc_apu_apmem.sv)
  deliberately accepts the pair together. Independently, `ar_win` recomputes
  lowest eligible port while `ARREADY=0`. Hold payload **and ID** from the
  first valid offer; suppress each accepted channel separately. A flush must
  not withdraw stalled AXI offers or discard a partially accepted write.
- [DMA join](../corev_apu/apu/g6lc_apu_tdma.sv): both masters ready for R,
  single-beat reads with ID 1. A issues 0x80 then 0x88. After the first RLAST,
  B issues 0x100. A's second return (data 0xa1) goes to B. The join locks
  only on acceptance and uses one busy bit per direction. Preserve stalled
  offers, account for W-before-AW, and retain the source through **all**
  outstanding responses, not just the first RLAST or B. Use a conservative
  serialized control before comparing counted ownership or ID remapping.
- Recheck with simultaneous issue/retire, different IDs, multi-beat traffic,
  independent backpressure, errors, flush and recovery. Scoreboard each
  accepted request through exactly one terminal response. With `RopWcEn`,
  [vgsys](../corev_apu/apu/g6lc_apu_vgsys.sv) has `8 + (P-1) + P` requesters:
  15 at four pipes, 23 at eight. Test both: the latter crosses `UseIdPool`
  (`N > 15`, 16 IDs per direction). Test channel 0 plus transfer DMA, then
  the 4-to-2 and 4-to-1 [system joins](../corev_apu/apu/g6lc_apu_sys.sv).
  Neither backing off to one outstanding per port nor adding external ports
  alone resolves all of these cases.

### P0: AXI ownership and Storamic

An offer sampled with VALID high belongs to its source until handshake.
[APMEM](../corev_apu/apu/g6lc_apu_apmem.sv) pins AR selection and reserves
pooled IDs on offer. AW and W stop independently once accepted. Either can
lead, including a burst whose WLAST precedes AW. An errored read beat returns
zero data. Flush can discard unoffered AXI requests, not stalled offers.
The [cluster](../corev_apu/apu/g6lc_apu_apmem_cluster.sv) drains buffered and
remaining write beats through the bound slice before discarding unissued
skid entries. Progress requires the producer to finish the burst and the
memory to make progress. There is no fixed flush latency.

[TDMA](../corev_apu/apu/g6lc_apu_tdma.sv) retains one source across both
directions, including gaps in W. AR minus accepted RLAST, AW minus B, and
WLAST minus B are separate credits (64 each). This keeps IDs unchanged at
the cost of blocking the peer until all offers and credits drain. A steady
stream from one master can starve its peer. Do not infer fair service or
new bandwidth from these checks.

Run the following targets with `bash verif/run-hyp8-apu.sh TARGET` inside
an isolated remote snapshot of the Hyp8 APU with its sibling core and
Storamic trees. Use distinct build directories per parameter set. Require
successful exit and explicit simulation PASS. The first four targets are
in the Hyp8 standard and full CI cohorts.

| Target | Directed evidence (Verilator 5.008, assertions on for simulations) |
| --- | --- |
| [axi-ownership](../verif/tb/apu/tb_g6lc_apu_axi_ownership.sv) | Original sequences, single FSM and two-port slots at depths 1/4, held offers across flush, fault data, W-first burst, R/B backpressure, simultaneous issue/retire, 65th read blocked then resumed |
| [tdma](../verif/tb/apu/tb_g6lc_apu_tdma.sv) | 4 cases, 11 checks, including disabled outputs and parked requester recovery |
| [tdma-tree](../verif/tb/apu/tb_g6lc_apu_tdma_tree.sv) | Channel 0 plus transfer traffic, 4:2 and 4:1 joins; 10 reads and 5 split writes per tree, reversed read IDs and stalled error B. Real arbiters with test masters, not the engines |
| [storamic](../verif/tb/apu/tb_g6lc_apu_storamic.sv) | Two-channel cluster (slice 0 exercised), TDMA, enabled bridge, gate and real AXI frontend; backend command responder modeled |
| [apmem](../verif/tb/apu/tb_g6lc_apu_apmem.sv) | 128 checks at default 8:1 (ports:depth), 130 at 15:2 and 290 at 23:4. The last crosses the 16-ID pool and tests lower-ID release during AR/AW stalls |
| [apmem-cluster](../verif/tb/apu/tb_g6lc_apu_apmem_cluster.sv) | 2,625 checks across 1/2/4 channels, including an eight-beat write flushed after four MP accepts, one AW, eight W, one B and data readback |
| `lint scalar 1` and `lint scalar 2` | Venus/DP elaborated with nonfatal width/unsigned warnings. XML confirms three system joins at 1, two at 2 and direct wires at 4 external ports |

Set `APU_APMEM_VLFLAGS` to `-GNP=15 -GMEMOUTST=2` or
`-GNP=23 -GMEMOUTST=4 -GSLV_DEPTH=32 -GSLV_RDLAT=40 -GSLV_WRLAT=96`
for the two larger slice runs. These are requester-count controls, not
whole four- or eight-pipe render tests.

**Storamic ordering.** Close the upstream gate first. A committed address
must reach the frontend before sealing its address admission, otherwise the
close can deadlock. A closed gate can still have an upstream request waiting;
`apu_paused_o` alone does not prove engine idle. The connected bench holds a
read across closure and interrupts a six-beat write after four MP accepts
with flush, pause and seal together **after** frontend AW acceptance. It
checks WLAST, backend addresses, data and tags, and observes two AW, seven W,
two B, two AR, two terminal R and four MP completions across the run.
Bridge policy acknowledgements 11 through 14 are separate from the frontend's
sequence epoch. With `SeqWidth=3`, sequence 0 is reused in epoch 1. An old
epoch, wrong reset generation, sequence, source, AXI ID or beat must each
raise a stale event without retiring the live read. Only its matching tag
completes it. This is not a reset-cycle or runtime-map test.

The [bridge](../corev_apu/apu/g6lc_apu_storamic_mem.sv) is listed in the
Venus file list, but the [harness](../corev_apu/tb/g6lc_testharness.sv)
routes the APU master to the DMA path, not through this bridge. Native
checkpoint producer accounting covers CPU, debug and VirtIO, not an
additional APU producer. SoC checkpoint integration remains open.

**Timing and synthesis.** Matched `sv-timing analyze --files-from
boards/venus-dp/venus-dp-83.f --all-modules` (ir-v7, delay-v51, 83 files,
no skips) substituted just the three baseline RTL files from `d15bfb43c`.
Module-local maxima in FO4: APMEM 37.00 to 37.00, cluster 23.00 to 23.00,
TDMA 7.75 to 10.50. The TDMA maximum moves from an output to a sequential
bundle. Grouped TDMA estimates rise from 24.75 to 29.50 under vgsys and
17.75 to 22.50 under sys_mc. These are structural estimates, not connected
STA. The tool's default 40-FO4 screen is not the 8-FO4 design goal. Check
credit updates, owner release and drain-to-ready in STA before scaling.

Yosys/slang `check -assert` and no-latch checks passed on enabled TDMA,
APMEM (4 ports, depth 4, SRAM off), cluster (2 ports, depth 2, 2 channels)
and four-stripe bridge. Cluster retained five `$mem_v2` cells. APMEM and
cluster reported 96 and 98 missing async-load warnings respectively (queue
temporaries, plus two SRAM read registers in the cluster). This is not
mapped area, power, scan or timing signoff. The protocol repair uses existing
configuration, clocks and resets; no ISA, DTS or Vulkan capability changes.

Remote evidence, prefix `hyp8-axi-d15bfb43c-` (same repaired RTL):

- `p0a1` stopped the Storamic build on constant lane/map comparisons.
  `p0b1` passed the memory matrix and three synth checks. Cluster synthesis
  hit the 4,000-iteration frontend limit on a 4,096-word SRAM. `p0b2` passed
  on the same source with `--unroll-limit=262144`, not smaller memories.
- `p0c1` passed ownership, TDMA, both trees, sequence renewal and both
  system lint targets; `p0c1-ports2` captured the selected XML hierarchies.
- `p0d1` stopped at the zero-sized vertex window comparison on the SRAM-free
  slice. `p0d2` passed the combined flush/pause test. The constant-comparison
  exceptions in [apu_axi.vlt](../verif/tb/apu/apu_axi.vlt) name exact lines.

Archive SHA-256:

    p0b1/b2  8ef1e977278f0ad8380317f7e3880693adb8ebccf0029f2b273782dabc67eb25
    p0c1     7b95cad8f0ff42a93e264b439bf99f85badcce571339683d148394ff2c6c9ee3
    p0d2     962d7a16656ed5d58d4cfc9744cfdecac1b64eefd2930f248969e309e304a008

Host quick Storamic passed 223 tests (WSL `storamic-ci --coverage quick`). Root
APU quick failed in the Venus model suite: four native CLI readiness timeouts
plus four teardown failures in 1,184 tests. The four affected tests passed
separately with Hyp8 fixtures and unchanged deadlines; that does not clear the
original failure. The aggregate platform verify was dry-run only. Full-system,
formal and FPS qualification remain open.

### P0: shader lane indexing, residency and Venus geometry

- **SIMT lane stride and masks.** [shwave](../corev_apu/apu/g6lc_apu_shwave.sv)
  now derives a single constant-shift `wave_base_w = 32'(wave_q) << $clog2(LAN)`
  for record addresses, helper-mask slicing, builtin invocation IDs, the
  non-power-of-two divider seed, and FS late-output completion; masks
  four-lane subgroup GE/GT/ballot/bitscan/clustered-rotate lanes via
  `SubgroupMask`; steps subgroup scan/reduce to `LAN - 1`; and zero-extends
  `vrob_bits8_w` for four-lane elaboration. Ordered fragment quads retain their
  four-at-a-time path.
- **Whole-launch admission and grid bounds.** `ent_fits_w` checks
  `1 <= ent_tot_w <= ShaderLanes * MaxWaves` before wave rounding/narrowing and
  rejects oversized compute or graphics launches in `W_ENT1` with
  `APU_SH_DONE_UNSUPPORTED` prior to register initialization or memory issue.
  `apu_sh_grid_valid` in [g6lc_apu_sh_pkg](../corev_apu/apu/include/g6lc_apu_sh_pkg.sv)
  rejects unrepresentable 32-bit compute grids (counts or `base + count > 65535`)
  in [shcluster](../corev_apu/apu/g6lc_apu_shcluster.sv),
  [shcore](../corev_apu/apu/g6lc_apu_shcore.sv) and
  [cmdexec](../corev_apu/apu/g6lc_apu_cmdexec.sv) before striping or 16-bit narrowing.
- **Truthful Venus device reporting and geometry guard.** The commit scanner
  enforces `[256, 256, 64]` and 256 total invocations. Narrower standalone
  shader configs remain valid leaf diagnostics (`apu_cfg_legal`), while
  `apu_venus_geometry_legal` in [g6lc_apu_cfg_pkg](../corev_apu/include/g6lc_apu_cfg_pkg.sv)
  and `$error` in [vgtop](../corev_apu/apu/g6lc_apu_vgtop.sv) restrict
  Vulkan 1.4 exposure (`VenusEn`) to 256-invocation geometries (`4x64`, `8x32`,
  `8x64`). [gen_vn_tables.py](../corev_apu/apu/tools/gen_vn_tables.py) interns
  four- and eight-lane ROM blocks separately and emits `apu_vn_profile(lanes)`
  in [g6lc_apu_vn_pkg](../corev_apu/apu/include/g6lc_apu_vn_pkg.sv), specializing
  words `375, 449, 450, 472, 669, 670` (`4` vs `8`) and `451, 671` (`64` vs `32`
  subgroups) at elaboration when `ShaderLanes` is threaded through
  `vgtop -> vnpump -> vnfront -> vnrep`. Analytical SKU Roofline projections stay
  labeled non-deployable where `lanes > 8` or residency `< 256`, and
  `audit_profile` rejects them before table emission.

Remote evidence (`ovh_calltorch`, Verilator 5.008, assertions enabled):

- `hyp8-sh-d15bfb43c-lane2` (`sh_lanes1.tgz` SHA-256
  `793ee083041e615aa530672b61f909a8b94b226cf124d0431a09ed9ed07e7193`):
  `4x8` passed 24 cases / 9,255 checks (`31->31` stores, `32->32`, `33->UNSUPPORTED`
  with 0 external requests, `5->5` with queued-grid backpressure); `4x64` passed
  49 cases / 18,695 checks; `8x32` passed 49 cases / 18,725 checks (`ulp=0`, `oum=0`).
- `hyp8-vn-51ed0d81` (`vn_geo1.tgz` SHA-256
  `51ed0d81c39300d55996c049dd39cc790433e2305d7789fd4917dbd4bc9ec288`) and
  `hyp8-vn-51ed0d81-fix1` (SHA-256
  `3d0cb52e83630b5a5947a447bc05187734f87653478d649d4af305423d01e0c7`):
  `cfg` passed 218 checks (`4x32` and `8x16` rejected for Venus; `4x64` and `8x32`
  accepted); `sh-residency` passed `4x8` (28 cases / 9,592 checks), `4x64`
  (61 / 20,026) and `8x64` (61 / 20,056) with `255->255`, `256->256`, `257`
  scanner `LOCALSIZE` fault, and graphics count rejection preserving work IDs;
  `vn-geometry` ([tb_g6lc_apu_vn_geometry](../verif/tb/apu/tb_g6lc_apu_vn_geometry.sv))
  passed `lanes=4` and `lanes=8` through the real `g6lc_apu_vnrep` engine across
  `SubgroupProperties`, `SubgroupSizeControlProperties`, `Vulkan11Properties`
  and `Vulkan13Properties`; `lint scalar 1` passed. Host `test_vn_vulkan14_pass.py`
  passed 10/10 tests.
- Full `g6lc_apu_shwave_fixture` Yosys lowering timed out inside `1.3 PROC_PRUNE`
  at both 300 s and 1,200 s for 4 and 8 lanes (inconclusive; no full-shwave
  synthesis claim). In `hyp8-vtx-51f3638d`, the extracted launch-admission cone
  (`g6lc_apu_admit_screen`, `synth -noabc; check -assert; no-latch`) passed in
  0.62 s / 0.59 s (2,138 / 2,157 cells for 4 / 8 lanes), and `read_slang --no-proc`
  frontend elaboration succeeded with 0 errors on `shwave_fixture` (73,185 /
  124,579 cells; pre-existing `tc_sram` async-load warnings only).

### P1: vertex-cache window and draw-populated slot mask

- **Shared 128 KiB scratch offset and 64 KiB boundary fix.**
  `apu_mp_vtx_base(scratch)` in [g6lc_apu_mp_pkg](../corev_apu/apu/include/g6lc_apu_mp_pkg.sv)
  places the vertex window after the full `APU_MP_RAST_SCRATCH_BYTES` (128 KiB)
  allocation (`APU_RAST_SCRATCH_BYTES` aliases the same constant), used by both
  [rast](../corev_apu/apu/g6lc_apu_rast.sv) and [vgsys](../corev_apu/apu/g6lc_apu_vgsys.sv).
  In [apmem](../corev_apu/apu/g6lc_apu_apmem.sv), `f_cl_ok` wraps `roff17` and
  `voff17` modulo 16 bits (`{1'b0, 16'(a[15:0] - base[15:0])}`) after the full
  64-bit window hit check so page-aligned allocations straddling a 64 KiB
  boundary (e.g. `0x1f000`) do not underflow the 17-bit burst-tail check.
- **Cold-slot suppression across reset and generation wrap.** Because `tc_sram`
  retains tags across reset while `vt_gen` restarts, [rast](../corev_apu/apu/g6lc_apu_rast.sv)
  tracks `vt_filled_q` per draw (cleared on reset and `APU_RAST_OP_DRAW`, set on
  word 19 of `S_VT_FL`). Unpopulated slots transition directly from `S_GA_IBX`
  to `S_VT_MISS` with zero tag-probe reads.

Remote evidence, tag `hyp8-vtx-51f3638d` (`vertex1.tgz`, 454 files, SHA-256
`51f3638d212682f827b065263b8cdc12d6998d9791b5825133a572f3d90eee67`):

- `vertex-window` ([tb_g6lc_apu_apmem_cluster](../verif/tb/apu/tb_g6lc_apu_apmem_cluster.sv))
  passed for `0` (2,637 checks) and `16/32/64` entries (2,689 checks each) at
  both `rec_base=0x10000` (`vtx_base=0x30000`) and relocated `rec_base=0x1f000`
  (`vtx_base=0x3f000`), verifying DRAM routing at `rec_base+0x10000`,
  `vtx_base-8` and `end_addr`, zero AXI traffic on channel-0 SRAM hits, legal
  penultimate two-beat reads, rejected cross-window bursts, and `vtx_en=0` fallback.
- `rast` ([tb_g6lc_apu_rast](../verif/tb/apu/tb_g6lc_apu_rast.sv)) passed all 97
  cases for `VtxCacheEntries=0` (70,817 checks; `vs=66, writes=0, reads=0`),
  `VtxCacheEntries=64` (70,817 checks; `vs=63, writes=1323, reads=63` despite
  three pre-seeded matching-generation stale tags), and decoupled geometry
  `VtxCacheEntries=16, RastPipes=2, MpPorts=2, GeomFeEn=1` (70,819 checks;
  `vs=63, writes=1323, reads=63`), plus cross-draw invalidation (`vs=3` per draw
  in case 45), `storamic` PASS, and `lint scalar 1` PASS.
- Enabled `g6lc_apu_apmem_cluster` Yosys synthesis (`N=2, MemOutstPerPort=2,
  MemChannels=2, VtxCacheEntries=64`) completed in 57.2 s with `check -assert`,
  zero latches, 3,432 cells, and 6 `$mem_v2` instances.
- Matched 83-file `sv-timing analyze --files-from boards/venus-dp/venus-dp-83.f
  --all-modules` (ir-v7, delay-v51, 0 skipped files) against the frozen post-AXI
  baseline (`verif/.build/shader-p0-timing/baseline.json` vs `vertex.json`):
  `shwave` moved from `40.00` to `39.00` FO4; `shcore` (`23.10`), `shcluster`
  (`24.50`), `vnrep` (`35.94`), `vnfront` (`38.75`), `vnpump` (`35.40`), `vgtop`
  (`24.50`), `vgsys` (`8.00`), `apmem` (`37.00`), `apmem_cluster` (`23.00`),
  `rast` (`38.00`), `rast_cluster` (`38.50`), `tdma` (`10.50`), and all 94
  cross-module paths were unchanged. Structural estimates only, not connected STA.

### Matched 83-module `< 20 FO4` execution-path & cross-module closure

All 26 modules previously at or above `20.00` FO4 and all 94 cross-module
port-bridged carry-over paths on [venus-dp-83.f](../boards/venus-dp/venus-dp-83.f)
were restructured across Waves 1–3 and verified against full functional
simulation:

- **Matched 83-file structural timing (`verif/.build/fo4-20/board-83-verified.json`,
  `sv-timing-core 0.1.0`, `ir=ir-v7`, `measurement=delay-v51`, `correction-v5`):**
  83 modules, 83 files parsed, 0 skipped files, 129 hierarchy instances, 3,122
  evaluated paths, **0 modules >= 20.00 FO4**, **0 paths >= 20.00 FO4**, and
  **0 cross-module carry-over paths** (`cross_module_path_count = 0`, down from
  94 in `cut-qrs.json`). Global worst path is `19.9700` FO4 (`g6lc_apu_vnfront`);
  highest modules: `vnfront` (`19.97`), `objmem` (`19.95`), `cmdexec` (`19.90`),
  `shwave` (`19.90`), `vnrep` (`19.90`), `shmod` (`19.90`), `vnpump` (`19.89`),
  `vndec` (`19.85`), `xfer` (`19.85`), `rast` (`19.80`), `apmem` (`19.65`),
  `vgctl` (`19.35`), `axi_lite` (`19.30`), `objpay` (`19.25`), `virtio_mmio`
  (`19.01`), `shcore` (`18.90`), `objtab` (`18.85`), `vqwalk` (`18.85`),
  `cmdrec` (`18.80`), `mathelper` (`18.57`), `alu64` (`18.54`), `tex_shared`
  (`18.30`), `dma_read` (`18.15`), `vgpages` (`18.05`), `dma_write` (`18.00`),
  `tess_unit` (`17.40`), `shwave_cf` (`17.16`), and `tdma` (`< 10.50`). These
  are structural `sv-timing` estimates, not connected physical STA sign-off.
- **Triage & functional corrections required during `< 20 FO4` closure:**
  - [shwave](../corev_apu/apu/g6lc_apu_shwave.sv): replaced generated-scope
    hierarchical reads (`g_ialu_pipe[l].*`) with module-scope unpacked arrays
    (`msb_v_q`, `pop_bv_q`, `rot_src_q`, `fcls32_q`, `fcls64_q`) for portable
    scalar/SMT2/MC/4-lane/8-lane elaboration, and fixed a truncated `16'd338`
    operand width in `W_SUBG`.
  - [shmod](../corev_apu/apu/g6lc_apu_shmod.sv): aligned `crow_b0_q`,
    `crow_lit_q`, and `crow_clr_q` staging one phase ahead of `co_we` in `S_CON`
    (`opc` `41,42,43,46,48,49,50`) so `OpConstant`, `OpSpecConstant`, and
    `OpConstantNull` latch into `crow_w_q` prior to constant-SRAM commit.
  - [rast](../corev_apu/apu/g6lc_apu_rast.sv): connected `ec_s2_q` / `ec_s3_q`
    and `S_PR_VF` 4-cycle warmup for varying-prefetch record bases across both
    `Pipe0` setup and `S_PR_WAIT` broadcast peers; restored exact `*255` (`u8`)
    and `*4095` (`u12`) clear-color shift-sub products (`clr_p32_q`, `clr_p36_q`);
    mapped `S_GA_CVT0` `ga_cls_q` to actual Vulkan `APU_RAST_VF_*` format IDs;
    excluded `S_FLUSH_FQ` from `GeomFeOnly` `fe_pix_st_w` idle remapping;
    replaced multi-cycle stale `cob_rec_q` with 0-cycle `cob_rec_w` plus
    2-stage `crec_ce_q`/`crec_ce16_q`/`crec_ceb_q`; collapsed `di_bpp_q` /
    `di_lane_q` destination-decode metadata to 1 flop stage; and synchronized
    `gen_stat.n_busy_q` with `st_cls_q`.
  - [tex_shared](../corev_apu/apu/g6lc_apu_tex_shared.sv) &
    [tb_g6lc_apu_tex_shared](../verif/tb/apu/tb_g6lc_apu_tex_shared.sv):
    registered replicated 16-bit slice owner flops (`own_rgba_oh_q`,
    `own_addr_oh_q`, `own_frsp_oh_q`) from `own_oh_q` while keeping 1-bit
    `sel_k` array indexing for Verilator 5.008 coroutine trigger inlining, and
    recorded `cap_cyc[c]` in `tb_g6lc_apu_tex_shared` so `fork/join` cycle
    writebacks survive Verilator 5.008 coroutine exit.
- **Remote & host verification (`hyp8-fo4-852e737a`, `snap.tgz` SHA-256
  `852e737a48ba707fee75878a45807ba67006f0cca6962eb08d7c4cf82f541499` on
  `ovh_calltorch` via `testharness_proxy.py`):**
  - Full-SoC Venus+DisplayPort Verilator lints: `scalar 1`, `scalar 2`,
    `scalar 4`, `smt2 1`, `mc 2`, and `rast-lint 4 2` — **PASS**.
  - Shader execution & residency: `sh-residency` `4x8` (`28` cases, `9,592`
    checks, `ulp=0, oum=0`), `4x64` (`61` cases, `20,026` checks, `ulp=0,
    oum=0`), `8x64` (`61` cases, `20,056` checks, `ulp=0, oum=0`), and full
    `shwave` corpus (`1,005` cases, `222,502` checks, `ulp1=52, ulp2=0,
    maxulp=1, ouw=36,060, oum=0`, including `isnan_isinf_1` `ulp=0`) — **PASS**.
  - Raster & multi-pipe scaling: `rast` `VtxCacheEntries=0` (`97` cases,
    `70,817` checks, `QSTAT 1350/576/41627/49582`), `VtxCacheEntries=64` (`97`
    cases, `70,817` checks, `vs=63, writes=1323, reads=63`), `fps 8 4` (`97`
    cases, `70,826` checks + 10/10 spatial/depth/fault/skip-coord workloads),
    and `fps 8 8` (`97` cases, `70,826` checks + 10/10 workloads) — **PASS**.
  - Leaf, memory, DMA, Storamic & DisplayPort benches: `cfg` (`218` checks),
    `ports`, `rcache`, `axi-ownership`, `storamic`, `tdma`, `tdma-tree`, `dp`
    (`5` cases, `50` checks), `vn-geometry` (`lanes=4,8`), `tex` (`7` cases,
    `69` checks), `tex-shared` (`6` cases, `72` checks, concurrent `c0=6,
    c1=5`), `vertex-window` (`0/16/32/64`: `2,637` + `3x 2,689` checks),
    `cmdexec` (`53` cases, `274` checks), `xfer` (`285` cases, `1,625` checks),
    `rop-wc` (`7` cases, `64` checks), and `apmem` (`128` checks) — **PASS**.
  - Focused `yosys-g6lc` (`read_slang`) synthesis & no-latch checks: 12 modules
    (`apmem_cluster`, `tdma`, `rop_wc`, `rop_blend` `22,243` cells, `tess_unit`,
    `alu64`, `shwave_cf`, `tex_shared`, `vndec`, `vnrep`, `vgpages`, `vgctl`)
    passed `synth -noabc; check -assert; select -assert-none t:$dlatch
    t:$_DLATCH_*` with 0 latches, and `read_slang --no-proc` elaborated
    `shwave`, `rast`, `shmod`, and `cmdexec` with 0 errors.
  - Host & platform gates: `stage_hyp8_apu.py --check` (`339` flists, `1,618`
    refs, `1,100` shader pairs), `gen_sh_opcodes.py --check`, `54` Python
    graphics/raster & Vulkan 1.4 profile/format tests (`0` findings),
    `storamic-ci --coverage quick`, `bunx tsc --noEmit`, and `bun test` (`305`
    pass, `1` skip, `0` fail) — **PASS**.

## Measured raster controls

`P:M` means `RastPipes:MpPorts`. M scales **both** ordinary apertures and
write-combiner apertures (M of each), not DRAM channels. The geometry front
end shares ordinary port 0 even at P=M. At 8:4 each pair `p,p+4` shares a
stripe in each family. Moving from 4:4 to 8:4 holds port count, not arbitration
or tile mapping, fixed. Moving from 8:4 to 8:8 holds pixel parallelism fixed.
Integrated `vgtop` sets M=P; 8:4 is a cluster diagnostic, not a preset.

Wall cycles from `SCALE.draw_cycles`, height 32, excluding initial clear.
Each cell is **keep / skip** `FragCoord`. L is the fixed response latency
setting of [tb_apu_mp_mem](../verif/tb/apu/tb_apu_mp_mem.sv), one outstanding
per port, 100% ready setting. Blend and depth include two draws. Batch is
one successful three-batch draw without fault injection. All 120 combinations
passed the bench checks, with all P pixel owners active.

| Width | L | Workload | 4:4 | 8:4 | 8:8 |
| ---: | ---: | --- | ---: | ---: | ---: |
| 32 | 1 | Opaque | 2835 / 2558 | 2925 / 2235 | 1725 / 1590 |
| 64 | 1 | Opaque | 5071 / 4510 | 5229 / 3897 | 2843 / 2566 |
| 128 | 1 | Opaque | 9543 / 8414 | 9837 / 7156 | 5079 / 4518 |
| 32 | 1 | Blend | 6183 / 5992 | 5296 / 4301 | 3503 / 3416 |
| 64 | 1 | Blend | 11559 / 11160 | 9495 / 7569 | 6191 / 6000 |
| 128 | 1 | Blend | 22311 / 21496 | 17939 / 14109 | 11567 / 11168 |
| 32 | 1 | Depth | 8535 / 7783 | 6239 / 5207 | 4799 / 4463 |
| 64 | 1 | Depth | 16039 / 14455 | 11405 / 9375 | 8551 / 7799 |
| 128 | 1 | Depth | 31047 / 27799 | 21737 / 17711 | 16055 / 14471 |
| 32 | 1 | Constant | 2540 / 2100 | 2234 / 1755 | 1532 / 1390 |
| 64 | 1 | Constant | 4572 / 3536 | 3922 / 2779 | 2548 / 2108 |
| 128 | 1 | Constant | 8636 / 6408 | 7298 / 4827 | 4580 / 3544 |
| 32 | 1 | Batch | 25966 / 22097 | 25864 / 21849 | 24848 / 21121 |
| 64 | 1 | Batch | 34900 / 30016 | 34795 / 29510 | 32664 / 28064 |
| 128 | 1 | Batch | 52012 / 44875 | 40911 / 34658 | 36504 / 31923 |
| 64 | 4 | Opaque | 10450 / 8704 | 8792 / 7078 | 5444 / 4536 |
| 64 | 4 | Blend | 19336 / 16666 | 15270 / 12162 | 10193 / 8843 |
| 64 | 4 | Depth | 23777 / 21508 | 19729 / 14815 | 12501 / 11364 |
| 64 | 4 | Constant | 7749 / 4922 | 7054 / 4398 | 4205 / 2874 |
| 64 | 4 | Batch | 67926 / 57187 | 65655 / 55245 | 62912 / 53011 |

Speedup = old cycles / new cycles at equal clock. Three consequences:

1. **Traffic changes the return on replication.** At L=1, 4:4 to 8:4 opaque
   gives 0.969x, 0.970x, 0.970x keeping coordinates and 1.145x, 1.157x,
   1.176x skipping them (widths 32/64/128). At width 128, 8:4 to 8:8 gives
   1.937x keeping and 1.584x skipping. Removing traffic and adding transport
   address overlapping costs. Do not multiply independently measured gains.
2. **Latency changes the ranking.** At width 64, L=4, even full-record opaque
   improves 1.189x from 4:4 to 8:4. At 8:8, skipping helps blend by 13.24%
   at L=4 versus 3.09% at L=1. This is a sensitivity test of both memory
   families together, not evidence of a particular DRAM latency.
3. **Work distribution matters.** At width 128, L=1, scaling 4:4 to 8:8
   yields 1.929x blend and 1.934x depth keeping coordinates, but only 1.425x
   batch. At width 64 the batch gain is just 1.068x. A larger viewport also
   changes which owners see the repeated triangles.

The separate 97-case corpus passed 70817 checks with equal QSTAT
`1350/576/41627/49582`: 389158, 403381 and 340060 wall cycles at 4:4, 8:4
and 8:8. This is not a skip-coordinate comparison. Width-64 fault recovery
also passed for both modes at all three topologies. Its `SCALE` includes
fault, clear and replay; never pair those counters with the initial
`BATCHES` time. At 8:8 the fault window counts 15032 fragment records, not
the 5968 of the isolated good draw.

## Where the cycles moved

At width 128 and L=1, every omitted coordinate removes two eight-byte
fragment input (FSI) beats, **16 bytes per produced fragment**. The byte
delta holds across all three widths; time savings do not scale by a fixed
percentage. `ROP_TRAFFIC.bytes` counts accepted write strobes on the combiner
ports, including private records, not external bytes or shader LSU reads.

| Workload | FSI fragments | FSI beats keep / skip | ROP bytes keep / skip |
| --- | ---: | ---: | ---: |
| Opaque | 4096 | 16384 / 8192 | 147456 / 81920 |
| Blend | 8192 | 32768 / 16384 | 294912 / 163840 |
| Depth | 8192 | 32768 / 16384 | 294912 / 163840 |
| Constant | 4096 | 8192 / 0 | 81920 / 16384 |
| Batch | 11152 | 44608 / 22304 | 398336 / 219904 |

Same conditions, **pixel pipe 0** except FE (producer id 8). `full` and
`bank` are `INTERP_WRITE` stalls; `bank` counts W0 holds only with coordinate
credit. `blocked` is just the `INTERP_WC` subset with valid but not ready.
`MP`, `FS wait` and `drain` are `DRAW_PIPE.mp_stall`, `fswait` and `drain`;
FE is `SCALE_PIPE.prim_block`. MP is draw-only, unlike `SCALE_PIPE.mp_block`
which can include clear. State, stall and background occupancies overlap;
**never add them to wall time**. FS wait is not shader execution time.

| Workload | P:M | Coord | full | bank | blocked | MP | FS wait | drain | FE |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Opaque | 8:4 | keep | 4528 | 0 | 2068 | 330 | 261 | 5707 | 0 |
| Opaque | 8:4 | skip | 2161 | 202 | 1047 | 560 | 436 | 5940 | 0 |
| Opaque | 8:8 | keep | 679 | 0 | 0 | 0 | 167 | 3162 | 0 |
| Opaque | 8:8 | skip | 0 | 498 | 0 | 0 | 245 | 3692 | 0 |
| Blend | 8:8 | keep | 3008 | 459 | 0 | 5 | 411 | 10032 | 0 |
| Blend | 8:8 | skip | 1168 | 2242 | 0 | 5 | 497 | 10199 | 0 |
| Depth | 8:8 | skip | 0 | 0 | 0 | 0 | 278 | 5396 | 0 |
| Constant | 8:4 | skip | 0 | 1130 | 0 | 1516 | 257 | 4076 | 0 |
| Batch | 8:8 | keep | 4866 | 2 | 0 | 820 | 830 | 22789 | 14295 |
| Batch | 8:8 | skip | 0 | 2282 | 0 | 979 | 1305 | 25895 | 10240 |

For 8:4 opaque keep, the 4528 full cycles split into 448 drain grants,
1732 combiner issue, 2068 blocked, 280 no issue (`response`). At 8:8 blend,
removing half the FSI beats saves only 399 wall cycles: bank holds rise by
1783 and drain occupancy stays high. ROP runs actually rise from 19976 to
20048 despite fewer bytes. At 8:8 depth skip, pipe 0 still spends 5378 cycles
in the depth class with neither recorded full nor bank stalls. These are
distinct follow-ups, not a reason to enlarge every FIFO.

### Spatial control: measured versus modeled

The batch draws 49 identical small triangles then a full-screen triangle.
`STREAM_PIPE.writes` counts accepted drain pixels, not helper invocations.
For eight pipes at L=1 the vectors match across both M settings and both
coordinate modes. Balance is `sum(writes) / (8 * max(writes))`, **not**
execution efficiency.

| Width | Measured writes, pipes 0..7 | Write balance | Modeled FSI balance 8x8 / 8x4 / 4x4 |
| ---: | --- | ---: | ---: |
| 32 | 1500, 128, 128, 128, 128, 128, 128, 128 | 19.97% | 17.86% / 24.87% / 40.90% |
| 64 | 2608, 1040, 256, 256, 256, 256, 256, 256 | 24.85% | 24.87% / 40.90% / 71.73% |
| 128 | 3256, 2472, 1688, 904, 512, 512, 512, 512 | 39.80% | 40.38% / 67.02% / 67.02% |

Model: count pixel centers strictly inside the right triangle with legs
`width/4` and 8 at the origin, expand each touched 2x2 quad to four records,
repeat 49 times and add the full viewport. Assign `(x,y)` to
`4 * ((y / Ty) % 2) + ((x / Tx) % 4)` with integer division. The 8x8 model
reproduces the measured write vectors before helper expansion and total FSI
counts 2984/5968/11152 after expansion. Alternative tile shapes are **not**
simulated. At width 128, 8x4 matches 4x4 for this proxy while retaining an
eight-pixel horizontal span. At 64 it does not. Smaller tiles increase
potential multicast fanout and can fragment bursts.

## Next experiments, in order

The [cut history](apu-cycle-cuts.md) shows why a queue alone is not a new
service resource. K/L used otherwise idle arithmetic; O bounded competition
between private writes and draining pixels; P released payload storage after
the last data beat but kept the port through B. Q uses eligible blend stalls
to prepare a successor, R captures a coherent D32 hit at the weight-sum exit,
and S omits an unused input without releasing the ROP's coordinates. Apply
the same rule at batch scale: identify the last consumer of each resource
and release only that resource, only after its last use.

1. **After the correctness gates, separate transport from record demand.**
   Hold P=8; add M=1/2 to the existing 4/8 controls, then independently vary
   ordinary and ROP groups (4/4, 4/8, 8/4, 8/8; proposed split). Record
   grant waits, accepted beats/bytes, bursts and final responses separately.
   Compare a compact local one-vec4 input/output path against the existing
   memory-backed layout with identical shaders. The producer alone exports
   its scratch carve; pixel-private records otherwise use the normal path.
   Two banks of 64 records on eight owners would cost 32 KiB of payload for
   two vec4s versus 320 KiB at full 176+144 byte strides, before metadata,
   ECC or routing. Preserve the generic fallback and test real shader reads.
2. **Split input, output and metadata lifetimes.** Test one tagged drain
   snapshot before adding banks. `frag_bank_hold_w` protects `fsxy_q` and
   helper metadata; skipping a shader input never makes them disposable.
   Recycle input only after the last shader read, keep output and metadata
   through ordered drain, and keep write-response/error ownership through B.
   Measure blend bank holds, queue-full reasons, drain service and wall time;
   reject a shift of stalls without throughput gain. Keep late/ordered,
   MSAA and unsupported attachment paths serial.
3. **Separate spatial from storage granularity.** Test 8x4 pixel ownership
   before 4x4, holding `PrimFifoDepth=4` and `PrimEarlyEn` fixed. Change FE
   bbox targeting, consumer scan and quad crossings together. Do not simply
   change `TS`: R8 clears span eight pixels per beat (`clr_tb_w`) and HiZ
   uses a separate 16x16 window. Preserve one owner per beat or separate
   clear mapping. Then sweep FIFO 2/4/8 and early ack separately. Track
   per-owner load, FE blocks, fanout, clip/VSO references, barriers and
   recovery when a consumer faults or retires. Do not reuse clip storage on
   enqueue alone.
4. **Measure actual shader supply and service.** The [raster cluster](../corev_apu/apu/g6lc_apu_rast_cluster.sv)
   admits one outstanding job per engine and alternates grant capture and
   issue. Eight pixel owners cannot feed 16 simultaneous fragment jobs.
   [shcluster](../corev_apu/apu/g6lc_apu_shcluster.sv) also has one pending
   memory owner. Compare 4/8/16 cores at fixed texture service; separate
   compute grids with X below/above the striping threshold from graphics.
   Then try two tagged 32-record jobs per owner instead of one 64-record job,
   keeping quads, helpers, side-effect order, descriptor pins and ordered
   retirement intact. Sixteen pixel slots plus a geometry slot need more
   than four direct tag bits or a bounded tag allocator; resize/check
   `rast_sh_cnt_q` too. Test 1/2/4 shader memory groups separately, including
   atomics, texture fills, barriers, coincident completions and faults.
5. **Overlap simple depth only where legal.** Compare inline versus a tagged
   D32 quad with an ordered join, retaining same-beat hazard checks, helper
   lanes and fault cancellation. Keep stencil, bias, late depth and MSAA on
   their original paths. Independently vary `MemOutstPerPort` 1/2/4, then
   `MemChannels` 1/2/4 at one external master, then `ExtDmaChannels` 1/2/4
   at four slices via `g6lc_apu_sys_mc`. The single-port SoC wrapper forces
   one external master. Sticky port binding and channel-0 carves further
   constrain bandwidth. Keep `DrawQueueEn` opt-in until submission stalls
   are measured.

For each proposed control require a legacy-equivalent default, legal
configuration, stable stalled offers, bit-identical outputs and query counts,
ordered error/flush recovery, matched clocks and synthesis cost. Measure
`(old cycles / new cycles) * (new frequency / old frequency)`. The prior
96.72 FO4 grouped combiner bridge screen is not connected endpoint STA.
The raster analysis itself changed no RTL, preset, timing constraint, guest capability or DTS. The later AXI repair is recorded separately above.

## Pre-repair reproduction

Remote proxy, Verilator 5.008, base `d15bfb43c` **plus the eight Q/R/S
working-tree changes**. All 98 raster/leaf archive files and 20 AXI archive
files matched the local source snapshots byte for byte. Run tags share prefix
`hyp8-qrs-d15bfb43c-`:

| Suffix | Evidence in isolated run directory |
| --- | --- |
| `leaf1` | `data/qrs.tgz`, `output/fps-8-4.log`, `output/fps-8-8.log` |
| `width1` | Eight pipes, `w<width>-p<M>-<mode>-<0-or-1>.log`, L=1, widths 32/128 plus isolated batch at 64 |
| `lat4` | Eight pipes, `p<M>-<mode>-<0-or-1>.log`, width 64, L=4 |
| `p4m4` | `fps-4-4.log`, `batch-keep.log`, `batch-skip.log`, width 64, L=1 |
| `p4width` | Four pipes, `w<width>-<mode>-<0-or-1>.log`, L=1 at 32/128 and L=4 at 64 |
| `owners1` | `output/ownership_probe.log`, isolated AXI failures, separate from raster |

SHA-256 pins:

    qrs.tgz       5648b3e157c12993119cef3f4f762d2cb22cb7d03363b7c70e12c55a12fe81f6
    4:4 binary    d49738e4f576474f3994bdab317db22fba46ca7f296479ef1746b085f50e6567
    8:4 binary    23e50e39836e17ff9994fee7c088fc7260672f7fc6c035b3024ff2dbb50684df
    8:8 binary    7f9befea12d7de756113339ed783d4bc89a7a4cb723b3061d1918e094e8d2190
    AXI archive   102ba99ec1b732145cf8d5a435b949188ca7e7ed3577fdf3ce36ffcfc94bf5f3
    AXI driver    21dac92b88221ca6e70631aebb3d6579ff83f9eaf060de96142958b6b116dd9b

Inside a fresh proxy snapshot use `bash verif/run-hyp8-apu.sh fps P M` for
4:4, 8:4 and 8:8. The [runner](../verif/tb/apu/run-apu-rast.sh) selects the
same stream-2 features at P=4 and P=8. Reuse each resulting
`verif/.build/hyp8-rast-${P}p${M}m/sim/tb_g6lc_apu_rast` in a fresh process
per point, `+scale_width=W` and one of no flag (opaque), `+scale_blend=1`,
`+scale_depth=1`, `+scale_constant`, `+scale_batches=1`. Append
`+scale_skip_coord` only for skip (a presence flag); for L=4 append
`+mp_lat_min=4 +mp_lat_max=4`. Leave `+vscost` at zero. Require `PASS`,
expected active owners and FSI beats; check the fault run separately with
`+scale_batches=1 +scale_fault=1`. The [bench](../verif/tb/apu/tb_g6lc_apu_rast.sv)
sets `fs_skip_coord` directly. In hardware only successful fragment scan
without a `FragCoord` declaration can supply that proof via the pinned
module entry; raster still excludes ordered, no-FS, line, barycentric and
point-coordinate cases and requires the eligible pipelined quad path.

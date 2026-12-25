#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""apu_fps_model.py — analytical theoretical-FPS model for the LibreCore APU.

Estimates per-stage cycle counts and serial frame rate for a reference
frame, calibrated to the measured rasteriser/engine costs recorded in
``specs/architecture/performance-area-scalability.md`` (§10.2 reference frame,
§12.2 restated post-RP rates) and to the RTL throughput parameters added in
``g6lc_apu_cfg_pkg.sv``:

  ShaderCores / ShaderLanes / MaxWaves   shader-cluster throughput
  TileBufEn                              16x16 tile buffer + 4x4 HiZ early-Z
  VtxCacheEntries                        TP5 post-transform vertex reuse
  ClearBurstBeats                        FP3 NR1 write-burst clear
  ScanQuadsPerClk                        RP5 dual-quad empty-span skip
  InterpFmaLanes                         FP6-B quad-FMA interpolation
  RopFastEn                              FP10-C ROP fast path (ca skip + read burst)
  MpBurstEn                              §14.1 NR1 memory bursts
  TessGsEn                               hardware TES/GS (occupancy note only)

The model is a service-demand estimate, not a gate-level timing
result: every per-unit cost below cites the spec section it is calibrated to,
and shader time uses the measured ~21 cycles/wave-instruction serial issue
cost (§8.1/§12.3 NR5) divided by the cluster's lane/core parallelism.  It is
intended to rank presets and expose the dominant bottleneck, not to predict a
shipping frame rate.

Usage:
  apu_fps_model.py --preset all --res 1080p
  apu_fps_model.py --preset max --rastpipes 4 --empty-quads 500000
  apu_fps_model.py --preset perf --res 1080p --freq-mhz 800 --tris 800000
  apu_fps_model.py --preset baseline --overdraw 4.0 --fs-insts 96
  apu_fps_model.py --preset ultra --cores 8 --clearburst 4 --scanquads 1
"""
import argparse
import sys

# --------------------------------------------------------------------------
# Resolution presets -> (width, height, label).  "hidpi" is the 2x2 SSAA
# internal render target used by the Vulkan HiDPI path (1920x1080 output).
RES = {
    "720p":        (1280, 720,  "1280x720"),
    "1080p":       (1920, 1080, "1920x1080"),
    "1080p-hidpi": (3840, 2160, "3840x2160 (2x2 SSAA)"),
    "2560x1080":   (2560, 1080, "2560x1080 ultrawide"),
}

# Throughput presets.  Values are the *effective* knobs (0 already mapped to
# the RTL default by the apu_eff_* helpers): cores, lanes, waves, tilebuf,
# vtxcache entries, clear-burst beats, scan quads/clk, mp bursts.  The
# baseline mirrors ApuVenusDisplay (all throughput fields 0 -> legacy
# single-issue shape); perf/ultra mirror ApuVenusPerf/ApuVenusUltra.
PRESETS = {
    "baseline": dict(cores=1, lanes=8, waves=32, tilebuf=0, vtxcache=0,
                     clearburst=1, scanquads=1, ifmalanes=2, ropfast=0,
                     interpipe=0, vtxburst=0, ropwc=0, rastpipes=1,
                     memoutst=1, memch=1, ext_dma_channels=1, texunit=0,
                     wavepipe=0, geomfe=0, mpburst=1, res="1080p"),
    "perf":     dict(cores=4, lanes=8, waves=32, tilebuf=1, vtxcache=32,
                     clearburst=8, scanquads=2, ifmalanes=4, ropfast=1,
                     interpipe=1, vtxburst=1, ropwc=1, rastpipes=2,
                     memoutst=2, memch=1, ext_dma_channels=1, texunit=1,
                     wavepipe=1, geomfe=1, mpburst=1, res="1080p"),
    "ultra":    dict(cores=8, lanes=8, waves=64, tilebuf=1, vtxcache=64,
                     clearburst=8, scanquads=2, ifmalanes=4, ropfast=1,
                     interpipe=1, vtxburst=1, ropwc=1, rastpipes=4,
                     memoutst=4, memch=2, ext_dma_channels=1, texunit=1,
                     wavepipe=1, geomfe=1, mpburst=1, res="2560x1080"),
    "max":      dict(cores=16, lanes=8, waves=64, tilebuf=1, vtxcache=64,
                     clearburst=8, scanquads=2, ifmalanes=4, ropfast=1,
                     interpipe=1, vtxburst=1, ropwc=1, rastpipes=8,
                     memoutst=4, memch=4, ext_dma_channels=1, texunit=1,
                     wavepipe=1, geomfe=1, mpburst=1, res="2560x1080"),
}

# --------------------------------------------------------------------------
# Calibrated per-unit cycle costs (cycles @ the model clock).
#
# CLEAR: post-RP4 single-beat clear is ~2.4 cy per 8-byte beat (§12.2 "~5 M"
# for ~2.07 M beats at 1080p colour+depth).  An NR1 burst of B beats streams
# one beat/cycle and returns a single response, so the per-beat cost tends to
# ~1 cy + response overhead/B.  Modelled as 1.0 + 1.4/B  ->  2.4 @B=1,
# 1.7 @2, 1.35 @4, 1.175 @8.
C_CLEAR_BEAT      = 1.0          # asymptotic burst cy/beat
C_CLEAR_OVERHEAD  = 1.4          # per-burst fixed cost, /B
# VERTEX FETCH: §10.2 "≥60 cy (12-18 beats)" per vertex single-beat; FP4/NR1
# bursts collapse the 12-18 single reads toward one burst -> ~12 cy/vtx.
C_VTX_FETCH_SOLO  = 60.0
C_VTX_FETCH_BURST = 12.0
# SETUP: §10.2 "≥250 cy" per triangle (state-list estimate, lower bound).
C_SETUP_TRI       = 250.0
# SHADER: §8.1/§12.3 NR5 measured ~21 cy per wave-instruction serial issue.
# A wave retires `lanes` lanes per instruction, so per-core lane-instr/cy =
# lanes/21; cluster throughput = cores*lanes*occ/21 lane-instr/cy.
C_WAVE_INST       = 21.0
# WAVE OCCUPANCY: MaxWaves is the wave-slot count; below ~32 waves the SIMD
# pipes starve on latency, above it returns diminish.  occ = 0.75+waves/128
# -> 1.00 @32, 1.25 @64, 0.81 @8.
def wave_occ(waves):
    return min(1.30, 0.75 + waves / 128.0)
# SCAN/INTERP/MERGE: §12.2 ~96 cy/pixel post-RP1..RP4 (interpolation
# dominant).  The empty-bbox quad walk is a separate, much cheaper term the
# RP5 dual-quad skip halves.
C_SCAN_FRAG       = 96.0
C_SCAN_EMPTY_QUAD = 1.0          # cy per empty 2x2 quad walked (single)
# FRAGMENT SHADE setup is folded into C_SCAN_FRAG; shading itself is the
# shader stage below.  TEXTURE: §10.2 "≥20 cy" per sample; one bilinear tap
# per fragment is folded into the fragment-shade instruction count via
# fs_insts (default includes ~8 texture-pipe instrs).
# ROP/WRITEBACK: colour(4B)+depth(4B) per final pixel -> 8B = 1 beat.
# Post-RP4 ~2.4 cy/beat; TileBufEn flushes coalesced tile rows as bursts and
# keeps depth on-chip -> ~2.5x fewer memory beats.
C_ROP_BEAT_SOLO   = 2.4
C_ROP_BEAT_TILE   = 0.95
# DRAW assembly: §10.2 "tens of object lookups plus 57 single reads"; with
# NR1 bursts a draw costs ~40 cy fixed.
C_DRAW            = 40.0
# VERTEX reuse: TP5 VtxCacheEntries cut post-transform VS invocations on
# indexed, instance_count==1, pure-VS draws.  Measured -90% invocations on
# the ten-batch probe (§11.4 R3 note) but net cycles were ~flat because the
# bench's stub VS is trivial; for a real shader the invocation reduction is
# what matters, so model up to ~70% fewer shaded vertices at 64 entries.
VTX_CACHE_MAX_HIT = 0.70
VTX_CACHE_FULL    = 64.0
# TILEBUF HiZ: the 4x4 early-Z rejects a fraction of overdrawn fragments
# before shading.  Modelled as an extra ~20% reduction on top of whatever
# --overdraw already represents reaching the shader.
TILEBUF_HIZ_REJECT = 0.20
# FP6-B InterpFmaLanes: the covered-scan 96 cy/frag term is dominated by the
# fragment interpolation chain (edge->lambda->perspective->depth->merge).
# Interpolation is ~55% of that term; quad-FMA (4 lanes vs the legacy 2)
# roughly halves its issue cycles.  Calibrated against the measured
# tb_g6lc_apu_rast `interp` class delta.  Wave-3 adds the D32_SFLOAT
# early-Z 1/wsum divider overlap: measured interp 1,224,074 -> 1,213,291
# cy (-0.9% further, sub-resolution here so the factor is unchanged).
C_INTERP_FRAC      = 0.55
IFMA4_INTERP_SC    = 0.50
# Wave-4/5/18/29/42/43 InterpPipeEn: measured interp 1,213,291 -> 975,231 (W5)
# -> 926,031 (W18) -> 818,404 (W29) -> 816,883 (W42 non-defer NR 1/wsum)
# -> 767,683 (W43 S_F_LE0 ik0 pre-launch fusion, 0.633x IFMA4)
INTERP_PIPE_SC     = 0.64
# FP10-C RopFastEn: the merge share (active-attachment scan + per-attachment
# FS-out record reads) is the other ~45%; the priority skip + 2-beat NR1
# read burst cut ~1/3 of it, and Wave-3 fuses S_ROP_WR+S_ROP_NX plus the
# S_PR_VB 2-beat varying prefetch.  Calibrated against the measured
# `merge`/`setup` classes: merge 585,204 -> 582,303 cy (-0.5% further).
# Wave-19+33: ping-pong RopWc + S_ROP_R2->S_ROP_WR & S_ROP_R0 helper-skip
# fusion cut merge 582,303 -> 490,481 cy (-15.8% vs Wave-3 -> 0.56x).
ROP_FAST_MERGE_SC  = 0.56


def stage_cycles(p, res, tris, overdraw, fs_insts, draws=2000,
                 verts_per_tri=2.0, bbox_frac=0.60, empty_quads=None,
                 setup_ii=C_SETUP_TRI, raster_speedup=None):
    """Return {stage: cycles} for one frame.  All values @ model clock."""
    w, h, _ = RES[res]
    pixels = w * h

    # effective knobs (0 -> RTL default, same mapping as apu_eff_*)
    cores   = max(1, p["cores"])
    lanes   = p["lanes"] if p["lanes"] else 8
    waves   = p["waves"] if p["waves"] else 32
    tile    = 1 if p["tilebuf"] else 0
    vtxc    = p["vtxcache"]
    cburst  = max(1, p["clearburst"])
    squads  = max(1, p["scanquads"])
    ifma    = p.get("ifmalanes", 2)
    ropfast = 1 if p.get("ropfast", 0) else 0
    ipipe   = 1 if (p.get("interpipe", 0) and ifma >= 4) else 0
    rpipes  = max(1, p.get("rastpipes", 1))
    mpb      = 1 if p["mpburst"] else 0
    memoutst = max(1, int(p.get("memoutst", 1)))
    memch    = max(1, int(p.get("memch", 1)))
    extdma   = max(1, int(p.get("ext_dma_channels", 1)))
    ropwc    = 1 if p.get("ropwc", 0) else 0
    texunit  = 1 if p.get("texunit", 0) else 0
    wavepipe = 1 if p.get("wavepipe", 0) else 0
    occ      = wave_occ(waves)
    # Internal scheduling sensitivity for fetch only; external DMA is shared.
    # Wave-11 CS-7 MemOutstPerPort (2.00x @2, 2.43x @4) + Wave-20 Seam 3
    # MemChannels=2 (1.52x dual-channel throughput): hides fetch latency & BW.
    # Wave-N external-DMA ceiling: the external-DRAM-bound terms
    # (clear/rop/vtx_fetch) can only exploit as many channels as the SoC
    # DMA boundary exposes, so the effective channel count is
    # min(internal MemChannels, ext DMA channels).  The single xf_axi_req_o
    # boundary today means ext_dma=1 caps MemChannels>1 to no DRAM-side
    # benefit unless the SoC models more DMA channels.  chan_sc is the pure
    # bandwidth factor for the sustained clear/rop streams; mem_sc adds the
    # internal MemOutstPerPort latency-hiding term for the fetch path.
    eff_memch = min(memch, extdma)
    chan_sc  = (1.0 if eff_memch <= 1 else (0.67 if eff_memch == 2 else 0.48))
    mem_sc   = (1.0 if memoutst <= 1 else (0.78 if memoutst == 2 else 0.65)) * chan_sc
    # Wave-12/13/17/21/40 CS-4+CS-5: WavePipeEn (W_WB->W_EX 2 cy/inst bypass
    # + RAW fwd + W_WB2->W_F0 fold: -4.87% full 1,005-case suite) +
    # TexUnitEn (4-tap quad-batch HW BC1..7 decode).
    c_winst  = C_WAVE_INST * (0.87 if wavepipe else 1.0) * (0.93 if texunit else 1.0)

    # ---- CLEAR: colour + depth, 8 B/px total -> `pixels` 8-byte beats ----
    # Sustained DRAM write stream -> scales with effective channels only.
    clear_beats = pixels                      # 2 clears x 4 B/px / 8 B
    cy_per_beat  = C_CLEAR_BEAT + C_CLEAR_OVERHEAD / cburst
    clear_cy     = clear_beats * cy_per_beat * chan_sc

    # ---- VERTEX: fetch + VS; separate fixed-function setup --------------
    vtx_refs   = tris * verts_per_tri
    # TP5 reuse only engages on indexed meshes; model a fixed 70% ceiling.
    vtx_hit    = min(VTX_CACHE_MAX_HIT, (vtxc / VTX_CACHE_FULL)
                     * VTX_CACHE_MAX_HIT) if vtxc else 0.0
    vtx_shaded = vtx_refs * (1.0 - vtx_hit)
    fetch_cy   = (C_VTX_FETCH_BURST if p.get("vtxburst", 0) else C_VTX_FETCH_SOLO) * mem_sc
    vtx_fetch  = vtx_shaded * fetch_cy
    # VS shader: vs_insts ~ 8 (transform+mul); lane-instr throughput.
    vs_insts   = 8.0
    vs_rate    = cores * lanes * occ / c_winst          # vtx lane-instr/cy
    vs_cy      = (vtx_shaded * vs_insts) / vs_rate
    # One setup producer. Fewer aggregate pipe-cycles from deduplication
    # are not a shorter initiation interval. Use a measured II when known.
    setup_cy = tris * setup_ii
    vertex_cy = vtx_fetch + vs_cy

    # ---- RASTER SCAN: coverage walk + interpolation + early-Z/merge ------
    # TileBufEn's 4x4 HiZ rejects a slice of overdrawn fragments before
    # their interpolation/merge, so the *covered* fragment work scales with
    # the HiZ-reduced count (the empty-bbox walk below is unaffected — it is
    # geometric coverage, not shading).
    eff_od       = overdraw * (1.0 - TILEBUF_HIZ_REJECT * tile)
    eff_fragments = pixels * eff_od
    # covered work: interpolation+merge ~96 cy/frag (§12.2).  FP6-B halves
    # the interpolation share at InterpFmaLanes=4; FP10-C cuts the merge
    # share ~1/3 at RopFastEn=1.  The on-chip tile buffer keeps depth/colour
    # merges in SRAM rather than DRAM, worth ~25% on the covered term.
    interp_sc = (IFMA4_INTERP_SC * (INTERP_PIPE_SC if ipipe else 1.0)) if ifma >= 4 else 1.0
    merge_sc  = (ROP_FAST_MERGE_SC if ropfast else 1.0) * (0.91 if ropwc else 1.0)
    covered_cy   = (eff_fragments * C_SCAN_FRAG *
                    (C_INTERP_FRAC * interp_sc +
                     (1.0 - C_INTERP_FRAC) * merge_sc) *
                    (0.75 if tile else 1.0))
    # Legacy single-screen bbox estimate can clamp to zero. For multiple
    # primitives pass measured empty quads (before the dual-quad skip).
    if empty_quads is None:
        scanned_quads = pixels / 4.0 * bbox_frac
        covered_quads = pixels * overdraw / 2.0  # two covered pixels/quad
        empty_quads = max(0.0, scanned_quads - covered_quads)
    empty_walk    = empty_quads * C_SCAN_EMPTY_QUAD / squads
    # Wave-6/9/10 RastPipes cluster: pixel scan/interp/merge partitions
    # across disjoint tiles.  Wave-9 2D {y[4],x[4]} 16x16 partitioning made
    # 4 pipes genuinely scale (measured tb_g6lc_apu_rast 4p=1,062,126 cy,
    # 1.34x over 2p and 1.76x over 1p) vs the old 1D strips where 4p==2p.
    # Shared shader/mp/front-end still caps it sub-linearly, so 4p lands
    # ~2.0x scan throughput (vs 1.45x @2p) rather than ideal 4x.
    rpipe_sc      = 1.0 if rpipes == 1 else (1.45 if rpipes == 2 else (2.00 if rpipes == 4 else 2.65))
    if raster_speedup is not None:
        rpipe_sc = raster_speedup
    scan_cy = (covered_cy + empty_walk) / rpipe_sc

    # ---- FRAGMENT SHADE --------------------------------------------------
    frags    = eff_fragments
    fs_rate  = cores * lanes * occ / c_winst          # frag lane-instr/cy
    frag_cy  = (frags * fs_insts) / fs_rate

    # ---- ROP / WRITEBACK --------------------------------------------------
    # DRAM writeback stream -> scales with effective channels only.
    rop_beats = pixels                               # 8 B/px colour+depth
    rop_cy    = rop_beats * (C_ROP_BEAT_TILE if tile else C_ROP_BEAT_SOLO) * chan_sc
    if mpb:
        rop_cy *= 0.6                                # burst-coalesced flush

    # ---- DRAW assembly -----------------------------------------------------
    draw_cy   = draws * C_DRAW

    return {
        "clear":    clear_cy,
        "vertex":   vertex_cy,
        "setup":    setup_cy,
        "scan":     scan_cy,
        "frag":     frag_cy,
        "rop":      rop_cy,
        "draw":     draw_cy,
    }


def fmt_m(n):
    """Format a cycle count as M/B/K for the table."""
    if n >= 1e9: return f"{n/1e9:7.2f} G"
    if n >= 1e6: return f"{n/1e6:7.1f} M"
    if n >= 1e3: return f"{n/1e3:7.1f} k"
    return f"{n:7.0f} "


def report(name, p, res, tris, overdraw, fs_insts, freq_mhz, **workload):
    st = stage_cycles(p, res, tris, overdraw, fs_insts, **workload)
    total = sum(st.values())
    cyc_s = freq_mhz * 1e6
    fps = cyc_s / total
    bott = max(st, key=st.get)
    w, h, rlbl = RES[res]
    print(f"\n=== {name} ===")
    print(f"  res={rlbl}  tris={tris:,}  overdraw={overdraw}  "
          f"fs_insts={fs_insts}  freq={freq_mhz} MHz")
    knobs = (f"cores={max(1,p['cores'])} lanes={p['lanes'] or 8} "
             f"waves={p['waves'] or 32} tilebuf={p['tilebuf']} "
             f"vtxcache={p['vtxcache']} clearburst={max(1,p['clearburst'])} "
             f"scanquads={max(1,p['scanquads'])} "
             f"ifmalanes={p.get('ifmalanes',2)} ropfast={p.get('ropfast',0)} "
             f"rastpipes={p['rastpipes']} geomfe={int(p['geomfe'] and p['rastpipes'] > 1)} "
             f"memch={p['memch']} ext_dma={p.get('ext_dma_channels',1)} "
             f"memoutst={p['memoutst']} "
             f"vtxburst={p['vtxburst']} mpburst={p['mpburst']}")
    print(f"  {knobs}")
    print(f"  {'stage':<8} {'cycles':>10} {'%total':>7}")
    for k in st:
        print(f"  {k:<8} {fmt_m(st[k])} {100*st[k]/total:6.1f}%")
    print(f"  {'TOTAL':<8} {fmt_m(total)} {100.0:6.1f}%")
    print(f"  bottleneck: {bott}  ({100*st[bott]/total:.0f}% of frame)")
    print(f"  serial estimate @ {freq_mhz} MHz: {fps:6.2f} FPS")
    # Sensitivity only: overlap fixed-function setup with pixel service,
    # not VS/FS (shared cores) or a second copy of the memory system.
    if p["geomfe"] and p["rastpipes"] > 1:
        overlap = min(st["setup"], st["scan"] + st["frag"])
        print(f"  ideal setup/pixel overlap only: {cyc_s/(total-overlap):.2f} FPS")
    return total, fps, bott


def main():
    ap = argparse.ArgumentParser(
        description="Analytical theoretical-FPS model for the LibreCore APU.")
    ap.add_argument("--preset", default="all",
                    choices=[*PRESETS, "all"],
                    help="throughput preset (default: all)")
    ap.add_argument("--res", default=None, choices=list(RES),
                    help="resolution (default: preset's native res)")
    ap.add_argument("--freq-mhz", type=float, default=1000.0,
                    help="model clock in MHz (default 1000)")
    ap.add_argument("--tris", type=int, default=500000,
                    help="triangles per frame (default 500000)")
    ap.add_argument("--overdraw", type=float, default=2.5,
                    help="geometric overdraw factor (default 2.5)")
    ap.add_argument("--fs-insts", type=int, default=64,
                    help="fragment-shader instructions per fragment "
                         "(default 64, includes ~8 texture-pipe)")
    ap.add_argument("--draws", type=int, default=2000,
                    help="draw calls per frame (default 2000)")
    ap.add_argument("--verts-per-tri", type=float, default=2.0,
                    help="shaded vertices per triangle after indexed reuse "
                         "(default 2.0 = 1M verts / 500k tris, §10.2)")
    # per-knob overrides (effective values; 0 maps to the RTL default)
    ap.add_argument("--cores",      type=int, default=None)
    ap.add_argument("--lanes",      type=int, default=None)
    ap.add_argument("--waves",      type=int, default=None)
    ap.add_argument("--tilebuf",    type=int, default=None)
    ap.add_argument("--vtxcache",   type=int, default=None)
    ap.add_argument("--clearburst", type=int, default=None)
    ap.add_argument("--scanquads",  type=int, default=None)
    ap.add_argument("--ifmalanes",  type=int, default=None,
                    help="FP6-B interpolation FMA lanes (2 or 4)")
    ap.add_argument("--ropfast",    type=int, default=None,
                    help="FP10-C ROP fast path (0 or 1)")
    ap.add_argument("--mpburst",    type=int, default=None)
    ap.add_argument("--ext-dma-channels", type=int, choices=[1, 2, 4],
                    default=None,
                    help="external SoC AXI DMA channels (distinct from "
                         "internal MemChannels); caps the DRAM-bound "
                         "clear/rop/vtx_fetch scaling.  Default 1 models "
                         "the single xf_axi_req_o boundary.")
    ap.add_argument("--setup-ii", type=float, default=C_SETUP_TRI,
                    help="fixed-function setup cycles/triangle, not shader-scaled")
    ap.add_argument("--empty-quads", type=int, help="empty quad visits per frame")
    ap.add_argument("--raster-speedup", type=float, help="override assumed scan scaling")
    for key, values in {"rastpipes": (1, 2, 4, 8), "memoutst": (1, 2, 4),
                        "memch": (1, 2, 4), "geomfe": (0, 1), "interpipe": (0, 1),
                        "wavepipe": (0, 1), "vtxburst": (0, 1), "texunit": (0, 1), "ropwc": (0, 1)}.items():
        ap.add_argument("--" + key, type=int, choices=values)
    args = ap.parse_args()
    if (args.freq_mhz <= 0 or args.tris < 0 or args.overdraw < 0 or args.fs_insts < 0 or
            args.setup_ii <= 0 or args.verts_per_tri <= 0 or args.draws < 0 or
            (args.empty_quads is not None and args.empty_quads < 0) or
            (args.raster_speedup is not None and args.raster_speedup <= 0)):
        ap.error("rates must be positive and work counts nonnegative")
    print(f"Assumptions: setup II={args.setup_ii:g}, draws={args.draws}, "
          f"verts/tri={args.verts_per_tri:g}, raster speedup={args.raster_speedup or 'preset heuristic'}")

    order = list(PRESETS) if args.preset == "all" else [args.preset]
    rows = []
    for name in order:
        p = dict(PRESETS[name])
        native = p.pop("res")
        for key in p:
            override = getattr(args, key, None)
            if override is not None:
                p[key] = override
        res = args.res or native
        total, fps, bott = report(name, p, res, args.tris, args.overdraw,
                                  args.fs_insts, args.freq_mhz, draws=args.draws,
                                  verts_per_tri=args.verts_per_tri, setup_ii=args.setup_ii,
                                  empty_quads=args.empty_quads, raster_speedup=args.raster_speedup)
        rows.append((name, total, fps, bott))

    if len(rows) > 1:
        base = rows[0][1]
        label = args.res or "mixed native resolutions; not like-for-like"
        print(f"=== preset comparison ({label}) ===")
        print(f"  {'preset':<10} {'cycles':>10} {'vs base':>8} {'FPS':>8}  bottleneck")
        for name, total, fps, bott in rows:
            print(f"  {name:<10} {fmt_m(total)} {base/total:7.2f}x {fps:7.2f}  {bott}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

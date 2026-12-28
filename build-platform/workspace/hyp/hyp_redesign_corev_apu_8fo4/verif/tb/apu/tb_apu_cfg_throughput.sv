// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// tb_apu_cfg_throughput — legality + effective-value checks for the FP3/RP5/
// TP5 throughput group added to apu_cfg_t (ShaderCores/ShaderLanes/MaxWaves/
// TileBufEn/VtxCacheEntries/ClearBurstBeats/ScanQuadsPerClk/TessGsEn) and the
// ApuVenusPerf / ApuVenusUltra presets.  The group is Venus-only: every
// non-legacy value is illegal without VenusEn, and each knob has a fixed
// legal range with VenusEn.  0 means "RTL default" via the apu_eff_* helpers.
module tb_apu_cfg_throughput;
  import g6lc_apu_cfg_pkg::*;

  int checks = 0, fails = 0;

  task automatic chk(input bit cond, input string name);
    checks++;
    if (!cond) begin
      fails++;
      $display("FAIL %s", name);
    end
  endtask

  // mutate one throughput field on a VenusEn base and return legality
  function automatic bit legal_with(input apu_cfg_t base,
                                    input string field, input longint val);
    apu_cfg_t c = base;
    case (field)
      "cores":      c.ShaderCores     = int'(val);
      "lanes":      c.ShaderLanes     = int'(val);
      "waves":      c.MaxWaves        = int'(val);
      "tilebuf":    c.TileBufEn       = (val != 0);
      "vtxcache":   c.VtxCacheEntries = int'(val);
      "clearburst": c.ClearBurstBeats = int'(val);
      "scanquads":  c.ScanQuadsPerClk = int'(val);
      "tessgs":     c.TessGsEn        = (val != 0);
      "ifmalanes":  c.InterpFmaLanes  = int'(val);
      "ropfast":    c.RopFastEn       = (val != 0);
      "interpipe":  c.InterpPipeEn    = (val != 0);
      "ropwc":      c.RopWcEn         = (val != 0);
      "vtxburst":   c.VtxBurstEn      = (val != 0);
      "rastpipes":  c.RastPipes       = int'(val);
      "quadpipe":   c.QuadPipeEn      = (val != 0);
      "ahead":      c.InterpAheadEn   = (val != 0);
      "roppipe":    c.RopPipeEn       = (val != 0);
      "depthpipe":  c.DepthPipeEn     = (val != 0);
      "tilefine":   c.TileFineEn      = (val != 0);
      "ropblend":   c.RopBlendEn      = (val != 0);
      "batpipe":    c.BatPipeEn       = (val != 0);
      "tilercache": c.TileRcacheEn    = (val != 0);
      "extdma":     c.ExtDmaChannels  = int'(val);
      "primdepth":  c.PrimFifoDepth   = int'(val);
      "primearly":  c.PrimEarlyEn     = (val != 0);
      "geofe":      c.GeomFeEn        = (val != 0);
      "drawqueue":  c.DrawQueueEn     = (val != 0);
      "memoutst":   c.MemOutstPerPort = int'(val);
      "memchannels": c.MemChannels    = int'(val);
      "texunit":    c.TexUnitEn       = (val != 0);
      "texunits":   c.TexUnits        = int'(val);
      "wavepipe":   c.WavePipeEn      = (val != 0);
      default:      return 1'bx;
    endcase
    return apu_cfg_legal(c);
  endfunction

  initial begin
    // ---- every shipped preset must stay legal (0 = legacy defaults) ------
    chk(apu_cfg_legal(ApuOff),                "ApuOff legal");
    chk(apu_cfg_legal(ApuP1Transport),        "ApuP1Transport legal");
    chk(apu_cfg_legal(ApuVenus),              "ApuVenus legal");
    chk(apu_cfg_legal(ApuVenusDisplay),       "ApuVenusDisplay legal");
    chk(apu_cfg_legal(ApuVenusDisplayUwfhd),  "ApuVenusDisplayUwfhd legal");
    chk(apu_cfg_legal(ApuHarness),            "ApuHarness legal");
    chk(apu_cfg_legal(ApuSchedBoth),          "ApuSchedBoth legal");
    // ApuBadVirglGrant is an *illegal* preset by design (bad grant) — skip.
    chk(apu_cfg_legal(ApuVenusPerf),          "ApuVenusPerf legal");
    chk(apu_cfg_legal(ApuVenusUltra),         "ApuVenusUltra legal");
    chk(apu_cfg_legal(ApuVenusMax),           "ApuVenusMax legal");

    // ---- preset knob values ------------------------------------------------
    chk(ApuVenusPerf.ShaderCores==4  && ApuVenusPerf.ShaderLanes==8 &&
        ApuVenusPerf.MaxWaves==32    && ApuVenusPerf.TileBufEn &&
        ApuVenusPerf.VtxCacheEntries==32 && ApuVenusPerf.ClearBurstBeats==8 &&
        ApuVenusPerf.ScanQuadsPerClk==2 && !ApuVenusPerf.TessGsEn,
        "ApuVenusPerf knobs");
    chk(ApuVenusUltra.ShaderCores==8 && ApuVenusUltra.ShaderLanes==8 &&
        ApuVenusUltra.MaxWaves==64   && ApuVenusUltra.TileBufEn &&
        ApuVenusUltra.VtxCacheEntries==64 && ApuVenusUltra.ClearBurstBeats==8 &&
        ApuVenusUltra.ScanQuadsPerClk==2 && ApuVenusUltra.TessGsEn &&
        ApuVenusUltra.InterpFmaLanes==4 && ApuVenusUltra.RopFastEn,
        "ApuVenusUltra knobs");
    chk(ApuVenusPerf.InterpFmaLanes==4 && ApuVenusPerf.RopFastEn &&
        ApuVenusPerf.InterpPipeEn && ApuVenusPerf.RopWcEn &&
        ApuVenusPerf.VtxBurstEn && ApuVenusPerf.RastPipes==2,
        "ApuVenusPerf FP6-B/FP10-C/Wave4/Wave6/CS-2d knobs");
    chk(ApuVenusUltra.InterpPipeEn && ApuVenusUltra.RopWcEn &&
        ApuVenusUltra.VtxBurstEn && ApuVenusUltra.RastPipes==4,
        "ApuVenusUltra Wave4/Wave6/Wave10/CS-2d knobs");
    // CS-7: per-port memory outstanding depth.  Legacy presets stay 0
    // (effective 1); Perf=2, Ultra=4.
    chk(ApuVenusPerf.MemOutstPerPort==2 && ApuVenusUltra.MemOutstPerPort==4 &&
        ApuVenus.MemOutstPerPort==0 && ApuVenusDisplay.MemOutstPerPort==0 &&
        ApuVenusDisplayUwfhd.MemOutstPerPort==0 && ApuHarness.MemOutstPerPort==0 &&
        ApuSchedBoth.MemOutstPerPort==0 && ApuOff.MemOutstPerPort==0 &&
        ApuP1Transport.MemOutstPerPort==0,
        "MemOutstPerPort presets");
    // Seam-3 MemChannels: Perf=1 (single), Ultra=2 (dual 16B/clk),
    // every legacy preset 0 (effective 1).
    chk(ApuVenusPerf.MemChannels==1 && ApuVenusUltra.MemChannels==2 &&
        ApuVenus.MemChannels==0 && ApuVenusDisplay.MemChannels==0 &&
        ApuVenusDisplayUwfhd.MemChannels==0 && ApuHarness.MemChannels==0 &&
        ApuSchedBoth.MemChannels==0 && ApuOff.MemChannels==0 &&
        ApuP1Transport.MemChannels==0,
        "MemChannels presets");
    // CS-4 TexUnitEn: 1 on Perf/Ultra, 0 on every legacy preset.
    chk(ApuVenusPerf.TexUnitEn && ApuVenusUltra.TexUnitEn &&
        !ApuVenus.TexUnitEn && !ApuVenusDisplay.TexUnitEn &&
        !ApuVenusDisplayUwfhd.TexUnitEn && !ApuHarness.TexUnitEn &&
        !ApuSchedBoth.TexUnitEn && !ApuOff.TexUnitEn &&
        !ApuP1Transport.TexUnitEn,
        "TexUnitEn presets");
    // Seam-2b TexUnits: texture-unit count decoupled from shader cores —
    // Perf=2 (4c), Ultra=4 (8c), Max=8 (16c); every legacy preset 0.
    chk(ApuVenusPerf.TexUnits==2 && ApuVenusUltra.TexUnits==4 &&
        ApuVenusMax.TexUnits==8 &&
        ApuVenus.TexUnits==0 && ApuVenusDisplay.TexUnits==0 &&
        ApuVenusDisplayUwfhd.TexUnits==0 && ApuHarness.TexUnits==0 &&
        ApuSchedBoth.TexUnits==0 && ApuOff.TexUnits==0 &&
        ApuP1Transport.TexUnits==0,
        "TexUnits presets");
    // CS-5 WavePipeEn: 1 on Perf/Ultra, 0 on every legacy preset.
    chk(ApuVenusPerf.WavePipeEn && ApuVenusUltra.WavePipeEn &&
        !ApuVenus.WavePipeEn && !ApuVenusDisplay.WavePipeEn &&
        !ApuVenusDisplayUwfhd.WavePipeEn && !ApuHarness.WavePipeEn &&
        !ApuSchedBoth.WavePipeEn && !ApuOff.WavePipeEn &&
        !ApuP1Transport.WavePipeEn,
        "WavePipeEn presets");
    // every other preset keeps the new knobs at legacy 0
    chk(ApuVenus.InterpFmaLanes==0 && !ApuVenus.RopFastEn &&
        !ApuVenus.InterpPipeEn && !ApuVenus.RopWcEn && !ApuVenus.VtxBurstEn &&
        ApuVenus.RastPipes==0 &&
        ApuVenusDisplay.InterpFmaLanes==0 && !ApuVenusDisplay.RopFastEn &&
        !ApuVenusDisplay.InterpPipeEn && !ApuVenusDisplay.RopWcEn &&
        !ApuVenusDisplay.VtxBurstEn && ApuVenusDisplay.RastPipes==0 &&
        ApuVenusDisplayUwfhd.InterpFmaLanes==0 && !ApuVenusDisplayUwfhd.RopFastEn &&
        !ApuVenusDisplayUwfhd.InterpPipeEn && !ApuVenusDisplayUwfhd.RopWcEn &&
        !ApuVenusDisplayUwfhd.VtxBurstEn && ApuVenusDisplayUwfhd.RastPipes==0,
        "display presets keep legacy throughput knobs");
    // Wave-36 GeomFeEn: decoupled geometry front-end promoted on the three
    // perf presets (Perf=2p, Ultra=4p, Max=8p); every legacy preset keeps 0.
    chk(ApuVenusPerf.GeomFeEn && ApuVenusUltra.GeomFeEn &&
        ApuVenusMax.GeomFeEn,
        "GeomFeEn perf presets on");
    chk(!ApuVenus.GeomFeEn && !ApuVenusDisplay.GeomFeEn &&
        !ApuVenusDisplayUwfhd.GeomFeEn && !ApuHarness.GeomFeEn &&
        !ApuSchedBoth.GeomFeEn && !ApuOff.GeomFeEn &&
        !ApuP1Transport.GeomFeEn,
        "GeomFeEn legacy presets off");
    // Wave-39/40 DrawQueueEn: the 1-deep elastic draw queue stays
    // implemented + legal but is OPT-IN — the perf presets keep 0 after
    // the vgsys suite showed ~42K cells for zero measured cycle delta.
    chk(!ApuVenusPerf.DrawQueueEn && !ApuVenusUltra.DrawQueueEn &&
        !ApuVenusMax.DrawQueueEn,
        "DrawQueueEn perf presets opt-in (off)");
    chk(!ApuVenus.DrawQueueEn && !ApuVenusDisplay.DrawQueueEn &&
        !ApuVenusDisplayUwfhd.DrawQueueEn && !ApuHarness.DrawQueueEn &&
        !ApuSchedBoth.DrawQueueEn && !ApuOff.DrawQueueEn &&
        !ApuP1Transport.DrawQueueEn,
        "DrawQueueEn legacy presets off");

    // ---- effective helpers map 0 -> RTL default ----------------------------
    chk(apu_eff_shader_cores(ApuVenus)==1,   "eff cores 0->1");
    chk(apu_eff_shader_lanes(ApuVenus)==8,   "eff lanes 0->8");
    chk(apu_eff_max_waves(ApuVenus)==32,     "eff waves 0->32");
    chk(apu_eff_clear_burst(ApuVenus)==1,    "eff clearburst 0->1");
    chk(apu_eff_scan_quads(ApuVenus)==1,     "eff scanquads 0->1");
    chk(apu_eff_shader_cores(ApuVenusUltra)==8, "eff cores ultra=8");
    chk(apu_eff_clear_burst(ApuVenusPerf)==8,   "eff clearburst perf=8");
    chk(apu_eff_scan_quads(ApuVenusPerf)==2,    "eff scanquads perf=2");
    chk(apu_eff_interp_fma_lanes(ApuVenus)==2,  "eff ifmalanes 0->2");
    chk(apu_eff_interp_fma_lanes(ApuVenusUltra)==4, "eff ifmalanes ultra=4");
    chk(apu_eff_interp_pipe_en(ApuVenus)==0 &&
        apu_eff_rop_wc_en(ApuVenus)==0 &&
        apu_eff_vtx_burst_en(ApuVenus)==0, "eff wave4 0->off");
    chk(apu_eff_interp_pipe_en(ApuVenusUltra)==1 &&
        apu_eff_rop_wc_en(ApuVenusPerf)==1 &&
        apu_eff_rop_wc_en(ApuVenusUltra)==1 &&
        apu_eff_vtx_burst_en(ApuVenusPerf)==1, "eff wave4 perf/ultra=on");
    chk(apu_eff_rast_pipes(ApuVenus)==1 &&
        apu_eff_rast_pipes(ApuVenusDisplay)==1 &&
        apu_eff_rast_pipes(ApuVenusPerf)==2 &&
        apu_eff_rast_pipes(ApuVenusUltra)==4 &&
        apu_eff_rast_pipes(ApuVenusMax)==8, "eff rastpipes presets");
    chk(apu_eff_mem_outst(ApuVenus)==1 &&
        apu_eff_mem_outst(ApuVenusPerf)==2 &&
        apu_eff_mem_outst(ApuVenusUltra)==4 &&
        apu_eff_mem_outst(ApuOff)==1, "eff memoutst presets");
    chk(apu_eff_mem_channels(ApuVenus)==1 &&
        apu_eff_mem_channels(ApuVenusPerf)==1 &&
        apu_eff_mem_channels(ApuVenusUltra)==2 &&
        apu_eff_mem_channels(ApuVenusMax)==4 &&
        apu_eff_mem_channels(ApuOff)==1, "eff memchannels presets");
    // Seam-2b: eff tex units — TexUnitEn off -> 0; presets Perf=2/Ultra=4/
    // Max=8; a 0 TexUnits would select ShaderCores (legacy 1-per-core).
    chk(apu_eff_tex_units(ApuVenus)==0 &&
        apu_eff_tex_units(ApuOff)==0 &&
        apu_eff_tex_units(ApuVenusPerf)==2 &&
        apu_eff_tex_units(ApuVenusUltra)==4 &&
        apu_eff_tex_units(ApuVenusMax)==8, "eff texunits presets");

    // ---- VenusEn base: each knob's legal values ----------------------------
    // ShaderCores: 0 or pow2 in {1,2,4,8,16}
    chk(legal_with(ApuVenus,"cores",0),  "cores 0 ok");
    chk(legal_with(ApuVenus,"cores",1),  "cores 1 ok");
    chk(legal_with(ApuVenus,"cores",16), "cores 16 ok");
    chk(legal_with(ApuVenus,"cores",2),  "cores 2 ok");
    chk(legal_with(ApuVenus,"cores",8),  "cores 8 ok");
    chk(!legal_with(ApuVenus,"cores",3), "cores 3 illegal");
    chk(!legal_with(ApuVenus,"cores",32),"cores 32 illegal");
    // ShaderLanes: 0,4,8
    chk(legal_with(ApuVenus,"lanes",0),  "lanes 0 ok");
    chk(legal_with(ApuVenus,"lanes",4),  "lanes 4 ok");
    chk(legal_with(ApuVenus,"lanes",8),  "lanes 8 ok");
    chk(!legal_with(ApuVenus,"lanes",2), "lanes 2 illegal");
    chk(!legal_with(ApuVenus,"lanes",16),"lanes 16 illegal");
    // MaxWaves: 0 or pow2 in {8,16,32,64}
    chk(legal_with(ApuVenus,"waves",0),  "waves 0 ok");
    chk(legal_with(ApuVenus,"waves",8),  "waves 8 ok");
    chk(legal_with(ApuVenus,"waves",64), "waves 64 ok");
    chk(!legal_with(ApuVenus,"waves",4), "waves 4 illegal");
    chk(!legal_with(ApuVenus,"waves",128),"waves 128 illegal");
    // VtxCacheEntries: 0,16,32,64
    chk(legal_with(ApuVenus,"vtxcache",0),  "vtxcache 0 ok");
    chk(legal_with(ApuVenus,"vtxcache",16), "vtxcache 16 ok");
    chk(legal_with(ApuVenus,"vtxcache",64), "vtxcache 64 ok");
    chk(!legal_with(ApuVenus,"vtxcache",8),  "vtxcache 8 illegal");
    chk(!legal_with(ApuVenus,"vtxcache",128),"vtxcache 128 illegal");
    // ClearBurstBeats: 0,1,2,4,8
    chk(legal_with(ApuVenus,"clearburst",0), "clearburst 0 ok");
    chk(legal_with(ApuVenus,"clearburst",2), "clearburst 2 ok");
    chk(legal_with(ApuVenus,"clearburst",8), "clearburst 8 ok");
    chk(!legal_with(ApuVenus,"clearburst",3), "clearburst 3 illegal");
    chk(!legal_with(ApuVenus,"clearburst",16),"clearburst 16 illegal");
    // ScanQuadsPerClk: 0,1,2
    chk(legal_with(ApuVenus,"scanquads",0), "scanquads 0 ok");
    chk(legal_with(ApuVenus,"scanquads",2), "scanquads 2 ok");
    chk(!legal_with(ApuVenus,"scanquads",3), "scanquads 3 illegal");
    // InterpFmaLanes: 0,2,4 (FP6-B)
    chk(legal_with(ApuVenus,"ifmalanes",0),  "ifmalanes 0 ok");
    chk(legal_with(ApuVenus,"ifmalanes",2),  "ifmalanes 2 ok");
    chk(legal_with(ApuVenus,"ifmalanes",4),  "ifmalanes 4 ok");
    chk(!legal_with(ApuVenus,"ifmalanes",1), "ifmalanes 1 illegal");
    chk(!legal_with(ApuVenus,"ifmalanes",8), "ifmalanes 8 illegal");
    chk(!legal_with(ApuVenus,"ifmalanes",3), "ifmalanes 3 illegal");
    // RopFastEn: single bit enable (FP10-C)
    chk(legal_with(ApuVenus,"ropfast",1), "ropfast 1 ok");
    // Wave-4 knobs: RopWcEn/VtxBurstEn are free enables; InterpPipeEn
    // additionally requires the quad-FMA array (IFMA>=4).
    chk(legal_with(ApuVenus,"ropwc",1),     "ropwc 1 ok");
    chk(legal_with(ApuVenus,"vtxburst",1),  "vtxburst 1 ok");
    // Seam-1b: RastPipes fans the rasterizer out over {1,2,4,8} pipes
    // (8 = 2D 16x16 tile partition); 0 selects the single-pipe default.
    // 3/5/6/7/16/... are illegal.
    chk(legal_with(ApuVenus,"rastpipes",0), "rastpipes 0 ok");
    chk(legal_with(ApuVenus,"rastpipes",1), "rastpipes 1 ok");
    chk(legal_with(ApuVenus,"rastpipes",2), "rastpipes 2 ok");
    chk(legal_with(ApuVenus,"rastpipes",4), "rastpipes 4 ok");
    chk(legal_with(ApuVenus,"rastpipes",8), "rastpipes 8 ok");
    chk(!legal_with(ApuVenus,"rastpipes",3), "rastpipes 3 illegal");
    chk(!legal_with(ApuVenus,"rastpipes",5), "rastpipes 5 illegal");
    chk(!legal_with(ApuVenus,"rastpipes",16), "rastpipes 16 illegal");
    // Wave-36 GeomFeEn: a single enable bit, legal on any VenusEn base
    // (the cluster self-disables it when the effective pipe count <=1).
    chk(legal_with(ApuVenus,"geofe",0), "geofe 0 ok");
    chk(legal_with(ApuVenus,"geofe",1), "geofe 1 ok (venus)");
    chk(legal_with(ApuVenusPerf,"geofe",1), "perf geofe ok");
    chk(legal_with(ApuVenus,"quadpipe",1), "quad queue independent of arithmetic width");
    chk(!legal_with(ApuVenusPerf,"ahead",1), "lookahead needs quad context");
    chk(!legal_with(ApuVenus,"roppipe",1), "drain needs fast ROP and combiner");
    chk(legal_with(ApuVenusMax,"roppipe",1), "opaque drain legal");
    // Wave-N DepthPipeEn: Venus-only single-beat depth prefetch pipe.
    chk(legal_with(ApuVenus,"depthpipe",1), "depthpipe venus ok");
    chk(!legal_with(ApuOff,"depthpipe",1), "depthpipe off illegal");
    // Wave-N TileFineEn: needs >=4 effective pipes; coexists with
    // TileBufEn (the tile buffer uses a fixed [15:4]/[3:0] window that is
    // independent of the TS tile split).
    chk(!legal_with(ApuVenus,"tilefine",1), "tilefine needs >=4 pipes");
    chk(legal_with(ApuVenusMax,"tilefine",1), "tilefine+tilebuf legal");
    begin
      apu_cfg_t tf;
      tf = ApuVenusMax; tf.TileBufEn = 1'b0;
      chk(legal_with(tf,"tilefine",1), "tilefine 8 pipes no tilebuf ok");
      tf.RastPipes = unsigned'(2);
      chk(!legal_with(tf,"tilefine",1), "tilefine 2 pipes illegal");
    end
    // Cut-1 RopBlendEn: the dedicated blend/RMW drain needs the
    // concurrent ROP-pipe drain (RopPipeEn) plus the enabled Venus path.
    chk(!legal_with(ApuVenusMax,"ropblend",1), "ropblend needs roppipe");
    chk(!legal_with(ApuOff,"ropblend",1), "ropblend off illegal");
    begin
      apu_cfg_t rb;
      rb = ApuVenusMax; rb.RopPipeEn = 1'b1;
      chk(legal_with(rb,"ropblend",1), "ropblend+roppipe legal");
      rb.RopPipeEn = 1'b0;
      chk(!legal_with(rb,"ropblend",1), "ropblend without roppipe illegal");
    end
    // Cut-3 BatPipeEn: requires GeomFeEn and >=2 effective raster pipes.
    chk(!legal_with(ApuVenus,"batpipe",1), "batpipe single-pipe illegal");
    chk(!legal_with(ApuOff,"batpipe",1), "batpipe off illegal");
    chk(legal_with(ApuVenusPerf,"batpipe",1), "batpipe perf 2p geofe ok");
    chk(legal_with(ApuVenusMax,"batpipe",1), "batpipe max 8p geofe ok");
    begin
      apu_cfg_t bp;
      bp = ApuVenusMax; bp.GeomFeEn = 1'b0;
      chk(!legal_with(bp,"batpipe",1), "batpipe without geofe illegal");
    end
    // Cut-4 TileRcacheEn + ExtDmaChannels.
    chk(legal_with(ApuVenus,"tilercache",1), "tilercache venus ok");
    chk(!legal_with(ApuOff,"tilercache",1), "tilercache off illegal");
    chk(apu_eff_ext_dma_channels(ApuVenus)==1 &&
        apu_eff_ext_dma_channels(ApuVenusMax)==1, "eff extdma default 1");
    chk(legal_with(ApuVenusMax,"extdma",0), "extdma 0 ok");
    chk(legal_with(ApuVenusMax,"extdma",2), "extdma 2 on 4ch ok");
    chk(legal_with(ApuVenusMax,"extdma",4), "extdma 4 on 4ch ok");
    chk(!legal_with(ApuVenusUltra,"extdma",4), "extdma > memchannels illegal");
    chk(!legal_with(ApuVenusMax,"extdma",3), "extdma 3 illegal");
    chk(!legal_with(ApuOff,"extdma",2), "extdma off illegal");
    begin
      apu_cfg_t stream;
      stream = ApuVenusPerf;
      stream.QuadPipeEn = 1'b1;
      chk(legal_with(stream,"ahead",1), "lookahead with four FMA lanes");
    end
    chk(!legal_with(ApuVenus,"primearly",1), "early multicast requires geometry producer");
    chk(legal_with(ApuVenusPerf,"primearly",1), "early multicast on multi-pipe");
    chk(!legal_with(ApuVenus,"primdepth",2), "no queues on legacy");
    chk(!legal_with(ApuVenusPerf,"primdepth",3), "reject non-power-of-two depth");
    chk(legal_with(ApuVenusPerf,"primdepth",2), "two primitive slots");
    chk(legal_with(ApuVenusUltra,"primdepth",4), "four primitive slots");
    chk(legal_with(ApuVenusMax,"primdepth",8), "eight primitive slots");
    // Wave-39 DrawQueueEn: a single enable bit gated only on Enable —
    // it buffers the cmdexec->rast draw seam on any enabled APU, so it
    // is NOT Venus-gated (unlike the throughput group).
    chk(legal_with(ApuVenus,"drawqueue",0), "drawqueue 0 ok");
    chk(legal_with(ApuVenus,"drawqueue",1), "drawqueue 1 ok (venus)");
    chk(legal_with(ApuVenusPerf,"drawqueue",1), "perf drawqueue ok");
    chk(legal_with(ApuP1Transport,"drawqueue",1), "p1 drawqueue ok (enable-gated)");
    // CS-7 MemOutstPerPort: 0 (legacy->1) or {1,2,4}; 3/5/8/... illegal.
    chk(legal_with(ApuVenus,"memoutst",0), "memoutst 0 ok");
    chk(legal_with(ApuVenus,"memoutst",1), "memoutst 1 ok");
    chk(legal_with(ApuVenus,"memoutst",2), "memoutst 2 ok");
    chk(legal_with(ApuVenus,"memoutst",4), "memoutst 4 ok");
    chk(!legal_with(ApuVenus,"memoutst",3), "memoutst 3 illegal");
    chk(!legal_with(ApuVenus,"memoutst",5), "memoutst 5 illegal");
    chk(!legal_with(ApuVenus,"memoutst",8), "memoutst 8 illegal");
    // Seam-3b MemChannels: 0 (legacy->1) or {1,2,4}; 3/8+ illegal.
    chk(legal_with(ApuVenus,"memchannels",0), "memchannels 0 ok");
    chk(legal_with(ApuVenus,"memchannels",1), "memchannels 1 ok");
    chk(legal_with(ApuVenus,"memchannels",2), "memchannels 2 ok");
    chk(legal_with(ApuVenus,"memchannels",4), "memchannels 4 ok");
    chk(!legal_with(ApuVenus,"memchannels",3), "memchannels 3 illegal");
    chk(!legal_with(ApuVenus,"memchannels",8), "memchannels 8 illegal");
    // CS-4 TexUnitEn: a single bit, legal only under VenusEn.
    chk(legal_with(ApuVenus,"texunit",0), "texunit 0 ok");
    chk(legal_with(ApuVenus,"texunit",1), "texunit 1 ok (venus)");
    chk(legal_with(ApuVenusPerf,"texunit",1), "perf texunit ok");
    // CS-5 WavePipeEn: a single bit, legal only under VenusEn.
    chk(legal_with(ApuVenus,"wavepipe",0), "wavepipe 0 ok");
    chk(legal_with(ApuVenus,"wavepipe",1), "wavepipe 1 ok (venus)");
    chk(legal_with(ApuVenusPerf,"wavepipe",1), "perf wavepipe ok");
    // Seam-2b TexUnits: 0 = 1-per-core; else pow2 in [1, ShaderCores] and
    // requires TexUnitEn.  ApuVenus has TexUnitEn=0 -> any nonzero illegal.
    chk(legal_with(ApuVenus,"texunits",0),  "texunits 0 ok");
    chk(!legal_with(ApuVenus,"texunits",2), "texunits needs TexUnitEn");
    // Ultra base: TexUnitEn=1, ShaderCores=8 -> pow2 <= 8 legal.
    chk(legal_with(ApuVenusUltra,"texunits",0), "texunits 0 ok (ultra)");
    chk(legal_with(ApuVenusUltra,"texunits",1), "texunits 1 ok");
    chk(legal_with(ApuVenusUltra,"texunits",2), "texunits 2 ok");
    chk(legal_with(ApuVenusUltra,"texunits",8), "texunits 8 ok (==cores)");
    chk(!legal_with(ApuVenusUltra,"texunits",3),  "texunits 3 illegal (non-pow2)");
    chk(!legal_with(ApuVenusUltra,"texunits",5),  "texunits 5 illegal (non-pow2)");
    chk(!legal_with(ApuVenusUltra,"texunits",16), "texunits 16 illegal (>cores)");
    // Max base: ShaderCores=16 -> texunits 16 (=cores) is legal.
    chk(legal_with(ApuVenusMax,"texunits",16), "texunits 16 ok (max cores)");
    // ApuVenus has InterpFmaLanes=0 (eff 2) -> InterpPipeEn=1 illegal.
    chk(!legal_with(ApuVenus,"interpipe",1), "interpipe needs ifma>=4");
    chk(legal_with(ApuVenusPerf,"interpipe",1), "perf interpipe ok");
    begin
      apu_cfg_t c;
      // InterpPipeEn=1 with the legacy 2-lane FMA is illegal...
      c = ApuVenus; c.InterpPipeEn = 1'b1; c.InterpFmaLanes = unsigned'(2);
      chk(!apu_cfg_legal(c), "interpipe+ifma2 illegal");
      c.InterpFmaLanes = unsigned'(0);   // 0 -> eff 2, still illegal
      chk(!apu_cfg_legal(c), "interpipe+ifma0 illegal");
      c.InterpFmaLanes = unsigned'(4);   // 4-lane FMA -> legal
      chk(apu_cfg_legal(c), "interpipe+ifma4 legal");
      // ...and InterpPipeEn=0 stays legal at any legal IFMA value.
      c.InterpPipeEn = 1'b0; c.InterpFmaLanes = unsigned'(2);
      chk(apu_cfg_legal(c), "no-interpipe+ifma2 legal");
    end
    begin
      apu_cfg_t c;
      // Wave-36: GeomFeEn is rejected when the APU is disabled
      // (Enable=0) even on a VenusEn base, and accepted once enabled.
      c = ApuVenus; c.GeomFeEn = 1'b1; c.Enable = 1'b0;
      chk(!apu_cfg_legal(c), "geofe+!enable illegal");
      c.Enable = 1'b1;
      chk(apu_cfg_legal(c), "geofe+enable legal");
      // ...and GeomFeEn=0 stays legal with Enable=0 (baseline).
      c.GeomFeEn = 1'b0; c.Enable = 1'b0;
      chk(apu_cfg_legal(c), "no-geofe+!enable legal");
      // Wave-39: DrawQueueEn is likewise rejected with Enable=0 and
      // accepted once the APU is enabled.
      c = ApuVenus; c.DrawQueueEn = 1'b1; c.Enable = 1'b0;
      chk(!apu_cfg_legal(c), "drawqueue+!enable illegal");
      c.Enable = 1'b1;
      chk(apu_cfg_legal(c), "drawqueue+enable legal");
      c.DrawQueueEn = 1'b0; c.Enable = 1'b0;
      chk(apu_cfg_legal(c), "no-drawqueue+!enable legal");
    end
    // TileBufEn / TessGsEn are single bits — any nonzero is the enable.
    chk(legal_with(ApuVenus,"tilebuf",1), "tilebuf 1 ok");
    chk(legal_with(ApuVenus,"tessgs",1),  "tessgs 1 ok");

    // ---- non-Venus base: ANY non-legacy throughput value is illegal ------
    chk(!legal_with(ApuOff,"cores",4),      "off cores4 illegal");
    chk(!legal_with(ApuOff,"tilebuf",1),    "off tilebuf illegal");
    chk(!legal_with(ApuOff,"clearburst",8), "off clearburst8 illegal");
    chk(!legal_with(ApuOff,"scanquads",2),  "off scanquads2 illegal");
    chk(!legal_with(ApuOff,"tessgs",1),     "off tessgs illegal");
    chk(!legal_with(ApuOff,"ifmalanes",4),  "off ifmalanes4 illegal");
    chk(!legal_with(ApuOff,"ropfast",1),    "off ropfast illegal");
    chk(!legal_with(ApuOff,"interpipe",1),  "off interpipe illegal");
    chk(!legal_with(ApuOff,"ropwc",1),      "off ropwc illegal");
    chk(!legal_with(ApuOff,"vtxburst",1),   "off vtxburst illegal");
    chk(!legal_with(ApuOff,"rastpipes",2),  "off rastpipes2 illegal");
    chk(!legal_with(ApuOff,"geofe",1),      "off geofe1 illegal");
    chk(!legal_with(ApuP1Transport,"geofe",1), "p1 geofe1 illegal");
    // DrawQueueEn is Enable-gated only: ApuOff (Enable=0) rejects it,
    // but enabled non-Venus bases still accept it (see the VenusEn
    // section above — it is deliberately not part of the throughput
    // group that !VenusEn rejects).
    chk(!legal_with(ApuOff,"drawqueue",1),  "off drawqueue1 illegal");
    chk(!legal_with(ApuOff,"memoutst",2),   "off memoutst2 illegal");
    chk(!legal_with(ApuOff,"memchannels",1), "off memchannels1 illegal");
    chk(!legal_with(ApuOff,"memchannels",2), "off memchannels2 illegal");
    chk(!legal_with(ApuOff,"memchannels",4), "off memchannels4 illegal");
    chk(!legal_with(ApuOff,"texunit",1),    "off texunit1 illegal");
    chk(!legal_with(ApuP1Transport,"texunit",1), "p1 texunit1 illegal");
    chk(!legal_with(ApuOff,"wavepipe",1),   "off wavepipe1 illegal");
    chk(!legal_with(ApuP1Transport,"wavepipe",1), "p1 wavepipe1 illegal");
    chk(!legal_with(ApuP1Transport,"vtxcache",32), "p1 vtxcache32 illegal");
    // ...but all-zero throughput on a non-Venus base stays legal.
    chk(legal_with(ApuOff,"cores",0) && legal_with(ApuOff,"tilebuf",0) &&
        legal_with(ApuOff,"clearburst",0) && legal_with(ApuOff,"scanquads",0) &&
        legal_with(ApuOff,"ifmalanes",0) && legal_with(ApuOff,"ropfast",0) &&
        legal_with(ApuOff,"interpipe",0) && legal_with(ApuOff,"ropwc",0) &&
        legal_with(ApuOff,"vtxburst",0) && legal_with(ApuOff,"rastpipes",0) &&
        legal_with(ApuOff,"geofe",0) && legal_with(ApuOff,"drawqueue",0) &&
        legal_with(ApuOff,"memoutst",0) && legal_with(ApuOff,"memchannels",0) &&
        legal_with(ApuOff,"texunit",0) &&
        legal_with(ApuOff,"wavepipe",0),
        "off all-zero throughput legal");

    // ApuVenusMax (16 cores = 128 lanes, 8 rast pipes, 4 mem channels, all opts)
    chk(apu_cfg_legal(ApuVenusMax), "ApuVenusMax legal");
    chk(apu_eff_shader_cores(ApuVenusMax) == 16, "Max 16 cores");
    chk(apu_eff_shader_lanes(ApuVenusMax) == 8, "Max 8 lanes");
    chk(apu_eff_max_waves(ApuVenusMax) == 64, "Max 64 waves");
    chk(apu_eff_rast_pipes(ApuVenusMax) == 8, "Max 8 rast pipes");
    chk(ApuVenusMax.RastPipes == 8, "Max RastPipes field =8");
    chk(apu_eff_mem_channels(ApuVenusMax) == 4, "Max 4 mem channels");
    chk(ApuVenusMax.MemChannels == 4, "Max MemChannels field =4");
    chk(apu_eff_mem_outst(ApuVenusMax) == 4, "Max 4 mem outst");
    chk(apu_eff_rop_wc_en(ApuVenusMax) == 1'b1, "Max ropwc");
    chk(ApuVenusMax.TexUnitEn == 1'b1 && ApuVenusMax.WavePipeEn == 1'b1,
        "Max texunit+wavepipe");

    // ApuHyp8Venus: hartless hyp8 preset legal across 1x1, 1x2 SMT2, and 4x2 MC
    begin
      config_pkg::cva6_cfg_t c1x1, c1x2, c4x2;
      apu_cfg_t dev;
      c1x1 = '0; c1x1.NrCores = 1; c1x1.NrHarts = 1;
      c1x2 = '0; c1x2.NrCores = 1; c1x2.NrHarts = 2;
      c4x2 = '0; c4x2.NrCores = 4; c4x2.NrHarts = 2;
      chk(apu_cfg_legal(ApuHyp8Venus), "ApuHyp8Venus legal");
      chk(ApuHyp8Venus.FirmwareHart == APU_FW_HART_UNASSIGNED &&
          ApuHyp8Venus.FirmwareRamBytes == 64'h0, "ApuHyp8Venus hartless");
      chk(ApuHyp8Venus.RopBlendEn && ApuHyp8Venus.TileRcacheEn &&
          ApuHyp8Venus.DepthPipeEn && ApuHyp8Venus.BatPipeEn, "ApuHyp8Venus stream stack");
      chk(apu_soc_legal(ApuHyp8Venus, c1x1), "ApuHyp8Venus 1x1 hyp8 scalar legal");
      chk(apu_soc_legal(ApuHyp8Venus, c1x2), "ApuHyp8Venus 1x2 hyp8 smt2 legal");
      chk(apu_soc_legal(ApuHyp8Venus, c4x2), "ApuHyp8Venus 4x2 hyp8 mc legal");
      dev=ApuHyp8Venus; dev.ShaderLanes=4; dev.MaxWaves=32;
      chk(!apu_soc_legal(dev,c1x1), "4x32 cannot expose Venus");
      dev.MaxWaves=64; chk(apu_soc_legal(dev,c1x1), "4x64 Venus");
      dev.ShaderLanes=8; dev.MaxWaves=16; chk(!apu_soc_legal(dev,c1x1), "8x16 cannot expose Venus");
      dev.MaxWaves=32; chk(apu_soc_legal(dev,c1x1), "8x32 Venus");
    end

    if (fails == 0)
      $display("PASS tb_apu_cfg_throughput checks=%0d", checks);
    else
      $display("FAIL tb_apu_cfg_throughput checks=%0d fails=%0d", checks, fails);
    $finish;
  end
endmodule

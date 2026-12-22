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
        ApuVenusPerf.InterpPipeEn && !ApuVenusPerf.RopWcEn &&
        ApuVenusPerf.VtxBurstEn && ApuVenusPerf.RastPipes==2,
        "ApuVenusPerf FP6-B/FP10-C/Wave4/Wave6 knobs");
    chk(ApuVenusUltra.InterpPipeEn && !ApuVenusUltra.RopWcEn &&
        ApuVenusUltra.VtxBurstEn && ApuVenusUltra.RastPipes==2,
        "ApuVenusUltra Wave4/Wave6 knobs");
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
        apu_eff_rop_wc_en(ApuVenusPerf)==0 &&
        apu_eff_vtx_burst_en(ApuVenusPerf)==1, "eff wave4 perf/ultra=on");
    chk(apu_eff_rast_pipes(ApuVenus)==1 &&
        apu_eff_rast_pipes(ApuVenusDisplay)==1 &&
        apu_eff_rast_pipes(ApuVenusPerf)==2 &&
        apu_eff_rast_pipes(ApuVenusUltra)==2, "eff rastpipes presets");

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
    // Wave-6: RastPipes fans the rasterizer out over {1,2,4} pipes;
    // 0 selects the single-pipe default.  3/5/8/... are illegal.
    chk(legal_with(ApuVenus,"rastpipes",0), "rastpipes 0 ok");
    chk(legal_with(ApuVenus,"rastpipes",1), "rastpipes 1 ok");
    chk(legal_with(ApuVenus,"rastpipes",2), "rastpipes 2 ok");
    chk(legal_with(ApuVenus,"rastpipes",4), "rastpipes 4 ok");
    chk(!legal_with(ApuVenus,"rastpipes",3), "rastpipes 3 illegal");
    chk(!legal_with(ApuVenus,"rastpipes",5), "rastpipes 5 illegal");
    chk(!legal_with(ApuVenus,"rastpipes",8), "rastpipes 8 illegal");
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
    chk(!legal_with(ApuP1Transport,"vtxcache",32), "p1 vtxcache32 illegal");
    // ...but all-zero throughput on a non-Venus base stays legal.
    chk(legal_with(ApuOff,"cores",0) && legal_with(ApuOff,"tilebuf",0) &&
        legal_with(ApuOff,"clearburst",0) && legal_with(ApuOff,"scanquads",0) &&
        legal_with(ApuOff,"ifmalanes",0) && legal_with(ApuOff,"ropfast",0) &&
        legal_with(ApuOff,"interpipe",0) && legal_with(ApuOff,"ropwc",0) &&
        legal_with(ApuOff,"vtxburst",0) && legal_with(ApuOff,"rastpipes",0),
        "off all-zero throughput legal");

    if (fails == 0)
      $display("PASS tb_apu_cfg_throughput checks=%0d", checks);
    else
      $display("FAIL tb_apu_cfg_throughput checks=%0d fails=%0d", checks, fails);
    $finish;
  end
endmodule

  // load_unit assertion "DcacheIdWidth parameter is not wide enough to
  // encode pending loads" fires at time 0. g6lc64_smt2 already carries
  // this fix ("G1n: hang-7 raised NrLoadBufEntries to 8; 1-bit D\$ rid
  // truncated"); it was never propagated to the OoO packages, which
  // could not reach simulation to expose it.
  localparam G6LCConfigDcacheIdWidth = 5;  // hyp8-mc: NrLoadBufEntries floors at NrIssuePorts*4 = 32 (r71: 3 fired the time-0 assert on model2)
  localparam G6LCConfigMemTidWidth = 4;

  localparam G6LCConfigWtDcacheWbufDepth = 8;
  // T28 (2026-10-14): the SL-W post-ACK fixup queue is ON here as on smt2.
  // With depth 0 the L1-stale class is live on this WT package: OpenSBI's FDT
  // walk read a stack word 13 cycles after the store buffer handed its store
  // to the dcache and got the line's previous content (fw_platform_init
  // fail-wfi, Spike lockstep at retirement 6,537; prof-t28fst).
  // T34 (2026-10-14): the depth-2 queue's full-queue fallback is the prime
  // suspect for the two stale-read kernel oopses seen with T28-T33 in (a NULL
  // task->cgroups at 1 s, a half-written device_node pointer in of_irq_init);
  // the queue is the wbuffer depth so every in-flight write-through is fixed up.
  localparam G6LCConfigWtDcacheFixupDepth = 8;
  localparam G6LCConfigWtDcacheFixupVoidKeepEn = 1'b0;

  localparam G6LCConfigNrScoreboardEntries = 32;

  localparam G6LCConfigNrLoadPipeRegs = 1;
  localparam G6LCConfigNrStorePipeRegs = 0;
  localparam G6LCConfigNrLoadBufEntries = 8;

  localparam G6LCConfigRASDepth = 2;
  localparam G6LCConfigBTBEntries = 32;
  localparam G6LCConfigBHTEntries = 128;

  localparam G6LCConfigTvalEn = 1;

  localparam G6LCConfigNrPMPEntries = 8;

  localparam G6LCConfigPerfCounterEn = 1;

  localparam config_pkg::cache_type_t G6LCConfigDcacheType = config_pkg::HPDCACHE_WT;

  localparam G6LCConfigMmuPresent = 1;

  localparam G6LCConfigRvfiTrace = 1;

  localparam config_pkg::g6lc_user_cfg_t g6lc_cfg = '{
      XLEN: unsigned'(G6LCConfigXlen),
      VLEN: unsigned'(64),
      FpgaEn: bit'(0),  // for Xilinx and Altera
      FpgaAlteraEn: bit'(0),  // for Altera (only)
      TechnoCut: bit'(0),
      SuperscalarEn: bit'(1),
      NrIssuePorts: unsigned'(8),  // hyp8-mc: 8-wide issue (max legal)
      FetchWidth: unsigned'(64),   // hyp8-mc: fetch-bound 8-issue on the hardened 64-bit path (r72 A)
      ALUBypass: bit'(0),
      NrCommitPorts: unsigned'(2),
      AxiAddrWidth: unsigned'(G6LCConfigAxiAddrWidth),
      AxiDataWidth: unsigned'(G6LCConfigAxiDataWidth),
      AxiIdWidth: unsigned'(G6LCConfigAxiIdWidth),
      AxiUserWidth: unsigned'(G6LCConfigDataUserWidth),
      MemTidWidth: unsigned'(G6LCConfigMemTidWidth),
      NrLoadBufEntries: unsigned'(G6LCConfigNrLoadBufEntries),
      RVF: bit'(G6LCConfigRVF),
      RVD: bit'(G6LCConfigRVD),
      XF16: bit'(G6LCConfigF16En),
      XF16ALT: bit'(G6LCConfigF16AltEn),
      XF8: bit'(G6LCConfigF8En),
      RVA: bit'(G6LCConfigAExtEn),
      RVZacas: bit'(1),  // Zacas AMOCAS.W/D — Linux-boot DTS advertises zacas
      RVB: bit'(G6LCConfigBExtEn),
      ZKN: bit'(1),
      RVV: bit'(G6LCConfigVExtEn),
      RVC: bit'(G6LCConfigCExtEn),
      RVH: bit'(G6LCConfigHExtEn),
      RVZCB: bit'(G6LCConfigZcbExtEn),
      RVZCMT: bit'(0),
      RVZCMP: bit'(G6LCConfigZcmpExtEn),
      XFVec: bit'(G6LCConfigFVecEn),
      CvxifEn: bit'(G6LCConfigCvxifEn),
      CoproType: config_pkg::COPRO_NONE,
      AiCfg: config_pkg::AiCfgOff,
      RVZiCond: bit'(G6LCConfigRVZiCond),
      // Zicbom: full execute path implemented (decode_s2/s3 -> store_unit ->
      // stb_drain -> wt_dcache cmo_op -> hpdcache_subsystem). Held at 0 only
      // pending CBO-suite qualification; enable for the cbo.clean/inval/flush
      // directed run per RFIX-131a backlog.
      RVZiCbom: bit'(1),
      RVZiCboz: bit'(1),
      RVZiCbop: bit'(1),
      RVZicntr: bit'(1),
      RVZihpm: bit'(1),
      // 89d3dadd0 ISA-knob port. NOP/hint-class decode-only extensions are
      // WT boundary — without the attributes the L2/L3 chain is a bypass
      // (T8a). Inclusive off; tag SRAM and write-update per the reference.
      WtAxiAllocEn: bit'(0),  // HPDCACHE mem_to_axi emits cacheable allocation attrs internally; WT-shim knob must stay off
      L3InclusiveEn: bit'(0),
      L2TagSramEn: bit'(1),
      L2WriteUpdateEn: bit'(1),
      L2CmoEn: bit'(1),
      L2PostedWriteEn: bit'(1),

      L2WriteTrackDepth: unsigned'(4),
      L2ReadTrackDepth: unsigned'(4),
      L2PrefetchEn: bit'(1),
      // Hitmax directed SQL (mc_l2_write_read/mc_l3_stride_scan) confirms
      // the combined operating point: L2 prefetch with warm-evict allocation,
      // L2 MSHR depth 4, and independent deep L3 lookahead. Write/read improved
      // to 355,306 cycles with 82.0% L2 and 48.4% L3 hit conversion; scan
      // completed in 682,915 cycles versus 693,516 baseline with L2 hit
      // coverage raised from 0.2% to 28.5% while L3 conditional hit coverage
      // remained 89.7%. Keep L2 geometry at the validated 4/4/quiet2 point and
      // use independent L3 8/8/quiet0 lookahead; exact zero requires
      // L3PfGeometryEn because zero otherwise means inherit.
      L2PfStreams: unsigned'(4),
      L2PfDistance: unsigned'(4),
      L2PfStrideEn: bit'(1),
      L2PfMshrReserve: unsigned'(1),
      L2PfMaxOutstanding: unsigned'(4),
      L2PfQuiet: unsigned'(2),
      L2PfEvictEn: bit'(1),
      L3PfGeometryEn: bit'(1),
      L3PfDistance: unsigned'(8),
      L3PfMaxOutstanding: unsigned'(8),
      L3PfQuiet: unsigned'(0),
      L3PrefetchEn: bit'(1),
      SharedTlbDepth: int'(64),

      NrLoadPipeRegs: int'(G6LCConfigNrLoadPipeRegs),
      NrStorePipeRegs: int'(G6LCConfigNrStorePipeRegs),
      DcacheIdWidth: int'(G6LCConfigDcacheIdWidth),
      StoramicEn: bit'(0),
      StoramicCheckpointEn: bit'(0),
      StoramicIoEn: bit'(0)
  };

  // The hyp8 redesign seam — every `// hyp8:` knob bound at compile time.
  // -DG6LC_HYP8_DEEP selects the r76 deep-publish profile (Hyp8 with
  // LoadPubStages==2), same seam style as G6LC_HYP8_SMT2.
`ifdef G6LC_HYP8_DEEP
  localparam g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfgSel = g6lc_hyp_pkg::Hyp8Deep;
`else
  localparam g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfgSel = g6lc_hyp_pkg::Hyp8;
`endif
  // r127: the profile now reaches the MMU, the LSU and the D$ (it stopped at
  // ex_stage / the cache subsystem before). The default binding keeps the
  // MMU staging every boot witness ran (g6lc_hyp_pkg::hyp_mmu_unstaged);
  // -DG6LC_HYP8_MMU_STAGED binds the profile as declared.
`ifdef G6LC_HYP8_MMU_STAGED
  localparam g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfgMmu = HypCfgSel;
`else
  localparam g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfgMmu =
      g6lc_hyp_pkg::hyp_mmu_unstaged(HypCfgSel);
`endif
  // r127 B2: -DG6LC_HYP8_IQSTEER2 selects the early IQ bank steer
  // (IqSteerStages=2); the default keeps the same-cycle steer.
`ifdef G6LC_HYP8_IQSTEER2
  localparam g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfgPre = g6lc_hyp_pkg::hyp_iq_steer2(HypCfgMmu);
`else
  localparam g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfgPre = HypCfgMmu;
`endif
  // r127 AES: -DG6LC_HYP8_AES3 selects the 3-stage AES/SHA pipe (AesStages=3);
  // composes with the IQSTEER2/MMU seams above. Default AesStages==1 is
  // bit/cycle-identical to the pre-change netlist.
`ifdef G6LC_HYP8_AES3
  localparam g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = g6lc_hyp_pkg::hyp_aes3(HypCfgPre);
`else
  localparam g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = HypCfgPre;
`endif

  // hyp8 bring-up: `initial` is illegal at package scope (a package body
  // parses even under translate_off), so the legality check runs at
  // elaboration time — same condition as the original assert.
  function automatic int hyp_cfg_check(input g6lc_hyp_pkg::g6lc_hyp_cfg_t c);
    if (!g6lc_hyp_pkg::hyp_cfg_ok(c))
      $fatal(1, "g6lc64_hyp8_config_pkg: HypCfg fails hyp_cfg_ok legality");
    return 1;
  endfunction
  localparam int _hyp_cfg_ok_check = hyp_cfg_check(HypCfg);

endpackage

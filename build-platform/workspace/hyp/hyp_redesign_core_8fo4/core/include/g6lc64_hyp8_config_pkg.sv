// Copyright 2021 Thales DIS design services SAS
//
// Licensed under the Solderpad Hardware Licence, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.0
// You may obtain a copy of the License at https://solderpad.org/licenses/
//
// hyp8 configuration package: the design's single compile-time config.
// Derived from the out-of-order config package; every field is verbatim
// except where a `// hyp8:` note marks a departure. The target is 8 FO4 per
// cycle (5 GHz nameplate at fo4_ps = 20, margin 0.2) — indicative,
// un-linted, un-simulated. Redesign knobs live in g6lc_hyp_pkg and are
// bound into the design via the `HypCfg` localparam at the bottom.
// Copyright (c) 2026 Etienne Cimon
// Original Author: Jean-Roch COULON - Thales

// ---- Licensing provenance (see LICENSE, LICENSE.CERN-OHL-S, NOTICE) --------
// The original work of the copyright holders named above remains licensed
// under the license stated above, and that grant is unaffected.
// Modifications (c) 2026 Etienne Cimon: hyp8 profile derived from the out-of-order config package template.
// Etienne Cimon offers this file AS A WHOLE under the dual licence below.
// Expressed as a non-SPDX tag because SPDX has no operator for "whole is X,
// portions remain Y"; the machine-readable form is in REUSE.toml.
// Outbound-License: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial


package g6lc_config_pkg;

  localparam G6LCConfigXlen = 64;

  localparam G6LCConfigRVF = 1;
  localparam G6LCConfigRVD = 1;
  localparam G6LCConfigF16En = 0;
  localparam G6LCConfigF16AltEn = 0;
  localparam G6LCConfigF8En = 0;
  localparam G6LCConfigFVecEn = 0;

  // 0: see g6lc64_smt2_config_pkg.sv -- CVXIF offload is issue-port-0 only, so
  // CvxifEn on a multi-issue core drops illegal-instruction exceptions.
  localparam G6LCConfigCvxifEn = 0;
  localparam G6LCConfigCExtEn = 1;
  localparam G6LCConfigZcbExtEn = 1;
  localparam G6LCConfigZcmpExtEn = 0;
  localparam G6LCConfigAExtEn = 1;
  localparam G6LCConfigHExtEn = 0;  // always disabled
  localparam G6LCConfigBExtEn = 1;
  localparam G6LCConfigVExtEn = 0;
  localparam G6LCConfigRVZiCond = 1;

  // hyp8 SMT2 integration seam: the default source profile stays
  // single-hart; -DG6LC_HYP8_SMT2 selects the two-hart configuration.
`ifdef G6LC_HYP8_SMT2
  localparam int unsigned G6LCConfigNrHarts = 2;
`else
  localparam int unsigned G6LCConfigNrHarts = 1;
`endif

  localparam G6LCConfigAxiIdWidth = 4;
  localparam G6LCConfigAxiAddrWidth = 64;
  localparam G6LCConfigAxiDataWidth = 64;
  localparam G6LCConfigFetchUserEn = 0;
  localparam G6LCConfigFetchUserWidth = G6LCConfigXlen;
  localparam G6LCConfigDataUserEn = 0;
  localparam G6LCConfigDataUserWidth = G6LCConfigXlen;

  localparam G6LCConfigIcacheByteSize = 32768;
  localparam G6LCConfigIcacheSetAssoc = 8;
  localparam G6LCConfigIcacheLineWidth = 128;
  localparam G6LCConfigDcacheByteSize = 32768;
  localparam G6LCConfigDcacheSetAssoc = 8;
  localparam G6LCConfigDcacheLineWidth = 128;

  localparam G6LCConfigDcacheFlushOnFence = 1'b0;
  localparam G6LCConfigDcacheFlushOnFenceI = 1'b0;
  localparam G6LCConfigDcacheInvalidateOnFlush = 1'b0;

  // 8 load-buffer entries need 3 bits of D\$ request id. At 1 the
  // load_unit assertion "DcacheIdWidth parameter is not wide enough to
  // encode pending loads" fires at time 0. g6lc64_smt2 already carries
  // this fix ("G1n: hang-7 raised NrLoadBufEntries to 8; 1-bit D\$ rid
  // truncated"); it was never propagated to the OoO packages, which
  // could not reach simulation to expose it.
  localparam G6LCConfigDcacheIdWidth = 4;
  // G6LC run-13653 C3 (VALIDATED): widen the D$<->memory transaction-ID space
  // so the WT write buffer keeps more write bursts in flight.
  // DCACHE_MAX_TX = 2^MemTidWidth (build_config_pkg.sv): 2->4 tx, 3->8 tx.
  // Boot census showed rtab_full (= &tx_vld_i, all write-tx slots busy) for
  // 55.5M cycles (2.77%) + a pathological dc_gnt=0 window @cyc 78-96M.
  // AxiIdWidth=4 leaves 16 AXI IDs so 8 write tx fit with headroom for the
  // read path (dedicated RdTxId) and icache; reads are unaffected.
  // Measured @DramLatency=80, st_stream (400K-cyc budget, both reps identical):
  //   MemTidWidth=2: ipc=0.188 rtab_full=379710 wbuf_full=360925 dmiss=18776
  //   MemTidWidth=3: ipc=0.359 rtab_full=250656 wbuf_full=326751 dmiss=35856
  //   -> +91% store IPC, -34% tx saturation. Correctness: spo_st_fwd/amocas_d/
  //      boot_sanity/l2_write_read/ldstale_sv39 all PASS, zero regression.
  //      (lat=0 benches show no delta: tx_vld only saturates at real DRAM
  //      latency; this is a latency-dependent write-MLP fix.)
  localparam G6LCConfigMemTidWidth = 3;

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
  // WT read-miss MSHR depth: outstanding read fills the missunit tracks in an
  // in-order FIFO (returns matched by AR-acceptance order — all dcache reads
  // share arid=1 and the DRAM model returns bursts in AR order). Was 1
  // (serial single read TX); raised to overlap DRAM-latency read misses.
  localparam G6LCConfigWtDcacheMshrDepth = 4;
  // Dual demand-load read port: two wt_dcache_ctrl instances share the single
  // load_unit stream so two load misses can be outstanding (the missunit MSHR
  // above already tracks the fills). 1 = legacy single load port.
  // Re-enabled (2026-12-19, hyp8-kfix1-wt-lat80): wt_dcache gen_ld_split now
  // bypasses kill_req's dummy data_rvalid combinatorially (preserving same-cycle
  // load_unit rkill_q / ex_pub timing) and gates offers on IDLE + drained rp_v_q,
  // alongside per-port wt_dcache_mem responses and store-side lsu_no_walk
  // hardening. Verified: 29/29 hyp8 smokes pass clean (0 ptw-err/bus-err),
  // mc_readmlp -14.28% cyc (mshr_occ 2-3 = 71%), 10/10 benches pass.
  localparam G6LCConfigWtDcacheLoadPorts = 2;

  localparam G6LCConfigNrScoreboardEntries = 64;

  localparam G6LCConfigNrLoadPipeRegs = 1;
  localparam G6LCConfigNrStorePipeRegs = 0;
  localparam G6LCConfigNrLoadBufEntries = 8;

  localparam G6LCConfigRASDepth = 16;
  localparam G6LCConfigBTBEntries = 128;
  localparam G6LCConfigBHTEntries = 128;

  localparam G6LCConfigTvalEn = 1;

  localparam G6LCConfigNrPMPEntries = 8;

  localparam G6LCConfigPerfCounterEn = 1;

  localparam config_pkg::cache_type_t G6LCConfigDcacheType = config_pkg::WT;

  localparam G6LCConfigMmuPresent = 1;

  localparam G6LCConfigRvfiTrace = 1;

  localparam config_pkg::g6lc_user_cfg_t g6lc_cfg = '{
      XLEN: unsigned'(G6LCConfigXlen),
      VLEN: unsigned'(64),
      FpgaEn: bit'(0),  // for Xilinx and Altera
      FpgaAlteraEn: bit'(0),  // for Altera (only)
      TechnoCut: bit'(0),
      SuperscalarEn: bit'(1),
      NrIssuePorts: unsigned'(4),
      FetchWidth: unsigned'(128),
      ALUBypass: bit'(0),
      NrCommitPorts: unsigned'(4),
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
      // implemented+enabled; the complex extensions stay 0 until their RTL
      // (g6lc_fp_zfa / g6lc_zicclsm / g6lc_za64rs / g6lc_zawrs_peer /
      // g6lc_pma_zi / g6lc_zabha) is ported and directed-tested — advertising
      // an unimplemented knob would trap legal code, so keep them off.
      RVZimop: bit'(1),     // mop.r.n / mop.rr.n -> ADD x0-class write-0
      RVZcmop: bit'(1),     // c.mop.n -> addi x0,x0,0 (requires RVC)
      RVZihintntl: bit'(1), // ntl.* drop dummy rs2 operand wait
      RVZfhmin: bit'(0),    // pending: FLH/FSH + fcvt H<->S/D
      RVZfa: bit'(0),       // pending: fli/fround/fcvtmod/fminm/fleq/fltq
      RVZicclsm: bit'(1),   // misaligned ldst 2-beat wrap split (g6lc_zicclsm)
      // za64rs: monitor g6lc_axi_lrsc keys reservations on exact AXI address
      // = a legal <=64B contiguous naturally-aligned set; D$ line 128b=16B
      // <=64B so invalidation cannot grow the set. Monitor appears compliant,
      // but held at 0 pending a dedicated za64rs reservation-independence
      // directed test (overlapping-store invalidation edge cases unverified).
      RVZa64rs: bit'(0),
      RVZiccif: bit'(0),    // pending: PMA predicate (g6lc_pma_zi)
      RVZiccrse: bit'(0),   // pending: PMA predicate (g6lc_pma_zi)
      RVZiccamoa: bit'(0),  // pending: PMA predicate (g6lc_pma_zi)
      RVZabha: bit'(0),     // pending: AMO .B/.H + missunit sign-extend
      NrScoreboardEntries: unsigned'(G6LCConfigNrScoreboardEntries),
      PerfCounterEn: bit'(G6LCConfigPerfCounterEn),
      MmuPresent: bit'(G6LCConfigMmuPresent),
      RVS: bit'(1),
      RVU: bit'(1),
      SoftwareInterruptEn: bit'(1),
      HaltAddress: 64'h800,
      ExceptionAddress: 64'h808,
      RASDepth: unsigned'(G6LCConfigRASDepth),
      BTBEntries: unsigned'(G6LCConfigBTBEntries),
      BPType: config_pkg::TAGE_LITE,
      BHTEntries: unsigned'(G6LCConfigBHTEntries),
      BHTHist: unsigned'(3),
      BPGhistLen: unsigned'(32),
      BPTageTables: unsigned'(4),
      BPTageTableEntries: unsigned'(128),
      BPTageTagBits: unsigned'(9),
      BPLoopEn: bit'(1),
      BPIndirectEn: bit'(1),
      BPIndirectEntries: unsigned'(64),
      BPStatCorEn: bit'(1),
      BPCkptDepth: unsigned'(64),
      BPBaseHash: bit'(0),
      DmBaseAddress: 64'h0,
      TvalEn: bit'(G6LCConfigTvalEn),
      DirectVecOnly: bit'(0),
      NrPMPEntries: unsigned'(G6LCConfigNrPMPEntries),
      PMPCfgRstVal: {64{64'h0}},
      PMPAddrRstVal: {64{64'h0}},
      PMPEntryReadOnly: 64'd0,
      PMPNapotEn: bit'(1),
      NOCType: config_pkg::NOC_TYPE_AXI4_ATOP,
      // rfix131a PMA: memory is the only idempotent space -- main memory (the
      // cached region, 1 GiB at 0x8000_0000) and the boot ROM (64 KiB at
      // 0x1_0000). Everything else is non-idempotent: the debug module and
      // the vacant hole below the ROM, the devices and holes between the ROM
      // and main memory (CLINT, PLIC, UART, ...), and everything above main
      // memory up to 2**PLEN. A load there issues only at commit time with
      // the store pipe drained (load_unit paddr_ni / stall_ni /
      // WAIT_SPEC_LOAD), and the I$ does not fetch there speculatively.
      // With all lengths 0, NonIdemPotenceEn was 0 and wrong-path and
      // stale-context loads reached the bus: 18,131 AXI DECERR reads per
      // Linux boot plus speculative reads of device registers
      // (verif/tests/custom/hyp8_spec_bus_clean.S). Rule 0 is the rightmost
      // element.
      NrNonIdempotentRules: unsigned'(3),
      NonIdempotentAddrBase: 1024'({64'h0000_0000_C000_0000, 64'h0002_0000, 64'h0}),
      NonIdempotentLength: 1024'({64'h00FF_FFFF_4000_0000, 64'h7FFE_0000, 64'h1_0000}),
      NrExecuteRegionRules: unsigned'(3),
      ExecuteRegionAddrBase: 1024'({64'h8000_0000, 64'h1_0000, 64'h0}),
      ExecuteRegionLength: 1024'({64'h40000000, 64'h10000, 64'h1000}),
      NrCachedRegionRules: unsigned'(1),
      CachedRegionAddrBase: 1024'({64'h8000_0000}),
      CachedRegionLength: 1024'({64'h40000000}),
      MaxOutstandingStores: unsigned'(8),
      DebugEn: bit'(1),
      SDTRIG: bit'(0),
      Mcontrol6: bit'(0),
      Icount: bit'(0),
      Etrigger: bit'(0),
      Itrigger: bit'(0),
      AxiBurstWriteEn: bit'(0),
      IcacheByteSize: unsigned'(G6LCConfigIcacheByteSize),
      IcacheSetAssoc: unsigned'(G6LCConfigIcacheSetAssoc),
      IcacheLineWidth: unsigned'(G6LCConfigIcacheLineWidth),
      DCacheType: G6LCConfigDcacheType,
      DcacheByteSize: unsigned'(G6LCConfigDcacheByteSize),
      DcacheSetAssoc: unsigned'(G6LCConfigDcacheSetAssoc),
      DcacheLineWidth: unsigned'(G6LCConfigDcacheLineWidth),
      DcacheFlushOnFence: unsigned'(G6LCConfigDcacheFlushOnFence),
      DcacheFlushOnFenceI: unsigned'(G6LCConfigDcacheFlushOnFenceI),
      DcacheInvalidateOnFlush: unsigned'(G6LCConfigDcacheInvalidateOnFlush),
      DataUserEn: unsigned'(G6LCConfigDataUserEn),
      WtDcacheWbufDepth: int'(G6LCConfigWtDcacheWbufDepth),
      WtDcacheFixupDepth: int'(G6LCConfigWtDcacheFixupDepth),
      WtDcacheFixupVoidKeepEn: bit'(G6LCConfigWtDcacheFixupVoidKeepEn),
      WtDcacheMshrDepth: int'(G6LCConfigWtDcacheMshrDepth),
      WtDcacheLoadPorts: int'(G6LCConfigWtDcacheLoadPorts),
      FetchUserWidth: unsigned'(G6LCConfigFetchUserWidth),
      FetchUserEn: unsigned'(G6LCConfigFetchUserEn),
      InstrTlbEntries: int'(16),
      DataTlbEntries: int'(16),
      UseSharedTlb: bit'(1),
      SvnapotEn: bit'(1),
      SstcEn: bit'(1),
      SscofpmfEn: bit'(1),
      ZihintpauseEn: bit'(1),
      SvpbmtEn: bit'(1),
      ZawrsEn: bit'(1),
      // hyp8 L3 integration seam: the default profile keeps the L2/L3
      // engines dark; -DG6LC_HYP8_L3 selects the ooocoh L2->L3->PF->DRAM
      // stack, values copied verbatim from g6lc64_smt2_l3 (the single-
      // core no-hub L3 package; ooocoh-p2-osbi-smt2l3-L0-r2 booted stock
      // OpenSBI on it).
`ifdef G6LC_HYP8_L3
      L2En: bit'(1),
      L2ByteSize: unsigned'(262144),
      L2SetAssoc: unsigned'(8),
      L2LineWidth: unsigned'(512),
      L2MshrDepth: unsigned'(8),
      L2DataBanks: unsigned'(4),
      L2RoundRobinEn: bit'(1),  // LLC (L2 + L3) round-robin victim: WT data traffic is cacheable here (WtAxiAllocEn)
`else
      L2En: bit'(0),
      L2ByteSize: unsigned'(0),
      L2SetAssoc: unsigned'(0),
      L2LineWidth: unsigned'(0),
      L2MshrDepth: unsigned'(0),
      L2DataBanks: unsigned'(0),
      L2RoundRobinEn: bit'(0),
`endif
      NrHarts: unsigned'(G6LCConfigNrHarts),
      SmtPolicy: config_pkg::SMT_HYBRID,
      SmtFetchQuantum: unsigned'(4),
      SmtStarveLimit: unsigned'(16),
      CoreSleepGate: bit'(0),
      NrCores: unsigned'(1),
      CohPolicy: config_pkg::COH_FILTERED,
      SnoopFilterEn: bit'(0),
      SnoopFilterEntries: unsigned'(0),
      CohInvalDepth: unsigned'(0),
      CohAxiStarveLimit: unsigned'(0),
      CohMaxOutstanding: unsigned'(0),
      WayPredEn: bit'(1),
      WayPredEntries: unsigned'(128),
      ReplPolicy: config_pkg::REPL_RRIP,
      HwPrefetchEn: bit'(0),
      HwPrefetchStreams: unsigned'(0),
      DcacheMshrDepth: unsigned'(0),
      FtqDepth: unsigned'(8),
      FdipEn: bit'(1),
      FdipDistance: unsigned'(2),
      IFetchPfEn: bit'(0),
      IFetchPfStreams: unsigned'(0),
      IFetchPfDistance: unsigned'(0),
      IFetchPfMaxOut: unsigned'(0),
      LoopBufEn: bit'(1),
      LoopBufEntries: unsigned'(8),
      SliceOoOEn: bit'(0),
      SliceIstEntries: unsigned'(0),
      SliceAiqDepth: unsigned'(0),
      SliceBiqDepth: unsigned'(0),
      SliceMaxRunahead: unsigned'(0),
      OoOEn: bit'(1),
      SmtDrainedHandoff: bit'(1),
      SmtDrainForceCycles: unsigned'(256),
      DeepSpecEn: bit'(1),
      RobEntries: unsigned'(0),
      PrfEntries: unsigned'(0),
      IqEntries: unsigned'(0),
      LsqLoadEntries: unsigned'(0),
      LsqStoreEntries: unsigned'(0),
      MemDepPredEn: bit'(1),
      OoORetireWidth: unsigned'(0),
      MultStages: unsigned'(8),  // hyp8: latency parameter co-emitted with the 8-stage multiplier (group 7)
`ifdef G6LC_HYP8_L3
      L3En: bit'(1),
      L3ByteSize: unsigned'(1048576),
      L3SetAssoc: unsigned'(16),
      L3LineWidth: unsigned'(512),
      L3MshrDepth: unsigned'(8),
      L3DataBanks: unsigned'(4),
`else
      L3En: bit'(0),
      L3ByteSize: unsigned'(0),
      L3SetAssoc: unsigned'(0),
      L3LineWidth: unsigned'(0),
      L3MshrDepth: unsigned'(0),
      L3DataBanks: unsigned'(0),
`endif
      ServerPrefetchEn: bit'(0),
      ServerPfStreams: unsigned'(0),
      ServerPfDistance: unsigned'(0),
`ifdef G6LC_HYP8_L3
      // WtAxiAllocEn emits BUFFERABLE|MODIFIABLE|RD_ALLOC|WR_ALLOC at the
      // WT boundary — without the attributes the L2/L3 chain is a bypass
      // (T8a). Inclusive off; tag SRAM and write-update per the reference.
      WtAxiAllocEn: bit'(1),
      L3InclusiveEn: bit'(0),
      L2TagSramEn: bit'(1),
      L2WriteUpdateEn: bit'(1),
      L2CmoEn: bit'(1),
      L2PostedWriteEn: bit'(1),
`else
      WtAxiAllocEn: bit'(0),
      L3InclusiveEn: bit'(0),
      L2TagSramEn: bit'(0),
      L2WriteUpdateEn: bit'(0),
      L2CmoEn: bit'(0),
      L2PostedWriteEn: bit'(0),
`endif
`ifdef G6LC_HYP8_L3
      L2EarlyBEn: bit'(1),  // lever#1a early store-drain; needs L2PostedWriteEn (config_pkg.sv:1572)
`else
      L2EarlyBEn: bit'(0),
`endif
      IcacheLineBufEn: bit'(0),
      MultiAluWbEn: bit'(1),
      WriteCombineEn: bit'(1),
`ifdef G6LC_HYP8_L3
      L2WriteTrackDepth: unsigned'(32),
`else
      L2WriteTrackDepth: unsigned'(4),
`endif
`ifdef G6LC_HYP8_L3
      // Scalar-L3 memory-hierarchy unbundling (Tier C.1): adopt the hyp8-mc
      // validated operating point verbatim (g6lc64_hyp8_mc_config_pkg.sv) —
      // L2 4-stream/distance-4/stride/quiet-2/warm-evict plus independent deep
      // L3 8/8/quiet-0 lookahead (mc comment: directed SQL confirmed 82% L2 +
      // 48.4% L3 hit conversion). L2PfMshrReserve=1 stays below both
      // L2MshrDepth=8 and L3MshrDepth=8 (config_pkg.sv:1590-1595 legality).
      L2ReadTrackDepth: unsigned'(8),
      L2PrefetchEn: bit'(1),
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
`else
      L2ReadTrackDepth: unsigned'(4),
      L2PrefetchEn: bit'(0),
      L2PfStreams: unsigned'(0),
      L2PfDistance: unsigned'(0),
      L2PfStrideEn: bit'(0),
      L2PfMshrReserve: unsigned'(0),
      L2PfMaxOutstanding: unsigned'(0),
      L2PfQuiet: unsigned'(0),
      L2PfEvictEn: bit'(0),
      L3PfGeometryEn: bit'(0),
      L3PfDistance: unsigned'(0),
      L3PfMaxOutstanding: unsigned'(0),
      L3PfQuiet: unsigned'(0),
      L3PrefetchEn: bit'(0),
`endif
      SharedTlbDepth: int'(64),

      NrLoadPipeRegs: int'(G6LCConfigNrLoadPipeRegs),
      NrStorePipeRegs: int'(G6LCConfigNrStorePipeRegs),
      DcacheIdWidth: int'(G6LCConfigDcacheIdWidth),
      StoramicEn: bit'(0),
      StoramicCheckpointEn: bit'(0),
      StoramicIoEn: bit'(0),
      NetNumPorts: int'(1),
      NetSpeedMbps: int'(1000),
      // Per-port speed slots inherit the scalar 1G default unless a target
      // binds an explicit packed 8x32-bit port table.
      NetPortSpeedMbps: 256'h0,
      NetPhyMode: int'(0),
      NetDataWidth: int'(8)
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

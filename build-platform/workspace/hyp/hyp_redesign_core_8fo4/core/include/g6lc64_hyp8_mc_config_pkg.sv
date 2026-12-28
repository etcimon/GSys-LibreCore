// Copyright 2021 Thales DIS design services SAS
//
// Licensed under the Solderpad Hardware Licence, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.0
// You may obtain a copy of the License at https://solderpad.org/licenses/
//
// hyp8-mc configuration package: 4-core coherence-hub variant of the hyp8 profile.
// Derived from g6lc64_hyp8_config_pkg: identical except where a
// "// hyp8-mc:" note marks a departure (NrCores=4, NrIssuePorts=8, L2/L3 + snoop on).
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
  // hyp8-mc: RVV/Ara ported (ACCEL head-only+port0 IQ contract, ara_attach,
  // cva6_config_pkg seam) and leaf-verified, but the full Ara cone pushes the
  // 4-core/8-hart Verilator elaboration past the remote builder's memory
  // (signal 9 @ ~104 GiB). Deferred for the mc OpenWrt witness — the mc .dts
  // advertises no 'v'/'zve' anyway. Flip to 1 once a larger builder lands.
  localparam G6LCConfigVExtEn = 0;
  localparam G6LCConfigRVZiCond = 1;

  // hyp8 SMT2 integration seam: the default source profile stays
  // single-hart; -DG6LC_HYP8_SMT2 selects the two-hart configuration.
  localparam int unsigned G6LCConfigNrHarts = 2;  // hyp8-mc: dual-hart cores (4x2 = 8 harts)

  // Sleep-gate qualification seam: -DG6LC_HYP8_MC_SLEEP enables the per-core
  // WFI ICG (CoreSleepGate) on an otherwise identical mc build. Kept off by
  // default — the gate costs ~17% sim speed awake (T22 measurement), so it is
  // a dedicated qualification target, not a boot-witness default.
`ifdef G6LC_HYP8_MC_SLEEP
  localparam bit G6LCConfigCoreSleepGate = 1'b1;
`else
  localparam bit G6LCConfigCoreSleepGate = 1'b0;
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
  // hyp8-mc ckpt: the resync-on-release flush_dcache must invalidate the L1
  // directory, not merely write back dirty lines. HPDCACHE_WT maps
  // dcache_flush_i to CMO_FLUSH_ALL when this is 0, which keeps clean lines
  // valid — a cdata[] line cached as pattern B before R_RESTORE then serves
  // stale B after the image write-back (FAIL_DATA_RESTORED). FLUSH_INVAL_ALL
  // drops the directory like the legacy-WT flush_i set-walk does. In this
  // package dcache_flush_i is only ever asserted by the checkpoint resync
  // (DcacheFlushOnFence*=0, exceptions use exc_flush), so the invalidate is
  // free outside ckpt.
  localparam G6LCConfigDcacheInvalidateOnFlush = 1'b1;

  // 8 load-buffer entries need 3 bits of D\$ request id. At 1 the
  // load_unit assertion "DcacheIdWidth parameter is not wide enough to
  // encode pending loads" fires at time 0. g6lc64_smt2 already carries
  // this fix ("G1n: hang-7 raised NrLoadBufEntries to 8; 1-bit D\$ rid
  // truncated"); it was never propagated to the OoO packages, which
  // could not reach simulation to expose it.
  localparam G6LCConfigDcacheIdWidth = 5;  // hyp8-mc: NrLoadBufEntries floors at NrIssuePorts*4 = 32 (r71: 3 fired the time-0 assert on model2)
  localparam G6LCConfigMemTidWidth = 4;  // witness baseline: 2 bits (4 ids) cannot span the hpdcache fill/MSHR id space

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
  // WtDcacheMshrDepth/WtDcacheLoadPorts are consumed only by the WT dcache
  // (DCacheType==WT). This package runs HPDCACHE_WT, so both fields are inert
  // here; they are initialized to keep the shared g6lc_user_cfg_t pattern
  // complete.
  localparam G6LCConfigWtDcacheMshrDepth = 1;
  localparam G6LCConfigWtDcacheLoadPorts = 1;

  // Keep MC8 at the DeepSpec floor. The 128-slot experiment repeatedly hit
  // the speculative-store replay timeout on OpenSBI stack restores. The ROB
  // still derives 128 entries from issue width, independently of this limit.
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

  // hyp8-mc: HPDCACHE_WT is the validated witness baseline (autopf campaign,
  // closure-mc-hpdautopf-*): the CV-HPDcache WT L1 carries the stride
  // prefetcher the autopf auto-arming drives; legacy WT predates it.
  // NOTE: ckptmcwt repro builds flip this to WT (origin_supported gate);
  // remote repo may hold the WT variant until the next sync.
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
      FetchWidth: unsigned'(128),  // hyp8-mc: full 128-bit I$ line supply (INSTR_PER_FETCH=8)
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
      RVZfhmin: bit'(1),    // FLH/FSH + fcvt H<->S/D (ported: decode+fpnew CONV/NONCOMP)
      RVZfa: bit'(1),       // fli/fround/froundnx/fcvtmod/fminm/fmaxm/fleq/fltq (ported)
      RVZicclsm: bit'(1),   // misaligned ldst 2-beat wrap split (g6lc_zicclsm)
      // za64rs: monitor g6lc_axi_lrsc keys reservations on exact AXI address
      // = a legal <=64B contiguous naturally-aligned set; D$ line 128b=16B
      // <=64B so invalidation cannot grow the set. Monitor appears compliant,
      // but held at 0 pending a dedicated za64rs reservation-independence
      // directed test (overlapping-store invalidation edge cases unverified).
      RVZa64rs: bit'(0),
      // ziccif/ziccrse/ziccamoa: PMA property advertisements. Behavior already
      // present and directed-verified on this config — g6lc_icache refills a
      // whole line and fetches 32b-aligned slices (ziccif); g6lc_axi_lrsc
      // exact-address reservation + coherent AMOs via the hub (ziccrse,
      // ziccamoa; mini_lrsc_d / mini_amoadd_w_spin / mini_amocas_d progExit=0).
      // g6lc_pma_zi is the executable predicate monitor (orphan in core/ too).
      RVZiccif: bit'(1),
      RVZiccrse: bit'(1),
      RVZiccamoa: bit'(1),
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
      BPCkptDepth: unsigned'(128),  // hyp8-mc: >= derived RobEntries (NrIssuePorts*16 = 128)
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
L2En: bit'(1),  // hyp8-mc: always on (4-core shared L2/L3)
      L2ByteSize: unsigned'(262144),
      L2SetAssoc: unsigned'(8),
      L2LineWidth: unsigned'(512),
      L2MshrDepth: unsigned'(16),  // witness baseline (4->16 measured neutral; kept for closure fidelity)
      L2DataBanks: unsigned'(4),
      L2RoundRobinEn: bit'(1),  // LLC (L2 + L3) round-robin victim: WT data traffic is cacheable here (WtAxiAllocEn)
      NrHarts: unsigned'(G6LCConfigNrHarts),
      SmtPolicy: config_pkg::SMT_RR,
      // RFIX-131a-45 diag: quantum=4 fetch_fires (~24cyc) let each SMT handoff
      // squash the in-flight coldboot-lottery amoswap (multi-cycle memory op)
      // before it retired -> fetch->decode->dispatch livelock at _try_lottery.
      // 4096 fetch_fires (~25k cycles/turn) gives the AMO/dependency chain room
      // to complete within one quantum. Diagnostic value; tune after fix lands.
      SmtFetchQuantum: unsigned'(4096),
      SmtStarveLimit: unsigned'(16),
      CoreSleepGate: bit'(G6LCConfigCoreSleepGate),
      NrCores: unsigned'(4),  // hyp8-mc
      CohPolicy: config_pkg::COH_FILTERED,  // HPDCACHE_WT is outside the COH_OOO envelope; use filtered coherence
      SnoopFilterEn: bit'(1),  // hyp8-mc: hub snoop filter on
      SnoopFilterEntries: unsigned'(0),  // auto -> 64xNrCores
      CohInvalDepth: unsigned'(4),
      CohAxiStarveLimit: unsigned'(16),
      CohMaxOutstanding: unsigned'(0),  // auto
      WayPredEn: bit'(1),
      WayPredEntries: unsigned'(128),
      ReplPolicy: config_pkg::REPL_RRIP,
      HwPrefetchEn: bit'(1),  // autopf: demand-trained stride prefetch auto-arming. rfix131a campaign
      // verdict (pfpace2 witness): the fixed chain (hysteresis + chaining + lead-bounded pacing +
      // boundary disarm) is verified correct end-to-end - 83% demand hit rate on the scan stream.
      // Scan/write-read do NOT accelerate on this machine (bit-identical): they are bound by the
      // core-wide pipeline serialization, not memory. The earlier -30.1%/-14.5% validations
      // predate the serialization finding and are not reproducible in the current witness line.
      // Prefetching stays enabled: correct, and valuable for genuinely memory-bound workloads.
      HwPrefetchStreams: unsigned'(4),
      DcacheMshrDepth: unsigned'(8),
      FtqDepth: unsigned'(8),
      FdipEn: bit'(1),
      FdipDistance: unsigned'(2),
      // I-side prefetch into L2/L3: the L1I$ is a single-outstanding,
      // miss-serialized fetch path, so at DRAM latency the frontend starves
      // (`empty` ~50% of retire slots, IPC 0.40->0.10 at lat0->lat120). This
      // channel injects I$-miss-trained speculative reads at the cache-subsystem
      // AXI arbiter so demand I$ misses hit L2 (~15cyc) instead of DRAM (~120cyc).
      // Prefetches are droppable speculative fills: never fault, never write
      // architectural state, PMA-gated to execute+cacheable+idempotent regions.
      IFetchPfEn: bit'(0),             // Verdict 1: +29% regression @lat80 (thrash vs L2/L3 PF); keep OFF
      IFetchPfStreams: unsigned'(4),   // >= NrHarts(2): covers SMT fetch interleave
      IFetchPfDistance: unsigned'(16), // ~1 KiB run-ahead (16 x 64B L2 lines)
      IFetchPfMaxOut: unsigned'(8),    // bound outstanding I-prefetch reads vs L2 MSHR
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
      L3En: bit'(1),  // hyp8-mc: always on
      L3ByteSize: unsigned'(1048576),
      L3SetAssoc: unsigned'(16),
      L3LineWidth: unsigned'(512),
      L3MshrDepth: unsigned'(8),
      L3DataBanks: unsigned'(4),
      ServerPrefetchEn: bit'(0),
      ServerPfStreams: unsigned'(0),
      ServerPfDistance: unsigned'(0),
      // WtAxiAllocEn emits BUFFERABLE|MODIFIABLE|RD_ALLOC|WR_ALLOC at the
      // WT boundary — without the attributes the L2/L3 chain is a bypass
      // (T8a). Inclusive off; tag SRAM and write-update per the reference.
      WtAxiAllocEn: bit'(0),  // HPDCACHE mem_to_axi emits cacheable allocation attrs internally; WT-shim knob must stay off
      L3InclusiveEn: bit'(0),
      L2TagSramEn: bit'(1),
      L2WriteUpdateEn: bit'(1),
      L2CmoEn: bit'(1),
      L2PostedWriteEn: bit'(1),
      // Lever#1a early store-drain: posted-write B returns on W-forward, not
      // DRAM-B. Off by default — enable via a dedicated early-B build variant
      // after directed + regression verification (store-path IPC probe).
      L2EarlyBEn: bit'(1),
      IcacheLineBufEn: bit'(0),
      MultiAluWbEn: bit'(1),
      WriteCombineEn: bit'(1),

      L2WriteTrackDepth: unsigned'(32),
      L2ReadTrackDepth: unsigned'(8),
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
  localparam g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfgAes = g6lc_hyp_pkg::hyp_aes3(HypCfgPre);
`else
  localparam g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfgAes = HypCfgPre;
`endif
  // rfix131a serialization campaign: -DG6LC_HYP8_ARB1 selects the
  // single-stage IQ arbiter (IqArbStages=1), one cycle less in every
  // dependent chain's take path. Kept opt-in (not promoted to default):
  // sv-timing (delay-v50, 5GHz/20ps) measured g6lc_iq_arb regtoreg
  // 32.21 -> 54.31 FO4 (+22.10 FO4).
`ifdef G6LC_HYP8_ARB1
  localparam g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = g6lc_hyp_pkg::hyp_arb1(HypCfgAes);
`else
  localparam g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = HypCfgAes;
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

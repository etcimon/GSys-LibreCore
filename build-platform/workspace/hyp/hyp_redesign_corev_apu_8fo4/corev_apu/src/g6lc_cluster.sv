// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// U6.2 SoC N-core cluster wrapper (1…G6LC_MAX_CORES).
//
// Instantiates NR_CORES × the core, g6lc_coherence_hub, optional L2/L3/PF,
// inclusive-L3 back-inval (parameter), and wires L1 inv adapters.
// PMU group-2 probes fan into each core's perf_counters.
// DRAM channels sit **below** this wrapper (`mem_req_o` → xbar → DRAM slave).
// Raising NR_CORES does not instantiate PHYs; see architecture/uncore/dram-channel-scaling.md.

module g6lc_cluster
  import g6lc_coherence_pkg::*;
  import config_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter int unsigned NR_CORES = 1,
    parameter bit          L2_ENABLE = 1'b0,
    parameter bit          IDENTITY_FAST = 1'b1,  // N=1 skip hub instance
    // Inclusive LLC: on L3 (or L2 if L3 off) victim replace, inv all L1s and
    // (when L3En) invalidate the matching L2 tag. Default on when L3En so the
    // stream-plane × multicore hierarchy stays coherent without TB knobs.
    parameter bit          INCLUSIVE_L3 = 1'b0,
    // When set, boot_addr_core_i[c] is the reset PC for physical core c.
    // Default off: every core uses boot_addr_i (ROM). FPGA/Altera unused.
    parameter bit          PerCoreBoot = 1'b0,
    // Per-core window guard, before the hub merges the cores. Default off.
    // A core whose hart is not FwHart cannot send the RAM or control window
    // into the hub. The firmware hart is a wire-through. FPGA/Altera unused.
    parameter bit          SrcGuard = 1'b0,
    parameter logic [31:0] FwHart = 32'hffff_ffff,
    parameter logic [63:0] GuardRamBase = 64'h0,
    parameter logic [63:0] GuardRamBytes = 64'h0,
    parameter logic [63:0] GuardCtrlBase = 64'h0,
    parameter logic [63:0] GuardCtrlBytes = 64'h0,
    // Secondary-core boot-hold length in cycles before the IPI/timeout
    // release (the `rel` term below). Default preserves the historical
    // 200000; directed benches may override (e.g. -G...BootHoldCyc) to
    // shorten the held-secondary wait without touching the release logic.
    parameter logic [17:0] BootHoldCyc = 18'd200000,
    parameter int unsigned AXI_ADDR_WIDTH = 64,
    parameter int unsigned AXI_DATA_WIDTH = 64,
    parameter int unsigned AXI_ID_WIDTH   = 4,
    parameter int unsigned AXI_USER_WIDTH = 1,
    parameter type axi_req_t  = logic,
    parameter type axi_resp_t = logic,
    parameter type rvfi_probes_t = logic
) (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic [G6LCCfg.VLEN-1:0] boot_addr_i,
    input  logic [NR_CORES-1:0][G6LCCfg.VLEN-1:0] boot_addr_core_i,
    // Per physical core × SMT hart: PLIC {MEIP,SEIP}, CLINT IPI, CLINT timer
    input  logic [NR_CORES-1:0][(G6LCCfg.NrHarts < 1 ? 1 : G6LCCfg.NrHarts)-1:0][1:0] irq_i,
    input  logic [NR_CORES-1:0][(G6LCCfg.NrHarts < 1 ? 1 : G6LCCfg.NrHarts)-1:0]     ipi_i,
    input  logic [NR_CORES-1:0][(G6LCCfg.NrHarts < 1 ? 1 : G6LCCfg.NrHarts)-1:0]     time_irq_i,
    input  logic [63:0]              rtc_time_i,
    input  logic [NR_CORES-1:0]      debug_req_i,
    output axi_req_t  mem_req_o,
    input  axi_resp_t mem_resp_i,
    output rvfi_probes_t rvfi_probes_o,
    // Optional hierarchy observability (SoC TB / external PMU)
    output logic l2_miss_o,
    output logic l3_hit_o,
    output logic l3_miss_o,
    output logic pf_issue_o,
    output logic pf_train_o,
    // Xg6lcai island sideband from core 0 (tie open/0 when no island)
    output logic        ai_sb_enq_valid_o,
    input  logic        ai_sb_enq_ready_i,
    input  logic [31:0] ai_sb_enq_ticket_i,
    output logic [7:0]  ai_sb_qid_o,
    output logic [31:0] ai_sb_ticket_o,
    output logic [G6LCCfg.XLEN-1:0] ai_sb_desc_ptr_o,
    input  logic        ai_isl_attached_i,
    input  logic        ai_isl_has_completion_i,
    input  logic        ai_isl_retired_valid_i,
    input  logic [31:0] ai_isl_retired_ticket_i,
    input  logic [31:0] ai_isl_last_ticket_i,
    input  logic [15:0] ai_isl_last_status_i,
    // AI island DMA-write invalidation (AiCfg.DmaInvalEn): the island's
    // g6lc_ai_inval_queue asks for one line inval per completed write; it goes
    // through the CMO engine's writer port (L1 broadcast + L2/L3 tag inval).
    input  logic                      ai_dma_inval_valid_i,
    input  logic [AXI_ADDR_WIDTH-1:0] ai_dma_inval_addr_i,
    output logic                      ai_dma_inval_ready_o,
    output logic                      ai_dma_inval_done_o,
    // Storamic VirtIO DMA-write invalidation (StoramicIoEn): shares CMO engine.
    input  logic                      storamic_dma_inval_valid_i,
    input  logic [AXI_ADDR_WIDTH-1:0] storamic_dma_inval_addr_i,
    output logic                      storamic_dma_inval_ready_o,
    output logic                      storamic_dma_inval_done_o,
    // Storamic C4/C5/W1/W2/W4 cluster pause/drain/LLC-resync sideband.
    input  logic                      storamic_pause_i,
    output logic                      storamic_drained_o
);

  localparam int unsigned NC = (NR_CORES < 1) ? 1 : NR_CORES;
  // Effective inclusion policy: TB override parameter OR package bit. The
  // testbench keeps INCLUSIVE_L3=0 so production packages own the policy.
  localparam bit INCL = INCLUSIVE_L3 || G6LCCfg.L3InclusiveEn;
  // C4/C5/W1/W2/W4 storamic pause/drain and LLC resync provider across all NC
  // cores (inert unless g6lc_storamic_origin_supported). Clock-held cores that
  // have never exited BOOT_HOLD count as drained and stay held until release.
  localparam bit HAS_LLC = L2_ENABLE || G6LCCfg.L2En;
  localparam bit STO_PAUSE_EN = config_pkg::g6lc_storamic_origin_supported(G6LCCfg);
  logic cluster_sto_pause;
  logic [NC-1:0] core_boot_rel;
  logic [NC-1:0] core_sto_drained_w, core_sto_drained_eff;
  logic all_cores_drained;
  logic hub_all_idle, l2_all_idle, l3_all_idle;
  logic l2_inval_all_done, l3_inval_all_done;
  logic incl_inv_busy;
  logic llc_armed_q, llc_inval_q;
  logic llc_inval_done, llc_release_pend, core_sto_pause;
  logic llc_quiesce, l2_block_slv, hub_block_slv;

  assign cluster_sto_pause = STO_PAUSE_EN ? storamic_pause_i : 1'b0;
  for (genvar c = 0; c < NC; c++) begin : gen_sto_drn_eff
    assign core_sto_drained_eff[c] = !core_boot_rel[c] || core_sto_drained_w[c];
  end
  assign all_cores_drained = &core_sto_drained_eff;

  if (STO_PAUSE_EN && HAS_LLC) begin : gen_sto_llc_resync
    assign llc_inval_done   = llc_inval_q && l2_inval_all_done && l3_inval_all_done;
    assign llc_release_pend = llc_inval_q || (llc_armed_q && !cluster_sto_pause);
    assign core_sto_pause   = cluster_sto_pause || llc_inval_q || llc_armed_q;
    assign llc_quiesce      = core_sto_pause;
    assign l2_block_slv     = (cluster_sto_pause && all_cores_drained) || llc_release_pend;
    assign hub_block_slv    = l2_block_slv;
    assign storamic_drained_o =
        all_cores_drained && hub_all_idle && l2_all_idle && l3_all_idle &&
        !incl_inv_busy && !llc_release_pend;

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        llc_armed_q <= 1'b0;
        llc_inval_q <= 1'b0;
      end else begin
        if (cluster_sto_pause && storamic_drained_o)
          llc_armed_q <= 1'b1;
        else if (llc_inval_done)
          llc_armed_q <= 1'b0;

        if (!llc_inval_q && llc_armed_q && !cluster_sto_pause)
          llc_inval_q <= 1'b1;
        else if (llc_inval_done)
          llc_inval_q <= 1'b0;
      end
    end
  end else begin : gen_sto_no_llc_resync
    assign llc_armed_q        = 1'b0;
    assign llc_inval_q        = 1'b0;
    assign llc_inval_done     = 1'b0;
    assign llc_release_pend   = 1'b0;
    assign core_sto_pause     = cluster_sto_pause;
    assign llc_quiesce        = 1'b0;
    assign l2_block_slv       = 1'b0;
    assign hub_block_slv      = STO_PAUSE_EN && cluster_sto_pause && all_cores_drained;
    assign storamic_drained_o = STO_PAUSE_EN ? (all_cores_drained && hub_all_idle) : 1'b0;
  end
  localparam int unsigned LINE_B =
      (G6LCCfg.DCACHE_LINE_WIDTH != 0) ? G6LCCfg.DCACHE_LINE_WIDTH / 8
                                       : COH_DEFAULT_LINE_BYTES;

  if (G6LCCfg.CohPolicy == COH_OOO &&
      (!G6LCCfg.OoOEn || !G6LCCfg.L2En || NC <= 1 || G6LCCfg.DCacheType != WT ||
       G6LCCfg.ICACHE_LINE_WIDTH != G6LCCfg.DCACHE_LINE_WIDTH)) begin : gen_bad_ooo_coherence
    $error("OoO coherence requires multiple OoO WT cores with equal L1 lines and L2");
    //pragma translate_off
`ifndef SYNTHESIS
    initial $fatal(1, "invalid OoO coherence configuration");
`endif
    //pragma translate_on
  end

  axi_req_t  [NC-1:0] core_req;
  axi_resp_t [NC-1:0] core_resp;
  axi_req_t  [NC-1:0] guarded_req;
  axi_resp_t [NC-1:0] guarded_resp;
  coh_inval_t [NC-1:0] inv_hub, inv_incl, inv_to_core;
  logic       [NC-1:0] inv_core_ready;
  logic [63:0]         l1_inv_addr [NC];
  logic                l1_inv_valid[NC];
  logic                l1_inv_ready[NC];

  axi_req_t  hub_mem_req, hub_wc_req;
  axi_resp_t hub_mem_resp, hub_wc_resp;
  logic      hub_wc_idle;

  logic l2_miss_w, l2_evict_v;
  logic [AXI_ADDR_WIDTH-1:0] l2_evict_a;
  logic l3_hit_w, l3_miss_w, l3_bypass_w, l3_evict_v;
  // T9b posted-write hold-cycle probes → PMU group 2, indices 7 (L2) / 8 (L3).
  logic l2_pwhold_w, l3_pwhold_w;
  // Hub snoop-filter effectiveness pulses -> PMU group 2 indices 11/12.
  logic coh_sf_filt_w, coh_sf_bcast_w;
  // T9h/M5: L2 prefetcher pulses (PMU group-2 9/10).
  logic l2_pf_iss_w, l2_pf_use_w;
  logic [AXI_ADDR_WIDTH-1:0] l3_evict_a;
  logic pf_issue_w, pf_train_w;
  logic evict_v, incl_evict_ready;
  logic [AXI_ADDR_WIDTH-1:0] evict_a;

  assign l2_miss_o  = l2_miss_w;
  assign l3_hit_o   = l3_hit_w;
  assign l3_miss_o  = l3_miss_w;
  assign pf_issue_o = pf_issue_w;
  assign pf_train_o = pf_train_w;

  if (!PerCoreBoot) begin : gen_boot_default
    logic unused_core_boot;
    assign unused_core_boot = |boot_addr_core_i;
  end

  // Prefer L3 victim when L3En; else L2 victim (feeds L1 inclusive inv)
  assign evict_v = G6LCCfg.L3En ? l3_evict_v : l2_evict_v;
  assign evict_a = G6LCCfg.L3En ? l3_evict_a : l2_evict_a;

  // L3→L2 tag back-inval (inclusive hierarchy). Active when the effective
  // inclusion policy and L3 are both on. The invalidate is qualified by the
  // victim ACCEPT edge, not the held offer: the L3 keeps l3_evict_v asserted
  // while it waits for l3_evict_rdy, so sampling the offer alone would fire
  // the L2 tag invalidate once per wait cycle instead of once per victim.
  // l3_evict_rdy ANDs the inclusive-inv accept with the L2's back-inval slot
  // so the victim commit lands on both consumers atomically.
  logic l2_back_inval_v;
  logic [AXI_ADDR_WIDTH-1:0] l2_back_inval_a;
  logic l2_back_inval_ready;
  logic l3_evict_rdy;
  // T9a: CMO engine wiring (valid only under G6LCCfg.L2CmoEn)
  logic       [NC-1:0] cmo_req_v, cmo_req_rdy, cmo_done;
  logic [1:0]          cmo_req_op  [NC];
  logic [G6LCCfg.PLEN-1:0]     cmo_req_paddr [NC];
  logic [AXI_ADDR_WIDTH-1:0]   cmo_req_addr  [NC];
  coh_inval_t [NC-1:0] inv_cmo;
  logic       [NC-1:0] inv_cmo_ready;
  logic                cmo_bcast_v, cmo_bcast_rdy, cmo_bcast_done;
  logic [AXI_ADDR_WIDTH-1:0] cmo_bcast_a;
  logic                cmo_l2_v, cmo_l2_rdy;
  logic [AXI_ADDR_WIDTH-1:0] cmo_l2_a;
  logic                cmo_l3_v, cmo_l3_rdy;
  logic [AXI_ADDR_WIDTH-1:0] cmo_l3_a;
  logic                l2_idle_w, l3_idle_w;
  // The L3 victim accept is the only competing user of the L2 back-inval
  // port; it wins the slot and the CMO simply keeps l2_inval_valid raised.
  logic vict_l2_take;
  assign vict_l2_take = INCL && G6LCCfg.L3En && l3_evict_v && l3_evict_rdy;
  assign l3_evict_rdy = incl_evict_ready && (INCL ? l2_back_inval_ready : 1'b1);
  assign l2_back_inval_v = vict_l2_take ? 1'b1 : cmo_l2_v;
  assign l2_back_inval_a = vict_l2_take ? l3_evict_a : cmo_l2_a;
  assign cmo_l2_rdy = !vict_l2_take && l2_back_inval_ready;

  logic [NC-1:0] inv_incl_ready;
  // Merge hub + inclusive victim + CMO broadcast inv (priority order)
  always_comb begin
    for (int unsigned c = 0; c < NC; c++) begin
      inv_incl_ready[c] = inv_core_ready[c] && !inv_hub[c].valid;
      inv_cmo_ready[c]  = inv_core_ready[c] && !inv_hub[c].valid &&
                          !inv_incl[c].valid;
      if (inv_hub[c].valid) inv_to_core[c] = inv_hub[c];
      else if (inv_incl[c].valid) inv_to_core[c] = inv_incl[c];
      else inv_to_core[c] = inv_cmo[c];
    end
  end

  // --------------------
  // Cores
  // --------------------
  rvfi_probes_t [NC-1:0] core_rvfi;

  logic        [NC-1:0]        core_sb_enq;
  logic        [NC-1:0][7:0]   core_sb_qid;
  logic        [NC-1:0][31:0]  core_sb_ticket;
  logic        [NC-1:0][G6LCCfg.XLEN-1:0] core_sb_desc_ptr;
  logic        [NC-1:0]        core_sb_gnt;

  // S4: multi-core SMT (N>1,T>1) secondary cores race OpenSBI's shared
  // lottery/stack (G1dg class *across cores*, not SMT). Hold c>0 clock-gated
  // until IPI (HSM) or BootHoldCyc (parameter; default 200000 = SMT_COLD_EXCL).
  // stream8 is T=1 so this localparam is 0. Core 0 always runs.
  // ICG IS_FUNCTIONAL: correctness, not power. test_en tied 0 until
  // testmode_i is threaded (DFT). Same clk; en_i is registered.
  localparam bit BOOT_HOLD = (NC > 1) && (G6LCCfg.NrHarts > 1);
  logic [17:0] boot_hold_q;
  logic [NC-1:0] ipi_seen_q;
  logic [NC-1:0] boot_rel_q;
  logic [NC-1:0] core_clk;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      boot_hold_q <= '0;
      ipi_seen_q  <= '0;
      boot_rel_q  <= '0;
    end else begin
      if (BOOT_HOLD && !core_sto_pause && (boot_hold_q != 18'h3ffff))
        boot_hold_q <= boot_hold_q + 18'd1;
      for (int unsigned c = 0; c < NC; c++) begin
        if (|ipi_i[c]) ipi_seen_q[c] <= 1'b1;
        if (!core_sto_pause && ((boot_hold_q >= BootHoldCyc) || ipi_seen_q[c]))
          boot_rel_q[c] <= 1'b1;
      end
    end
  end

  // Core sleep gate (G6LCCfg.CoreSleepGate): a core whose harts all sit in WFI and
  // that has no NoC transaction in flight loses its clock through the same functional
  // ICG as the boot hold. Everything that can make such a core do work again is an
  // ungated wake source and re-enables the clock combinationally in the cycle it
  // asserts, so the first clock edge the core sees is the one it would have seen
  // without the gate: the harts' own WFI wake condition re-evaluated from the raw
  // PLIC/CLINT lines, the Sstc comparators and the stable enable bits (core_wake_o —
  // mip is registered inside the gated domain, so it cannot be used), debug, an L1
  // invalidation it has to accept, a CMO completion, and an AI island completion
  // broadcast. The in-flight count is kept
  // here on the ungated clock from the core's own AXI handshakes (one per AW/AR
  // issued, one per B/R-last returned), so a response can never arrive at a stopped
  // core. Architecturally visible effect: mcycle/mhpmcounters do not advance while
  // the core is gated (allowed: no core clock cycles execute); `time` comes from the
  // ungated platform timer. Timing: en_i is a flop AND-tree over ≤ NrHarts WFI bits,
  // a registered counter==0 and an OR of input lines — no new long path.
  localparam bit SLEEP_GATE = G6LCCfg.CoreSleepGate;
  logic [NC-1:0] core_wfi_all;
  logic [NC-1:0] core_wake;
  logic [NC-1:0] core_sleep_ok;
  logic [NC-1:0] core_noc_idle;

  for (genvar c = 0; c < NC; c++) begin : gen_core
    if (SLEEP_GATE) begin : gen_sleep_cnt
      logic aw_hs, ar_hs, b_hs, rl_hs;
      logic [7:0] inflight_q;
      assign aw_hs = core_req[c].aw_valid & core_resp[c].aw_ready;
      assign ar_hs = core_req[c].ar_valid & core_resp[c].ar_ready;
      assign b_hs  = core_resp[c].b_valid & core_req[c].b_ready;
      assign rl_hs = core_resp[c].r_valid & core_req[c].r_ready & core_resp[c].r.last;
      // Saturating at 0: a response for a transaction issued before a core-only reset
      // (the testharness pulses core reset during its ELF preload while the uncore keeps
      // running) is an orphan the reset core drops; it must not wrap the count to 255
      // and pin the core awake. Saturating at 255 keeps a pathological count "busy".
      // Single saturating inc/dec adder replaces 4-deep serial +1/+1/-1/-1 chain (<10 FO4 vs 25.15 FO4!)
      logic [7:0] inflight_d;
      wire  [1:0] inc_2b   = {1'b0, aw_hs} + {1'b0, ar_hs};
      wire  [1:0] dec_2b   = {1'b0, b_hs}  + {1'b0, rl_hs};
      wire  [8:0] sum_inc9 = {1'b0, inflight_q} + {7'd0, inc_2b};
      wire  [8:0] diff_9   = sum_inc9 - {7'd0, dec_2b};
      wire        sat_hi   = (inflight_q == 8'hff) & (aw_hs | ar_hs);
      wire        gt_dec   = (sum_inc9 > {7'd0, dec_2b});
      assign inflight_d    = sat_hi ? 8'hff : (gt_dec ? diff_9[7:0] : 8'd0);
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          inflight_q <= '0;
        end else begin
          inflight_q <= inflight_d;
        end
      end
      //pragma translate_off
      // Orphan responses are reported (expected only after a core-only reset pulse);
      // a saturated count is a defect (more than 255 transactions in flight).
      always_ff @(posedge clk_i) begin
        if (rst_ni) begin
          if ((b_hs || rl_hs) && inflight_q == 8'd0 && !(aw_hs || ar_hs))
            $display("[sleep] core%0d orphan NoC response (count 0) at %0t", c, $time);
          assert (inflight_q != 8'hff)
            else $error("[sleep] core%0d NoC in-flight count saturated", c);
        end
      end
      //pragma translate_on
      // idle: nothing outstanding and nothing being presented on any request channel
      assign core_noc_idle[c] = (inflight_q == 8'd0) & hub_wc_idle & ~core_req[c].aw_valid &
                                ~core_req[c].ar_valid & ~core_req[c].w_valid;
      assign core_sleep_ok[c] = core_wfi_all[c] & core_noc_idle[c] & ~core_wake[c] &
                                ~debug_req_i[c] & ~l1_inv_valid[c] & ~cmo_done[c] &
                                ~ai_isl_retired_valid_i;
    end else begin : gen_sleep_off
      assign core_noc_idle[c]  = 1'b1;
      assign core_sleep_ok[c]  = 1'b0;
    end

    // (block name and `rel` are probed by g6lc_testharness's hold verdict)
    if (SLEEP_GATE || (BOOT_HOLD && (c != 0))) begin : gen_boot_icg
      logic rel;
      if (BOOT_HOLD && (c != 0)) begin : gen_boot_rel
        assign rel = STO_PAUSE_EN ? boot_rel_q[c]
                                  : ((boot_hold_q >= BootHoldCyc) || ipi_seen_q[c]);
      end else begin : gen_boot_norel
        assign rel = 1'b1;
      end
      assign core_boot_rel[c] = rel;
      tc_clk_gating #(
          .IS_FUNCTIONAL(1'b1)
      ) i_core_icg (
          .clk_i,
          .en_i     (rel & (~core_sleep_ok[c] | core_sto_pause)),
          .test_en_i(1'b0),
          .clk_o    (core_clk[c])
      );
    end else begin : gen_boot_feed
      assign core_boot_rel[c] = 1'b1;
      assign core_clk[c] = clk_i;
    end
`ifdef G6LC_CORE_HB
    // Hierarchical-Verilation build: the core is the closed wrapper
    // g6lc_core_hb (one child library shared by every instance; see its
    // header). Its configuration is the target package's; the cluster's must
    // be the same one.
    if (G6LCCfg != g6lc_core_hb_pkg::Cfg) begin : gen_hb_cfg_mismatch
      $error("g6lc_cluster: G6LC_CORE_HB needs G6LCCfg == g6lc_config_pkg's configuration");
    end
    g6lc_core_hb i_g6lc (
`else
    g6lc_hart #(
        .G6LCCfg       (G6LCCfg),
        .rvfi_probes_t (rvfi_probes_t),
        .noc_req_t     (axi_req_t),
        .noc_resp_t    (axi_resp_t)
    ) i_g6lc (
`endif
`ifndef G6LC_CORE_HB
        // The hart's axi_cdc dst side is the cluster/uncore clock — this SoC
        // ties uncore = cluster clock (H13). Without this pin the CDC dst
        // never clocks and every noc request deadlocks in the gray FIFO.
        .clk_uncore_i     (clk_i),
`endif
        .clk_i            (core_clk[c]),
        .rst_ni,
        .boot_addr_i      (PerCoreBoot ? boot_addr_core_i[c] : boot_addr_i),
        // mhartid base: core_index × NrHarts (SMT banks add +h in csr bank)
        .hart_id_i        (G6LCCfg.XLEN'(c * ((G6LCCfg.NrHarts < 1) ? 1 : G6LCCfg.NrHarts))),
        .irq_i            (irq_i[c]),      // [NrHarts-1:0][1:0]
        .ipi_i            (ipi_i[c]),      // [NrHarts-1:0]
        .time_irq_i       (time_irq_i[c]), // [NrHarts-1:0]

        .rtc_time_i       (rtc_time_i),
        .debug_req_i      (debug_req_i[c]),
        .core_wfi_all_o   (core_wfi_all[c]),
        .core_wake_o      (core_wake[c]),
        .rvfi_probes_o    (core_rvfi[c]),
        .noc_req_o        (core_req[c]),
        .noc_resp_i       (core_resp[c]),
        .l1_inval_addr_i  (l1_inv_addr[c]),
        .l1_inval_valid_i (l1_inv_valid[c]),
        .l1_inval_ready_o (l1_inv_ready[c]),
        // T9a CMO sideband → g6lc_cmo_engine (idle ties when L2CmoEn=0)
        .cmo_valid_o      (cmo_req_v[c]),
        .cmo_op_o         (cmo_req_op[c]),
        .cmo_addr_o       (cmo_req_paddr[c]),
        .cmo_ready_i      (cmo_req_rdy[c]),
        .cmo_done_i       (cmo_done[c]),
        // Fan hierarchy probes to every core's PMU group 2
        .l2_miss_i        (l2_miss_w),
        .l3_hit_i         (l3_hit_w),
        .l3_miss_i        (l3_miss_w),
        .pf_issue_i       (pf_issue_w),
        .pf_train_i       (pf_train_w),
        .l2_pwhold_i      (l2_pwhold_w),
        .l3_pwhold_i      (l3_pwhold_w),
        .l2_pf_issue_i    (l2_pf_iss_w),
        .l2_pf_useful_i   (l2_pf_use_w), .coh_sf_filtered_i   (coh_sf_filt_w), .coh_sf_broadcast_i   (coh_sf_bcast_w),
        .ai_sb_enq_valid_o(core_sb_enq[c]),
        // Every core reaches the island through the round-robin sideband
        // arbiter below (one kick accepted per cycle; a core holds its kick
        // until granted). The island allocates the ticket and broadcasts it.
        .ai_sb_enq_ready_i(core_sb_gnt[c] && ai_sb_enq_ready_i),
        .ai_sb_enq_ticket_i(ai_sb_enq_ticket_i),
        .ai_sb_qid_o      (core_sb_qid[c]),
        .ai_sb_ticket_o   (core_sb_ticket[c]),
        .ai_sb_desc_ptr_o (core_sb_desc_ptr[c]),
        .ai_isl_attached_i(ai_isl_attached_i),
        // Broadcast island completion to every core for ai.poll
        .ai_isl_has_completion_i(ai_isl_has_completion_i),
        .ai_isl_retired_valid_i(ai_isl_retired_valid_i),
        .ai_isl_retired_ticket_i(ai_isl_retired_ticket_i),
        .ai_isl_last_ticket_i   (ai_isl_last_ticket_i),
        .ai_isl_last_status_i   (ai_isl_last_status_i),
        .storamic_pause_i       (core_sto_pause),
        .storamic_drained_o     (core_sto_drained_w[c])
    );

    g6lc_l1_inv_adapter #(
        .LINE_BYTES(LINE_B)
    ) i_inv_ad (
        .clk_i,
        .rst_ni,
        .inv_i           (inv_to_core[c]),
        .inv_ready_o     (inv_core_ready[c]),
        .l1_inval_addr_o (l1_inv_addr[c]),
        .l1_inval_valid_o(l1_inv_valid[c]),
        .l1_inval_ready_i(l1_inv_ready[c])
    );

    // PLEN (core side) → AXI_ADDR_WIDTH (hierarchy side)
    assign cmo_req_addr[c] = AXI_ADDR_WIDTH'(cmo_req_paddr[c]);
  end

  assign rvfi_probes_o = core_rvfi[0];

  //pragma translate_off
  // [sleep] evidence: cycles each core spent clock-gated by the sleep gate and how
  // many times it entered sleep (ungated clock; printed at the end of the run).
  if (SLEEP_GATE) begin : gen_sleep_probe
    longint unsigned sleep_cyc_q [NC];
    longint unsigned sleep_ent_q [NC];
    logic [NC-1:0]   sleep_prev_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        for (int c = 0; c < NC; c++) begin sleep_cyc_q[c] <= 0; sleep_ent_q[c] <= 0; end
        sleep_prev_q <= '0;
      end else begin
        for (int c = 0; c < NC; c++) begin
          if (core_sleep_ok[c]) sleep_cyc_q[c] <= sleep_cyc_q[c] + 1;
          if (core_sleep_ok[c] && !sleep_prev_q[c]) sleep_ent_q[c] <= sleep_ent_q[c] + 1;
        end
        sleep_prev_q <= core_sleep_ok;
      end
    end
    final begin
      for (int c = 0; c < NC; c++)
        $display("[sleep] core%0d gated_cycles=%0d entries=%0d", c, sleep_cyc_q[c], sleep_ent_q[c]);
    end
  end
  //pragma translate_on

  // Sideband enqueue arbiter (g6lc_ai_enq_arb): round-robin over the cores'
  // held kicks, one kick offered per cycle, ready back to the winner only.
  g6lc_ai_enq_arb #(
      .NC(NC), .QidW(8), .AddrW(G6LCCfg.XLEN)
  ) i_ai_enq_arb (
      .clk_i,
      .rst_ni,
      .valid_i  (core_sb_enq),
      .qid_i    (core_sb_qid),
      .ticket_i (core_sb_ticket),
      .ptr_i    (core_sb_desc_ptr),
      .gnt_o    (core_sb_gnt),
      .valid_o  (ai_sb_enq_valid_o),
      .qid_o    (ai_sb_qid_o),
      .ticket_o (ai_sb_ticket_o),
      .ptr_o    (ai_sb_desc_ptr_o),
      .ready_i  (ai_sb_enq_ready_i)
  );

  // Per-core guard in front of the hub. SrcGuard=0 is a wire.
  localparam int unsigned HART_STRIDE =
      (G6LCCfg.NrHarts < 1) ? 1 : G6LCCfg.NrHarts;
  for (genvar c = 0; c < NC; c++) begin : gen_src
    if (SrcGuard) begin : gen_guard
      g6lc_apu_src_guard #(
          .Hart      (32'(c * HART_STRIDE)),
          .FwHart    (FwHart),
          .RamBase   (GuardRamBase),
          .RamBytes  (GuardRamBytes),
          .CtrlBase  (GuardCtrlBase),
          .CtrlBytes (GuardCtrlBytes),
          .axi_req_t (axi_req_t),
          .axi_resp_t(axi_resp_t)
      ) i_guard (
          .clk_i,
          .rst_ni,
          .up_req_i (core_req[c]),
          .up_resp_o(core_resp[c]),
          .dn_req_o (guarded_req[c]),
          .dn_resp_i(guarded_resp[c])
      );
    end else begin : gen_wire
      assign guarded_req[c]  = core_req[c];
      assign core_resp[c]    = guarded_resp[c];
    end
  end

  // --------------------
  // Coherence hub
  // --------------------
  // S4: SKIP_HUB identity (s4-v-skiphub-minis) same stock HANG @40000 —
  // not the hub. Keep NC>1 hub on _v.
  if (NC <= 1 && IDENTITY_FAST) begin : gen_single
    assign hub_mem_req      = guarded_req[0];
    assign guarded_resp[0]  = hub_mem_resp;
    assign inv_hub       = '{default: '0};
    assign coh_sf_filt_w  = 1'b0;
    assign coh_sf_bcast_w = 1'b0;
    assign hub_all_idle   = 1'b1;
  end else begin : gen_hub
    g6lc_coherence_hub #(
        .NR_CORES             (NC),
        // T9a: package-configured outstanding-transaction credit limit
        // (0 → default 4; legality range enforced by check_cfg)
        // 0 is the unset package value: 2 slots per core, at least 4, at most 14.
        .MAX_OUTSTANDING      (G6LCCfg.CohMaxOutstanding != 0 ? G6LCCfg.CohMaxOutstanding :
                               ((NC * 2 < 4) ? 4 : ((NC * 2 > 14) ? 14 : NC * 2))),
        .SNOOP_FILTER_EN      (G6LCCfg.SnoopFilterEn),
        .SNOOP_FILTER_ENTRIES (G6LCCfg.SnoopFilterEntries != 0 ? G6LCCfg.SnoopFilterEntries
                                                               : COH_DEFAULT_SF_ENTRIES),
        .INVAL_DEPTH          (G6LCCfg.CohInvalDepth != 0 ? G6LCCfg.CohInvalDepth
                                                          : COH_DEFAULT_INVAL_DEPTH),
        .LINE_BYTES           (LINE_B),
        .AXI_STARVE_LIMIT     (G6LCCfg.CohAxiStarveLimit != 0 ? G6LCCfg.CohAxiStarveLimit : 16),
        .POLICY               (G6LCCfg.CohPolicy),
        .AXI_ADDR_WIDTH       (AXI_ADDR_WIDTH),
        .AXI_DATA_WIDTH       (AXI_DATA_WIDTH),
        .AXI_ID_WIDTH         (AXI_ID_WIDTH),
        .AXI_USER_WIDTH       (AXI_USER_WIDTH),
        .axi_req_t            (axi_req_t),
        .axi_resp_t           (axi_resp_t)
    ) i_hub (
        .clk_i,
        .rst_ni,
        .core_req_i       (guarded_req),
        .core_resp_o      (guarded_resp),
        .mem_req_o        (hub_mem_req),
        .mem_resp_i       (hub_mem_resp),
        .inv_core_o       (inv_hub),
        .inv_core_ready_i (inv_core_ready),
        .lr_valid_i       (1'b0),
        .lr_addr_i        ('0),
        .lr_core_i        ('0),
        .coh_inv_fire_o   (),
        .coh_sf_hit_o     (coh_sf_filt_w),
        .coh_sf_overapprox_o(coh_sf_bcast_w),
        .coh_arb_starve_o (),
        .coh_split_conflict_o(),
        .coh_sc_noresv_o  (),
        .coh_lr_kill_o    (),
        // TB reads the levels hierarchically; no cluster ports.
        .hub_aw_sc_collide_o (),
        .hub_ar_wr_hold_o     (),
        .hub_aw_hold_slot_o   (),
        .hub_aw_hold_other_o  (),
        .hub_block_slv_i      (hub_block_slv),
        .hub_idle_o           (hub_all_idle)
    );
  end

  // --------------------
  // Post-hub 64-byte write combiner → L2 → L3 → PF → DRAM
  // --------------------
  // Placed at the coherence serialization point (downstream of i_hub), so
  // every core store still triggers exact LINE_B (16B) L1 snoop invalidations
  // before 8 x 8B sequential beats coalesce into a single 64B L2/L3/DRAM burst.
  localparam int unsigned WC_LINE_B =
      (G6LCCfg.L2LineWidth != 0) ? (G6LCCfg.L2LineWidth / 8) : 32'd64;
  logic l2_raw_write_idle;
  g6lc_axi_write_combiner #(
      .Enable        (G6LCCfg.WriteCombineEn),
      .LINE_BYTES    (WC_LINE_B),
      .AXI_ADDR_WIDTH(AXI_ADDR_WIDTH),
      .AXI_DATA_WIDTH(AXI_DATA_WIDTH),
      .AXI_ID_WIDTH  (AXI_ID_WIDTH),
      .AXI_USER_WIDTH(AXI_USER_WIDTH),
      .RamBase       ((G6LCCfg.NrCachedRegionRules >= 1) ? G6LCCfg.CachedRegionAddrBase[63:0]
                                                         : 64'h0000_0000_8000_0000),
      .RamBytes      ((G6LCCfg.NrCachedRegionRules >= 1) ? G6LCCfg.CachedRegionLength[63:0]
                                                         : 64'h0000_0000_4000_0000),
      .axi_req_t     (axi_req_t),
      .axi_resp_t    (axi_resp_t)
  ) i_hub_write_combiner (
      .clk_i,
      .rst_ni,
      .flush_i   ((&core_wfi_all) | (|cmo_req_v) | cmo_l2_v | l2_back_inval_v | llc_quiesce),
      .up_req_i  (hub_mem_req),
      .up_resp_o (hub_mem_resp),
      .dn_req_o  (hub_wc_req),
      .dn_resp_i (hub_wc_resp),
      .wc_idle_o (hub_wc_idle),
      .wc_merge_o(),
      .wc_burst_o()
  );

  axi_req_t  l2_mst_req, l3_mst_req;
  axi_resp_t l2_mst_resp, l3_mst_resp;

  if (L2_ENABLE || G6LCCfg.L2En) begin : gen_l2
    g6lc_l2_top #(
        .Enable         (1'b1),
        .BYTE_SIZE      (G6LCCfg.L2ByteSize != 0 ? G6LCCfg.L2ByteSize : 32'd262144),
        .SET_ASSOC      (G6LCCfg.L2SetAssoc != 0 ? G6LCCfg.L2SetAssoc : 32'd8),
        .LINE_WIDTH     (G6LCCfg.L2LineWidth != 0 ? G6LCCfg.L2LineWidth :
                         (G6LCCfg.DCACHE_LINE_WIDTH != 0 ? G6LCCfg.DCACHE_LINE_WIDTH : 32'd512)),
        .MSHR_DEPTH     (G6LCCfg.L2MshrDepth != 0 ? G6LCCfg.L2MshrDepth : 32'd8),
        .DATA_BANKS     (G6LCCfg.L2DataBanks != 0 ? G6LCCfg.L2DataBanks : 32'd4),
        .RR_EN          (G6LCCfg.L2RoundRobinEn),
        .FAIR_WRITES    (G6LCCfg.OoOEn),
        .TAG_SRAM       (G6LCCfg.L2TagSramEn),
        .WRITE_UPDATE   (G6LCCfg.L2WriteUpdateEn),
        .POSTED_WRITES  (G6LCCfg.L2PostedWriteEn),
        .WTRK_DEPTH     (G6LCCfg.L2WriteTrackDepth != 0 ? G6LCCfg.L2WriteTrackDepth : 32'd4),
        .RDTRK_DEPTH    (G6LCCfg.L2ReadTrackDepth != 0 ? G6LCCfg.L2ReadTrackDepth : 32'd4),
        .EARLY_B        (G6LCCfg.L2EarlyBEn),
        .PF_EN          (G6LCCfg.L2PrefetchEn),
        .PF_STREAMS     (G6LCCfg.L2PfStreams != 0 ? G6LCCfg.L2PfStreams : 32'd4),
        .PF_DISTANCE    (G6LCCfg.L2PfDistance != 0 ? G6LCCfg.L2PfDistance : 32'd2),
        .PF_STRIDE      (G6LCCfg.L2PfStrideEn),
        .PF_MSHR_RESERVE(G6LCCfg.L2PfMshrReserve != 0 ? G6LCCfg.L2PfMshrReserve : 32'd1),
        .PF_MAX_OUT     (G6LCCfg.L2PfMaxOutstanding != 0 ? G6LCCfg.L2PfMaxOutstanding : 32'd1),
        .PF_QUIET       (G6LCCfg.L2PfQuiet != 0 ? G6LCCfg.L2PfQuiet : 32'd8),
        .PF_EVICT_OK    (G6LCCfg.L2PfEvictEn && G6LCCfg.L3En && !G6LCCfg.L3InclusiveEn),
        .AXI_ADDR_WIDTH (AXI_ADDR_WIDTH),
        .AXI_DATA_WIDTH (AXI_DATA_WIDTH),
        .AXI_ID_WIDTH   (AXI_ID_WIDTH),
        .AXI_USER_WIDTH (AXI_USER_WIDTH),
        .axi_req_t      (axi_req_t),
        .axi_resp_t     (axi_resp_t)
    ) i_l2 (
        .clk_i,
        .rst_ni,
        .slv_req_i          (hub_wc_req),
        .slv_resp_o         (hub_wc_resp),
        .mst_req_o          (l2_mst_req),
        .mst_resp_i         (l2_mst_resp),
        .l2_hit_o           (),
        .l2_miss_o          (l2_miss_w),
        .l2_bypass_o        (),
        .l2_mshr_full_o     (),
        .l2_bank_conflict_o (),
        // TB reads the pulses hierarchically; no cluster ports.
        .l2_selfinv_hit_o   (),
        .l2_wupdate_o       (),
        .l2_wtrk_full_o     (),
        .l2_wtrk_line_hold_o(),
        .l2_hold_r1_o       (),
        .l2_hold_r1_wu_o    (),
        .l2_hold_r2_o       (),
        .l2_posted_o        (),
        .l2_rdtrk_o         (),
        .l2_posted_hold_o   (l2_pwhold_w),
        // T9h/M5 prefetcher: drop pulse is TB-visible only (hierarchical);
        // issue/useful feed PMU group 2.
        .l2_pf_issue_o      (l2_pf_iss_w),
        .l2_pf_useful_o     (l2_pf_use_w),
        .l2_pf_drop_o       (),
        .l2_evict_valid_o   (l2_evict_v),
        .l2_evict_addr_o    (l2_evict_a),
        // Under L3En the L2's evict output is not the inclusive broadcast
        // source (l3_evict_v is), so it always sees ready; without L3 the L2
        // is the producer and must hold its victim until the inv engine takes
        // it.
        .l2_evict_ready_i   (G6LCCfg.L3En ? 1'b1 : incl_evict_ready),
        .l2_back_inval_valid_i (l2_back_inval_v),
        .l2_back_inval_addr_i  (l2_back_inval_a),
        .l2_back_inval_ready_o (l2_back_inval_ready),
        .l2_write_idle_o       (l2_raw_write_idle),
        .l2_quiesce_i          (llc_quiesce),
        .l2_block_slv_i        (l2_block_slv),
        .l2_idle_o             (l2_all_idle),
        .l2_inval_all_i        (llc_inval_q),
        .l2_inval_all_done_o   (l2_inval_all_done)
    );
    assign l2_idle_w = l2_raw_write_idle & hub_wc_idle;
  end else begin : gen_no_l2
    assign l2_mst_req        = hub_wc_req;
    assign hub_wc_resp       = l2_mst_resp;
    assign l2_miss_w         = 1'b0;
    assign l2_evict_v        = 1'b0;
    assign l2_evict_a        = '0;
    assign l2_back_inval_ready = 1'b1;
    assign l2_raw_write_idle = 1'b1;
    assign l2_idle_w         = hub_wc_idle;
    assign l2_all_idle  = 1'b1;
    assign l2_inval_all_done = llc_inval_q;
    assign l2_pwhold_w  = 1'b0;
    assign l2_pf_iss_w  = 1'b0;
    assign l2_pf_use_w  = 1'b0;
  end

  if (G6LCCfg.L3En) begin : gen_l3
    g6lc_l3_top #(
        .Enable         (1'b1),
        // L2RoundRobinEn selects the LLC victim policy for L2 and L3 alike.
        .RR_EN          (G6LCCfg.L2RoundRobinEn),
        .FAIR_WRITES    (G6LCCfg.OoOEn),
        .BYTE_SIZE      (G6LCCfg.L3ByteSize != 0 ? G6LCCfg.L3ByteSize : 32'd2097152),
        .SET_ASSOC      (G6LCCfg.L3SetAssoc != 0 ? G6LCCfg.L3SetAssoc : 32'd16),
        .LINE_WIDTH     (G6LCCfg.L3LineWidth != 0 ? G6LCCfg.L3LineWidth :
                         (G6LCCfg.L2LineWidth != 0 ? G6LCCfg.L2LineWidth : 32'd512)),
        .MSHR_DEPTH     (G6LCCfg.L3MshrDepth != 0 ? G6LCCfg.L3MshrDepth : 32'd16),
        .DATA_BANKS     (G6LCCfg.L3DataBanks != 0 ? G6LCCfg.L3DataBanks : 32'd8),
        .TAG_SRAM       (G6LCCfg.L2TagSramEn),
        .WRITE_UPDATE   (G6LCCfg.L2WriteUpdateEn),
        .POSTED_WRITES  (G6LCCfg.L2PostedWriteEn),
        .WTRK_DEPTH     (G6LCCfg.L2WriteTrackDepth != 0 ? G6LCCfg.L2WriteTrackDepth : 32'd4),
        .RDTRK_DEPTH    (G6LCCfg.L2ReadTrackDepth != 0 ? G6LCCfg.L2ReadTrackDepth : 32'd4),
        .EARLY_B        (G6LCCfg.L2EarlyBEn),
        // T9h/M5: L3 instance shares the L2 prefetch geometry fields;
        // L3PrefetchEn may be enabled independently of L2PrefetchEn.
        .PF_EN          (G6LCCfg.L3PrefetchEn),
        .PF_STREAMS     (G6LCCfg.L2PfStreams != 0 ? G6LCCfg.L2PfStreams : 32'd4),
        .PF_DISTANCE    (G6LCCfg.L3PfDistance != 0 ? G6LCCfg.L3PfDistance :
                          (G6LCCfg.L2PfDistance != 0 ? G6LCCfg.L2PfDistance : 32'd2)),
        .PF_STRIDE      (G6LCCfg.L2PfStrideEn),
        .PF_MSHR_RESERVE(G6LCCfg.L2PfMshrReserve != 0 ? G6LCCfg.L2PfMshrReserve : 32'd1),
        .PF_MAX_OUT     (G6LCCfg.L3PfMaxOutstanding != 0 ? G6LCCfg.L3PfMaxOutstanding :
                          (G6LCCfg.L2PfMaxOutstanding != 0 ? G6LCCfg.L2PfMaxOutstanding : 32'd1)),
        .PF_QUIET       (G6LCCfg.L3PfGeometryEn ? G6LCCfg.L3PfQuiet :
                          (G6LCCfg.L2PfQuiet != 0 ? G6LCCfg.L2PfQuiet : 32'd8)),
        .PF_EVICT_OK    (!G6LCCfg.L3InclusiveEn),
        .AXI_ADDR_WIDTH (AXI_ADDR_WIDTH),
        .AXI_DATA_WIDTH (AXI_DATA_WIDTH),
        .AXI_ID_WIDTH   (AXI_ID_WIDTH),
        .AXI_USER_WIDTH (AXI_USER_WIDTH),
        .axi_req_t      (axi_req_t),
        .axi_resp_t     (axi_resp_t)
    ) i_l3 (
        .clk_i,
        .rst_ni,
        .slv_req_i        (l2_mst_req),
        .slv_resp_o       (l2_mst_resp),
        .mst_req_o        (l3_mst_req),
        .mst_resp_i       (l3_mst_resp),
        .l3_hit_o         (l3_hit_w),
        .l3_miss_o        (l3_miss_w),
        .l3_bypass_o      (l3_bypass_w),
        // TB reads the pulses hierarchically; no cluster ports.
        .l3_selfinv_hit_o (),
        .l3_wupdate_o       (),
        .l3_wtrk_full_o     (),
        .l3_wtrk_line_hold_o(),
        .l3_hold_r1_o       (),
        .l3_hold_r1_wu_o    (),
        .l3_hold_r2_o       (),
        .l3_posted_o        (),
        .l3_rdtrk_o         (),
        .l3_posted_hold_o   (l3_pwhold_w),
        // TB reads the L3 pf pulses hierarchically; no cluster ports.
        .l3_pf_issue_o      (),
        .l3_pf_useful_o     (),
        .l3_pf_drop_o       (),
        .l3_evict_valid_o (l3_evict_v),
        .l3_evict_addr_o  (l3_evict_a),
        .l3_evict_ready_i (l3_evict_rdy),
        // T9a CMO: L3 match-inval + write-idle for clean/flush ordering
        .l3_write_idle_o       (l3_idle_w),
        .l3_back_inval_valid_i (cmo_l3_v),
        .l3_back_inval_addr_i  (cmo_l3_a),
        .l3_back_inval_ready_o (cmo_l3_rdy),
        .l3_quiesce_i          (llc_quiesce),
        .l3_block_slv_i        (l2_block_slv),
        .l3_idle_o             (l3_all_idle),
        .l3_inval_all_i        (llc_inval_q),
        .l3_inval_all_done_o   (l3_inval_all_done)
    );
  end else begin : gen_no_l3
    assign l3_mst_req  = l2_mst_req;
    assign l2_mst_resp = l3_mst_resp;
    assign l3_hit_w    = 1'b0;
    assign l3_miss_w   = 1'b0;
    assign l3_bypass_w = 1'b1;
    assign l3_evict_v  = 1'b0;
    assign l3_evict_a  = '0;
    assign l3_idle_w   = 1'b1;
    assign l3_all_idle = 1'b1;
    assign l3_inval_all_done = llc_inval_q;
    assign l3_pwhold_w = 1'b0;
    assign cmo_l3_rdy  = 1'b1;
  end

  g6lc_server_prefetcher #(
      .Enable         (G6LCCfg.ServerPrefetchEn),
      .NR_STREAMS     (G6LCCfg.ServerPfStreams != 0 ? G6LCCfg.ServerPfStreams : 4),
      .PF_DISTANCE    (G6LCCfg.ServerPfDistance != 0 ? G6LCCfg.ServerPfDistance : 2),
      .LINE_BYTES     ((G6LCCfg.L2LineWidth != 0 ? G6LCCfg.L2LineWidth : 512) / 8),
      .AXI_ADDR_WIDTH (AXI_ADDR_WIDTH),
      .AXI_DATA_WIDTH (AXI_DATA_WIDTH),
      .AXI_ID_WIDTH   (AXI_ID_WIDTH),
      .AXI_USER_WIDTH (AXI_USER_WIDTH),
      .axi_req_t      (axi_req_t),
      .axi_resp_t     (axi_resp_t)
  ) i_server_pf (
      .clk_i,
      .rst_ni,
      .up_req_i   (l3_mst_req),
      .up_resp_o  (l3_mst_resp),
      .dn_req_o   (mem_req_o),
      .dn_resp_i  (mem_resp_i),
      .pf_issue_o (pf_issue_w),
      .pf_train_o (pf_train_w)
  );

  // Inclusive back-inval (parameter; default off; incl_inv_busy declared above).
  // Walk all L1 sub-lines of the evicted 64B L2/L3 victim line (T49 parity).
  g6lc_l3_inclusive_inv #(
      .InclusiveEn      (INCL),
      .NR_CORES         (NC),
      .LINE_BYTES       (LINE_B),
      .VICTIM_LINE_BYTES((G6LCCfg.L2LineWidth != 0 ? G6LCCfg.L2LineWidth : 512) / 8),
      .AXI_ADDR_WIDTH   (AXI_ADDR_WIDTH)
  ) i_incl_inv (
      .clk_i,
      .rst_ni,
      .evict_valid_i(evict_v),
      .evict_addr_i (evict_a),
      .inv_ready_i  (inv_incl_ready),
      .inv_o        (inv_incl),
      .inv_busy_o   (incl_inv_busy),
      .evict_ready_o(incl_evict_ready),
      .drain_done_o ()
  );

  //pragma translate_off
  // T23/T24 `+incl_trace`: the per-core invalidation bus while an inclusive
  // victim drain is pending. mc_l3_evict_inclusion (24+ same-set lines, a
  // second core live, COH_FILTERED server) wedges the evicting core's store
  // behind an L3 victim whose back-invalidation never completes; this names,
  // once per cycle inside the drain and at most INCL_TRACE_MAX lines, which
  // source holds each core's bus (hub > inclusive > cmo), whether the core's
  // adapter is ready, and the drain's done mask -- the blocked party, not a
  // guess. `[incl] final` always prints the drain census.
  if (INCL) begin : gen_incl_trace
    bit incl_trace;
    int unsigned incl_trace_max, incl_lines;
    longint unsigned incl_drains, incl_drain_cyc, incl_drain_max, incl_cur;
    initial begin
      incl_trace = $test$plusargs("incl_trace");
      incl_trace_max = 2000;
      void'($value$plusargs("incl_trace_max=%0d", incl_trace_max));
      incl_lines = 0; incl_drains = 0; incl_drain_cyc = 0; incl_drain_max = 0; incl_cur = 0;
    end
    always @(posedge clk_i) begin
      if (rst_ni && i_incl_inv.gen_on.pend_q) begin
        incl_drain_cyc++; incl_cur++;
        if (incl_cur > incl_drain_max) incl_drain_max = incl_cur;
        if (incl_trace && incl_lines < incl_trace_max) begin
          incl_lines++;
          for (int c = 0; c < NC; c++) begin
            $display("[incl] addr=%h done=%b core%0d src=%s ready=%0d l1_v=%0d l1_rdy=%0d hubv=%0d cmov=%0d evict_v=%0d",
                     i_incl_inv.gen_on.addr_q, i_incl_inv.gen_on.done_q, c,
                     inv_hub[c].valid ? "hub" : inv_incl[c].valid ? "incl" : inv_cmo[c].valid ? "cmo" : "-",
                     inv_core_ready[c], l1_inv_valid[c], l1_inv_ready[c], inv_hub[c].valid,
                     inv_cmo[c].valid, evict_v);
          end
        end
      end else begin
        if (incl_cur != 0) incl_drains++;
        incl_cur = 0;
      end
    end
    final
      $display("[incl] final drains=%0d drain_cycles=%0d longest=%0d pending_at_end=%0d",
               incl_drains, incl_drain_cyc, incl_drain_max, i_incl_inv.gen_on.pend_q);
  end
  //pragma translate_on

  // --------------------
  // T9a eWT CMO engine + L1 broadcaster
  // --------------------
  // One CMO in flight, round-robin over the cores' cmo sidebands. The
  // broadcaster is a second inclusive-inv instance so the CMO broadcast
  // inherits the same all-cores-ack drain contract; it merges into
  // inv_to_core at lowest priority (hub > inclusive victim > cmo).
  // The engine exists for the cores' CBOs (L2CmoEn) or for the island's DMA
  // invalidations (AiCfg.DmaInvalEn); both share it.
`ifdef G6LC_NET
  // In a network-enabled composition this sideband is shared by Storamic and
  // the network DMA writer through g6lc_net_inval_join.
  localparam bit STO_INVAL = 1'b1;
`else
  localparam bit STO_INVAL = G6LCCfg.StoramicIoEn;
`endif
  localparam bit CMO_EN = G6LCCfg.L2CmoEn || G6LCCfg.AiCfg.DmaInvalEn || STO_INVAL;
  localparam int unsigned AI_CMO_IDX  = NC;
  localparam int unsigned STO_CMO_IDX = NC + (G6LCCfg.AiCfg.DmaInvalEn ? 1 : 0);
  localparam int unsigned CMO_NW = NC + (G6LCCfg.AiCfg.DmaInvalEn ? 1 : 0) + (STO_INVAL ? 1 : 0);
  logic [CMO_NW-1:0]         cmo_w_v, cmo_w_rdy, cmo_w_done;
  logic [1:0]                cmo_w_op   [CMO_NW];
  logic [AXI_ADDR_WIDTH-1:0] cmo_w_addr [CMO_NW];
  always_comb begin
    for (int unsigned c = 0; c < NC; c++) begin
      cmo_w_v[c]    = cmo_req_v[c];
      cmo_w_op[c]   = cmo_req_op[c];
      cmo_w_addr[c] = cmo_req_addr[c];
      cmo_req_rdy[c] = cmo_w_rdy[c];
      cmo_done[c]    = cmo_w_done[c];
    end
    if (G6LCCfg.AiCfg.DmaInvalEn) begin
      cmo_w_v[AI_CMO_IDX]    = ai_dma_inval_valid_i;
      cmo_w_op[AI_CMO_IDX]   = 2'd0;                 // inval only
      cmo_w_addr[AI_CMO_IDX] = ai_dma_inval_addr_i;
    end
    if (STO_INVAL) begin
      cmo_w_v[STO_CMO_IDX]    = storamic_dma_inval_valid_i;
      cmo_w_op[STO_CMO_IDX]   = 2'd0;                // inval only
      cmo_w_addr[STO_CMO_IDX] = storamic_dma_inval_addr_i;
    end
  end
  assign ai_dma_inval_ready_o       = G6LCCfg.AiCfg.DmaInvalEn ? cmo_w_rdy[AI_CMO_IDX]   : 1'b0;
  assign ai_dma_inval_done_o        = G6LCCfg.AiCfg.DmaInvalEn ? cmo_w_done[AI_CMO_IDX]  : 1'b0;
  assign storamic_dma_inval_ready_o = STO_INVAL                ? cmo_w_rdy[STO_CMO_IDX]  : 1'b0;
  assign storamic_dma_inval_done_o  = STO_INVAL                ? cmo_w_done[STO_CMO_IDX] : 1'b0;
  if (CMO_EN) begin : gen_cmo
    g6lc_l3_inclusive_inv #(
        .InclusiveEn   (1'b1),
        .NR_CORES      (NC),
        .LINE_BYTES    (LINE_B),
        .AXI_ADDR_WIDTH(AXI_ADDR_WIDTH)
    ) i_cmo_bcast (
        .clk_i,
        .rst_ni,
        .evict_valid_i(cmo_bcast_v),
        .evict_addr_i (cmo_bcast_a),
        .inv_ready_i  (inv_cmo_ready),
        .inv_o        (inv_cmo),
        .inv_busy_o   (),
        .evict_ready_o(cmo_bcast_rdy),
        .drain_done_o (cmo_bcast_done)
    );

    g6lc_cmo_engine #(
        .NR_CORES       (NC),
        .NR_WRITERS     (CMO_NW),
        .L2_EN          (G6LCCfg.L2En),
        .L3_EN          (G6LCCfg.L3En),
        .AXI_ADDR_WIDTH (AXI_ADDR_WIDTH),
        // T49: an inval walks the 64-byte block as L1-line sub-lines
        .CMO_BLOCK_BYTES(config_pkg::CBO_BLOCK_BYTES),
        .L1_LINE_BYTES  (G6LCCfg.DCACHE_LINE_WIDTH / 8)
    ) i_cmo_engine (
        .clk_i,
        .rst_ni,
        .cmo_valid_i      (cmo_w_v),
        .cmo_op_i         (cmo_w_op),
        .cmo_addr_i       (cmo_w_addr),
        .cmo_ready_o      (cmo_w_rdy),
        .cmo_done_o       (cmo_w_done),
        .l1_bcast_valid_o (cmo_bcast_v),
        .l1_bcast_addr_o  (cmo_bcast_a),
        .l1_bcast_ready_i (cmo_bcast_rdy),
        .l1_bcast_done_i  (cmo_bcast_done),
        .l2_inval_valid_o (cmo_l2_v),
        .l2_inval_addr_o  (cmo_l2_a),
        .l2_inval_ready_i (cmo_l2_rdy),
        .l3_inval_valid_o (cmo_l3_v),
        .l3_inval_addr_o  (cmo_l3_a),
        .l3_inval_ready_i (cmo_l3_rdy),
        .l2_write_idle_i  (l2_idle_w),
        .l3_write_idle_i  (l3_idle_w)
    );
  end else begin : gen_no_cmo
    // The cores complete CBOs locally (L2CmoEn=0) — sideband stays idle.
    for (genvar c = 0; c < NC; c++) begin : gen_cmo_idle
      assign inv_cmo[c]    = '0;
    end
    assign cmo_w_rdy  = '0;
    assign cmo_w_done = '0;
    assign cmo_l2_v        = 1'b0;
    assign cmo_l2_a        = '0;
    assign cmo_l3_v        = 1'b0;
    assign cmo_l3_a        = '0;
    assign cmo_bcast_v     = 1'b0;
    assign cmo_bcast_a     = '0;
    assign cmo_bcast_rdy   = 1'b0;
    assign cmo_bcast_done  = 1'b0;
    logic unused_cmo_w;
    assign unused_cmo_w = |cmo_req_v;
  end

  // Silence unused
  // NOTE: incl_evict_ready is now honoured end-to-end on the selected producer
  // (i_l3 under L3En, i_l2 otherwise): both engines hold their victim offer in
  // S_TAG until the inclusive-inv leaf accepts it, so a victim arriving while
  // a previous back-invalidation drains is no longer dropped. Under INCL the
  // L3 victim accept additionally waits on the L2 back-inval slot and the L2
  // invalidate fires only on that accept edge.
  // Remaining gap (documented in architecture/multi-core/README.md): under
  // L3En the shared L2's OWN evictions are not an inv source at all — evict_v
  // selects only l3_evict_v — so an L2 victim displacing an L1-held line does
  // not broadcast an invalidation.
  logic _unused_bypass, _unused_incl_busy;
  assign _unused_bypass = l3_bypass_w;
  assign _unused_incl_busy = incl_inv_busy;

endmodule

`include "g6lc_apu_src_guard.sv"

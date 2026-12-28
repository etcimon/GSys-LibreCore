// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// U6.2 coherent multi-core hub — N AXI masters → 1 AXI toward L2/memory
// + write-invalidate + LR/SC cluster tracking.
//
// Aggressive contention optimisations (vs single-serial ARB):
//   1. Split AR || AW channels — read and write address grants concurrent
//   2. Multi-outstanding via OT scoreboard: mem-side id = slot, restore
//      original core AXI id on R/B (never clobber L1 tid bits — I$ uses
//      ICACHE_RDTXID = 1<<(MEM_TID_WIDTH-1) which collides with "encode
//      core in upper AXI id bits")
//   3. Independent RR + starve counters per channel
//   4. Snoop filter guided inv (owners only)
//   5. Inv coalesce + per-core FIFOs (g6lc_inval_bus)
//   6. Invalidation retention beyond AXI credits remains a separate obligation
//   7. Global LR/SC tracker — kill remote reservations on store/AMO
//   8. NC (non-cacheable) skips SF/inv entirely
//   9. NR_CORES==1 → pure AXI identity

module g6lc_coherence_hub
  import g6lc_coherence_pkg::*;
  import config_pkg::*;
#(
    parameter int unsigned NR_CORES             = 1,
    parameter bit          SNOOP_FILTER_EN      = 1'b1,
    parameter int unsigned SNOOP_FILTER_ENTRIES = COH_DEFAULT_SF_ENTRIES,
    parameter int unsigned INVAL_DEPTH          = COH_DEFAULT_INVAL_DEPTH,
    parameter int unsigned LINE_BYTES           = COH_DEFAULT_LINE_BYTES,
    parameter int unsigned AXI_STARVE_LIMIT     = 16,
    parameter int unsigned MAX_OUTSTANDING      = 4,  // shared AR/AW slots
    parameter coh_policy_t POLICY               = COH_FILTERED,
    // Withhold the writer's B response until its invalidation obligation has
    // been delivered to every target core (bus pop) plus INV_APPLY_LATENCY
    // margin cycles for the target L1 to apply it. 0 selects the
    // ack-before-invalidation compatibility mode.
    parameter bit          ACK_AFTER_INVAL      = 1'b1,
    // Extra settle cycles between bus delivery (pop edge E) and B forwarding.
    // The WT L1 applies a popped invalidation during E+1 (array write at the
    // E+1 edge), so the minimum safe B presentation is E+2 -- latency 0. The
    // default of 1 adds one margin cycle.
    parameter int unsigned INV_APPLY_LATENCY    = 1,
    parameter int unsigned AXI_ADDR_WIDTH       = 64,
    parameter int unsigned AXI_DATA_WIDTH       = 64,
    parameter int unsigned AXI_ID_WIDTH         = 4,
    parameter int unsigned AXI_USER_WIDTH       = 1,
    parameter type         axi_req_t            = logic,
    parameter type         axi_resp_t           = logic
) (
    input  logic     clk_i,
    input  logic     rst_ni,
    input  axi_req_t  [NR_CORES-1:0] core_req_i,
    output axi_resp_t [NR_CORES-1:0] core_resp_o,
    output axi_req_t  mem_req_o,
    input  axi_resp_t mem_resp_i,
    output coh_inval_t [NR_CORES-1:0] inv_core_o,
    input  logic       [NR_CORES-1:0] inv_core_ready_i,
    // Optional LR/SC sideband (tie 0 if unused)
    input  logic                       lr_valid_i,
    input  logic [AXI_ADDR_WIDTH-1:0]  lr_addr_i,
    input  logic [$clog2(NR_CORES > 1 ? NR_CORES : 2)-1:0] lr_core_i,
    output logic                       coh_inv_fire_o,
    output logic                       coh_sf_hit_o,
    output logic                       coh_sf_overapprox_o,
    output logic                       coh_arb_starve_o,
    output logic                       coh_split_conflict_o, // W-data vs AW owner mismatch
    // SC-shaped store with no reservation recorded here (see g6lc_lr_sc_tracker).
    output logic                       coh_sc_noresv_o,
    output logic                       coh_lr_kill_o,
    // T9c/M1c hold-cycle level: any core offers an AW while a live AW slot
    // of the SAME core already holds that line — the R2 same-line/different-
    // id hold the L2 will charge counts as same-core serialization here
    // (the L2 only sees the hub's slot ids). The TB counts it as
    // hub_aw_sc_collide; leave unconnected elsewhere.
    output logic                       hub_aw_sc_collide_o,
    // T9e/M1d hold-cycle level: any core offers an AR that is ineligible
    // because a same-line AW is pending at a port or live in an AW slot —
    // the hub-side read-behind-write hold (ar_wr_line_live). The TB counts
    // it as hub_ar_hold; leave unconnected elsewhere.
    output logic                       hub_ar_wr_hold_o,
    // T10c/N4 hold-cycle levels: an AW actually held at a core port
    // (aw_valid && !aw_ready), split by blocker. _slot: the shared AR/AW
    // slot table or the AW free-slot pick is exhausted (slot_used/AR
    // pre-emption); _other: W-data in flight, inv-retention admission,
    // signature gating, mem-side !aw_ready, or an RR loss. The same-line
    // collide above never gates aw_grant — it is observation only.
    output logic                       hub_aw_hold_slot_o,
    output logic                       hub_aw_hold_other_o,
    // Storamic W2 multi-core pause/drain: block new slave AR/AW acceptance
    // once all cores are drained, and certify zero in-flight hub state.
    input  logic                       hub_block_slv_i,
    output logic                       hub_idle_o
);

  localparam bit OOO_SF = (POLICY == COH_OOO) && SNOOP_FILTER_EN;
  localparam int unsigned NC     = (NR_CORES < 1) ? 1 : NR_CORES;
  localparam int unsigned CID_W  = (NC <= 1) ? 1 : $clog2(NC);
  localparam int unsigned ST_W   = (AXI_STARVE_LIMIT <= 1) ? 1 : $clog2(AXI_STARVE_LIMIT + 1);
  // Outstanding table slots: mem-side AXI id is the slot index. Cap by both
  // MAX_OUTSTANDING and the id space so the slot always fits in AXI_ID_WIDTH.
  localparam int unsigned OT_ID_CAP = (AXI_ID_WIDTH >= 31) ? 32'd32 : (32'd1 << AXI_ID_WIDTH);
  localparam int unsigned OT_MAX =
      (MAX_OUTSTANDING < 1) ? 1 :
      (MAX_OUTSTANDING > OT_ID_CAP) ? OT_ID_CAP : MAX_OUTSTANDING;
  localparam int unsigned OT_W   = (OT_MAX <= 1) ? 1 : $clog2(OT_MAX);
  localparam int unsigned OT_CNT_W = (OT_MAX <= 1) ? 1 : $clog2(OT_MAX + 1);

  if (NC > 1 && OOO_SF && OT_MAX < 2) begin : gen_bad_signature_credits
    $error("OoO coherence signatures require at least two transaction credits");
    //pragma translate_off
`ifndef SYNTHESIS
    initial $fatal(1, "OoO coherence signatures require at least two transaction credits");
`endif
    //pragma translate_on
  end

  if (INV_APPLY_LATENCY > 3) begin : gen_bad_inv_latency
    $error("INV_APPLY_LATENCY must be in 0..3");
    //pragma translate_off
`ifndef SYNTHESIS
    initial $fatal(1, "INV_APPLY_LATENCY must be in 0..3");
`endif
    //pragma translate_on
  end

  if (NC <= 1) begin : gen_identity
    

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_coherence_hub  region=6137  makespan=8.000 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: ar_hold_owner_q  ready_cycle=1  ready_fo4=6.500  OpenSTA: report_timing -from clk_i -to ar_hold_owner_q
// order expect: ar_hold_q  ready_cycle=1  ready_fo4=4.500  OpenSTA: report_timing -from clk_i -to ar_hold_q
// order expect: ar_hold_slot_q  ready_cycle=1  ready_fo4=6.500  OpenSTA: report_timing -from clk_i -to ar_hold_slot_q
// order expect: ar_ot_cnt_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to ar_ot_cnt_q
// order expect: ar_ot_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to ar_ot_q
// order expect: ar_rr_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to ar_rr_q
// order expect: ar_starve_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to ar_starve_q
// order expect: aw_hold_owner_q  ready_cycle=1  ready_fo4=6.500  OpenSTA: report_timing -from clk_i -to aw_hold_owner_q
// order expect: aw_hold_q  ready_cycle=1  ready_fo4=4.500  OpenSTA: report_timing -from clk_i -to aw_hold_q
// order expect: aw_hold_slot_q  ready_cycle=1  ready_fo4=6.500  OpenSTA: report_timing -from clk_i -to aw_hold_slot_q
// order expect: aw_ot_cnt_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to aw_ot_cnt_q
// order expect: aw_ot_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to aw_ot_q
// order expect: aw_rr_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to aw_rr_q
// order expect: aw_starve_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to aw_starve_q
// order expect: b_offer_locked_q  ready_cycle=1  ready_fo4=8.000  OpenSTA: report_timing -from clk_i -to b_offer_locked_q
// order expect: b_offer_slot_q  ready_cycle=1  ready_fo4=8.000  OpenSTA: report_timing -from clk_i -to b_offer_slot_q
// order expect: b_predecessors_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to b_predecessors_q
// order expect: inv_ot_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to inv_ot_q
// order expect: inv_pend_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to inv_pend_q
// order expect: inv_pend_slot_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to inv_pend_slot_q
// order expect: inv_pend_tgt_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to inv_pend_tgt_q
// order expect: inv_pend_valid_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to inv_pend_valid_q
// order expect: w_busy_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to w_busy_q
// order expect: w_owner_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to w_owner_q
// order expect: w_slot_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to w_slot_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     ar_hold_owner_q <= …; // sv-timing: cycle 1/1 on clk_i
//     ar_hold_q <= …; // sv-timing: cycle 1/1 on clk_i
//     ar_hold_slot_q <= …; // sv-timing: cycle 1/1 on clk_i
//     ar_ot_cnt_q <= …; // sv-timing: cycle 1/1 on clk_i
//     ar_ot_q <= …; // sv-timing: cycle 1/1 on clk_i
//     ar_rr_q <= …; // sv-timing: cycle 1/1 on clk_i
//     ar_starve_q <= …; // sv-timing: cycle 1/1 on clk_i
//     aw_hold_owner_q <= …; // sv-timing: cycle 1/1 on clk_i
//     aw_hold_q <= …; // sv-timing: cycle 1/1 on clk_i
//     aw_hold_slot_q <= …; // sv-timing: cycle 1/1 on clk_i
//     aw_ot_cnt_q <= …; // sv-timing: cycle 1/1 on clk_i
//     aw_ot_q <= …; // sv-timing: cycle 1/1 on clk_i
//     aw_rr_q <= …; // sv-timing: cycle 1/1 on clk_i
//     aw_starve_q <= …; // sv-timing: cycle 1/1 on clk_i
//     b_offer_locked_q <= …; // sv-timing: cycle 1/1 on clk_i
//     b_offer_slot_q <= …; // sv-timing: cycle 1/1 on clk_i
//     b_predecessors_q <= …; // sv-timing: cycle 1/1 on clk_i
//     inv_ot_q <= …; // sv-timing: cycle 1/1 on clk_i
//     inv_pend_q <= …; // sv-timing: cycle 1/1 on clk_i
//     inv_pend_slot_q <= …; // sv-timing: cycle 1/1 on clk_i
//     inv_pend_tgt_q <= …; // sv-timing: cycle 1/1 on clk_i
//     inv_pend_valid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     w_busy_q <= …; // sv-timing: cycle 1/1 on clk_i
//     w_owner_q <= …; // sv-timing: cycle 1/1 on clk_i
//     w_slot_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node21621 c=3.50 slack=4.50 */
//     /* node21622 c=3.50 slack=4.50 */
//     /* node21623 c=3.50 slack=4.50 */
//     /* node21624 c=3.50 slack=4.50 */
//     /* node21625 c=3.50 slack=4.50 */
//     /* node21626 c=3.50 slack=4.50 */
//     /* node21627 c=3.50 slack=4.50 */
//     /* node21628 c=3.50 slack=4.50 */
//     /* node21629 c=3.50 slack=4.50 */
//     /* node21630 c=3.50 slack=4.50 */
//     /* node21631 c=3.50 slack=4.50 */
//     /* node21632 c=3.50 slack=4.50 */
//     /* node21633 c=3.50 slack=4.50 */
//     /* node21634 c=3.50 slack=4.50 */
//     /* node21635 c=3.50 slack=4.50 */
//     /* node21636 c=3.50 slack=4.50 */
//     /* node21637 c=3.50 slack=4.50 */
//     /* node21638 c=3.50 slack=4.50 */
//     /* node21639 c=3.50 slack=4.50 */
//     /* node21640 c=3.50 slack=4.50 */
//     /* node21641 c=3.50 slack=4.50 */
//     /* node21642 c=3.50 slack=4.50 */
//     /* node21643 c=3.50 slack=4.50 */
//     /* node21644 c=3.50 slack=4.50 */
//     /* node21645 c=3.50 slack=4.50 */
//     /* node21646 c=3.50 slack=4.50 */
//     /* node21647 c=3.50 slack=4.50 */
//     /* node21648 c=3.50 slack=4.50 */
//     /* node21649 c=3.50 slack=4.50 */
//     /* node21650 c=4.50 slack=3.50 */
//     /* node21651 c=4.50 slack=3.50 */
//     /* node21652 c=6.50 slack=1.50 */
//     /* node21653 c=6.50 slack=1.50 */
//     /* node21654 c=6.50 slack=1.50 */
//     /* node21655 c=6.50 slack=1.50 */
//     /* node21656 c=3.50 slack=4.50 */
//     /* node21657 c=3.50 slack=4.50 */
//     /* node21658 c=3.50 slack=4.50 */
//     /* node21659 c=3.50 slack=4.50 */
//     /* node21660 c=3.50 slack=4.50 */
//     /* node21661 c=3.50 slack=4.50 */
//     /* node21662 c=3.50 slack=4.50 */
//     /* node21663 c=3.50 slack=4.50 */
//     /* node21664 c=3.50 slack=4.50 */
//     /* node21665 c=3.50 slack=4.50 */
//     /* node21666 c=3.50 slack=4.50 */
//     /* node21667 c=3.50 slack=4.50 */
//     /* node21668 c=3.50 slack=4.50 */
//     /* node21669 c=6.00 slack=2.00 */
//     /* node21670 c=8.00 slack=0.00 */
//     /* node21671 c=8.00 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_coherence_hub  region=6141  makespan=4.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: sig_done_q  ready_cycle=1  ready_fo4=4.500  OpenSTA: report_timing -from clk_i -to sig_done_q
// order expect: sig_owner_q  ready_cycle=1  ready_fo4=4.500  OpenSTA: report_timing -from clk_i -to sig_owner_q
// order expect: sig_pending_q  ready_cycle=1  ready_fo4=4.500  OpenSTA: report_timing -from clk_i -to sig_pending_q
// order expect: sig_present_q  ready_cycle=1  ready_fo4=4.500  OpenSTA: report_timing -from clk_i -to sig_present_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     sig_done_q <= …; // sv-timing: cycle 1/1 on clk_i
//     sig_owner_q <= …; // sv-timing: cycle 1/1 on clk_i
//     sig_pending_q <= …; // sv-timing: cycle 1/1 on clk_i
//     sig_present_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node21675 c=3.50 slack=1.00 */
//     /* node21676 c=3.50 slack=1.00 */
//     /* node21677 c=3.50 slack=1.00 */
//     /* node21678 c=3.50 slack=1.00 */
//     /* node21679 c=4.50 slack=0.00 */
//     /* node21680 c=4.50 slack=0.00 */
//     /* node21681 c=4.50 slack=0.00 */
//     /* node21682 c=4.50 slack=0.00 */
//     /* node21683 c=4.50 slack=0.00 */
//     /* node21684 c=4.50 slack=0.00 */
//     /* node21685 c=4.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
assign mem_req_o            = core_req_i[0];
    assign core_resp_o[0]       = mem_resp_i;
    assign inv_core_o           = '{default: '0};
    assign coh_inv_fire_o       = 1'b0;
    assign coh_sf_hit_o         = 1'b0;
    assign coh_sf_overapprox_o  = 1'b0;
    assign coh_arb_starve_o     = 1'b0;
    assign coh_split_conflict_o = 1'b0;
    assign coh_sc_noresv_o      = 1'b0;
    assign coh_lr_kill_o        = 1'b0;
    assign hub_aw_sc_collide_o  = 1'b0;
    assign hub_ar_wr_hold_o     = 1'b0;
    assign hub_aw_hold_slot_o   = 1'b0;
    assign hub_aw_hold_other_o  = 1'b0;
    assign hub_idle_o           = 1'b1;
    logic _unused_hub_blk;
    assign _unused_hub_blk = hub_block_slv_i;
  end else begin : gen_cluster

    // ================================================================
    // Split-channel RR + starve (AR and AW independent)
    // ================================================================
    logic [CID_W-1:0] aw_rr_q, aw_rr_d, ar_rr_q, ar_rr_d;
    logic [ST_W-1:0]  aw_starve_q[NC], aw_starve_d[NC];
    logic [ST_W-1:0]  ar_starve_q[NC], ar_starve_d[NC];
    logic [NC-1:0]    aw_starved_q, ar_starved_q;
    logic [NC-1:0]    aw_starved_d, ar_starved_d;
    logic [NC-1:0]    aw_req, ar_req;
    logic [CID_W-1:0] aw_winner, ar_winner;
    logic             aw_starve_force, ar_starve_force;
    logic aw_hold_q, ar_hold_q;
    logic [CID_W-1:0] aw_hold_owner_q, ar_hold_owner_q;
    logic [OT_W-1:0] aw_hold_slot_q, ar_hold_slot_q;
    logic sig_initialized, sig_start, sig_pending_q, sig_done_q, sig_result_valid;
    logic sig_alloc_ready, coh_block_ar;
    logic [CID_W-1:0] sig_owner_q;
    logic [NC-1:0] sig_present, sig_present_q;

    // Every AR is re-tagged with its slot index toward memory, so two reads
    // from one core with the same original id become distinct ids downstream
    // and the L2 may legally answer the younger one first (hit under miss).
    // AXI still owes the core same-id R order, so a core's AR is not eligible
    // while an older AR slot of the same (core, original id) is live.
    logic [NC-1:0] ar_same_id_live;
    // Same-line RAW closure (HUB_STALE_REFILL_PUBLICATION): a fill whose AR is
    // forwarded to memory while a same-line write is still pending at the port
    // or live in an AW slot can return pre-write data. The write's
    // invalidation was already delivered (or will be consumed before the fill
    // lands), so nothing kills the stale copy afterwards. An AR is therefore
    // ineligible until no AW input request and no live AW slot carries the
    // same line -- the slot only frees after B is forwarded, i.e. after the
    // write's data is in memory and its invalidation was applied everywhere.
    logic [NC-1:0] ar_wr_line_live;
    for (genvar c = 0; c < NC; c++) begin : gen_req
      assign aw_req[c] = !hub_block_slv_i && core_req_i[c].aw_valid;
      assign ar_req[c] = !hub_block_slv_i && core_req_i[c].ar_valid &&
                         !ar_same_id_live[c] && !ar_wr_line_live[c];
    end

    function automatic logic [CID_W-1:0] pick_rr(
        input logic [NC-1:0] reqs,
        input logic [CID_W-1:0] start
    );
      // r127: the first requester in ring order from `start`, in slot order:
      // the lowest requester at or above `start`, else the lowest below it
      // (two prefix-OR isolates split by the pointer thermometer and an OR
      // encode), instead of NC modulo additions feeding a serial first-found
      // scan. No requester returns `start`, as before. Checked against the
      // scan for every (reqs, start) -- including start >= NC -- at NC = 1..8 by
      // verif/tb/l2/tb_g6lc_hub_pick_rr_eq.sv.
      logic [NC-1:0]    ge, hi, lo, hi_bl, lo_bl, pick;
      logic [CID_W-1:0] sel, st;
      // The scan started at start % NC. A pointer is always below NC here,
      // but the form stays exact for any CID_W value: on a non-power-of-two
      // NC a start in [NC, 2**CID_W) wraps once (2**CID_W < 2*NC).
      st = start;
      if (((NC & (NC - 1)) != 0) && (int'(start) >= NC)) st = CID_W'(int'(start) - NC);
      for (int unsigned i = 0; i < NC; i++) ge[i] = (i >= int'(st));
      hi    = reqs & ge;
      lo    = reqs & ~ge;
      hi_bl = hi << 1;
      lo_bl = lo << 1;
      for (int unsigned l = 1; l < NC; l = l << 1) begin
        hi_bl = hi_bl | (hi_bl << l);
        lo_bl = lo_bl | (lo_bl << l);
      end
      pick = (|hi) ? (hi & ~hi_bl) : (lo & ~lo_bl);
      sel  = '0;
      for (int unsigned i = 0; i < NC; i++) if (pick[i]) sel = sel | CID_W'(i);
      return (|reqs) ? sel : start;
    endfunction

    //  The starve override picks ROUND-ROBIN among starved cores, not "last one
    //  the loop looked at".
    //
    //  The previous form assigned `winner = c` inside the scan, so the
    //  HIGHEST-INDEXED starved core won every time. That is harmless while the
    //  override never engages, and it does not engage at 2 or 4 cores even with
    //  memory accepting one request in four. At EIGHT cores with the same memory it
    //  engages hard, and the consequence is not a mild bias: measured
    //  1,1,1,100,100,99,99,99 grants over 2000 cycles -- a hundredfold disparity --
    //  and at one-in-eight acceptance a core is never granted at all. The mechanism
    //  meant to rescue a starved core was instead the thing starving it, because a
    //  core that wins re-qualifies immediately and keeps winning the tie.
    //
    //  Reusing pick_rr over the starved subset keeps the rotation the fair path
    //  already has, so a forced grant advances the pointer's intent instead of
    //  fighting it. No new state: the mask is combinational over existing counters.
    logic [NC-1:0] aw_starved_req, ar_starved_req;
    for (genvar c = 0; c < NC; c++) begin : gen_starved_mask
      assign aw_starved_req[c] = (AXI_STARVE_LIMIT != 0) && aw_req[c] && aw_starved_q[c];
      assign ar_starved_req[c] = (AXI_STARVE_LIMIT != 0) && ar_req[c] && ar_starved_q[c];
    end

    // Single flat genvar round-robin pick per channel (A136 slot-order split +
    // A118 parallel speculative normal/starved prefix-OR + flat 4-tier select).
    logic [NC-1:0] aw_arb_reqs, ar_arb_reqs;
    logic [NC-1:0] aw_ge, ar_ge;
    logic [NC-1:0] aw_st_ge, aw_st_lt, ar_st_ge, ar_st_lt;
    logic [NC-1:0] aw_hi, aw_lo, aw_hi_oh, aw_lo_oh, aw_pick_oh;
    logic [NC-1:0] aw_shi, aw_slo, aw_shi_oh, aw_slo_oh;
    logic [NC-1:0] ar_hi, ar_lo, ar_hi_oh, ar_lo_oh, ar_pick_oh;
    logic [NC-1:0] ar_shi, ar_slo, ar_shi_oh, ar_slo_oh;
    logic [NC-1:0] aw_win_oh, ar_win_oh;
    logic          aw_slo_en, aw_hi_en, aw_lo_en;
    logic          ar_slo_en, ar_hi_en, ar_lo_en;
    logic [CID_W-1:0] aw_sel_enc, ar_sel_enc, aw_rr_pick, ar_rr_pick;
    assign aw_arb_reqs = (|aw_starved_req) ? aw_starved_req : aw_req;
    assign ar_arb_reqs = (|ar_starved_req) ? ar_starved_req : ar_req;
    wire [NC-1:0] aw_hi_w, aw_lo_w, aw_shi_w, aw_slo_w;
    wire [NC-1:0] ar_hi_w, ar_lo_w, ar_shi_w, ar_slo_w;
    wire [NC-1:0] aw_pick_w, ar_pick_w;
    for (genvar c = 0; c < NC; c++) begin : gen_rr_pick
      wire aw_ge_c = (c >= int'(aw_rr_q));
      wire ar_ge_c = (c >= int'(ar_rr_q));
      assign aw_hi_w[c]  = aw_req[c] &  aw_ge_c;
      assign aw_lo_w[c]  = aw_req[c] & ~aw_ge_c;
      assign aw_shi_w[c] = (AXI_STARVE_LIMIT != 0) ? (aw_req[c] & aw_starved_q[c] &  aw_ge_c) : 1'b0;
      assign aw_slo_w[c] = (AXI_STARVE_LIMIT != 0) ? (aw_req[c] & aw_starved_q[c] & ~aw_ge_c) : 1'b0;
      assign ar_hi_w[c]  = ar_req[c] &  ar_ge_c;
      assign ar_lo_w[c]  = ar_req[c] & ~ar_ge_c;
      assign ar_shi_w[c] = (AXI_STARVE_LIMIT != 0) ? (ar_req[c] & ar_starved_q[c] &  ar_ge_c) : 1'b0;
      assign ar_slo_w[c] = (AXI_STARVE_LIMIT != 0) ? (ar_req[c] & ar_starved_q[c] & ~ar_ge_c) : 1'b0;
    end
    wire aw_slo_en_w = ~(|aw_shi_w);
    wire aw_hi_en_w  = aw_slo_en_w & ~(|aw_slo_w);
    wire aw_lo_en_w  = aw_hi_en_w  & ~(|aw_hi_w);
    wire ar_slo_en_w = ~(|ar_shi_w);
    wire ar_hi_en_w  = ar_slo_en_w & ~(|ar_slo_w);
    wire ar_lo_en_w  = ar_hi_en_w  & ~(|ar_hi_w);
    for (genvar c = 0; c < NC; c++) begin : gen_pick_flat
      wire aw_h_oh  = (c == 0) ? aw_hi_w[0]  : (aw_hi_w[c]  & ~(|aw_hi_w[c-1:0]));
      wire aw_l_oh  = (c == 0) ? aw_lo_w[0]  : (aw_lo_w[c]  & ~(|aw_lo_w[c-1:0]));
      wire aw_sh_oh = (c == 0) ? aw_shi_w[0] : (aw_shi_w[c] & ~(|aw_shi_w[c-1:0]));
      wire aw_sl_oh = (c == 0) ? aw_slo_w[0] : (aw_slo_w[c] & ~(|aw_slo_w[c-1:0]));
      wire ar_h_oh  = (c == 0) ? ar_hi_w[0]  : (ar_hi_w[c]  & ~(|ar_hi_w[c-1:0]));
      wire ar_l_oh  = (c == 0) ? ar_lo_w[0]  : (ar_lo_w[c]  & ~(|ar_lo_w[c-1:0]));
      wire ar_sh_oh = (c == 0) ? ar_shi_w[0] : (ar_shi_w[c] & ~(|ar_shi_w[c-1:0]));
      wire ar_sl_oh = (c == 0) ? ar_slo_w[0] : (ar_slo_w[c] & ~(|ar_slo_w[c-1:0]));
      assign aw_pick_w[c] = aw_sh_oh | (aw_slo_en_w & aw_sl_oh) | (aw_hi_en_w & aw_h_oh) | (aw_lo_en_w & aw_l_oh);
      assign ar_pick_w[c] = ar_sh_oh | (ar_slo_en_w & ar_sl_oh) | (ar_hi_en_w & ar_h_oh) | (ar_lo_en_w & ar_l_oh);
      assign aw_pick_oh[c] = aw_pick_w[c];
      assign ar_pick_oh[c] = ar_pick_w[c];
      assign aw_win_oh[c]  = (OOO_SF && sig_pending_q) ? (sig_owner_q == CID_W'(c)) :
                             aw_hold_q                 ? (aw_hold_owner_q == CID_W'(c)) : aw_pick_w[c];
      assign ar_win_oh[c]  = ar_hold_q ? (ar_hold_owner_q == CID_W'(c)) : ar_pick_w[c];
    end
    // Replicate final winner mux per group (1-hop instead of 3-hop tree!)
    logic [3:0][NC-1:0]  aw_oh_l1, ar_oh_l1;
    logic [15:0][NC-1:0] aw_oh_c,  ar_oh_c;
    for (genvar g1 = 0; g1 < 4; g1++) begin : gen_win_oh_tree
      for (genvar c = 0; c < NC; c++) begin : gc
        assign aw_oh_l1[g1][c] = (OOO_SF && sig_pending_q) ? (sig_owner_q == CID_W'(c)) :
                                 aw_hold_q                 ? (aw_hold_owner_q == CID_W'(c)) : aw_pick_w[c];
        assign ar_oh_l1[g1][c] = ar_hold_q ? (ar_hold_owner_q == CID_W'(c)) : ar_pick_w[c];
      end
      for (genvar g2 = 0; g2 < 4; g2++) begin : gen_l2
        assign aw_oh_c[g1 * 4 + g2] = aw_oh_l1[g1];
        assign ar_oh_c[g1 * 4 + g2] = ar_oh_l1[g1];
      end
    end
    logic [CID_W-1:0] ar_win_core;
    for (genvar b = 0; b < CID_W; b++) begin : gen_win_enc
      logic [NC-1:0] aw_wb, ar_wb, ar_cb;
      for (genvar c = 0; c < NC; c++) begin : gen_wb
        assign aw_wb[c] = ((c >> b) & 1) ? aw_oh_c[0][c] : 1'b0;
        assign ar_wb[c] = ((c >> b) & 1) ? ar_oh_c[0][c] : 1'b0;
        assign ar_cb[c] = ((c >> b) & 1) ? ar_oh_c[1][c] : 1'b0;
      end
      assign aw_winner[b]   = |aw_wb;
      assign ar_winner[b]   = |ar_wb;
      assign ar_win_core[b] = |ar_cb;
    end

    // A122: next RR pointers directly from one-hot win_oh (zero winner+1 mod NC)
    logic [CID_W-1:0] aw_win_next_rr, ar_win_next_rr;
    for (genvar b = 0; b < CID_W; b++) begin : gen_win_next_rr
      logic [NC-1:0] aw_nb, ar_nb;
      for (genvar c = 0; c < NC; c++) begin : gen_nb
        localparam int unsigned NEXT_C = (c + 1) % NC;
        assign aw_nb[c] = ((NEXT_C >> b) & 1) ? aw_oh_c[1][c] : 1'b0;
        assign ar_nb[c] = ((NEXT_C >> b) & 1) ? ar_oh_c[2][c] : 1'b0;
      end
      assign aw_win_next_rr[b] = |aw_nb;
      assign ar_win_next_rr[b] = |ar_nb;
    end

    assign aw_starve_force = (|aw_starved_req) && !aw_hold_q && !(OOO_SF && sig_pending_q);
    assign ar_starve_force = (|ar_starved_req) && !ar_hold_q;

    assign coh_arb_starve_o = aw_starve_force | ar_starve_force;

    // Outstanding scoreboard: mem-side AXI id = slot index; original core id
    // restored on R/B so L1 tid bits (e.g. ICACHE_RDTXID) are never clobbered.
    // expect_r: AXI ATOP with bit5 set (AtomicLoad / Swap / Compare) returns old
    // data on R with the AW id. axi_riscv_amos injects that R *after* B, so we
    // must not free aw_ot on B alone — otherwise R is safety-drained and the
    // core never sees amoswap/amocas completion (OpenSBI boot-lottery hang).
    typedef struct packed {
      logic                      valid;
      logic                      expect_r;
      logic                      b_done;
      logic [CID_W-1:0]          core;
      logic [AXI_ID_WIDTH-1:0]   orig_id;
      // b_held: the mem-side B was consumed but is withheld from the core
      // until the invalidation has been applied.
      logic                                b_held;
      logic [1:0]                          b_resp;
      logic [AXI_USER_WIDTH-1:0]           b_user;
      // r_held: the mem-side ATOP R beat was consumed but is withheld from
      // the core until the invalidation has been applied (b_held analogue).
      // Parking is mandatory, not optional: withholding the beat at the port
      // (r_ready=0) stalls the single shared R channel, and the same-line
      // fill whose completion inv_fill_hold waits on may be queued behind it
      // -- ATOP R waits on delivery, delivery waits on the fill, the fill's
      // R waits on the ATOP R. Deadlock (observed: amocas second-op hang,
      // OpenSBI boot-lottery amoswap stall).
      logic                                r_held;
      logic                                r_last;
      logic [AXI_DATA_WIDTH-1:0]           r_data;
      logic [1:0]                          r_resp;
      logic [AXI_USER_WIDTH-1:0]           r_user;
      // Line tag of the request, registered at admission. AR slots use it to
      // hold an invalidation delivery until the fill lands; AW slots use it
      // to keep same-line ARs ineligible until the write has fully completed
      // (stale-refill publication closure).
      logic [55:0]                         line_addr;
    } ot_entry_t;

    // ACK-after-invalidation bookkeeping (AW slots only). Kept in a separate
    // array because it is written by the invalidation process, which reads the
    // bus's combinational accept path -- reading that path in the process that
    // produces aw_fire would close a combinational loop.
    //   inv_owed: an obligation exists that the bus has not accepted yet (it
    //     lives in inv_pend); the slot must not ack until it is stamped.
    //   inv_wait: cores whose delivery pop is still outstanding.
    //   inv_need: per-core enqueue sequence number inv_deq_seq must reach.
    //   inv_settle: saturating count of cycles since the last wait bit fell.
    typedef struct packed {
      logic                             inv_owed;
      logic [NC-1:0]                    inv_wait;
      logic [NC-1:0][COH_INV_SEQ_W-1:0] inv_need;
      logic [1:0]                       inv_settle;
    } inv_ot_t;

    logic                       ar_ot_v_q     [OT_MAX];
    logic                       aw_ot_v_q     [OT_MAX];
    logic                       aw_ot_expr_q  [OT_MAX];
    logic                       aw_ot_bd_q    [OT_MAX];
    logic                       aw_ot_bh_q    [OT_MAX];
    logic                       aw_ot_rh_q    [OT_MAX];
    logic                       aw_ot_rlast_q [OT_MAX];
    logic [CID_W-1:0]           ar_ot_core_q  [OT_MAX];
    logic [CID_W-1:0]           aw_ot_core_q  [OT_MAX];
    logic [AXI_ID_WIDTH-1:0]    ar_ot_oid_q   [OT_MAX];
    logic [AXI_ID_WIDTH-1:0]    aw_ot_oid_q   [OT_MAX];
    logic [55:0]                ar_ot_ladr_q  [OT_MAX];
    logic [55:0]                aw_ot_ladr_q  [OT_MAX];
    logic [1:0]                 aw_ot_bresp_q [OT_MAX];
    logic [1:0]                 aw_ot_rresp_q [OT_MAX];
    logic [AXI_USER_WIDTH-1:0]  aw_ot_buser_q [OT_MAX];
    logic [AXI_USER_WIDTH-1:0]  aw_ot_ruser_q [OT_MAX];
    logic [AXI_DATA_WIDTH-1:0]  aw_ot_rdata_q [OT_MAX];
    inv_ot_t   inv_ot_q[OT_MAX];
    // r127: the outstanding-transaction counters have no functional reader
    // (slot occupancy comes from the slot valid bits; these feed only
    // themselves and a testbench probe). Every write to them is fenced as
    // a simulation diagnostic, so the serial decrement chain is not part of
    // the synthesized next-state cone. Simulation still carries them.
    logic [OT_CNT_W-1:0] ar_ot_cnt_q, ar_ot_cnt_d, aw_ot_cnt_q, aw_ot_cnt_d;
    logic ar_ot_full, aw_ot_full;
    logic [OT_W-1:0] ar_free_slot, aw_free_slot;
    logic            ar_have_free, aw_have_free;

    // AR and AW share the mem-side ID/slot space: a slot may be AR *or* AW,
    // never both (ATOP load returns R with the AW id; concurrent AR with the
    // same id would be un-demuxable).
    logic slot_used [OT_MAX];
    for (genvar s = 0; s < OT_MAX; s++) begin : gen_slot_used
      assign slot_used[s] = ar_ot_v_q[s] | aw_ot_v_q[s] |
          (ar_hold_q && ar_hold_slot_q == OT_W'(s)) |
          (aw_hold_q && aw_hold_slot_q == OT_W'(s));
    end
    localparam int unsigned SU_G4 = (OT_MAX + 3) / 4;
    logic su_all4 [SU_G4], su_any4 [SU_G4];
    for (genvar g4 = 0; g4 < SU_G4; g4++) begin : gen_su4
      wire u0 = ((g4*4 + 0) < OT_MAX) ? slot_used[g4*4 + 0] : 1'b1;
      wire u1 = ((g4*4 + 1) < OT_MAX) ? slot_used[g4*4 + 1] : 1'b1;
      wire u2 = ((g4*4 + 2) < OT_MAX) ? slot_used[g4*4 + 2] : 1'b1;
      wire u3 = ((g4*4 + 3) < OT_MAX) ? slot_used[g4*4 + 3] : 1'b1;
      wire a0 = ((g4*4 + 0) < OT_MAX) ? slot_used[g4*4 + 0] : 1'b0;
      wire a1 = ((g4*4 + 1) < OT_MAX) ? slot_used[g4*4 + 1] : 1'b0;
      wire a2 = ((g4*4 + 2) < OT_MAX) ? slot_used[g4*4 + 2] : 1'b0;
      wire a3 = ((g4*4 + 3) < OT_MAX) ? slot_used[g4*4 + 3] : 1'b0;
      assign su_all4[g4] = u0 & u1 & u2 & u3;
      assign su_any4[g4] = a0 | a1 | a2 | a3;
    end
    wire su_full_w = ((SU_G4 > 0 ? su_all4[0] : 1'b1) & (SU_G4 > 1 ? su_all4[1] : 1'b1)) &
                     ((SU_G4 > 2 ? su_all4[2] : 1'b1) & (SU_G4 > 3 ? su_all4[3] : 1'b1));
    wire su_any_w  = ((SU_G4 > 0 ? su_any4[0] : 1'b0) | (SU_G4 > 1 ? su_any4[1] : 1'b0)) |
                     ((SU_G4 > 2 ? su_any4[2] : 1'b0) | (SU_G4 > 3 ? su_any4[3] : 1'b0));
    assign ar_ot_full = su_full_w;
    assign aw_ot_full = su_full_w;

    // Per-core invalidation delivery hold: while core c still has a same-line
    // fill outstanding -- an AR that beat the write to the memory port and may
    // legally return pre-write data -- the head of c's invalidation queue is
    // neither presented nor popped, so the invalidation lands after the fill
    // and kills the stale copy. A held AR already at the memory port
    // (ar_hold) counts as an outstanding fill for the same reason.
    logic [NC-1:0]   inv_fill_hold;
    coh_inval_t [NC-1:0] inv_bus_o;
    logic [NC-1:0]   inv_bus_ready;

    // A38/A140/H-PT3: independent per-core flat genvar hazard reductions using
    // direct line bit-slices and parallel 16-bit chunk equality trees.
    localparam int unsigned HUB_LINE_OFF = $clog2(LINE_BYTES);
    localparam int unsigned HUB_LTAG_W   = 56 - HUB_LINE_OFF;
    localparam int unsigned HUB_LCHUNKS  = (HUB_LTAG_W + 15) / 16;
    // Zero-hop wire hazard reductions shave 5.5 FO4 off ar_req[c] (L333)!
    for (genvar c = 0; c < NC; c++) begin : gen_ar_hazards
      wire [55:0] ar_line_c = {core_req_i[c].ar.addr[55:HUB_LINE_OFF], {HUB_LINE_OFF{1'b0}}};
      wire [NC-1:0] wr_in_hit;
      for (genvar c2 = 0; c2 < NC; c2++) begin : gen_wr_in
        wire [HUB_LCHUNKS-1:0] wi_eq;
        for (genvar gc = 0; gc < HUB_LCHUNKS; gc++) begin : gen_wieq
          localparam int unsigned LO = HUB_LINE_OFF + gc * 16;
          localparam int unsigned HI = ((LO + 15) <= 55) ? (LO + 15) : 55;
          assign wi_eq[gc] = (core_req_i[c2].aw.addr[HI:LO] == core_req_i[c].ar.addr[HI:LO]);
        end
        assign wr_in_hit[c2] = core_req_i[c2].aw_valid & (&wi_eq);
      end
      localparam int unsigned OT_G4 = (OT_MAX + 3) / 4;
      wire [OT_G4-1:0] sid_g, wot_g, iot_g;
      for (genvar g4 = 0; g4 < OT_G4; g4++) begin : gen_ot_g4
        wire [3:0] sid4, wot4, iot4;
        for (genvar k = 0; k < 4; k++) begin : gk
          localparam int unsigned s = g4 * 4 + k;
          if (s < OT_MAX) begin : gin
            wire [HUB_LCHUNKS-1:0] wo_eq;
            for (genvar gc = 0; gc < HUB_LCHUNKS; gc++) begin : gen_woeq
              localparam int unsigned LO = HUB_LINE_OFF + gc * 16;
              localparam int unsigned HI = ((LO + 15) <= 55) ? (LO + 15) : 55;
              assign wo_eq[gc] = (aw_ot_ladr_q[s][HI:LO] == core_req_i[c].ar.addr[HI:LO]);
            end
            wire io_m = (ar_ot_ladr_q[s][15:0]  == inv_bus_o[c].line_addr[15:0])  &
                        (ar_ot_ladr_q[s][31:16] == inv_bus_o[c].line_addr[31:16]) &
                        (ar_ot_ladr_q[s][47:32] == inv_bus_o[c].line_addr[47:32]) &
                        (ar_ot_ladr_q[s][55:48] == inv_bus_o[c].line_addr[55:48]);
            assign sid4[k] = ar_ot_v_q[s] & (ar_ot_core_q[s] == CID_W'(c)) & (ar_ot_oid_q[s] == core_req_i[c].ar.id);
            assign wot4[k] = aw_ot_v_q[s] & (&wo_eq);
            assign iot4[k] = ar_ot_v_q[s] & (ar_ot_core_q[s] == CID_W'(c)) & inv_bus_o[c].valid & io_m;
          end else begin : gpd
            assign sid4[k] = 1'b0; assign wot4[k] = 1'b0; assign iot4[k] = 1'b0;
          end
        end
        assign sid_g[g4] = |sid4;
        assign wot_g[g4] = |wot4;
        assign iot_g[g4] = |iot4;
      end
      wire hld_eq = (ar_line_c[15:0]  == inv_bus_o[c].line_addr[15:0])  &
                    (ar_line_c[31:16] == inv_bus_o[c].line_addr[31:16]) &
                    (ar_line_c[47:32] == inv_bus_o[c].line_addr[47:32]) &
                    (ar_line_c[55:48] == inv_bus_o[c].line_addr[55:48]);
      assign ar_same_id_live[c] = |sid_g;
      assign ar_wr_line_live[c] = (|wr_in_hit) | (|wot_g);
      assign inv_fill_hold[c]   = (|iot_g) | (ar_hold_q & (ar_hold_owner_q == CID_W'(c)) & inv_bus_o[c].valid & hld_eq);
    end

    // M1c: an offered AW colliding on line with a live AW slot of the same
    // core — the R2 serialization the L2 will charge is same-core. Level
    // counts hold cycles; nc=1 folds to the gen_identity tie-off.
    always_comb begin
      hub_aw_sc_collide_o = 1'b0;
      for (int unsigned c = 0; c < NC; c++) begin
        if (core_req_i[c].aw_valid) begin
          for (int unsigned s = 0; s < OT_MAX; s++) begin
            if (aw_ot_v_q[s] && aw_ot_core_q[s] == CID_W'(c) &&
                aw_ot_ladr_q[s] ==
                    coh_line_tag(core_req_i[c].aw.addr, LINE_BYTES))
              hub_aw_sc_collide_o = 1'b1;
          end
        end
      end
    end

    // T10c/N4: an AW actually held at a core port (aw_valid && !aw_ready),
    // split by blocker — slot table exhausted vs everything else. The
    // same-line collide above is *not* in aw_grant, so a collide alone
    // never produces a hold.
    // Vectorized PMU hold indicators replace the NC-deep procedural loop.
    logic [NC-1:0] aw_held_vec, ar_wr_held_vec;
    for (genvar c = 0; c < NC; c++) begin : gen_hold_vecs
      assign aw_held_vec[c]    = core_req_i[c].aw_valid && !(aw_fire && aw_oh_c[2][c]);
      assign ar_wr_held_vec[c] = core_req_i[c].ar_valid && ar_wr_line_live[c];
    end
    assign hub_aw_hold_slot_o  = (|aw_held_vec) && (aw_ot_full || !aw_have_free);
    assign hub_aw_hold_other_o = (|aw_held_vec) && !(aw_ot_full || !aw_have_free);
    assign hub_ar_wr_hold_o    = |ar_wr_held_vec;

    // The hold suppresses both pop and presentation: a suppressed head is not
    // visible to the core at all, so no ready edge can be mistaken for a
    // delivery while the fill it must outlive is still in flight.
    for (genvar c = 0; c < NC; c++) begin : gen_inv_hold
      assign inv_core_o[c]       = '{valid:   inv_bus_o[c].valid && !inv_fill_hold[c],
                                     all_ways: inv_bus_o[c].all_ways,
                                     dcache:   inv_bus_o[c].dcache,
                                     icache:   inv_bus_o[c].icache,
                                     line_addr: inv_bus_o[c].line_addr};
      assign inv_bus_ready[c]    = inv_core_ready_i[c] && !inv_fill_hold[c];
    end

    // A134/A136 registered dual-end free-slot summary: computed from next-state
    // slot occupancy at the clock edge so aw_have_free/ar_have_free/free_slot
    // arrive at t=0 without waiting on slot_used -> two_free_row -> enc.
    logic slot_used_next [OT_MAX];
    logic free_vec_next  [OT_MAX];
    logic              aw_grant_ot;
    logic [OT_W-1:0]   ar_free_enc_next, aw_free_enc_next;
    logic              any_free_next, two_free_next;
    logic aw_free_oh_q [OT_MAX];
    logic [OT_W-1:0]   ar_free_enc_q, aw_free_enc_q;
    logic              any_free_slot_q, two_free_slots_q;
    // A118/H-PT1/H-PT2: standalone per-slot 1-bit event strobes & next-valid
    // equations for AR and AW OT tables (shared by slot_used_next and gen_aw_ot_ff).
    // Forward one-hot `held_b_oh` / `held_r_oh` directly from `gen_held_pick`
    // (eliminates `b_oh -> held_slot -> (held_slot == s)` encode/decode round-trip).
    logic held_b_oh [NC][OT_MAX];
    logic held_r_oh [NC][OT_MAX];
    logic aw_b_held_fire_v [OT_MAX];
    logic aw_r_held_fire_v [OT_MAX];
    logic aw_r_held_last_v [OT_MAX];
    logic aw_b_done_next_v [OT_MAX];
    logic aw_free_now_v    [OT_MAX];
    for (genvar s = 0; s < OT_MAX; s++) begin : gen_slot_used_next
      logic ar_slot_is_s, ar_free_now, ar_v_next, aw_v_next;
      logic [NC-1:0] bh_hit_c, rh_hit_c, rhl_hit_c;
      for (genvar c = 0; c < NC; c++) begin : gen_hfree
        assign bh_hit_c[c]  = held_b_oh[c][s] && core_req_i[c].b_ready;
        assign rh_hit_c[c]  = held_r_oh[c][s] && core_req_i[c].r_ready;
        assign rhl_hit_c[c] = rh_hit_c[c] && aw_ot_rlast_q[s];
      end
      logic r_done_now_s, aw_bfire_any_s, free_if_bfire_s, free_if_nobfire_s;
      assign ar_slot_is_s        = (ar_free_slot == OT_W'(s));
      assign ar_free_now         = mem_resp_i.r_valid && r_ar_fire_p[s] && mem_resp_i.r.last;
      assign ar_v_next           = (ar_ot_v_q[s] && !ar_free_now) || (arg_c[1 + (s / 4)] && ar_slot_is_s);
      assign aw_b_held_fire_v[s] = |bh_hit_c;
      assign aw_r_held_fire_v[s] = |rh_hit_c;
      assign aw_r_held_last_v[s] = |rhl_hit_c;
      assign r_done_now_s        = aw_r_held_last_v[s] || (mem_resp_i.r_valid && r_aw_fire_p[s]);
      assign aw_bfire_any_s      = aw_b_held_fire_v[s] || b_fire_p[s];
      assign aw_b_done_next_v[s] = aw_ot_bd_q[s] || (aw_bfire_any_s && aw_ot_expr_q[s]);
      assign free_if_bfire_s     = !aw_ot_expr_q[s] || (r_done_now_s && (aw_ot_bd_q[s] || aw_ot_expr_q[s]));
      assign free_if_nobfire_s   = r_done_now_s && aw_ot_bd_q[s];
      assign aw_free_now_v[s]    = aw_bfire_any_s ? free_if_bfire_s : free_if_nobfire_s;
      assign aw_v_next           = (aw_ot_v_q[s] && !aw_free_now_v[s]) || (awg_c[1 + (s / 4)] && aw_slot_oh[s]);
      assign slot_used_next[s]   = ar_v_next | aw_v_next;
    end
    for (genvar gs = 0; gs < OT_MAX; gs++) begin : gen_fvn_u
      assign free_vec_next[gs] = ~slot_used_next[gs];
    end
    localparam int unsigned FG4 = (OT_MAX + 3) / 4;
    logic fg_any [FG4], fg_two [FG4], fg_first_oh [FG4], fg_last_oh [FG4];
    for (genvar g4 = 0; g4 < FG4; g4++) begin : gen_fg4
      wire f0 = ((g4*4 + 0) < OT_MAX) ? free_vec_next[g4*4 + 0] : 1'b0;
      wire f1 = ((g4*4 + 1) < OT_MAX) ? free_vec_next[g4*4 + 1] : 1'b0;
      wire f2 = ((g4*4 + 2) < OT_MAX) ? free_vec_next[g4*4 + 2] : 1'b0;
      wire f3 = ((g4*4 + 3) < OT_MAX) ? free_vec_next[g4*4 + 3] : 1'b0;
      assign fg_any[g4] = f0 | f1 | f2 | f3;
      assign fg_two[g4] = (f0 & (f1 | f2 | f3)) | (f1 & (f2 | f3)) | (f2 & f3);
    end
    wire fg_a0 = (FG4 > 0) ? fg_any[0] : 1'b0;
    wire fg_a1 = (FG4 > 1) ? fg_any[1] : 1'b0;
    wire fg_a2 = (FG4 > 2) ? fg_any[2] : 1'b0;
    wire fg_a3 = (FG4 > 3) ? fg_any[3] : 1'b0;
    if (FG4 > 0) begin : gfo0 assign fg_first_oh[0] = fg_a0; end
    if (FG4 > 1) begin : gfo1 assign fg_first_oh[1] = fg_a1 & ~fg_a0; end
    if (FG4 > 2) begin : gfo2 assign fg_first_oh[2] = fg_a2 & ~(fg_a0 | fg_a1); end
    if (FG4 > 3) begin : gfo3 assign fg_first_oh[3] = fg_a3 & ~(fg_a0 | fg_a1 | fg_a2); end
    if (FG4 > 0) begin : glo0 assign fg_last_oh[0] = fg_a0 & ~(fg_a1 | fg_a2 | fg_a3); end
    if (FG4 > 1) begin : glo1 assign fg_last_oh[1] = fg_a1 & ~(fg_a2 | fg_a3); end
    if (FG4 > 2) begin : glo2 assign fg_last_oh[2] = fg_a2 & ~fg_a3; end
    if (FG4 > 3) begin : glo3 assign fg_last_oh[3] = fg_a3; end
    wire cross_grp_two = (fg_a1 & fg_a0) | (fg_a2 & (fg_a0 | fg_a1)) | (fg_a3 & (fg_a0 | fg_a1 | fg_a2));
    assign any_free_next = fg_a0 | fg_a1 | fg_a2 | fg_a3;
    assign two_free_next = ((FG4 > 0 ? fg_two[0] : 1'b0) | (FG4 > 1 ? fg_two[1] : 1'b0) |
                            (FG4 > 2 ? fg_two[2] : 1'b0) | (FG4 > 3 ? fg_two[3] : 1'b0)) | cross_grp_two;

    logic ar_foh_u [OT_MAX];
    logic aw_foh_u [OT_MAX];
    for (genvar g4 = 0; g4 < FG4; g4++) begin : gen_slot_foh
      wire f0 = ((g4*4 + 0) < OT_MAX) ? free_vec_next[g4*4 + 0] : 1'b0;
      wire f1 = ((g4*4 + 1) < OT_MAX) ? free_vec_next[g4*4 + 1] : 1'b0;
      wire f2 = ((g4*4 + 2) < OT_MAX) ? free_vec_next[g4*4 + 2] : 1'b0;
      wire f3 = ((g4*4 + 3) < OT_MAX) ? free_vec_next[g4*4 + 3] : 1'b0;
      wire lf0 = f0, lf1 = f1 & ~f0, lf2 = f2 & ~(f0 | f1), lf3 = f3 & ~(f0 | f1 | f2);
      wire ll3 = f3, ll2 = f2 & ~f3, ll1 = f1 & ~(f2 | f3), ll0 = f0 & ~(f1 | f2 | f3);
      for (genvar k = 0; k < 4; k++) begin : gen_k_oh
        localparam int unsigned SI = g4 * 4 + k;
        if (SI < OT_MAX) begin : gin
          wire loc_f = (k == 0) ? lf0 : ((k == 1) ? lf1 : ((k == 2) ? lf2 : lf3));
          wire loc_l = (k == 0) ? ll0 : ((k == 1) ? ll1 : ((k == 2) ? ll2 : ll3));
          wire ar_oh_s = fg_first_oh[g4] & loc_f;
          wire aw_oh_s = fg_last_oh[g4]  & loc_l;
          assign ar_foh_u[SI] = ar_oh_s;
          assign aw_foh_u[SI] = aw_oh_s;
          always_ff @(posedge clk_i or negedge rst_ni) begin : p_awoh_u_ff
            if (!rst_ni) aw_free_oh_q[SI] <= (SI == (OT_MAX - 1));
            else         aw_free_oh_q[SI] <= aw_oh_s;
          end
        end
      end
    end

    for (genvar b = 0; b < OT_W; b++) begin : gen_dual_free_enc
      logic ar_g4 [FG4], aw_g4 [FG4];
      for (genvar g4 = 0; g4 < FG4; g4++) begin : gg4
        localparam int unsigned B0 = g4 * 4;
        wire a0 = ((B0+0 < OT_MAX) && (((B0+0) >> b) & 1)) ? ar_foh_u[B0+0] : 1'b0;
        wire a1 = ((B0+1 < OT_MAX) && (((B0+1) >> b) & 1)) ? ar_foh_u[B0+1] : 1'b0;
        wire a2 = ((B0+2 < OT_MAX) && (((B0+2) >> b) & 1)) ? ar_foh_u[B0+2] : 1'b0;
        wire a3 = ((B0+3 < OT_MAX) && (((B0+3) >> b) & 1)) ? ar_foh_u[B0+3] : 1'b0;
        wire w0 = ((B0+0 < OT_MAX) && (((B0+0) >> b) & 1)) ? aw_foh_u[B0+0] : 1'b0;
        wire w1 = ((B0+1 < OT_MAX) && (((B0+1) >> b) & 1)) ? aw_foh_u[B0+1] : 1'b0;
        wire w2 = ((B0+2 < OT_MAX) && (((B0+2) >> b) & 1)) ? aw_foh_u[B0+2] : 1'b0;
        wire w3 = ((B0+3 < OT_MAX) && (((B0+3) >> b) & 1)) ? aw_foh_u[B0+3] : 1'b0;
        assign ar_g4[g4] = a0 | a1 | a2 | a3;
        assign aw_g4[g4] = w0 | w1 | w2 | w3;
      end
      assign ar_free_enc_next[b] = ((FG4 > 0 ? ar_g4[0] : 1'b0) | (FG4 > 1 ? ar_g4[1] : 1'b0)) |
                                   ((FG4 > 2 ? ar_g4[2] : 1'b0) | (FG4 > 3 ? ar_g4[3] : 1'b0));
      assign aw_free_enc_next[b] = ((FG4 > 0 ? aw_g4[0] : 1'b0) | (FG4 > 1 ? aw_g4[1] : 1'b0)) |
                                   ((FG4 > 2 ? aw_g4[2] : 1'b0) | (FG4 > 3 ? aw_g4[3] : 1'b0));
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_free_cnt_ff
      if (!rst_ni) begin any_free_slot_q <= 1'b1; two_free_slots_q <= (OT_MAX >= 2); end
      else         begin any_free_slot_q <= any_free_next; two_free_slots_q <= two_free_next; end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_free_enc_ff
      if (!rst_ni) begin ar_free_enc_q <= '0; aw_free_enc_q <= OT_W'(OT_MAX - 1); end
      else         begin ar_free_enc_q <= ar_free_enc_next; aw_free_enc_q <= aw_free_enc_next; end
    end
    logic aw_free_oh [OT_MAX];
    logic              any_free_slot, two_free_slots, ar_competing;
    for (genvar gs = 0; gs < OT_MAX; gs++) begin : gen_awfoh_cp
      assign aw_free_oh[gs] = aw_free_oh_q[gs];
    end
    assign any_free_slot  = any_free_slot_q;
    assign two_free_slots = two_free_slots_q;
    logic [NC-1:0] ar_raw_valid;
    for (genvar c = 0; c < NC; c++) begin : gen_ar_raw_v
      assign ar_raw_valid[c] = core_req_i[c].ar_valid;
    end
    assign ar_competing   = (|ar_raw_valid) && !ar_hold_q && !coh_block_ar;
    assign ar_have_free   = ar_hold_q ? 1'b1 : any_free_slot_q;
    assign ar_free_slot   = ar_hold_q ? ar_hold_slot_q : ar_free_enc_q;
    assign aw_have_free   = aw_hold_q ? 1'b1 : (two_free_slots_q || (any_free_slot_q && !ar_competing));
    assign aw_free_slot   = aw_hold_q ? aw_hold_slot_q : aw_free_enc_q;

    // H-PT1/H-PT2: standalone circular pointer W-owner FIFO (eliminates the
    // shift loop and wq_count_q - 1 subtractor from the main always_comb).
    localparam int unsigned WQ_DEPTH = (OT_MAX < 2) ? 2 : OT_MAX;
    localparam int unsigned WQ_PTR_W = $clog2(WQ_DEPTH);
    localparam int unsigned WQ_CNT_W = $clog2(WQ_DEPTH + 1);
    logic [CID_W-1:0]    w_owner_fifo_q [WQ_DEPTH];
    logic [OT_W-1:0]     w_slot_fifo_q  [WQ_DEPTH];
    logic [WQ_PTR_W-1:0] wq_rptr_q, wq_wptr_q;
    logic [WQ_CNT_W-1:0] wq_count_q;
    logic                wq_pop, wq_full;
    logic [CID_W-1:0]    w_owner_q;
    logic                w_busy_q;
    logic [OT_W-1:0]     w_slot_q;

    assign w_busy_q  = (wq_count_q != '0);
    assign w_owner_q = w_owner_fifo_q[wq_rptr_q];
    assign w_slot_q  = w_slot_fifo_q[wq_rptr_q];
    assign wq_full   = (wq_count_q == WQ_CNT_W'(WQ_DEPTH));

    // Inv ready (from bus). Still never used to gate AW: admission consults the
    // registered retention occupancy below instead, which keeps the obligation
    // lossless without creating an AW<->inv combinational loop.
    logic inv_ready;
    // Per-core delivery sequences exported by the invalidation bus.
    logic [NC-1:0][COH_INV_SEQ_W-1:0] inv_enq_seq, inv_deq_seq;

    // Retained invalidation obligation for an already-accepted write.
    coh_inval_t    inv_pend_q, inv_pend_d;
    logic [NC-1:0] inv_pend_tgt_q, inv_pend_tgt_d;
    logic          inv_pend_valid_q, inv_pend_valid_d;
    // AW slot that owns the retained obligation (valid only when the captured
    // obligation was write-owned; guarded by the slot's inv_owed at stamp).
    logic [OT_W-1:0] inv_pend_slot_q, inv_pend_slot_d;

    // A write-owned obligation is not yet safe to ack even before it is
    // stamped: between AW acceptance and bus acceptance the slot carries
    // inv_owed, which keeps applied() false.
    function automatic logic slot_applied(input inv_ot_t e);
      return !ACK_AFTER_INVAL ||
             (!e.inv_owed && (e.inv_wait == '0) &&
              (e.inv_settle >= 2'(INV_APPLY_LATENCY)));
    endfunction

    logic [NC-1:0]   b_offer_locked_q;
    logic [OT_W-1:0] b_offer_slot_q [NC];
    logic [OT_W-1:0] b_offer_slot [NC];
    logic [OT_MAX-1:0] b_predecessors_q [OT_MAX], b_predecessors_d [OT_MAX];
    logic [OT_MAX-1:0] b_completed;

    // Lowest-index held-B and parked-R slots per core (A140 flat genvar
    // prefix-OR + constant-indexed OR encode; zero dynamic core indexing).
    logic slot_app [OT_MAX];
    for (genvar s = 0; s < OT_MAX; s++) begin : gen_slot_app
      assign slot_app[s] = !ACK_AFTER_INVAL ||
          (!inv_ot_q[s].inv_owed && (inv_ot_q[s].inv_wait == '0) &&
           (inv_ot_q[s].inv_settle >= 2'(INV_APPLY_LATENCY)));
    end

    logic [NC-1:0]   held_found, r_held_found;
    logic [OT_W-1:0] held_slot [NC], r_held_slot [NC];

    for (genvar c = 0; c < NC; c++) begin : gen_held_pick
      logic b_elig [OT_MAX], b_oh [OT_MAX], r_elig [OT_MAX], r_oh [OT_MAX];
      logic bg_any [FG4], rg_any [FG4], bg_oh [FG4], rg_oh [FG4];
      for (genvar s = 0; s < OT_MAX; s++) begin : gen_el
        wire bp_z = (b_predecessors_q[s][7:0] == 8'h00) & (b_predecessors_q[s][OT_MAX-1:8] == '0);
        assign b_elig[s] = aw_ot_v_q[s] & aw_ot_bh_q[s] &
                           (aw_ot_core_q[s] == CID_W'(c)) & bp_z &
                           slot_app[s] & (~b_offer_locked_q[c] | (b_offer_slot_q[c] == OT_W'(s)));
        assign r_elig[s] = aw_ot_v_q[s] & aw_ot_rh_q[s] &
                           (aw_ot_core_q[s] == CID_W'(c)) & slot_app[s];
        assign held_b_oh[c][s] = b_oh[s];
        assign held_r_oh[c][s] = r_oh[s];
      end
      for (genvar g4 = 0; g4 < FG4; g4++) begin : gen_hg4
        localparam int unsigned B0 = g4 * 4;
        wire be0 = (B0+0 < OT_MAX) ? b_elig[B0+0] : 1'b0;
        wire be1 = (B0+1 < OT_MAX) ? b_elig[B0+1] : 1'b0;
        wire be2 = (B0+2 < OT_MAX) ? b_elig[B0+2] : 1'b0;
        wire be3 = (B0+3 < OT_MAX) ? b_elig[B0+3] : 1'b0;
        wire re0 = (B0+0 < OT_MAX) ? r_elig[B0+0] : 1'b0;
        wire re1 = (B0+1 < OT_MAX) ? r_elig[B0+1] : 1'b0;
        wire re2 = (B0+2 < OT_MAX) ? r_elig[B0+2] : 1'b0;
        wire re3 = (B0+3 < OT_MAX) ? r_elig[B0+3] : 1'b0;
        assign bg_any[g4] = be0 | be1 | be2 | be3;
        assign rg_any[g4] = re0 | re1 | re2 | re3;
        if (B0+0 < OT_MAX) begin : gk0 assign b_oh[B0+0] = bg_oh[g4] & be0; assign r_oh[B0+0] = rg_oh[g4] & re0; end
        if (B0+1 < OT_MAX) begin : gk1 assign b_oh[B0+1] = bg_oh[g4] & be1 & ~be0; assign r_oh[B0+1] = rg_oh[g4] & re1 & ~re0; end
        if (B0+2 < OT_MAX) begin : gk2 assign b_oh[B0+2] = bg_oh[g4] & be2 & ~(be0 | be1); assign r_oh[B0+2] = rg_oh[g4] & re2 & ~(re0 | re1); end
        if (B0+3 < OT_MAX) begin : gk3 assign b_oh[B0+3] = bg_oh[g4] & be3 & ~(be0 | be1 | be2); assign r_oh[B0+3] = rg_oh[g4] & re3 & ~(re0 | re1 | re2); end
      end
      wire bga0 = (FG4 > 0) ? bg_any[0] : 1'b0, bga1 = (FG4 > 1) ? bg_any[1] : 1'b0;
      wire bga2 = (FG4 > 2) ? bg_any[2] : 1'b0, bga3 = (FG4 > 3) ? bg_any[3] : 1'b0;
      wire rga0 = (FG4 > 0) ? rg_any[0] : 1'b0, rga1 = (FG4 > 1) ? rg_any[1] : 1'b0;
      wire rga2 = (FG4 > 2) ? rg_any[2] : 1'b0, rga3 = (FG4 > 3) ? rg_any[3] : 1'b0;
      if (FG4 > 0) begin : gbo0 assign bg_oh[0] = bga0; assign rg_oh[0] = rga0; end
      if (FG4 > 1) begin : gbo1 assign bg_oh[1] = bga1 & ~bga0; assign rg_oh[1] = rga1 & ~rga0; end
      if (FG4 > 2) begin : gbo2 assign bg_oh[2] = bga2 & ~(bga0 | bga1); assign rg_oh[2] = rga2 & ~(rga0 | rga1); end
      if (FG4 > 3) begin : gbo3 assign bg_oh[3] = bga3 & ~(bga0 | bga1 | bga2); assign rg_oh[3] = rga3 & ~(rga0 | rga1 | rga2); end
      assign held_found[c]   = (bga0 | bga1) | (bga2 | bga3);
      assign r_held_found[c] = (rga0 | rga1) | (rga2 | rga3);
      for (genvar b = 0; b < OT_W; b++) begin : gen_henc
        logic bm4 [FG4], rm4 [FG4];
        for (genvar g4 = 0; g4 < FG4; g4++) begin : gg4
          localparam int unsigned B0 = g4 * 4;
          wire bo0 = ((B0+0 < OT_MAX) && (((B0+0) >> b) & 1)) ? b_oh[B0+0] : 1'b0;
          wire bo1 = ((B0+1 < OT_MAX) && (((B0+1) >> b) & 1)) ? b_oh[B0+1] : 1'b0;
          wire bo2 = ((B0+2 < OT_MAX) && (((B0+2) >> b) & 1)) ? b_oh[B0+2] : 1'b0;
          wire bo3 = ((B0+3 < OT_MAX) && (((B0+3) >> b) & 1)) ? b_oh[B0+3] : 1'b0;
          wire ro0 = ((B0+0 < OT_MAX) && (((B0+0) >> b) & 1)) ? r_oh[B0+0] : 1'b0;
          wire ro1 = ((B0+1 < OT_MAX) && (((B0+1) >> b) & 1)) ? r_oh[B0+1] : 1'b0;
          wire ro2 = ((B0+2 < OT_MAX) && (((B0+2) >> b) & 1)) ? r_oh[B0+2] : 1'b0;
          wire ro3 = ((B0+3 < OT_MAX) && (((B0+3) >> b) & 1)) ? r_oh[B0+3] : 1'b0;
          assign bm4[g4] = bo0 | bo1 | bo2 | bo3;
          assign rm4[g4] = ro0 | ro1 | ro2 | ro3;
        end
        assign held_slot[c][b]   = ((FG4 > 0 ? bm4[0] : 1'b0) | (FG4 > 1 ? bm4[1] : 1'b0)) |
                                   ((FG4 > 2 ? bm4[2] : 1'b0) | (FG4 > 3 ? bm4[3] : 1'b0));
        assign r_held_slot[c][b] = ((FG4 > 0 ? rm4[0] : 1'b0) | (FG4 > 1 ? rm4[1] : 1'b0)) |
                                   ((FG4 > 2 ? rm4[2] : 1'b0) | (FG4 > 3 ? rm4[3] : 1'b0));
      end
    end
    // ================================================================
    // Flat genvar B/R response demux (A38/A140): constant-index slot/core
    // match, bit-column one-hot gather, zero nested procedural loops.
    // ================================================================
    logic              b_hit_p      [OT_MAX];
    logic              b_park_p     [OT_MAX];
    logic b_fire_p [OT_MAX];
    logic [NC-1:0]     b_fwd_c;
    logic [OT_W-1:0]   b_fwd_slot_c [NC];
    logic [AXI_ID_WIDTH-1:0] b_fwd_orig_c [NC];
    logic              b_ready_p;
    logic              r_ar_hit_p   [OT_MAX];
    logic              r_aw_hit_p   [OT_MAX];
    logic              r_aw_park_p  [OT_MAX];
    logic r_ar_fire_p [OT_MAX];
    logic r_aw_fire_p [OT_MAX];
    logic [NC-1:0]     r_fwd_c;
    logic [AXI_ID_WIDTH-1:0] r_fwd_orig_c [NC];
    logic              r_ready_p;

    logic [NC-1:0] core_b_rdy_v, core_r_rdy_v;
    for (genvar c = 0; c < NC; c++) begin : gen_core_rdy_v
      assign core_b_rdy_v[c] = core_req_i[c].b_ready;
      assign core_r_rdy_v[c] = core_req_i[c].r_ready;
    end
    // <=4-load fanout copies on core_r_rdy_v (32 loads -> <=4!) & core_b_rdy_v (16 loads -> <=4!)
    logic [3:0][NC-1:0] cbr_g4, crr_l1;
    logic [7:0][NC-1:0] crr_g2;
    for (genvar g4 = 0; g4 < 4; g4++) begin : gen_crdy_tree
      assign cbr_g4[g4]       = core_b_rdy_v;
      assign crr_l1[g4]       = core_r_rdy_v;
      assign crr_g2[2*g4]     = crr_l1[g4];
      assign crr_g2[2*g4 + 1] = crr_l1[g4];
    end

    // 2-level <=4-load fanout copies on held_found & r_held_found + unpacked 4x4 gen_br_core (<15 FO4 vs 26.1 FO4!)
    logic [3:0][NC-1:0] hf_g4, rhf_l1;
    logic [7:0][NC-1:0] rhf_g2;
    for (genvar g4 = 0; g4 < 4; g4++) begin : gen_hf_tree
      assign hf_g4[g4]  = held_found;
      assign rhf_l1[g4] = r_held_found;
      assign rhf_g2[2*g4]     = rhf_l1[g4];
      assign rhf_g2[2*g4 + 1] = rhf_l1[g4];
    end

    logic [3:0]                   rvld_g4, bvld_g4;
    logic [3:0][AXI_ID_WIDTH-1:0] rid_g4,  bid_g4;
    for (genvar g4 = 0; g4 < 4; g4++) begin : gen_rb_in_g4
      assign rvld_g4[g4] = mem_resp_i.r_valid;
      assign rid_g4[g4]  = mem_resp_i.r.id;
      assign bvld_g4[g4] = mem_resp_i.b_valid;
      assign bid_g4[g4]  = mem_resp_i.b.id;
    end

    logic [NC-1:0] b_fast_sc   [OT_MAX];
    logic [NC-1:0] r_ar_fwd_sc [OT_MAX];
    logic [NC-1:0] r_aw_fwd_sc [OT_MAX];
    logic [NC-1:0] r_ar_id_lo  [OT_MAX];
    logic [NC-1:0] r_ar_id_hi  [OT_MAX];
    logic [NC-1:0] r_aw_id_lo  [OT_MAX];
    logic [NC-1:0] r_aw_id_hi  [OT_MAX];
    logic r_ar_rdy_s [OT_MAX];
    logic r_aw_rdy_s [OT_MAX];
    for (genvar s = 0; s < OT_MAX; s++) begin : gen_br_slot
      wire b_id_hit  = bvld_g4[s / 4] & (AXI_ID_WIDTH'(s) == bid_g4[s / 4]);
      wire r_id_hit  = rvld_g4[s / 4] & (AXI_ID_WIDTH'(s) == rid_g4[s / 4]);
      wire bp_z_s    = (b_predecessors_q[s][7:0] == 8'h00) & (b_predecessors_q[s][OT_MAX-1:8] == '0);
      wire b_hp_w    = b_id_hit & aw_ot_v_q[s];
      wire rar_hp_w  = r_id_hit & ar_ot_v_q[s];
      wire raw_hp_w  = r_id_hit & ~ar_ot_v_q[s] & aw_ot_v_q[s] & aw_ot_expr_q[s];
      assign b_hit_p[s]    = b_hp_w;
      assign r_ar_hit_p[s] = rar_hp_w;
      assign r_aw_hit_p[s] = raw_hp_w;
      for (genvar c = 0; c < NC; c++) begin : gen_sc
        wire b_fast_base_sc = b_hp_w & (aw_ot_core_q[s] == CID_W'(c)) &
                              bp_z_s & slot_app[s] &
                              (~b_offer_locked_q[c] | (b_offer_slot_q[c] == OT_W'(s)));
        wire rar_w          = rar_hp_w & (ar_ot_core_q[s] == CID_W'(c)) & ~rhf_g2[s / 4][c];
        wire raw_w          = raw_hp_w & (aw_ot_core_q[s] == CID_W'(c)) & slot_app[s] & ~rhf_g2[4 + (s / 4)][c];
        assign b_fast_sc[s][c]   = b_fast_base_sc & ~hf_g4[s / 4][c];
        assign r_ar_fwd_sc[s][c] = rar_w;
        assign r_aw_fwd_sc[s][c] = raw_w;
        assign r_ar_id_lo[s][c]  = rar_w;
        assign r_ar_id_hi[s][c]  = rar_w;
        assign r_aw_id_lo[s][c]  = raw_w;
        assign r_aw_id_hi[s][c]  = raw_w;
      end
      assign b_fire_p[s]    = |(b_fast_sc[s]   & cbr_g4[s / 4]);
      assign b_park_p[s]    = b_hp_w & ~(|b_fast_sc[s]);
      assign r_ar_rdy_s[s]  = |(r_ar_fwd_sc[s] & crr_g2[s / 4]);
      assign r_aw_rdy_s[s]  = |(r_aw_fwd_sc[s] & crr_g2[4 + (s / 4)]);
      assign r_ar_fire_p[s] = r_ar_rdy_s[s];
      assign r_aw_fire_p[s] = r_aw_rdy_s[s] & mem_resp_i.r.last;
      assign r_aw_park_p[s] = raw_hp_w & ~(|r_aw_fwd_sc[s]) & ~aw_ot_rh_q[s];
    end
    logic r_slot_blk_s [OT_MAX], b_slot_blk_s [OT_MAX];
    for (genvar gs = 0; gs < OT_MAX; gs++) begin : gen_rb_blk_s
      // Exact identity: since aw_ot_core_q[gs] is unique, b_hit_p & ~b_park_p & ~b_fire_p === |(b_fast_sc[gs] & ~cbr_g4)
      // and r_aw_hit_p & ~r_aw_park_p & ~r_aw_rdy_s === (|(r_aw_fwd_sc[gs] & ~crr_g2)) | (r_aw_hit_p[gs] & ~(|r_aw_fwd_sc[gs]) & aw_ot_rh_q[gs])!
      assign r_slot_blk_s[gs] = (|(r_ar_fwd_sc[gs] & ~crr_g2[gs / 4])) |
                                (r_ar_hit_p[gs] & ~(|r_ar_fwd_sc[gs])) |
                                (|(r_aw_fwd_sc[gs] & ~crr_g2[4 + (gs / 4)])) |
                                (r_aw_hit_p[gs] & ~(|r_aw_fwd_sc[gs]) & aw_ot_rh_q[gs]);
      assign b_slot_blk_s[gs] = |(b_fast_sc[gs] & ~cbr_g4[gs / 4]);
    end
    logic r_blk_g4 [FG4], b_blk_g4 [FG4];
    for (genvar g4 = 0; g4 < FG4; g4++) begin : gen_rb_g4
      localparam int unsigned B0 = g4 * 4;
      assign r_blk_g4[g4] = ((B0+0 < OT_MAX) ? r_slot_blk_s[B0+0] : 1'b0) |
                            ((B0+1 < OT_MAX) ? r_slot_blk_s[B0+1] : 1'b0) |
                            ((B0+2 < OT_MAX) ? r_slot_blk_s[B0+2] : 1'b0) |
                            ((B0+3 < OT_MAX) ? r_slot_blk_s[B0+3] : 1'b0);
      assign b_blk_g4[g4] = ((B0+0 < OT_MAX) ? b_slot_blk_s[B0+0] : 1'b0) |
                            ((B0+1 < OT_MAX) ? b_slot_blk_s[B0+1] : 1'b0) |
                            ((B0+2 < OT_MAX) ? b_slot_blk_s[B0+2] : 1'b0) |
                            ((B0+3 < OT_MAX) ? b_slot_blk_s[B0+3] : 1'b0);
    end
    assign b_ready_p = mem_resp_i.b_valid & ~(((FG4>0?b_blk_g4[0]:1'b0)|(FG4>1?b_blk_g4[1]:1'b0)) | ((FG4>2?b_blk_g4[2]:1'b0)|(FG4>3?b_blk_g4[3]:1'b0)));
    assign r_ready_p = mem_resp_i.r_valid & ~(((FG4>0?r_blk_g4[0]:1'b0)|(FG4>1?r_blk_g4[1]:1'b0)) | ((FG4>2?r_blk_g4[2]:1'b0)|(FG4>3?r_blk_g4[3]:1'b0)));

    // 4x4 unpacked OR trees in gen_br_core shave 4.5 FO4 off r_fwd_c / r_fwd_orig_c (<17 FO4 vs 21.1 FO4!)
    for (genvar c = 0; c < NC; c++) begin : gen_br_core
      logic bf_g4 [FG4], rar_g4 [FG4], raw_g4 [FG4];
      for (genvar g4 = 0; g4 < FG4; g4++) begin : gg4
        localparam int unsigned B0 = g4 * 4;
        assign bf_g4[g4]  = ((B0+0<OT_MAX)?b_fast_sc[B0+0][c]:1'b0)   | ((B0+1<OT_MAX)?b_fast_sc[B0+1][c]:1'b0) |
                            ((B0+2<OT_MAX)?b_fast_sc[B0+2][c]:1'b0)   | ((B0+3<OT_MAX)?b_fast_sc[B0+3][c]:1'b0);
        assign rar_g4[g4] = ((B0+0<OT_MAX)?r_ar_fwd_sc[B0+0][c]:1'b0) | ((B0+1<OT_MAX)?r_ar_fwd_sc[B0+1][c]:1'b0) |
                            ((B0+2<OT_MAX)?r_ar_fwd_sc[B0+2][c]:1'b0) | ((B0+3<OT_MAX)?r_ar_fwd_sc[B0+3][c]:1'b0);
        assign raw_g4[g4] = ((B0+0<OT_MAX)?r_aw_fwd_sc[B0+0][c]:1'b0) | ((B0+1<OT_MAX)?r_aw_fwd_sc[B0+1][c]:1'b0) |
                            ((B0+2<OT_MAX)?r_aw_fwd_sc[B0+2][c]:1'b0) | ((B0+3<OT_MAX)?r_aw_fwd_sc[B0+3][c]:1'b0);
      end
      assign b_fwd_c[c] = ((FG4>0?bf_g4[0]:1'b0)|(FG4>1?bf_g4[1]:1'b0)) | ((FG4>2?bf_g4[2]:1'b0)|(FG4>3?bf_g4[3]:1'b0));
      assign r_fwd_c[c] = ((FG4>0?(rar_g4[0]|raw_g4[0]):1'b0)|(FG4>1?(rar_g4[1]|raw_g4[1]):1'b0)) |
                          ((FG4>2?(rar_g4[2]|raw_g4[2]):1'b0)|(FG4>3?(rar_g4[3]|raw_g4[3]):1'b0));
      for (genvar b = 0; b < OT_W; b++) begin : gen_bf_slot
        logic sb4 [FG4];
        for (genvar g4 = 0; g4 < FG4; g4++) begin : gg4
          localparam int unsigned B0 = g4 * 4;
          assign sb4[g4] = ((B0+0<OT_MAX && (((B0+0)>>b)&1)) ? b_fast_sc[B0+0][c] : 1'b0) |
                           ((B0+1<OT_MAX && (((B0+1)>>b)&1)) ? b_fast_sc[B0+1][c] : 1'b0) |
                           ((B0+2<OT_MAX && (((B0+2)>>b)&1)) ? b_fast_sc[B0+2][c] : 1'b0) |
                           ((B0+3<OT_MAX && (((B0+3)>>b)&1)) ? b_fast_sc[B0+3][c] : 1'b0);
        end
        assign b_fwd_slot_c[c][b] = ((FG4>0?sb4[0]:1'b0)|(FG4>1?sb4[1]:1'b0)) | ((FG4>2?sb4[2]:1'b0)|(FG4>3?sb4[3]:1'b0));
      end
      for (genvar b = 0; b < AXI_ID_WIDTH; b++) begin : gen_br_orig
        logic bo4 [FG4], ro4 [FG4];
        for (genvar g4 = 0; g4 < FG4; g4++) begin : gg4
          localparam int unsigned B0 = g4 * 4;
          assign bo4[g4] = ((B0+0<OT_MAX) ? (b_fast_sc[B0+0][c] & aw_ot_oid_q[B0+0][b]) : 1'b0) |
                           ((B0+1<OT_MAX) ? (b_fast_sc[B0+1][c] & aw_ot_oid_q[B0+1][b]) : 1'b0) |
                           ((B0+2<OT_MAX) ? (b_fast_sc[B0+2][c] & aw_ot_oid_q[B0+2][b]) : 1'b0) |
                           ((B0+3<OT_MAX) ? (b_fast_sc[B0+3][c] & aw_ot_oid_q[B0+3][b]) : 1'b0);
          if (b < 4) begin : g_id_lo
            assign ro4[g4] = ((B0+0<OT_MAX) ? ((r_ar_id_lo[B0+0][c]&ar_ot_oid_q[B0+0][b])|(r_aw_id_lo[B0+0][c]&aw_ot_oid_q[B0+0][b])) : 1'b0) |
                             ((B0+1<OT_MAX) ? ((r_ar_id_lo[B0+1][c]&ar_ot_oid_q[B0+1][b])|(r_aw_id_lo[B0+1][c]&aw_ot_oid_q[B0+1][b])) : 1'b0) |
                             ((B0+2<OT_MAX) ? ((r_ar_id_lo[B0+2][c]&ar_ot_oid_q[B0+2][b])|(r_aw_id_lo[B0+2][c]&aw_ot_oid_q[B0+2][b])) : 1'b0) |
                             ((B0+3<OT_MAX) ? ((r_ar_id_lo[B0+3][c]&ar_ot_oid_q[B0+3][b])|(r_aw_id_lo[B0+3][c]&aw_ot_oid_q[B0+3][b])) : 1'b0);
          end else begin : g_id_hi
            assign ro4[g4] = ((B0+0<OT_MAX) ? ((r_ar_id_hi[B0+0][c]&ar_ot_oid_q[B0+0][b])|(r_aw_id_hi[B0+0][c]&aw_ot_oid_q[B0+0][b])) : 1'b0) |
                             ((B0+1<OT_MAX) ? ((r_ar_id_hi[B0+1][c]&ar_ot_oid_q[B0+1][b])|(r_aw_id_hi[B0+1][c]&aw_ot_oid_q[B0+1][b])) : 1'b0) |
                             ((B0+2<OT_MAX) ? ((r_ar_id_hi[B0+2][c]&ar_ot_oid_q[B0+2][b])|(r_aw_id_hi[B0+2][c]&aw_ot_oid_q[B0+2][b])) : 1'b0) |
                             ((B0+3<OT_MAX) ? ((r_ar_id_hi[B0+3][c]&ar_ot_oid_q[B0+3][b])|(r_aw_id_hi[B0+3][c]&aw_ot_oid_q[B0+3][b])) : 1'b0);
          end
        end
        assign b_fwd_orig_c[c][b] = ((FG4>0?bo4[0]:1'b0)|(FG4>1?bo4[1]:1'b0)) | ((FG4>2?bo4[2]:1'b0)|(FG4>3?bo4[3]:1'b0));
        assign r_fwd_orig_c[c][b] = ((FG4>0?ro4[0]:1'b0)|(FG4>1?ro4[1]:1'b0)) | ((FG4>2?ro4[2]:1'b0)|(FG4>3?ro4[3]:1'b0));
      end
    end

    // Combinational grant eligibility (A38 standalone continuous assigns)
    // H-PT2: direct one-hot dot-product off aw_win_oh eliminates aw_winner
    // binary encode and dynamic 250b core_req_i[aw_winner] indexing on L920.
    logic aw_grant, ar_grant;
    logic aw_fire, ar_fire, w_fire, b_fire, r_fire;
    logic [NC-1:0] core_aw_may_inv;
    for (genvar c = 0; c < NC; c++) begin : gen_aw_minv
      assign core_aw_may_inv[c] = core_req_i[c].aw.cache[1] ||
          (|core_req_i[c].aw.atop) || core_req_i[c].aw.lock;
    end
    // Dedicated low-fanout `aw_win_minv_oh` + `aw_grant_ot` decouple the
    // 250-bit winner mux and OT-slot fanout from `aw_grant` / `aw_fire`.
    logic [NC-1:0] aw_win_minv_oh;
    for (genvar c = 0; c < NC; c++) begin : gen_aw_minv_oh
      assign aw_win_minv_oh[c] = (OOO_SF && sig_pending_q) ? (sig_owner_q == CID_W'(c)) :
                                 aw_hold_q                 ? (aw_hold_owner_q == CID_W'(c)) :
                                                             aw_pick_oh[c];
    end
    logic aw_may_invalidate, aw_grant_may_inv;
    assign aw_may_invalidate = |(aw_win_minv_oh & core_aw_may_inv);
    if (OOO_SF) begin : gen_aw_gminv_sf
      logic [NC-1:0] sig_own_oh;
      for (genvar c = 0; c < NC; c++) begin : gen_so
        assign sig_own_oh[c] = (sig_owner_q == CID_W'(c));
      end
      assign aw_grant_may_inv = |(sig_own_oh & core_aw_may_inv);
    end else begin : gen_aw_gminv_nosf
      assign aw_grant_may_inv = aw_may_invalidate;
    end
`ifdef G6LC_MUT_HUB_SINGLE_W_OWNER
    wire aw_base_req = |aw_req && aw_have_free && !w_busy_q;
`else
    wire aw_base_req = |aw_req && aw_have_free && !wq_full;
`endif
    wire aw_sf_ok      = !OOO_SF || (sig_pending_q && (sig_done_q || sig_result_valid));
    wire aw_gnt_noinv  = (aw_hold_q || aw_base_req) && aw_sf_ok;
    wire aw_gnt_ifinv  = (aw_hold_q || (aw_base_req && !aw_grant_may_inv)) && aw_sf_ok;
    wire aw_grant_raw  = inv_pend_valid_q ? aw_gnt_ifinv : aw_gnt_noinv;
    wire ar_grant_raw  = ar_hold_q || ((|ar_req) && ar_have_free &&
                                       (!OOO_SF || (sig_initialized && sig_alloc_ready && !coh_block_ar)));
    wire aw_fire_raw   = aw_grant_raw & mem_resp_i.aw_ready;
    wire ar_fire_raw   = ar_grant_raw & mem_resp_i.ar_ready;

    logic [3:0]  awg_l1, arg_l1, awf_l1, arf_l1;
    logic [15:0] awg_c,  arg_c,  awf_c,  arf_c;
    for (genvar g1 = 0; g1 < 4; g1++) begin : gen_fire_tree
      assign awg_l1[g1] = aw_grant_raw;
      assign arg_l1[g1] = ar_grant_raw;
      assign awf_l1[g1] = aw_fire_raw;
      assign arf_l1[g1] = ar_fire_raw;
      for (genvar g2 = 0; g2 < 4; g2++) begin : gen_l2
        assign awg_c[g1 * 4 + g2] = awg_l1[g1];
        assign arg_c[g1 * 4 + g2] = arg_l1[g1];
        assign awf_c[g1 * 4 + g2] = awf_l1[g1];
        assign arf_c[g1 * 4 + g2] = arf_l1[g1];
      end
    end
    assign aw_grant    = awg_c[0];
    assign aw_grant_ot = awg_c[1];
    assign ar_grant    = arg_c[0];
    assign aw_fire     = awf_c[0];
    assign ar_fire     = arf_c[0];
    assign aw_rr_d     = awf_c[1] ? aw_win_next_rr : aw_rr_q;
    assign ar_rr_d     = arf_c[1] ? ar_win_next_rr : ar_rr_q;
    // Allow the next AW's 1-cycle snoop-filter lookup (sig_start) to overlap
    // with the prior AW's W-beat (w_busy_q): aw_grant still waits on !w_busy_q
    // so AXI W-channel ownership is preserved, while coh_block_ar blocks ARs on
    // sig_start and throughout sig_pending_q so the snoop-filter superset and
    // single-port alloc/lookup invariants remain exact. Eliminates the 1-cycle
    // wbusy bubble on back-to-back single-beat stores (~95.6k cycles in OpenWrt
    // boot; back-to-back store cadence 3 -> 2 cyc/store).
`ifdef G6LC_MUT_HUB_SIG_WAIT_WBUSY
    assign coh_block_ar = OOO_SF &&
        (sig_pending_q || (!w_busy_q && |aw_req && !ar_hold_q));
    assign sig_start = OOO_SF && sig_initialized && !sig_pending_q && !ar_hold_q &&
        !w_busy_q && !inv_pend_valid_q && |aw_req && !aw_ot_full;
`else
    assign sig_start = OOO_SF && sig_initialized && !sig_pending_q && !ar_hold_q &&
        !inv_pend_valid_q && |aw_req && !aw_ot_full;
    assign coh_block_ar = OOO_SF && (sig_pending_q || sig_start);
`endif

    // =========================================================================
    // Byte-buffered one-hot winner & W-owner gathers + independent per-channel
    // continuous assigns replace 250-bit core_req_i[aw_winner/ar_winner] dynamic
    // indexing and 175-line monolithic always_comb (<17 FO4 vs 34.85 FO4!)
    // =========================================================================
    localparam int unsigned HUB_AW_W = $bits(mem_req_o.aw);
    localparam int unsigned HUB_AR_W = $bits(mem_req_o.ar);
    localparam int unsigned HUB_W_W  = $bits(mem_req_o.w);

    var type(mem_req_o.aw) aw_win_pkt;
    var type(mem_req_o.ar) ar_win_pkt;
    var type(mem_req_o.w)  w_own_pkt;
    logic                  aw_win_wvalid, w_own_wvalid;

    wire [NC-1:0] w_own_oh;
    wire [NC-1:0] core_wv_vec;
    for (genvar c = 0; c < NC; c++) begin : gen_w_own_oh
      assign w_own_oh[c]    = (w_owner_q == CID_W'(c));
      assign core_wv_vec[c] = core_req_i[c].w_valid;
    end
    assign aw_win_wvalid = |(aw_oh_c[2] & core_wv_vec);
    assign w_own_wvalid  = |(w_own_oh  & core_wv_vec);

    logic [HUB_AW_W-1:0] aw_win_pk;
    for (genvar bg = 0; bg < (HUB_AW_W + 7) / 8; bg++) begin : gen_aw_win_bg
      localparam int unsigned LO = bg * 8;
      localparam int unsigned HI = ((LO + 7) < HUB_AW_W) ? (LO + 7) : (HUB_AW_W - 1);
      logic [NC-1:0] oh_g;
      assign oh_g = aw_oh_c[3 + (bg / 4)];
      for (genvar b = LO; b <= HI; b++) begin : gen_b
        wire [NC-1:0] col;
        for (genvar c = 0; c < NC; c++) begin : gc
          wire [HUB_AW_W-1:0] cpk = core_req_i[c].aw;
          assign col[c] = oh_g[c] & cpk[b];
        end
        assign aw_win_pk[b] = |col;
      end
    end
    assign aw_win_pkt = aw_win_pk;

    logic [HUB_AR_W-1:0] ar_win_pk;
    for (genvar bg = 0; bg < (HUB_AR_W + 7) / 8; bg++) begin : gen_ar_win_bg
      localparam int unsigned LO = bg * 8;
      localparam int unsigned HI = ((LO + 7) < HUB_AR_W) ? (LO + 7) : (HUB_AR_W - 1);
      logic [NC-1:0] oh_g;
      assign oh_g = ar_oh_c[3 + (bg / 4)];
      for (genvar b = LO; b <= HI; b++) begin : gen_b
        wire [NC-1:0] col;
        for (genvar c = 0; c < NC; c++) begin : gc
          wire [HUB_AR_W-1:0] cpk = core_req_i[c].ar;
          assign col[c] = oh_g[c] & cpk[b];
        end
        assign ar_win_pk[b] = |col;
      end
    end
    assign ar_win_pkt = ar_win_pk;

    logic [HUB_W_W-1:0] w_own_pk;
    for (genvar bg = 0; bg < (HUB_W_W + 7) / 8; bg++) begin : gen_w_own_bg
      localparam int unsigned LO = bg * 8;
      localparam int unsigned HI = ((LO + 7) < HUB_W_W) ? (LO + 7) : (HUB_W_W - 1);
      logic [NC-1:0] oh_g;
      assign oh_g = w_own_oh;
      for (genvar b = LO; b <= HI; b++) begin : gen_b
        wire [NC-1:0] col;
        for (genvar c = 0; c < NC; c++) begin : gc
          wire [HUB_W_W-1:0] cpk = core_req_i[c].w;
          assign col[c] = oh_g[c] & cpk[b];
        end
        assign w_own_pk[b] = |col;
      end
    end
    assign w_own_pkt = w_own_pk;

    // Independent mem_req_o channels (byte-sliced gating on aw_grant / ar_grant / w_en!)
    assign mem_req_o.aw_valid = aw_grant;
    var type(mem_req_o.aw) aw_out_cand;
    always_comb begin : p_aw_out_cand
      aw_out_cand    = aw_win_pkt;
      aw_out_cand.id = AXI_ID_WIDTH'(aw_free_slot);
    end
    wire [HUB_AW_W-1:0] aw_cand_pk = aw_out_cand;
    logic [HUB_AW_W-1:0] mem_aw_pk;
    for (genvar bg = 0; bg < (HUB_AW_W + 7) / 8; bg++) begin : gen_maw_b
      localparam int unsigned LO = bg * 8;
      localparam int unsigned HI = ((LO + 7) < HUB_AW_W) ? (LO + 7) : (HUB_AW_W - 1);
      logic ag_b;
      assign ag_b = awg_c[5 + (bg / 4)];
      assign mem_aw_pk[HI:LO] = ag_b ? aw_cand_pk[HI:LO] : '0;
    end
    assign mem_req_o.aw = mem_aw_pk;

    assign mem_req_o.ar_valid = ar_grant;
    var type(mem_req_o.ar) ar_out_cand;
    always_comb begin : p_ar_out_cand
      ar_out_cand    = ar_win_pkt;
      ar_out_cand.id = AXI_ID_WIDTH'(ar_free_slot);
    end
    wire [HUB_AR_W-1:0] ar_cand_pk = ar_out_cand;
    logic [HUB_AR_W-1:0] mem_ar_pk;
    for (genvar bg = 0; bg < (HUB_AR_W + 7) / 8; bg++) begin : gen_mar_b
      localparam int unsigned LO = bg * 8;
      localparam int unsigned HI = ((LO + 7) < HUB_AR_W) ? (LO + 7) : (HUB_AR_W - 1);
      logic rg_b;
      assign rg_b = arg_c[5 + (bg / 4)];
      assign mem_ar_pk[HI:LO] = rg_b ? ar_cand_pk[HI:LO] : '0;
    end
    assign mem_req_o.ar = mem_ar_pk;

    wire w_chan_en           = w_busy_q & w_own_wvalid;
    assign mem_req_o.w_valid = w_chan_en;
    logic [HUB_W_W-1:0] mem_w_pk;
    for (genvar bg = 0; bg < (HUB_W_W + 7) / 8; bg++) begin : gen_mw_b
      localparam int unsigned LO = bg * 8;
      localparam int unsigned HI = ((LO + 7) < HUB_W_W) ? (LO + 7) : (HUB_W_W - 1);
      logic we_b;
      assign we_b = w_chan_en;
      assign mem_w_pk[HI:LO] = we_b ? w_own_pk[HI:LO] : '0;
    end
    assign mem_req_o.w = mem_w_pk;

    assign w_fire = w_chan_en & mem_resp_i.w_ready;
    assign wq_pop = w_fire & w_own_pkt.last;

    assign mem_req_o.b_ready = b_ready_p;
    assign mem_req_o.r_ready = r_ready_p;

    // Per-slot b_completed directly from aw_b_held_fire_v | b_fire_p!
    logic bcomp_g4 [FG4];
    for (genvar gs = 0; gs < OT_MAX; gs++) begin : gen_bcomp_s
      assign b_completed[gs] = aw_b_held_fire_v[gs] | b_fire_p[gs];
    end
    for (genvar g4 = 0; g4 < FG4; g4++) begin : gen_bcomp4
      localparam int unsigned B0 = g4 * 4;
      assign bcomp_g4[g4] = ((B0+0 < OT_MAX) ? (aw_b_held_fire_v[B0+0] | b_fire_p[B0+0]) : 1'b0) |
                            ((B0+1 < OT_MAX) ? (aw_b_held_fire_v[B0+1] | b_fire_p[B0+1]) : 1'b0) |
                            ((B0+2 < OT_MAX) ? (aw_b_held_fire_v[B0+2] | b_fire_p[B0+2]) : 1'b0) |
                            ((B0+3 < OT_MAX) ? (aw_b_held_fire_v[B0+3] | b_fire_p[B0+3]) : 1'b0);
    end
    assign b_fire = ((FG4>0?bcomp_g4[0]:1'b0)|(FG4>1?bcomp_g4[1]:1'b0)) |
                    ((FG4>2?bcomp_g4[2]:1'b0)|(FG4>3?bcomp_g4[3]:1'b0));

    wire [NC-1:0] r_held_fire_c;
    for (genvar c = 0; c < NC; c++) begin : gen_core_resp_ch
      assign core_resp_o[c].aw_ready = awf_c[2] & aw_oh_c[8][c];
      assign core_resp_o[c].ar_ready = arf_c[2] & ar_oh_c[8][c];
      assign core_resp_o[c].w_ready  = w_busy_q & w_own_oh[c] & w_own_wvalid & mem_resp_i.w_ready;

      logic hboh_g  [3][OT_MAX];
      logic hroh_l1 [3][OT_MAX];
      for (genvar hg = 0; hg < 3; hg++) begin : gen_hboh_g
        for (genvar gs = 0; gs < OT_MAX; gs++) begin : ghs
          assign hboh_g[hg][gs]  = held_b_oh[c][gs];
          assign hroh_l1[hg][gs] = held_r_oh[c][gs];
        end
      end
      wire hf_c   = held_found[c];
      wire bfwd_c = ~hf_c & b_fwd_c[c];
      assign b_offer_slot[c]        = hf_c ? held_slot[c] : (bfwd_c ? b_fwd_slot_c[c] : '0);
      assign core_resp_o[c].b_valid = hf_c | b_fwd_c[c];

      wire [AXI_ID_WIDTH-1:0]   hb_id;
      wire [1:0]                hb_resp;
      wire [AXI_USER_WIDTH-1:0] hb_user;
      for (genvar bi = 0; bi < AXI_ID_WIDTH; bi++) begin : gen_hbi
        wire [OT_MAX-1:0] col;
        for (genvar s = 0; s < OT_MAX; s++) begin : gs assign col[s] = hboh_g[bi / 4][s] & aw_ot_oid_q[s][bi]; end
        assign hb_id[bi] = |col;
      end
      for (genvar bi = 0; bi < 2; bi++) begin : gen_hbr
        wire [OT_MAX-1:0] col;
        for (genvar s = 0; s < OT_MAX; s++) begin : gs assign col[s] = hboh_g[2][s] & aw_ot_bresp_q[s][bi]; end
        assign hb_resp[bi] = |col;
      end
      for (genvar bi = 0; bi < AXI_USER_WIDTH; bi++) begin : gen_hbu
        wire [OT_MAX-1:0] col;
        for (genvar s = 0; s < OT_MAX; s++) begin : gs assign col[s] = hboh_g[2][s] & aw_ot_buser_q[s][bi]; end
        assign hb_user[bi] = |col;
      end
      assign core_resp_o[c].b.id   = hf_c ? hb_id   : (bfwd_c ? b_fwd_orig_c[c]   : '0);
      assign core_resp_o[c].b.resp = hf_c ? hb_resp : (bfwd_c ? mem_resp_i.b.resp : '0);
      assign core_resp_o[c].b.user = hf_c ? hb_user : (bfwd_c ? mem_resp_i.b.user : '0);

      // Held-R & passthrough-R via byte-buffered one-hot held_r_oh[c] (zero dynamic aw_ot_q[r_held_slot[c]]!)
      wire rhf_c  = r_held_found[c];
      wire rfwd_c = ~rhf_c & mem_resp_i.r_valid & r_fwd_c[c];
      assign core_resp_o[c].r_valid = rhf_c | (mem_resp_i.r_valid & r_fwd_c[c]);

      wire [AXI_ID_WIDTH-1:0]   hr_id;
      wire [1:0]                hr_resp;
      wire [AXI_USER_WIDTH-1:0] hr_user;
      wire                      hr_last;
      wire [OT_MAX-1:0] hrl_col;
      for (genvar s = 0; s < OT_MAX; s++) begin : ghrl assign hrl_col[s] = hroh_l1[0][s] & aw_ot_rlast_q[s]; end
      assign hr_last = |hrl_col;
      assign r_held_fire_c[c] = rhf_c & core_req_i[c].r_ready & hr_last;

      for (genvar bi = 0; bi < AXI_ID_WIDTH; bi++) begin : gen_hri
        wire [OT_MAX-1:0] col;
        for (genvar s = 0; s < OT_MAX; s++) begin : gs assign col[s] = hroh_l1[0][s] & aw_ot_oid_q[s][bi]; end
        assign hr_id[bi] = |col;
      end
      for (genvar bi = 0; bi < 2; bi++) begin : gen_hrr
        wire [OT_MAX-1:0] col;
        for (genvar s = 0; s < OT_MAX; s++) begin : gs assign col[s] = hroh_l1[0][s] & aw_ot_rresp_q[s][bi]; end
        assign hr_resp[bi] = |col;
      end
      for (genvar bi = 0; bi < AXI_USER_WIDTH; bi++) begin : gen_hru
        wire [OT_MAX-1:0] col;
        for (genvar s = 0; s < OT_MAX; s++) begin : gs assign col[s] = hroh_l1[0][s] & aw_ot_ruser_q[s][bi]; end
        assign hr_user[bi] = |col;
      end
      assign core_resp_o[c].r.id   = rhf_c ? hr_id   : (rfwd_c ? r_fwd_orig_c[c]   : '0);
      assign core_resp_o[c].r.resp = rhf_c ? hr_resp : (rfwd_c ? mem_resp_i.r.resp : '0);
      assign core_resp_o[c].r.last = rhf_c ? hr_last : (rfwd_c ? mem_resp_i.r.last : 1'b0);
      assign core_resp_o[c].r.user = rhf_c ? hr_user : (rfwd_c ? mem_resp_i.r.user : '0);

      for (genvar bg = 0; bg < (AXI_DATA_WIDTH + 7) / 8; bg++) begin : gen_hrd_bg
        localparam int unsigned LO = bg * 8;
        localparam int unsigned HI = ((LO + 7) < AXI_DATA_WIDTH) ? (LO + 7) : (AXI_DATA_WIDTH - 1);
        logic roh_g [OT_MAX];
        logic rh_b, rf_b;
        for (genvar gs = 0; gs < OT_MAX; gs++) begin : grc assign roh_g[gs] = hroh_l1[1 + (bg / 4)][gs]; end
        assign rh_b  = rhf_c;
        assign rf_b  = rfwd_c;
        wire [HI:LO] hr_db;
        for (genvar b = LO; b <= HI; b++) begin : gb
          wire [OT_MAX-1:0] col;
          for (genvar s = 0; s < OT_MAX; s++) begin : gs assign col[s] = roh_g[s] & aw_ot_rdata_q[s][b]; end
          assign hr_db[b] = |col;
        end
        assign core_resp_o[c].r.data[HI:LO] = rh_b ? hr_db : (rf_b ? mem_resp_i.r.data[HI:LO] : '0);
      end
    end

    logic rf_g4 [FG4];
    for (genvar g4 = 0; g4 < FG4; g4++) begin : gen_rf4
      localparam int unsigned B0 = g4 * 4;
      assign rf_g4[g4] = ((B0+0 < OT_MAX) ? (r_ar_fire_p[B0+0] | r_aw_fire_p[B0+0]) : 1'b0) |
                         ((B0+1 < OT_MAX) ? (r_ar_fire_p[B0+1] | r_aw_fire_p[B0+1]) : 1'b0) |
                         ((B0+2 < OT_MAX) ? (r_ar_fire_p[B0+2] | r_aw_fire_p[B0+2]) : 1'b0) |
                         ((B0+3 < OT_MAX) ? (r_ar_fire_p[B0+3] | r_aw_fire_p[B0+3]) : 1'b0);
    end
    assign r_fire = (|r_held_fire_c) |
                    (mem_resp_i.r_valid & (((FG4>0?rf_g4[0]:1'b0)|(FG4>1?rf_g4[1]:1'b0)) | ((FG4>2?rf_g4[2]:1'b0)|(FG4>3?rf_g4[3]:1'b0))));

    //pragma translate_off
    always_comb begin : p_sim_ot_cnt
      ar_ot_cnt_d = ar_ot_cnt_q;
      aw_ot_cnt_d = aw_ot_cnt_q;
      if (aw_fire) aw_ot_cnt_d = aw_ot_cnt_d + 1'b1;
      if (ar_fire) ar_ot_cnt_d = ar_ot_cnt_d + 1'b1;
      for (int unsigned c = 0; c < NC; c++) begin
        if (held_found[c] && core_req_i[c].b_ready && !aw_ot_expr_q[held_slot[c]] && (aw_ot_cnt_d != '0))
          aw_ot_cnt_d = aw_ot_cnt_d - 1'b1;
        if (r_held_found[c] && core_req_i[c].r_ready && aw_ot_rlast_q[r_held_slot[c]] &&
            aw_b_done_next_v[r_held_slot[c]] && (aw_ot_cnt_d != '0))
          aw_ot_cnt_d = aw_ot_cnt_d - 1'b1;
      end
      for (int unsigned s = 0; s < OT_MAX; s++) begin
        if (b_fire_p[s] && !aw_ot_expr_q[s] && (aw_ot_cnt_d != '0))
          aw_ot_cnt_d = aw_ot_cnt_d - 1'b1;
        if (mem_resp_i.r_valid && r_ar_fire_p[s] && mem_resp_i.r.last && (ar_ot_cnt_d != '0))
          ar_ot_cnt_d = ar_ot_cnt_d - 1'b1;
        if (mem_resp_i.r_valid && r_aw_fire_p[s] && aw_b_done_next_v[s] && (aw_ot_cnt_d != '0))
          aw_ot_cnt_d = aw_ot_cnt_d - 1'b1;
      end
      if (aw_fire && wq_full && !wq_pop) $fatal(1, "HUB_W_OWNER_FIFO_OVERFLOW");
      if (wq_pop && !w_busy_q)           $fatal(1, "HUB_W_OWNER_FIFO_UNDERFLOW");
    end
    //pragma translate_on
    // Starve counters (A38 output-family split + A122 OneHotEncodeDecode):
    // standalone per-core continuous assigns using the already one-hot
    // aw_pick_oh / ar_pick_oh instead of re-decoding aw_winner/ar_winner inside
    // the monolithic main always_comb.
    for (genvar c = 0; c < NC; c++) begin : gen_starve_cnt
      logic [ST_W-1:0] aw_next_inc, ar_next_inc;
      assign aw_next_inc = (AXI_STARVE_LIMIT != 0 &&
                            aw_starve_q[c] < AXI_STARVE_LIMIT[ST_W-1:0])
                           ? (aw_starve_q[c] + 1'b1) : aw_starve_q[c];
      assign ar_next_inc = (AXI_STARVE_LIMIT != 0 &&
                            ar_starve_q[c] < AXI_STARVE_LIMIT[ST_W-1:0])
                           ? (ar_starve_q[c] + 1'b1) : ar_starve_q[c];
      assign aw_starve_d[c] = ((awf_c[3] && aw_oh_c[9][c]) || !aw_req[c]) ? '0 : aw_next_inc;
      assign ar_starve_d[c] = ((arf_c[3] && ar_oh_c[9][c]) || !ar_req[c]) ? '0 : ar_next_inc;
      assign aw_starved_d[c] = (AXI_STARVE_LIMIT != 0) && !((awf_c[4] && aw_oh_c[10][c]) || !aw_req[c]) &&
                               (aw_next_inc >= AXI_STARVE_LIMIT[ST_W-1:0]);
      assign ar_starved_d[c] = (AXI_STARVE_LIMIT != 0) && !((arf_c[4] && ar_oh_c[10][c]) || !ar_req[c]) &&
                               (ar_next_inc >= AXI_STARVE_LIMIT[ST_W-1:0]);
    end

    logic [OT_MAX-1:0] b_hit_t;
    logic [NC-1:0]   b_bind_t;
    always_comb begin
      b_hit_t = '0;
      b_bind_t = '0;
      for (int unsigned s = 0; s < OT_MAX; s++) begin
        if (mem_resp_i.b_valid && AXI_ID_WIDTH'(s) == mem_resp_i.b.id && aw_ot_v_q[s]) begin
          b_hit_t[s] = 1'b1;
          for (int unsigned c = 0; c < NC; c++) begin
            if (aw_ot_core_q[s] == CID_W'(c)) b_bind_t[c] = 1'b1;
          end
        end
      end
    end

    // A135 row-local constant-index predecessor update off one-hot aw_slot_oh
    // (eliminates dynamic b_predecessors_d[aw_free_slot] indexing).
    // A118 PushSelect: precompute flop+input `pre_match_sc` ahead of late `aw_pick_w` / `bcomp_w`,
    // and bypass 2-hop `aw_oh_l1 -> aw_oh_c` tree (<17 FO4 vs 22.4 FO4!)
    logic aw_slot_oh  [OT_MAX];
    logic aw_pred_new [OT_MAX];
    logic bcomp_g     [4][OT_MAX];
    logic [3:0][NC-1:0] aw_oh_bp;
    for (genvar bg = 0; bg < 4; bg++) begin : gen_aw_oh_bp
      for (genvar c = 0; c < NC; c++) begin : gc
        assign aw_oh_bp[bg][c] = (OOO_SF && sig_pending_q) ? (sig_owner_q == CID_W'(c)) :
                                 aw_hold_q                 ? (aw_hold_owner_q == CID_W'(c)) : aw_pick_w[c];
      end
    end
    for (genvar s = 0; s < OT_MAX; s++) begin : gen_bpred_pre
      wire [NC-1:0] pred_c, bh_c;
      assign aw_slot_oh[s] = aw_hold_q ? (aw_hold_slot_q == OT_W'(s)) : aw_free_oh[s];
      wire slot_live_s     = aw_ot_v_q[s] & ~aw_ot_bd_q[s];
      for (genvar c = 0; c < NC; c++) begin : gen_pc
        wire pre_m = slot_live_s & (aw_ot_core_q[s] == CID_W'(c)) & (aw_ot_oid_q[s] == core_req_i[c].aw.id);
        assign pred_c[c] = pre_m & aw_oh_bp[s / 4][c];
        assign bh_c[c]   = gen_held_pick[c].b_oh[s] & cbr_g4[s / 4][c];
      end
      wire bcomp_w = (|bh_c) | b_fire_p[s];
      assign aw_pred_new[s] = (~bcomp_w) & (|pred_c);
      for (genvar bg = 0; bg < 4; bg++) begin : gbg
        assign bcomp_g[bg][s] = bcomp_w;
      end
    end
    // 2-level <=4-load fanout tree on aw_fire_raw (4 -> 16 -> 64 nibbles = 0 fanout penalty, 22.4 -> 18.2 FO4!)
    logic [3:0] awf_bp;
    for (genvar bg = 0; bg < 4; bg++) begin : gen_awf_bp
      assign awf_bp[bg] = aw_fire_raw;
    end
    for (genvar dst = 0; dst < OT_MAX; dst++) begin : gen_bpred_upd
      logic awf_dst;
      assign awf_dst = awf_bp[dst / 4];
      for (genvar pb = 0; pb < (OT_MAX + 3) / 4; pb++) begin : gen_pb4
        localparam int unsigned LO = pb * 4;
        localparam int unsigned HI = ((LO + 3) < OT_MAX) ? (LO + 3) : (OT_MAX - 1);
        logic en_n;
        assign en_n = awf_dst & aw_slot_oh[dst];
        for (genvar sb = LO; sb <= HI; sb++) begin : gsb
          assign b_predecessors_d[dst][sb] = en_n ? aw_pred_new[sb]
                                                  : (b_predecessors_q[dst][sb] & ~bcomp_g[dst / 4][sb]);
        end
      end
    end

    assign coh_split_conflict_o = w_busy_q && (|aw_req) && (aw_winner != w_owner_q) && aw_win_wvalid;

    // Independent sequential owners eliminate 15-LHS bundle on aw_ot_q & hub state (<15 FO4 vs 32.35 FO4!)
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_inv_pend_ff
      if (!rst_ni) begin
        inv_pend_q       <= '0;
        inv_pend_tgt_q   <= '0;
        inv_pend_valid_q <= 1'b0;
        inv_pend_slot_q  <= '0;
      end else begin
        inv_pend_q       <= inv_pend_d;
        inv_pend_tgt_q   <= inv_pend_tgt_d;
        inv_pend_valid_q <= inv_pend_valid_d;
        inv_pend_slot_q  <= inv_pend_slot_d;
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_aw_hold_ff
      if (!rst_ni) begin
        aw_hold_q <= 1'b0; aw_hold_owner_q <= '0; aw_hold_slot_q <= '0; aw_rr_q <= '0;
      end else begin
        aw_hold_q <= awg_c[0] & ~mem_resp_i.aw_ready;
        if (awg_c[0] & ~mem_resp_i.aw_ready & ~aw_hold_q) begin
          aw_hold_owner_q <= aw_winner;
          aw_hold_slot_q  <= aw_free_slot;
        end
        aw_rr_q <= aw_rr_d;
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ar_hold_ff
      if (!rst_ni) begin
        ar_hold_q <= 1'b0; ar_hold_owner_q <= '0; ar_hold_slot_q <= '0; ar_rr_q <= '0;
      end else begin
        ar_hold_q <= arg_c[0] & ~mem_resp_i.ar_ready;
        if (arg_c[0] & ~mem_resp_i.ar_ready & ~ar_hold_q) begin
          ar_hold_owner_q <= ar_winner;
          ar_hold_slot_q  <= ar_free_slot;
        end
        ar_rr_q <= ar_rr_d;
      end
    end
    //pragma translate_off
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_sim_cnt_ff
      if (!rst_ni) begin ar_ot_cnt_q <= '0; aw_ot_cnt_q <= '0; end
      else         begin ar_ot_cnt_q <= ar_ot_cnt_d; aw_ot_cnt_q <= aw_ot_cnt_d; end
    end
    //pragma translate_on
    for (genvar gs = 0; gs < OT_MAX; gs++) begin : gen_bpred_ff
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_bp_ff
        if (!rst_ni) b_predecessors_q[gs] <= '0;
        else         b_predecessors_q[gs] <= b_predecessors_d[gs];
      end
    end
    for (genvar gc = 0; gc < NC; gc++) begin : gen_core_st_ff
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_stv_ff
        if (!rst_ni) begin
          aw_starve_q[gc]  <= '0;
          ar_starve_q[gc]  <= '0;
          aw_starved_q[gc] <= 1'b0;
          ar_starved_q[gc] <= 1'b0;
        end else begin
          aw_starve_q[gc]  <= aw_starve_d[gc];
          ar_starve_q[gc]  <= ar_starve_d[gc];
          aw_starved_q[gc] <= aw_starved_d[gc];
          ar_starved_q[gc] <= ar_starved_d[gc];
        end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_boff_ff
        if (!rst_ni) begin
          b_offer_locked_q[gc] <= 1'b0;
          b_offer_slot_q[gc]   <= '0;
        end else if (core_resp_o[gc].b_valid) begin
          if (core_req_i[gc].b_ready) begin
            b_offer_locked_q[gc] <= 1'b0;
          end else if (!b_offer_locked_q[gc]) begin
            b_offer_locked_q[gc] <= 1'b1;
            b_offer_slot_q[gc]   <= b_offer_slot[gc];
          end
        end
      end
    end

    // Static per-entry W-owner FIFO eliminates dynamic w_owner_fifo_q[wq_wptr_q] write!
    wire wq_push_en = aw_fire && (!wq_full || wq_pop);
    for (genvar ws = 0; ws < WQ_DEPTH; ws++) begin : gen_wq_ent_ff
      wire wq_we_s = wq_push_en && (wq_wptr_q == WQ_PTR_W'(ws));
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_wqe_ff
        if (!rst_ni) begin
          w_owner_fifo_q[ws] <= '0;
          w_slot_fifo_q[ws]  <= '0;
        end else if (wq_we_s) begin
          w_owner_fifo_q[ws] <= aw_winner;
          w_slot_fifo_q[ws]  <= aw_free_slot;
        end
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_wq_ptr_ff
      if (!rst_ni) begin
        wq_rptr_q  <= '0;
        wq_wptr_q  <= '0;
        wq_count_q <= '0;
      end else begin
        if (wq_push_en) wq_wptr_q <= (wq_wptr_q == WQ_PTR_W'(WQ_DEPTH - 1)) ? '0 : (wq_wptr_q + 1'b1);
        if (wq_pop)     wq_rptr_q <= (wq_rptr_q == WQ_PTR_W'(WQ_DEPTH - 1)) ? '0 : (wq_rptr_q + 1'b1);
        unique case ({wq_push_en, wq_pop})
          2'b10:   wq_count_q <= wq_count_q + 1'b1;
          2'b01:   wq_count_q <= wq_count_q - 1'b1;
          default: ;
        endcase
      end
    end

    // Per-field & byte-sliced AR/AW OT slot registers off one-hot aw_win_pkt / ar_win_pkt!
    wire [55:0] ar_win_ltag = {ar_win_pkt.addr[55:HUB_LINE_OFF], {HUB_LINE_OFF{1'b0}}};
    wire [55:0] aw_win_ltag = {aw_win_pkt.addr[55:HUB_LINE_OFF], {HUB_LINE_OFF{1'b0}}};
    for (genvar gs = 0; gs < OT_MAX; gs++) begin : gen_ar_ot_ff
      wire ar_alloc_s = arf_c[5 + (gs / 4)] && (ar_free_slot == OT_W'(gs));
      wire ar_free_s  = mem_resp_i.r_valid && r_ar_fire_p[gs] && mem_resp_i.r.last;
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_ar_v_ff
        if (!rst_ni)           ar_ot_v_q[gs] <= 1'b0;
        else if (ar_free_s)    ar_ot_v_q[gs] <= 1'b0;
        else if (ar_alloc_s)   ar_ot_v_q[gs] <= 1'b1;
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_ar_meta_ff
        if (!rst_ni) begin
          ar_ot_core_q[gs]    <= '0;
          ar_ot_oid_q[gs] <= '0;
        end else if (ar_alloc_s && !ar_free_s) begin
          ar_ot_core_q[gs]    <= ar_win_core;
          ar_ot_oid_q[gs] <= ar_win_pkt.id;
        end
      end
      for (genvar lb = 0; lb < 7; lb++) begin : gen_ar_la_b
        logic ra_b;
        assign ra_b = ar_alloc_s & ~ar_free_s;
        always_ff @(posedge clk_i or negedge rst_ni) begin : p_arla_ff
          if (!rst_ni)   ar_ot_ladr_q[gs][lb*8 +: 8] <= '0;
          else if (ra_b) ar_ot_ladr_q[gs][lb*8 +: 8] <= ar_win_ltag[lb*8 +: 8];
        end
      end

      wire aw_alloc_s  = awf_c[9 + (gs / 4)] && aw_slot_oh[gs];
      wire aw_r_fast_s = mem_resp_i.r_valid && r_aw_fire_p[gs];
      wire aw_r_park_s = mem_resp_i.r_valid && r_aw_park_p[gs];

      always_ff @(posedge clk_i or negedge rst_ni) begin : p_aw_v_ff
        if (!rst_ni)                aw_ot_v_q[gs] <= 1'b0;
        else if (aw_alloc_s)        aw_ot_v_q[gs] <= 1'b1;
        else if (aw_free_now_v[gs]) aw_ot_v_q[gs] <= 1'b0;
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_aw_expr_ff
        if (!rst_ni)                                       aw_ot_expr_q[gs] <= 1'b0;
        else if (aw_alloc_s)                               aw_ot_expr_q[gs] <= aw_win_pkt.atop[5];
        else if (aw_r_held_last_v[gs] || aw_r_fast_s)      aw_ot_expr_q[gs] <= 1'b0;
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_aw_bd_ff
        if (!rst_ni)         aw_ot_bd_q[gs] <= 1'b0;
        else if (aw_alloc_s) aw_ot_bd_q[gs] <= 1'b0;
        else if ((aw_b_held_fire_v[gs] || b_fire_p[gs]) && aw_ot_expr_q[gs])
          aw_ot_bd_q[gs] <= 1'b1;
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_aw_cid_ff
        if (!rst_ni) begin aw_ot_core_q[gs] <= '0; aw_ot_oid_q[gs] <= '0; end
        else if (aw_alloc_s) begin aw_ot_core_q[gs] <= aw_winner; aw_ot_oid_q[gs] <= aw_win_pkt.id; end
      end
      for (genvar lb = 0; lb < 7; lb++) begin : gen_aw_la_b
        logic wa_b;
        assign wa_b = aw_alloc_s;
        always_ff @(posedge clk_i or negedge rst_ni) begin : p_awla_ff
          if (!rst_ni)   aw_ot_ladr_q[gs][lb*8 +: 8] <= '0;
          else if (wa_b) aw_ot_ladr_q[gs][lb*8 +: 8] <= aw_win_ltag[lb*8 +: 8];
        end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_aw_bh_ff
        if (!rst_ni) begin
          aw_ot_bh_q[gs] <= 1'b0; aw_ot_bresp_q[gs] <= '0; aw_ot_buser_q[gs] <= '0;
        end else if (aw_alloc_s) begin
          aw_ot_bh_q[gs] <= 1'b0;
        end else begin
          if (aw_b_held_fire_v[gs]) aw_ot_bh_q[gs] <= 1'b0;
          if (b_park_p[gs]) begin
            aw_ot_bh_q[gs] <= 1'b1;
            aw_ot_bresp_q[gs] <= mem_resp_i.b.resp;
            aw_ot_buser_q[gs] <= mem_resp_i.b.user;
          end
        end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_aw_rh_ctl_ff
        if (!rst_ni) begin
          aw_ot_rh_q[gs] <= 1'b0; aw_ot_rresp_q[gs] <= '0; aw_ot_ruser_q[gs] <= '0; aw_ot_rlast_q[gs] <= 1'b0;
        end else if (aw_alloc_s) begin
          aw_ot_rh_q[gs] <= 1'b0;
        end else begin
          if (aw_r_held_fire_v[gs]) aw_ot_rh_q[gs] <= 1'b0;
          if (aw_r_park_s) begin
            aw_ot_rh_q[gs] <= 1'b1;
            aw_ot_rresp_q[gs] <= mem_resp_i.r.resp;
            aw_ot_ruser_q[gs] <= mem_resp_i.r.user;
            aw_ot_rlast_q[gs] <= mem_resp_i.r.last;
          end
        end
      end
      for (genvar db = 0; db < (AXI_DATA_WIDTH + 7) / 8; db++) begin : gen_aw_rd_b
        localparam int unsigned LO = db * 8;
        localparam int unsigned HI = ((LO + 7) < AXI_DATA_WIDTH) ? (LO + 7) : (AXI_DATA_WIDTH - 1);
        logic rp_b;
        assign rp_b = ~aw_alloc_s & aw_r_park_s;
        always_ff @(posedge clk_i or negedge rst_ni) begin : p_awrd_ff
          if (!rst_ni)   aw_ot_rdata_q[gs][HI:LO] <= '0;
          else if (rp_b) aw_ot_rdata_q[gs][HI:LO] <= mem_resp_i.r.data[HI:LO];
        end
      end
    end
    // ================================================================
    // Snoop filter
    // ================================================================
    logic [NC-1:0] sf_present, legacy_sf_present;
    logic          sf_hit, sf_over, legacy_sf_hit, legacy_sf_over;
    // COH_OOO: the signature and the tagged filter are both sound supersets
    // of a line's holders, so their intersection is one too. The tagged
    // lookup is taken together with the signature lookup at sig_start and
    // registered: between sig_start and the write's aw_fire no AR is granted
    // (coh_block_ar) and delivered invalidations only remove sharers, so the
    // registered set stays a superset. Only the tagged filter can shrink (it
    // clears a core on each delivered invalidation), which is what keeps a
    // long-running store-heavy system from drifting toward broadcast.
    logic [NC-1:0] tag_present_q;
    assign sf_present = OOO_SF ? ((sig_result_valid ? sig_present : sig_present_q) & tag_present_q)
                               : legacy_sf_present;

    if (OOO_SF) begin : gen_ooo_coherence
      g6lc_ooo_snoop_filter #(
          .NR_CORES(NC), .NR_ENTRIES(SNOOP_FILTER_ENTRIES),
          .LINE_BYTES(LINE_BYTES), .ADDR_WIDTH(AXI_ADDR_WIDTH)
      ) i_signature (
          .clk_i, .rst_ni,
          .alloc_valid_i(ar_fire | aw_fire),
          .alloc_addr_i(sf_al_addr),
          .alloc_core_i(aw_fire ? aw_winner : ar_winner), .alloc_ready_o(sig_alloc_ready),
          .lookup_valid_i(sig_start), .lookup_addr_i(aw_win_pkt.addr),
          .lookup_ready_o(), .result_valid_o(sig_result_valid),
          .present_o(sig_present), .ready_o(sig_initialized)
      );
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          sig_pending_q <= 1'b0;
          sig_done_q <= 1'b0;
          sig_owner_q <= '0;
          sig_present_q <= '1;
          tag_present_q <= '1;
        end else begin
          if (sig_start) begin
            sig_pending_q <= 1'b1;
            sig_done_q <= 1'b0;
            sig_owner_q <= aw_winner;
          end
          if (sig_result_valid) begin
            sig_done_q <= 1'b1;
            sig_present_q <= sig_present;
          end
          if (sig_start) tag_present_q <= legacy_sf_present;
          if (aw_fire) begin
            sig_pending_q <= 1'b0;
            sig_done_q <= 1'b0;
          end
        end
      end
      //pragma translate_off
      always_ff @(posedge clk_i) begin
        if (rst_ni && ar_fire && aw_fire) $fatal(1, "HUB_SIGNATURE_ALLOC_CONFLICT");
      end
      //pragma translate_on
    end else begin : gen_legacy_coherence
      assign sig_initialized = 1'b1;
      assign sig_alloc_ready = 1'b1;
      assign sig_result_valid = 1'b0;
      assign sig_present = '1;
      assign sig_pending_q = 1'b0;
      assign sig_done_q = 1'b0;
      assign sig_owner_q = '0;
      assign sig_present_q = '1;
      assign tag_present_q = '1;
    end
    logic [AXI_ADDR_WIDTH-1:0] sf_lu_addr, sf_al_addr;
    logic [CID_W-1:0]          sf_al_core;
    // Presence clear source: the delivered (handshaken) D$ invalidations.
    logic [NC-1:0]                     inv_clr_v, inv_clr_all;
    logic [NC-1:0][AXI_ADDR_WIDTH-1:0] inv_clr_addr;
    for (genvar c = 0; c < NC; c++) begin : gen_inv_clear
      assign inv_clr_v[c]    = inv_core_o[c].valid && inv_core_ready_i[c] && inv_core_o[c].dcache;
      assign inv_clr_all[c]  = inv_core_o[c].all_ways;
      assign inv_clr_addr[c] = AXI_ADDR_WIDTH'(coh_line_base(inv_core_o[c].line_addr, LINE_BYTES));
    end

    assign sf_lu_addr = aw_win_pkt.addr;
    for (genvar bg = 0; bg < (AXI_ADDR_WIDTH + 7) / 8; bg++) begin : gen_sf_al_b
      localparam int unsigned LO = bg * 8;
      localparam int unsigned HI = ((LO + 7) < AXI_ADDR_WIDTH) ? (LO + 7) : (AXI_ADDR_WIDTH - 1);
      logic rf_b;
      assign rf_b = arf_c[9 + (bg / 4)];
      assign sf_al_addr[HI:LO] = rf_b ? ar_win_pkt.addr[HI:LO] : aw_win_pkt.addr[HI:LO];
    end
    assign sf_al_core = ar_fire ? ar_winner : aw_winner;

    g6lc_snoop_filter #(
        .Enable     (SNOOP_FILTER_EN && (POLICY inside {COH_FILTERED, COH_OOO})),
        .NR_CORES   (NC),
        .NR_ENTRIES (SNOOP_FILTER_ENTRIES),
        .LINE_BYTES (LINE_BYTES),
        .ADDR_WIDTH (AXI_ADDR_WIDTH)
    ) i_sf (
        .clk_i,
        .rst_ni,
        .alloc_valid_i (aw_fire | ar_fire),
        .alloc_addr_i  (sf_al_addr),
        .alloc_core_i  (sf_al_core),
        .clear_valid_i (1'b0),
        .clear_addr_i  ('0),
        .clear_core_i  ('0),
        .clear_all_i   (1'b0),
        .inv_clear_valid_i(inv_clr_v),
        .inv_clear_all_i  (inv_clr_all),
        .inv_clear_addr_i (inv_clr_addr),
        .lookup_valid_i(OOO_SF ? sig_start : aw_fire),
        .lookup_addr_i (sf_lu_addr),
        .present_o     (legacy_sf_present),
        .lookup_hit_o  (legacy_sf_hit),
        .overapprox_o  (legacy_sf_over)
    );

    assign coh_sf_hit_o        = sf_hit;
    assign coh_sf_overapprox_o = sf_over;

    // ================================================================
    // LR/SC tracker
    // ================================================================
    logic [NC-1:0] lr_kill_cores;
    logic          lr_kill_v;
    logic [55:0]   lr_kill_line;
    logic          is_atop_aw;
    logic          is_lock_aw;

    assign is_atop_aw = |aw_win_pkt.atop;
    assign is_lock_aw = aw_win_pkt.lock;

    g6lc_lr_sc_tracker #(
        .NR_CORES   (NC),
        .LINE_BYTES (LINE_BYTES),
        .ADDR_WIDTH (AXI_ADDR_WIDTH)
    ) i_lrsc (
        .clk_i,
        .rst_ni,
        .lr_valid_i   (lr_valid_i),
        .lr_addr_i    (lr_addr_i),
        .lr_core_i    (lr_core_i),
        .store_valid_i(aw_fire && aw_may_invalidate),
        .store_addr_i (aw_win_pkt.addr),
        .store_core_i (aw_winner),
        .store_is_sc_i(is_lock_aw && is_atop_aw),  // coarse SC hint
        // The SC probe is tied off deliberately, and it cannot be otherwise at
        // this layer: the hub does not adjudicate SC. g6lc_l2_top forwards AxLOCK
        // downstream on purpose (see its LDEX/STEX note) because the authoritative
        // reservation is the downstream exclusive monitor, so the hub never learns
        // whether an SC succeeded. The tracker's per-core slots are used only to
        // generate kill hints (kill_cores_o -> invalidations), which the hub DOES
        // know about.
        //
        // The former coh_sc_fail_o hung off this probe and was therefore permanently
        // zero — the one hub observability output that could not fire, while
        // coh_inv_fire_o, coh_sf_hit_o, coh_sf_overapprox_o, coh_arb_starve_o,
        // coh_split_conflict_o and coh_lr_kill_o are all really driven. It has been
        // re-pointed at coh_sc_noresv_o, which the hub genuinely observes: an
        // SC-shaped store arriving with no reservation recorded for that core.
        .sc_probe_i   (1'b0),
        .sc_addr_i    ('0),
        .sc_core_i    ('0),
        .sc_ok_o      (),
        .kill_cores_o (lr_kill_cores),
        .kill_line_o  (lr_kill_line),
        .kill_valid_o (lr_kill_v),
        .lr_set_o     (),
        .sc_noresv_o  (coh_sc_noresv_o)
    );

    assign coh_lr_kill_o = lr_kill_v;

    // ================================================================
    // Invalidation request (write + LR-kill union)
    // ================================================================
    coh_inval_t    inv_req;
    logic [NC-1:0] inv_target;

    // r127: the candidate target set of a write by aw_winner depends only on
    // the winner and the filter answer, so it is formed beside the grant
    // (inv_wr_cand) instead of behind aw_fire; the fire event then only
    // selects it. Same values as the former in-place shift/mask.
    logic [NC-1:0] inv_others;
    logic [NC-1:0] inv_wr_cand;
    assign inv_others  = ~aw_oh_c[15];
    assign inv_wr_cand = (POLICY == COH_BROADCAST) ? inv_others : (sf_present & inv_others);

    // A118: inv_new / inv_new_target / inv_wr_target always_comb removed
    // (retention capture uses inv_wr_cand/lr_kill directly; PMU sf_hit/sf_over
    // already gate on aw_fire && aw_may_invalidate so they read inv_wr_cand
    // directly, cutting 6.7 FO4 off the aw_fire cone).
    logic inv_wr_spared;
    assign inv_wr_spared = (inv_wr_cand != inv_others);
    assign sf_hit  = aw_fire && aw_may_invalidate &&  inv_wr_spared;
    assign sf_over = aw_fire && aw_may_invalidate && !inv_wr_spared;

    // Retention of an accepted write's invalidation obligation (A106 decouple):
    // every invalidating AW / LR-kill captures into inv_pend_q (guaranteed
    // free because AW admission gates on !(aw_may_invalidate && inv_pend_valid_q)),
    // and i_inval consumes solely from inv_pend_q one cycle later. This breaks
    // the 62.2-FO4 P10-locked aw_fire -> inv_target -> coh_inv_fire_o ->
    // do_stamp -> inv_ot_d chain while exercising the exact same inv_owed /
    // inv_pend_q state machine already used under backpressure.
    // A118: when !inv_pend_valid_q the retention payload flops are empty/unused,
    // so load inv_pend_d/inv_pend_tgt_d/inv_pend_slot_d gated ONLY on the 1-bit
    // flop !inv_pend_valid_q (detaching wide line_addr/slot capture from aw_fire
    // and inv_cap_en); only 1-bit inv_pend_valid_d depends on aw_fire.
    // Note: lr_kill_v is driven by i_lrsc(.store_valid_i(aw_fire && aw_may_invalidate)),
    // so whenever inv_cap_en fires, aw_inv_evt is guaranteed 1.
    logic aw_inv_evt, inv_has_cand;
    assign inv_has_cand     = (|inv_wr_cand) || (lr_kill_v && (|lr_kill_cores));
    assign aw_inv_evt       = aw_fire && aw_grant_may_inv;
    logic [NC-1:0] inv_tgt_cand;
    assign inv_tgt_cand     = inv_wr_cand | ({NC{lr_kill_v}} & lr_kill_cores);
    assign inv_pend_valid_d = inv_pend_valid_q
        ? !inv_ready
        : (aw_fire && aw_grant_may_inv && inv_has_cand);
    assign inv_pend_tgt_d   = inv_pend_valid_q ? inv_pend_tgt_q  : inv_tgt_cand;
    assign inv_pend_slot_d  = inv_pend_valid_q ? inv_pend_slot_q : aw_free_slot;
    assign inv_pend_d.valid    = inv_pend_valid_q ? inv_pend_q.valid    : 1'b1;
    assign inv_pend_d.dcache   = inv_pend_valid_q ? inv_pend_q.dcache   : 1'b1;
    assign inv_pend_d.icache   = inv_pend_valid_q ? inv_pend_q.icache   : 1'b0;
    assign inv_pend_d.all_ways = inv_pend_valid_q ? inv_pend_q.all_ways : 1'b0;
    for (genvar lb = 0; lb < 7; lb++) begin : gen_invp_la_b
      logic pv_b, lk_b, ro_b;
      assign pv_b = inv_pend_valid_q;
      assign lk_b = lr_kill_v;
      assign ro_b = inv_pend_valid_q;
      wire [7:0] new_lb = lk_b ? lr_kill_line[lb*8 +: 8] : aw_win_ltag[lb*8 +: 8];
      assign inv_pend_d.line_addr[lb*8 +: 8] = pv_b ? inv_pend_q.line_addr[lb*8 +: 8] : new_lb;
      assign inv_req.line_addr[lb*8 +: 8]    = ro_b ? inv_pend_q.line_addr[lb*8 +: 8] : 8'h00;
    end
    assign inv_req.valid    = inv_pend_valid_q & inv_pend_q.valid;
    assign inv_req.dcache   = inv_pend_valid_q & inv_pend_q.dcache;
    assign inv_req.icache   = inv_pend_valid_q & inv_pend_q.icache;
    assign inv_req.all_ways = inv_pend_valid_q & inv_pend_q.all_ways;
    assign inv_target = inv_pend_valid_q ? inv_pend_tgt_q : '0;

    assign coh_inv_fire_o = inv_pend_valid_q && inv_ready && (|inv_pend_tgt_q);

    // ---- Invalidation delivery bookkeeping (AW slots) ----
    // A wait bit falls the cycle after the bus's deq sequence reaches the
    // stamped enqueue sequence -- the pop edge E is visible at E+1 through
    // deq_seq_q. Once all targets are delivered, the settle counter runs up to
    // its cap. Because i_inval fires strictly from inv_pend_q (registered),
    // aw_fire only sets inv_owed without depending on inv_ready, and stamping
    // reads only inv_pend_slot_q / inv_pend_tgt_q (disjoint from aw_free_slot).
    // H-PT2: row-local genvar inv_ot_q per slot (replaces nested for(s)/for(c)
    // and dynamic inv_ot_d[aw_free_slot] / inv_ot_d[inv_pend_slot_q] writes).
    wire aw_inv_owed_new = aw_may_invalidate && (|inv_wr_cand);
    for (genvar gs = 0; gs < OT_MAX; gs++) begin : gen_inv_ot_ff
      logic [NC-1:0] wait_clr_c;
      for (genvar c = 0; c < NC; c++) begin : gen_wclr
        assign wait_clr_c[c] = inv_ot_q[gs].inv_wait[c] &&
                               (inv_deq_seq[c] == inv_ot_q[gs].inv_need[c]);
      end
      wire [1:0] settle_next = (inv_ot_q[gs].inv_wait == '0)
          ? ((inv_ot_q[gs].inv_settle == 2'd3) ? 2'd3 : (inv_ot_q[gs].inv_settle + 2'd1))
          : 2'd0;
      wire is_inv_aw_alloc = awf_c[13 + (gs / 8)] && aw_slot_oh[gs];
      wire is_inv_stamp    = coh_inv_fire_o && inv_ot_q[gs].inv_owed && (inv_pend_slot_q == OT_W'(gs));

      always_ff @(posedge clk_i or negedge rst_ni) begin : p_inv_ot_row
        if (!rst_ni) begin
          inv_ot_q[gs] <= '0;
        end else if (is_inv_stamp) begin
          inv_ot_q[gs].inv_wait   <= inv_pend_tgt_q;
          inv_ot_q[gs].inv_settle <= '0;
          inv_ot_q[gs].inv_owed   <= 1'b0;
          for (int unsigned c = 0; c < NC; c++)
            inv_ot_q[gs].inv_need[c] <= inv_enq_seq[c];
        end else if (is_inv_aw_alloc) begin
          inv_ot_q[gs].inv_wait   <= '0;
          inv_ot_q[gs].inv_need   <= '0;
          inv_ot_q[gs].inv_settle <= '0;
`ifdef G6LC_MUT_HUB_NO_INV_OWED
          inv_ot_q[gs].inv_owed   <= 1'b0;
`else
          inv_ot_q[gs].inv_owed   <= aw_inv_owed_new;
`endif
        end else begin
          inv_ot_q[gs].inv_wait   <= inv_ot_q[gs].inv_wait & ~wait_clr_c;
          inv_ot_q[gs].inv_settle <= settle_next;
        end
      end
    end

    g6lc_inval_bus #(
        .NR_CORES   (NC),
        .DEPTH      (INVAL_DEPTH),
        .LINE_BYTES (LINE_BYTES)
    ) i_inval (
        .clk_i,
        .rst_ni,
        .inv_req_i       (inv_req),
        .inv_target_i    (inv_target),
        .inv_ready_o     (inv_ready),
        .inv_core_o      (inv_bus_o),
        .inv_core_ready_i(inv_bus_ready),
        .inv_stall_o     (),
        .inv_coalesce_o  (),
        .inv_enq_seq_o   (inv_enq_seq),
        .inv_deq_seq_o   (inv_deq_seq)
    );

    // Use synthesized slot_used (ar_ot_cnt_q/aw_ot_cnt_q are translate_off
    // diagnostics) and require !sig_pending_q so Storamic pause/drain never
    // certifies idle while an AR/AW slot or snoop-filter lookup is live.
    assign hub_idle_o = ~su_any_w && !w_busy_q && !aw_hold_q && !ar_hold_q &&
                        !sig_pending_q && !inv_pend_valid_q && (inv_enq_seq == inv_deq_seq);

    //pragma translate_off
    // N1d/T10g hub stall dump (+smt_stats): birth-stamp AR/AW slots; when a
    // slot outlives CS_STALL_GAP cycles it re-dumps per additional gap
    // (bounded to CS_DUMP_MAX), and dumps again at final while any slot is
    // live. The ring-32 boot hangs with a drain pending ~6 M cycles; this
    // pinpoints whether a hub slot/held response is the wedge.
    ot_entry_t ar_ot_q[OT_MAX];
    ot_entry_t aw_ot_q[OT_MAX];
    always_comb begin : p_sim_ot_mirror
      for (int unsigned s = 0; s < OT_MAX; s++) begin
        ar_ot_q[s]           = '0;
        ar_ot_q[s].valid     = ar_ot_v_q[s];
        ar_ot_q[s].core      = ar_ot_core_q[s];
        ar_ot_q[s].orig_id   = ar_ot_oid_q[s];
        ar_ot_q[s].line_addr = ar_ot_ladr_q[s];
        aw_ot_q[s].valid     = aw_ot_v_q[s];
        aw_ot_q[s].expect_r  = aw_ot_expr_q[s];
        aw_ot_q[s].b_done    = aw_ot_bd_q[s];
        aw_ot_q[s].core      = aw_ot_core_q[s];
        aw_ot_q[s].orig_id   = aw_ot_oid_q[s];
        aw_ot_q[s].b_held    = aw_ot_bh_q[s];
        aw_ot_q[s].b_resp    = aw_ot_bresp_q[s];
        aw_ot_q[s].b_user    = aw_ot_buser_q[s];
        aw_ot_q[s].r_held    = aw_ot_rh_q[s];
        aw_ot_q[s].r_last    = aw_ot_rlast_q[s];
        aw_ot_q[s].r_data    = aw_ot_rdata_q[s];
        aw_ot_q[s].r_resp    = aw_ot_rresp_q[s];
        aw_ot_q[s].r_user    = aw_ot_ruser_q[s];
        aw_ot_q[s].line_addr = aw_ot_ladr_q[s];
      end
    end
    bit cs_en;
    longint unsigned cs_cyc;
    int unsigned cs_dump_cnt;
    longint signed cs_ar_birth[OT_MAX], cs_aw_birth[OT_MAX];
    function automatic void cs_stall_dump(input string why);
      for (int unsigned s = 0; s < OT_MAX; s++) begin
        if (ar_ot_q[s].valid)
          $display("[coh-stall] %s cyc=%0d ar[%0d] core=%0d oid=%0d xr=%0d bdone=%0d bh=%0d rh=%0d line=%h owed=%0d invw=%h",
                   why, cs_cyc, s, ar_ot_q[s].core, ar_ot_q[s].orig_id,
                   ar_ot_q[s].expect_r, ar_ot_q[s].b_done, ar_ot_q[s].b_held,
                   ar_ot_q[s].r_held, ar_ot_q[s].line_addr,
                   inv_ot_q[s].inv_owed, inv_ot_q[s].inv_wait);
        if (aw_ot_q[s].valid)
          $display("[coh-stall] %s cyc=%0d aw[%0d] core=%0d oid=%0d xr=%0d bdone=%0d bh=%0d rh=%0d rl=%0d line=%h owed=%0d invw=%h invs=%0d",
                   why, cs_cyc, s, aw_ot_q[s].core, aw_ot_q[s].orig_id,
                   aw_ot_q[s].expect_r, aw_ot_q[s].b_done, aw_ot_q[s].b_held,
                   aw_ot_q[s].r_held, aw_ot_q[s].r_last, aw_ot_q[s].line_addr,
                   inv_ot_q[s].inv_owed, inv_ot_q[s].inv_wait,
                   inv_ot_q[s].inv_settle);
      end
      for (int unsigned c = 0; c < NC; c++)
        $display("[coh-stall] %s cyc=%0d inv[%0d] v=%0d rdy=%0d line=%h ways=%0d pendv=%0d pendline=%h enq=%0d deq=%0d",
                 why, cs_cyc, c, inv_bus_o[c].valid, inv_bus_ready[c],
                 inv_bus_o[c].line_addr, inv_bus_o[c].all_ways,
                 inv_pend_q.valid, inv_pend_q.line_addr,
                 inv_enq_seq[c], inv_deq_seq[c]);
      $display("[coh-stall] %s cyc=%0d arh=%0d ahs=%0d aho=%0d awh=%0d aws=%0d awo=%0d awll=%h ifh=%h sigp=%0d",
               why, cs_cyc, ar_hold_q, ar_hold_slot_q, ar_hold_owner_q,
               aw_hold_q, aw_hold_slot_q, aw_hold_owner_q,
               ar_wr_line_live, inv_fill_hold, sig_pending_q);
    endfunction
    initial begin
      cs_en = $test$plusargs("smt_stats");
      cs_cyc = 0; cs_dump_cnt = 0;
      for (int s = 0; s < OT_MAX; s++) begin
        cs_ar_birth[s] = -1; cs_aw_birth[s] = -1;
      end
    end
    always @(posedge clk_i) begin
      if (!rst_ni) begin
        cs_cyc <= 0;
        for (int s = 0; s < OT_MAX; s++) begin
          cs_ar_birth[s] <= -1; cs_aw_birth[s] <= -1;
        end
      end else if (cs_en) begin
        bit cs_fire;
        cs_cyc <= cs_cyc + 1;
        cs_fire = 0;
        for (int s = 0; s < OT_MAX; s++) begin
          if (ar_ot_q[s].valid && cs_ar_birth[s] < 0) cs_ar_birth[s] <= cs_cyc;
          if (!ar_ot_q[s].valid) cs_ar_birth[s] <= -1;
          if (aw_ot_q[s].valid && cs_aw_birth[s] < 0) cs_aw_birth[s] <= cs_cyc;
          if (!aw_ot_q[s].valid) cs_aw_birth[s] <= -1;
          if (cs_ar_birth[s] >= 0 && cs_cyc - cs_ar_birth[s] >= 65536) begin
            cs_fire = 1;
            cs_ar_birth[s] <= cs_cyc;
          end
          if (cs_aw_birth[s] >= 0 && cs_cyc - cs_aw_birth[s] >= 65536) begin
            cs_fire = 1;
            cs_aw_birth[s] <= cs_cyc;
          end
        end
        if (cs_fire && cs_dump_cnt < 8) begin
          cs_stall_dump("slot-age");
          cs_dump_cnt <= cs_dump_cnt + 1;
        end
      end
    end
    final begin
      if (cs_en) cs_stall_dump("final");
    end
    //pragma translate_on

  end

endmodule

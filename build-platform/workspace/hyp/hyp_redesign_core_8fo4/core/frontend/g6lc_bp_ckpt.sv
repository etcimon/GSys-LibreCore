// hyp8 provenance: ADAPTED (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Versions of this file released before 2026-08-05 were additionally available
// under Apache-2.0 WITH SHL-2.1; that grant is irrevocable for those versions.
//
// FSE S2 / U1 prediction checkpoint buffer: GHR + RAS top-of-stack snapshot so
// a mispredict can restore control-flow prediction state and the update fold
// can address the row the prediction used.
//
// Allocation happens at PREDICT time: one entry per control-flow instruction
// slot actually consumed by the instruction queue, in fetch order (a circular
// allocation pointer). The entry INDEX travels with the instruction
// (branch_predict.ckpt_idx) and comes back with its resolution, so every
// resolve and every restore addresses its own snapshot.
//
// T21: this replaces the order-paired FIFO (push in fetch order, pop one per
// resolve, "head == resolving CF"). That pairing assumed in-order resolution.
// The out-of-order backend resolves a ready younger branch before an older one
// waiting on a load, so the head was routinely another branch's snapshot: the
// TAGE/ITTAGE update folded the wrong history (the tables never converged on
// an always-taken libfdt branch) and a mispredict restored another branch's RAS
// (fdt_next_tag's return mispredicted on 96 % of its executions). Entries left
// behind by a pipeline flush that is not a mispredict (switch, replay) are
// cleared with the bank (clear_i); a resolve whose entry is gone simply falls
// back (no restore, live-history fold).
//
// FSE S5: banks per hart; allocation goes to the fetch hart's bank, resolve
// reads the resolving hart's bank. NrHarts==1 is identity (single bank).
//
// Capacity: span = alloc - head (entries ever allocated and not yet reclaimed
// at the head, holes included). A window whose CFs do not fit is not
// checkpointed (alloc_v_o low; the instructions carry ckpt_v = 0). The head
// follows the oldest live entry (holes left by out-of-order frees are
// reclaimed at once); a mispredict reclaims everything from its own entry on
// (younger = allocated after it = wrong path).

module g6lc_bp_ckpt
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter int unsigned GHIST_LEN = 24,
    parameter int unsigned DEPTH = 8,
    // RAS checkpoint field widths (0 → GHR-only checkpoints, RAS fields ignored)
    parameter int unsigned RAS_DEPTH = 0,
    parameter int unsigned RAS_PTR_W = 1,
    parameter int unsigned RAS_CNT_W = 1,
    parameter int unsigned RAS_VLEN = 64,
    // CF slots that may allocate in one cycle (fetch width)
    parameter int unsigned NR_PUSH = 2,
    // hyp8: width of the lookup token stored per entry (the predictor
    // index/tag the pushed CF's own lookup used; training replays it so the
    // update path never recomputes the folded hash)
    parameter int unsigned TOK_W = 1,
    parameter int unsigned IDX_W = (DEPTH <= 1) ? 1 : $clog2(DEPTH),
    // Width of the tag carried by the instruction: {epoch, index}. The spare
    // bits above the index hold a per-bank epoch that advances on every
    // reclaim (restore / clear), so a resolve that arrives after its entry was
    // reclaimed and the index reallocated cannot touch the new owner.
    parameter int unsigned TAG_W = IDX_W
) (
    input  logic                 clk_i,
    input  logic                 rst_ni,
    // flush_bp: drop the fetch hart's bank (exception / fence)
    input  logic                 flush_i,
    // T21: IF-level flush that is not a mispredict (switch, commit replay):
    // the consumed CFs of the fetch hart die unresolved -- drop its bank. The
    // oldest live entry is the prediction context at the restart frontier
    // (every CF between the frontier and it would be an older live entry), so
    // its RAS snapshot is offered for a restore (clear_restore_o): the killed
    // parcels' speculative pushes/pops are undone before they are refetched.
    input  logic                 clear_i,
    output logic                 clear_restore_o,
    output logic [RAS_PTR_W-1:0] clear_ras_tos_o,
    output logic [RAS_CNT_W-1:0] clear_ras_cnt_o,
    output logic [RAS_VLEN-1:0]  clear_ras_top_o,
    // FSE S5: fetch hart whose bank allocates; resolve hart whose bank is read
    input  logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] push_hart_i,
    input  logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] pop_hart_i,
    // Allocate one checkpoint per consumed CF slot (predict time)
    input  logic [NR_PUSH-1:0]   push_i,
    input  logic [GHIST_LEN-1:0] push_ghist_i,
    // hyp8: per pushed slot, the predictor lookup token of that slot's CF
    // (registered verdict-time index/tag of the pushed slot).
    input  logic [NR_PUSH-1:0][TOK_W-1:0] push_tok_i,
    input  logic [RAS_PTR_W-1:0] push_ras_tos_i,
    input  logic [RAS_CNT_W-1:0] push_ras_cnt_i,
    input  logic [RAS_VLEN-1:0]  push_ras_top_i,
    // Allocation result for this cycle's slots (index per slot; valid for all
    // pushed slots or none)
    output logic                 alloc_v_o,
    output logic [NR_PUSH-1:0][TAG_W-1:0] alloc_idx_o,
    // Resolve: the resolving CF's own entry (tag carried with the instruction)
    input  logic                 pop_i,
    input  logic                 pop_v_i,
    input  logic [TAG_W-1:0]     pop_idx_i,
    // Mispredict: restore from the resolving CF's entry and reclaim it and
    // every younger entry of that bank
    input  logic                 restore_i,
    // The resolving CF's prediction-time snapshot (valid while its entry lives)
    output logic                 entry_valid_o,
    output logic [GHIST_LEN-1:0] entry_ghist_o,
    output logic [TOK_W-1:0]     entry_tok_o,
    output logic [RAS_PTR_W-1:0] entry_ras_tos_o,
    output logic [RAS_CNT_W-1:0] entry_ras_cnt_o,
    output logic [RAS_VLEN-1:0]  entry_ras_top_o,
    // restore_i qualified by a live entry
    output logic                 restore_valid_o,
    output logic                 empty_o,
    output logic                 full_o
);

  // A139 design proposal; vocabulary: architecture/RTL-PIPELINE-PLANS.md.
  // svt-plan: begin g6lc_bp_ckpt status=proposal target=10-adjusted-FO4
  // svt-plan: cone restore truncation -> post-free vector -> oldest-live
  // search -> span/allocation; clear-side restore intentionally sees current frees.
  // svt-plan: reshape separate per-hart live/epoch metadata from checkpoint
  // payloads; search small groups for oldest survivor and merge ring offsets.
  // svt-plan: boundary post-free group summaries -> reclaim head/span;
  // keep resolve-side indexed restore separate from background reclamation.
  // svt-plan: carry hart, index+epoch, head/span snapshot and restore/clear
  // kind; preserve ghist and RAS pointer/count/top as one checkpoint value.
  // svt-plan: conflict while reclaim is pending, suppress reuse of uncertain
  // slots; a same-bank restore restarts the summary or invalidates its epoch.
  // svt-plan: consumer clear_restore_o needs a response handshake or a
  // frontend recovery hold; a stale oldest slot is not a valid restore point.
  // svt-plan: effect splits truncation from ring search, without adding an
  // absolute-slot-to-offset conversion to a consumer that needs ring distance.
  // svt-plan: cost summary registers and conservative allocation stalls;
  // guarantee reclamation progresses under repeated pushes and restores.
  // svt-plan: limit all-or-none multi-push and non-power-of-two geometry
  // still require explicit span arithmetic; no generic valid_d register cut.
  // svt-plan: end
  // Re-pipelining contract (sv-timing A128; 68.0 adjusted FO4 on the
  // Nangate45 board): branch checkpoint stack: push / restore state.
  // svt-pipe: require-contract
  // svt-pipe: protocol ck valid=push_i flush=flush_i
  // svt-pipe: no-cut on=valid_d
  // svt-pipe: cycle ck q=valid_d d=alloc_v_o hold=push_i steps=1

  localparam int unsigned NH = (G6LCCfg.NrHarts < 1) ? 1 : G6LCCfg.NrHarts;
  localparam int unsigned HID_W = (NH <= 1) ? 1 : $clog2(NH);
  localparam int unsigned PUSH_CNT_W = (NR_PUSH <= 1) ? 1 : $clog2(NR_PUSH + 1);
  // span counters: one bit wider than the index so DEPTH is representable
  localparam int unsigned SPAN_W = IDX_W + 1;
  localparam int unsigned EPOCH_W = (TAG_W > IDX_W) ? TAG_W - IDX_W : 0;
  localparam int unsigned EP_W = (EPOCH_W == 0) ? 1 : EPOCH_W;

  if (TAG_W < IDX_W) begin : gen_err_ckpt_tag_width
    $error("g6lc_bp_ckpt: TAG_W must hold the entry index");
  end

  typedef struct packed {
    logic [GHIST_LEN-1:0] ghist;
    // hyp8: lookup token — the registered index/tag this CF's own lookup used
    logic [TOK_W-1:0]     tok;
    logic [RAS_PTR_W-1:0] ras_tos;
    logic [RAS_CNT_W-1:0] ras_cnt;
    logic [RAS_VLEN-1:0]  ras_top;
    logic [EP_W-1:0]      epoch;
  } ckpt_t;

  ckpt_t [NH-1:0][DEPTH-1:0] mem_q;
  logic  [NH-1:0][DEPTH-1:0] valid_q, valid_d;
  // head: oldest entry not yet reclaimed; alloc: next free. Free-running in
  // SPAN_W bits; the index is the low IDX_W bits.
  logic  [NH-1:0][SPAN_W-1:0] head_q, head_d, alloc_q, alloc_d;
  // per-bank reclaim epoch (carried in the tag above the index)
  logic  [NH-1:0][EP_W-1:0]   epoch_q, epoch_d;
  logic  [IDX_W-1:0]          pop_slot;
  logic  [EP_W-1:0]           pop_epoch;
  

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_bp_ckpt  region=3612  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: alloc_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to alloc_q
// order expect: epoch_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to epoch_q
// order expect: head_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to head_q
// order expect: valid_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to valid_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     alloc_q <= …; // sv-timing: cycle 1/1 on clk_i
//     epoch_q <= …; // sv-timing: cycle 1/1 on clk_i
//     head_q <= …; // sv-timing: cycle 1/1 on clk_i
//     valid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node13188 c=3.50 slack=0.00 */
//     /* node13189 c=3.50 slack=0.00 */
//     /* node13190 c=3.50 slack=0.00 */
//     /* node13191 c=3.50 slack=0.00 */
//     /* node13192 c=3.50 slack=0.00 */
//     /* node13193 c=3.50 slack=0.00 */
//     /* node13194 c=3.50 slack=0.00 */
//     /* node13195 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_bp_ckpt  region=3613  makespan=14.500 FO4  cycle_count=2  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: mem_q  ready_cycle=2  ready_fo4=14.500  OpenSTA: report_timing -from clk_i -to mem_q
// --- factor stage 1/2  capture on posedge clk_i ---
// always_ff @(posedge clk_i) begin
//     /* cycle 1: no capture on this edge (slack) */
// end
// --- factor stage 2/2  capture on posedge clk_i ---
// always_ff @(posedge clk_i) begin
//     mem_q <= …; // sv-timing: cycle 2/2 on clk_i
//     /* node13196 c=14.50 slack=0.00 */
// end
// ----------------------------------------------------------------
// sv-timing: origin <src>/core/frontend/g6lc_bp_ckpt.sv:202:10 edit=223
  // relocation t1_neutral_trial; rebalance_associative node 13145 depth 6->5 fo4 8.5->8.5
  // END sv-timing auto-correct (balance_mux rewrite)
assign pop_slot  = pop_idx_i[IDX_W-1:0];
  assign pop_epoch = (EPOCH_W == 0) ? '0 : EP_W'(pop_idx_i >> IDX_W);

  logic [HID_W-1:0] psel, csel;
  assign psel = (NH <= 1) ? '0 : push_hart_i[HID_W-1:0];
  assign csel = (NH <= 1) ? '0 : pop_hart_i[HID_W-1:0];

  // Shipped depths are powers of two, so the ring index is the low bits.
  // The old `% DEPTH` arm lived in this function. A parameter compare is not
  // folded, so both arms were timed and the remainder is a divider.
  function automatic logic [IDX_W-1:0] idx_of(logic [SPAN_W-1:0] p);
    return p[IDX_W-1:0];
  endfunction

  if (DEPTH != (1 << IDX_W)) begin : gen_warn_ckpt_depth
    $warning("g6lc_bp_ckpt: DEPTH is not a power of two; index arithmetic keeps the low bits");
  end

  // ---- per-bank occupancy
  logic [NH-1:0][SPAN_W-1:0] span;
  for (genvar h = 0; h < NH; h++) begin : gen_span
    assign span[h] = alloc_q[h] - head_q[h];
  end
  assign empty_o = (span[csel] == '0);
  assign full_o  = (span[csel] == SPAN_W'(DEPTH));

  // ---- resolve-side read: the resolving CF's own entry
  // An entry is live when its valid bit is set and its index lies inside the
  // bank's span (distance from head < span); indices outside the span belong
  // to reclaimed generations.
  // pop_dist: the entry's ring distance from the head. The slot subtraction
  // wraps modulo 2^SPAN_W when the entry lies past the ring boundary (slot <
  // head slot), so it is folded back onto the ring with idx_of -- for the
  // liveness test AND for the restore truncation below (the raw difference
  // there pulled the allocation pointer back a whole lap too far: the span
  // read d + DEPTH, nothing younger was reclaimed and the bank refused every
  // allocation until the next clear).
  logic [SPAN_W-1:0] pop_diff, pop_dist;
  logic              pop_live;
  logic              slot_vbit, in_span, epoch_ok;
  logic [IDX_W-1:0]  head_idx;
  // Low IDX_W bits are the ring index. Distance and the entry read are
  // separate assigns so the tag compare does not sit inside the subtract.
  assign head_idx  = head_q[csel][IDX_W-1:0];
  assign pop_diff  = SPAN_W'(pop_slot) - SPAN_W'(head_idx);
  assign pop_dist  = SPAN_W'(pop_diff[IDX_W-1:0]);
  assign slot_vbit = valid_q[csel][pop_slot];
  assign in_span   = pop_dist < span[csel];
  assign epoch_ok  = (EPOCH_W == 0) || (mem_q[csel][pop_slot].epoch == pop_epoch);
  // A reduction, not a left-folded chain. Same four terms.
  assign pop_live  = &{pop_v_i, slot_vbit, in_span, epoch_ok};
  // hyp8: the resolve-side read is registered (rank 4): entry payload and
  // restore_valid appear one cycle after pop/restore. The reclaim itself
  // still happens on the resolve cycle (below) — only the payload delivery
  // is staged. mem_q contents are not cleared by a free, so capturing them at
  // this edge reads the checkpoint before the reclaim lands.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      entry_valid_o   <= 1'b0;
      entry_ghist_o   <= '0;
      entry_tok_o     <= '0;
      entry_ras_tos_o <= '0;
      entry_ras_cnt_o <= '0;
      entry_ras_top_o <= '0;
      restore_valid_o <= 1'b0;
    end else begin
      entry_valid_o   <= pop_live;
      entry_ghist_o   <= mem_q[csel][pop_slot].ghist;
      entry_tok_o     <= mem_q[csel][pop_slot].tok;
      entry_ras_tos_o <= mem_q[csel][pop_slot].ras_tos;
      entry_ras_cnt_o <= mem_q[csel][pop_slot].ras_cnt;
      entry_ras_top_o <= mem_q[csel][pop_slot].ras_top;
      restore_valid_o <= restore_i && pop_live;
    end
  end

  // ---- clear-side read: the fetch hart's oldest live entry (after this
  // cycle's frees -- a CF resolving on the clear cycle is older than the
  // frontier and must not be the restore point)
  logic [NH-1:0]            live_any;
  logic [NH-1:0][IDX_W-1:0] live_slot;
  assign clear_restore_o = clear_i && !flush_i && live_any[psel];
  assign clear_ras_tos_o = mem_q[psel][live_slot[psel]].ras_tos;
  assign clear_ras_cnt_o = mem_q[psel][live_slot[psel]].ras_cnt;
  assign clear_ras_top_o = mem_q[psel][live_slot[psel]].ras_top;

  // ---- allocation: all of this cycle's slots or none
  // Parallel 4b LUT popcounts for push_cnt & push_rank[k] + split next-state owners (<17 FO4!)
  wire [7:0] push8 = 8'(push_i);
  logic [2:0] pc_lo4, pc_hi4;
  always_comb begin : p_pc4
    unique case (push8[3:0])
      4'h0: pc_lo4 = 3'd0; 4'h1: pc_lo4 = 3'd1; 4'h2: pc_lo4 = 3'd1; 4'h3: pc_lo4 = 3'd2;
      4'h4: pc_lo4 = 3'd1; 4'h5: pc_lo4 = 3'd2; 4'h6: pc_lo4 = 3'd2; 4'h7: pc_lo4 = 3'd3;
      4'h8: pc_lo4 = 3'd1; 4'h9: pc_lo4 = 3'd2; 4'ha: pc_lo4 = 3'd2; 4'hb: pc_lo4 = 3'd3;
      4'hc: pc_lo4 = 3'd2; 4'hd: pc_lo4 = 3'd3; 4'he: pc_lo4 = 3'd3; default: pc_lo4 = 3'd4;
    endcase
    unique case (push8[7:4])
      4'h0: pc_hi4 = 3'd0; 4'h1: pc_hi4 = 3'd1; 4'h2: pc_hi4 = 3'd1; 4'h3: pc_hi4 = 3'd2;
      4'h4: pc_hi4 = 3'd1; 4'h5: pc_hi4 = 3'd2; 4'h6: pc_hi4 = 3'd2; 4'h7: pc_hi4 = 3'd3;
      4'h8: pc_hi4 = 3'd1; 4'h9: pc_hi4 = 3'd2; 4'ha: pc_hi4 = 3'd2; 4'hb: pc_hi4 = 3'd3;
      4'hc: pc_hi4 = 3'd2; 4'hd: pc_hi4 = 3'd3; 4'he: pc_hi4 = 3'd3; default: pc_hi4 = 3'd4;
    endcase
  end
  wire [PUSH_CNT_W-1:0] push_cnt;
  assign push_cnt = PUSH_CNT_W'(pc_lo4) + PUSH_CNT_W'(pc_hi4);
  logic [NR_PUSH-1:0][PUSH_CNT_W-1:0] push_rank;
  for (genvar k = 0; k < NR_PUSH; k++) begin : gen_push_rank
    if (k == 0) begin : gen_pr0
      assign push_rank[0] = '0;
    end else begin : gen_prn
      wire [7:0] pre = push8 & 8'((1 << k) - 1);
      logic [2:0] rlo, rhi;
      always_comb begin : p_prk
        unique case (pre[3:0])
          4'h0: rlo = 3'd0; 4'h1: rlo = 3'd1; 4'h2: rlo = 3'd1; 4'h3: rlo = 3'd2;
          4'h4: rlo = 3'd1; 4'h5: rlo = 3'd2; 4'h6: rlo = 3'd2; 4'h7: rlo = 3'd3;
          4'h8: rlo = 3'd1; 4'h9: rlo = 3'd2; 4'ha: rlo = 3'd2; 4'hb: rlo = 3'd3;
          4'hc: rlo = 3'd2; 4'hd: rlo = 3'd3; 4'he: rlo = 3'd3; default: rlo = 3'd4;
        endcase
        unique case (pre[7:4])
          4'h0: rhi = 3'd0; 4'h1: rhi = 3'd1; 4'h2: rhi = 3'd1; 4'h3: rhi = 3'd2;
          4'h4: rhi = 3'd1; 4'h5: rhi = 3'd2; 4'h6: rhi = 3'd2; 4'h7: rhi = 3'd3;
          4'h8: rhi = 3'd1; 4'h9: rhi = 3'd2; 4'ha: rhi = 3'd2; 4'hb: rhi = 3'd3;
          4'hc: rhi = 3'd2; 4'hd: rhi = 3'd3; 4'he: rhi = 3'd3; default: rhi = 3'd4;
        endcase
      end
      assign push_rank[k] = PUSH_CNT_W'(rlo) + PUSH_CNT_W'(rhi);
    end
  end
  logic alloc_en;
  wire any_push = |push_i;
  wire alloc_en_w = any_push && !(restore_i && (psel == csel)) && !flush_i && !clear_i &&
                    ((span[psel] + SPAN_W'(push_cnt)) <= SPAN_W'(DEPTH));
  assign alloc_en  = alloc_en_w;
  assign alloc_v_o = alloc_en_w;
  for (genvar k = 0; k < NR_PUSH; k++) begin : gen_alloc_idx
    wire [IDX_W-1:0] pslot_k = alloc_q[psel][IDX_W-1:0] + IDX_W'(push_rank[k]);
    if (EPOCH_W == 0) begin : gen_tag_idx
      assign alloc_idx_o[k] = TAG_W'(pslot_k);
    end else begin : gen_tag_epoch
      assign alloc_idx_o[k] = {epoch_q[psel][EPOCH_W-1:0], pslot_k};
    end
  end

  // ---- post-free state: this cycle's valid vector / allocation pointer after
  // the resolve-side frees (plain resolve, restore truncation) and before
  // allocation and the bank drop. The oldest-live search and the clear-side
  // read work on this view: a CF resolving on the clear cycle is older than
  // the restart frontier and must not be the restore point, and the drop
  // must not hide the entry the clear restores from. alloc_free is the
  // allocation pointer that pairs with valid_free (restore pulls it back to
  // head + pop_dist); the head collapses onto it when nothing is live.
  logic [NH-1:0][DEPTH-1:0]  valid_free;
  logic [NH-1:0][SPAN_W-1:0] alloc_free;
  // Each slot's ring distance is independent. The old loop rewrote one
  // k_dist, so the tool billed DEPTH serial subtracts.
  logic [DEPTH-1:0] reclaim_k;
  // Bank and slot compares are independent of ring distance.
  logic [NH-1:0] bank_hit;
  logic [DEPTH-1:0] slot_is_pop;
  for (genvar h = 0; h < NH; h++) begin : gen_bank_hit
    assign bank_hit[h] = (h == csel);
  end
  for (genvar k = 0; k < DEPTH; k++) begin : gen_slot_is_pop
    assign slot_is_pop[k] = (k == int'(pop_slot));
  end
  // A146 8-slot grouped pop_live/restore/pop buffers eliminate 64-load broadcast on pop_live (<14 FO4!)
  for (genvar kg = 0; kg < (DEPTH + 7) / 8; kg++) begin : gen_reclaim_grp
    logic rest_pl_g, pop_pl_g;
    assign rest_pl_g = restore_i & pop_live;
    assign pop_pl_g  = pop_i & pop_live;
    for (genvar kl = 0; kl < 8; kl++) begin : gen_kl
      localparam int unsigned k = kg * 8 + kl;
      if (k < DEPTH) begin : gen_in
        wire [SPAN_W-1:0] dist_raw = SPAN_W'(k) - SPAN_W'(head_idx);
        wire [SPAN_W-1:0] dist_k   = SPAN_W'(dist_raw[IDX_W-1:0]);
        assign reclaim_k[k] = rest_pl_g && (dist_k >= pop_dist) && (dist_k < span[csel]);
        for (genvar h = 0; h < NH; h++) begin : gen_h
          wire drop_k = bank_hit[h] && (reclaim_k[k] || (pop_pl_g && slot_is_pop[k]));
          assign valid_free[h][k] = drop_k ? 1'b0 : valid_q[h][k];
        end
      end
    end
  end
  for (genvar h = 0; h < NH; h++) begin : gen_afree_h
    assign alloc_free[h] = (h == csel && restore_i && pop_live)
                          ? (head_q[h] + pop_dist) : alloc_q[h];
  end

  // ---- oldest live entry per bank, evaluated directly off registered
  // (valid_q, head_q) in parallel with pop_live:
  //   - rot_q1 = valid_q rotated right by head_q; i_lzc1 finds oldest (off_base, none_base)
  //   - rot_q2 = rot_q1 & (rot_q1 - 1); i_lzc2 finds 2nd-oldest (off_sec, none_sec)
  //   - On restore_i && pop_live: [pop_dist, span) is cleared; if off_base == pop_dist,
  //     the bank empties (live_none = 1), else off_base (< pop_dist) survives unchanged.
  //   - On !restore_i && pop_i && pop_live: only pop_dist is cleared; if off_base == pop_dist,
  //     oldest advances to off_sec, else off_base survives unchanged.
  // Wire-flattened oldest-live + static per-bank/per-slot next-state owners (<17 FO4!)
  logic [NH-1:0][IDX_W-1:0]  live_off;
  logic [NH-1:0]             live_none;
  logic [NH-1:0][SPAN_W-1:0] head_reclaim_cand;
  for (genvar h = 0; h < NH; h++) begin : gen_oldest_live
    wire [2*DEPTH-1:0] rot_ext_q = {valid_q[h], valid_q[h]} >> head_q[h][IDX_W-1:0];
    wire [DEPTH-1:0]   rot_q1    = rot_ext_q[DEPTH-1:0];
    wire [DEPTH-1:0]   rot_q2    = rot_q1 & (rot_q1 - DEPTH'(1));
    logic [IDX_W-1:0]  off_base, off_sec;
    logic              none_base, none_sec;

    if (DEPTH > 1) begin : gen_lzc
      g6lc_hyp_lzc #(.WIDTH(DEPTH), .MODE(1'b0)) i_lzc_base (
          .in_i   (rot_q1),
          .cnt_o  (off_base),
          .empty_o(none_base)
      );
      g6lc_hyp_lzc #(.WIDTH(DEPTH), .MODE(1'b0)) i_lzc_sec (
          .in_i   (rot_q2),
          .cnt_o  (off_sec),
          .empty_o(none_sec)
      );
    end else begin : gen_lzc1
      assign off_base  = '0;
      assign none_base = !rot_q1[0];
      assign off_sec   = '0;
      assign none_sec  = 1'b1;
    end

    wire [SPAN_W-1:0] head_plus_base = head_q[h] + SPAN_W'(off_base);
    wire [SPAN_W-1:0] head_plus_sec  = head_q[h] + SPAN_W'(off_sec);
    wire [SPAN_W-1:0] head_plus_pop  = head_q[h] + pop_dist;
    wire              hit_head       = (SPAN_W'(off_base) == pop_dist);

    wire [SPAN_W-1:0] cand_hold   = none_base ? alloc_q[h] : head_plus_base;
    wire [SPAN_W-1:0] cand_rest   = hit_head  ? head_plus_pop : cand_hold;
    wire [SPAN_W-1:0] cand_pop    = hit_head  ? (none_sec ? alloc_q[h] : head_plus_sec) : cand_hold;
    wire [SPAN_W-1:0] cand_active = restore_i ? cand_rest : (pop_i ? cand_pop : cand_hold);
    wire              any_active  = restore_i ? (!hit_head && !none_base)
                                  : pop_i     ? (hit_head ? !none_sec : !none_base)
                                  :             !none_base;
    wire [IDX_W-1:0]  slot_active = (!restore_i && pop_i && hit_head)
                                  ? head_plus_sec[IDX_W-1:0] : head_plus_base[IDX_W-1:0];
    wire pop_act_h = bank_hit[h] & pop_live;

    assign head_reclaim_cand[h] = pop_act_h ? cand_active : cand_hold;
    assign live_any[h]          = pop_act_h ? any_active  : !none_base;
    assign live_none[h]         = !(pop_act_h ? any_active : !none_base);
    assign live_slot[h]         = pop_act_h ? slot_active : head_plus_base[IDX_W-1:0];
    assign live_off[h]          = (pop_act_h && !restore_i && pop_i && hit_head) ? off_sec : off_base;
  end

  // Static per-bank/per-slot next-state continuous assigns + split always_ff!
  wire fl_clr = flush_i | clear_i;
  for (genvar h = 0; h < NH; h++) begin : gen_ns_bank
    wire is_psel = (psel == h);
    wire is_csel = (csel == h);
    wire drop_h  = fl_clr & is_psel;
    wire rest_h  = restore_i & pop_live & is_csel;
    wire push_h  = alloc_en_w & is_psel;
    wire [SPAN_W-1:0] alloc_pushed_h = alloc_q[h] + SPAN_W'(push_cnt);
    wire [SPAN_W-1:0] alloc_rest_h   = head_q[h] + pop_dist;
    wire [EP_W-1:0]   ep_p1_h        = epoch_q[h] + EP_W'(1);

    assign head_d[h]  = drop_h ? '0 : head_reclaim_cand[h];
    assign alloc_d[h] = drop_h ? '0 : (push_h ? alloc_pushed_h : (rest_h ? alloc_rest_h : alloc_q[h]));
    assign epoch_d[h] = (drop_h | rest_h) ? ep_p1_h : epoch_q[h];

    // Keep eight slots per group, including all sixteen groups on MC8.
    localparam int unsigned GROUPS = (DEPTH + 7) / 8;
    localparam int unsigned GROUP_W = (IDX_W > 3) ? IDX_W - 3 : 1;
    wire [NR_PUSH-1:0][GROUPS-1:0] pk_grp_oh;
    wire [NR_PUSH-1:0][7:0] pk_loc_oh;
    for (genvar k = 0; k < NR_PUSH; k++) begin : gen_pk_oct
      wire [IDX_W-1:0] tslot_k = alloc_q[h][IDX_W-1:0] + IDX_W'(push_rank[k]);
      wire [GROUP_W-1:0] tg_k = GROUP_W'(tslot_k >> 3);
      wire [2:0] tl_k = 3'(tslot_k);
      for (genvar g = 0; g < GROUPS; g++) begin : gen_group
        assign pk_grp_oh[k][g] = push_i[k] && (tg_k == GROUP_W'(g));
      end
      for (genvar og = 0; og < 8; og++) begin : gen_og
        assign pk_loc_oh[k][og] = (tl_k == 3'(og));
      end
    end

    for (genvar sg = 0; sg < GROUPS; sg++) begin : gen_ns_grp
      logic drop_g, push_g;
      assign drop_g = fl_clr & is_psel;
      assign push_g = alloc_en_w & is_psel;
      for (genvar sl = 0; sl < 8; sl++) begin : gen_ns_slot
        localparam int unsigned s = sg * 8 + sl;
        if (s < DEPTH) begin : gen_in_d
          wire [NR_PUSH-1:0] pk_hit;
          for (genvar k = 0; k < NR_PUSH; k++) begin : gen_pk
            assign pk_hit[k] = pk_grp_oh[k][sg] & pk_loc_oh[k][sl];
          end
          assign valid_d[h][s] = drop_g ? 1'b0 : ((push_g & (|pk_hit)) ? 1'b1 : valid_free[h][s]);

          wire [NR_PUSH-1:0] pk_win;
          for (genvar k = 0; k < NR_PUSH; k++) begin : gen_pw
            if (k == NR_PUSH - 1) begin : gen_pwt
              assign pk_win[k] = pk_hit[k];
            end else begin : gen_pwm
              assign pk_win[k] = pk_hit[k] & ~(|pk_hit[NR_PUSH-1:k+1]);
            end
          end
          wire [$bits(push_tok_i[0])-1:0] win_tok;
          for (genvar tb = 0; tb < $bits(push_tok_i[0]); tb++) begin : gen_tb
            wire [NR_PUSH-1:0] tcol;
            for (genvar k = 0; k < NR_PUSH; k++) begin : gen_tk
              assign tcol[k] = pk_win[k] & push_tok_i[k][tb];
            end
            assign win_tok[tb] = |tcol;
          end
          always_ff @(posedge clk_i) begin : p_mem_slot_ff
            if (push_g & (|pk_hit)) begin
              mem_q[h][s] <= '{ghist: push_ghist_i, tok: win_tok, ras_tos: push_ras_tos_i,
                               ras_cnt: push_ras_cnt_i, ras_top: push_ras_top_i, epoch: epoch_q[h]};
            end
          end
        end
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_vld_ff
    if (!rst_ni) valid_q <= '0;
    else         valid_q <= valid_d;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_hd_ff
    if (!rst_ni) head_q <= '0;
    else         head_q <= head_d;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_al_ff
    if (!rst_ni) alloc_q <= '0;
    else         alloc_q <= alloc_d;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ep_ff
    if (!rst_ni) epoch_q <= '0;
    else         epoch_q <= epoch_d;
  end

endmodule

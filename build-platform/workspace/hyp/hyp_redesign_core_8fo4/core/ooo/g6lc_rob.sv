// hyp8 provenance: ADAPTED (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// U5.2 Reorder Buffer — circular buffer allocated in program order,
// completed out of order (by scoreboard trans_id), retired in order.
// Multi-WB complete ports. Stores tid separately so entry_t need not expose fields.
//
// hyp8 (group 4/5): the head re-anchor is a 2-step lowest-set with a
// registered intermediate (analysis/t1_rest.md, rank 4 bookkeeping): each
// cycle the post-event stop vector is quartered and every quarter's
// lowest-set bit is captured; the next cycle the four quarter candidates
// are merged in absolute slot order against the registered head -- first
// candidate at or above head, else the lowest candidate (same semantics as
// the single-cycle hi/lo split it replaces, computed one cycle later).
// Because each merge re-derives "at or above" against the *current* head_q,
// the anchor can never regress: a freed-underneath stop leaves head on a
// dead slot for at most one cycle and the next record re-anchors past it
// (retire_valid_o reads valid && complete, so the slot simply stalls a
// retire for that cycle -- a bubble, never a wrong retire).
// Completion by tid from the WB records, retire by tid from the commit
// bundle, flush identity: all unchanged.

module g6lc_rob #(
    parameter int unsigned ROB_ENTRIES = 16,
    parameter int unsigned ROB_W       = 4,
    parameter int unsigned NR_ALLOC    = 2,
    parameter int unsigned NR_RETIRE   = 2,
    parameter int unsigned NR_COMPLETE = 2,
    parameter int unsigned TID_W       = 5,
    parameter int unsigned NR_SB       = 16,
    parameter type entry_t = logic
) (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic flush_i,
    // U5 production: squash slots whose scoreboard tid is cancelled
    input  logic [NR_SB-1:0]                       cancelled_mask_i,
    // Allocate at dispatch
    input  logic [NR_ALLOC-1:0]                    alloc_valid_i,
    input  entry_t [NR_ALLOC-1:0]                  alloc_entry_i,
    input  logic [NR_ALLOC-1:0][TID_W-1:0]         alloc_tid_i,
    output logic [NR_ALLOC-1:0][ROB_W-1:0]         alloc_id_o,
    output logic                                   full_o,
    // Drained-handoff seam (T6a): the thread selector may switch only when
    // empty_o holds.
    output logic                                   empty_o,
    // Complete (writeback) — match by scoreboard trans_id
    input  logic [NR_COMPLETE-1:0]                 complete_valid_i,
    input  logic [NR_COMPLETE-1:0][TID_W-1:0]      complete_tid_i,
    input  logic [NR_COMPLETE-1:0]                 complete_exc_i,
    // Retire
    output logic [NR_RETIRE-1:0]                   retire_valid_o,
    output entry_t [NR_RETIRE-1:0]                 retire_entry_o,
    output logic [NR_RETIRE-1:0][ROB_W-1:0]        retire_id_o,
    input  logic [NR_RETIRE-1:0]                   retire_ack_i,
    // T6b-4b: the committing scoreboard tid per retire port. Under per-hart
    // commit heads the committed slot need not be the ring head, so frees
    // are keyed by tid, not by head position.
    input  logic [NR_RETIRE-1:0][TID_W-1:0]        retire_tid_i
);

  // A136: the head re-anchor searches the post-free valid vector in
  // absolute slot order (two parallel-prefix find-firsts split at the
  // registered head) instead of rotating it by the head first; the head
  // becomes the found slot, not head + steps. hyp8: the same find is done
  // in two steps across a cycle boundary -- per-quarter lowest-set
  // registered, quarter candidates merged next cycle.

  typedef struct packed {
    logic             valid;
    logic             complete;
    logic             exc;
    logic [TID_W-1:0] tid;
    entry_t           e;
  } rob_slot_t;

  rob_slot_t [ROB_ENTRIES-1:0] rob_q, rob_d;
  logic [ROB_W-1:0] head_q, head_d, tail_q, tail_d;
  logic [ROB_W:0]   count_q, count_d;
  // Free-by-tid hit vectors per retire port and the head re-anchor scratch
  // (driven only in the always_comb below; module-scope so every frontend
  // scopes them the same way).
  logic [NR_RETIRE-1:0][ROB_ENTRIES-1:0] free_hit;
  logic [ROB_ENTRIES-1:0] anchor_stop;
  // hyp8: quartered stage-1 candidates (one lowest-set one-hot per quarter)
  localparam int unsigned NQ = 4;
  localparam int unsigned QW = (ROB_ENTRIES + NQ - 1) / NQ;
  logic [NQ-1:0][ROB_ENTRIES-1:0] qstop_d, qstop_q;

  // Lowest set bit as a log-depth prefix OR (no carry chain). Exact for any
  // width: a bit is the lowest set bit iff it is set and no lower bit is.
  function automatic logic [ROB_ENTRIES-1:0] lowest_set(input logic [ROB_ENTRIES-1:0] x);
    logic [ROB_ENTRIES-1:0] below;
    below = x << 1;
    for (int unsigned l = 1; l < ROB_ENTRIES; l = l << 1) below = below | (below << l);
    return x & ~below;
  endfunction

  assign full_o  = (count_q > ROB_ENTRIES[ROB_W:0] - NR_ALLOC[ROB_W:0]);
  assign empty_o = (count_q == '0);

  // Branchless popcount for alloc & retire + single net count update
  // (replaces $countones + serial count_d add/sub chain that billed 27.15 FO4).
  logic [NR_ALLOC-1:0]  alloc_fire_w;
  logic [NR_RETIRE-1:0] ret_fire_w;
  logic [ROB_W:0]       alloc_cnt_w, ret_cnt_w;
  for (genvar a = 0; a < NR_ALLOC; a++) begin : gen_af
    assign alloc_fire_w[a] = alloc_valid_i[a] && !full_o;
    assign alloc_id_o[a]   = alloc_fire_w[a] ? (tail_q + ROB_W'(a)) : '0;
  end
  for (genvar r = 0; r < NR_RETIRE; r++) begin : gen_rf
    logic [ROB_W-1:0] rhid;
    assign rhid              = head_q + ROB_W'(r);
    assign retire_valid_o[r] = rob_q[rhid].valid && rob_q[rhid].complete;
    assign retire_entry_o[r] = rob_q[rhid].e;
    assign retire_id_o[r]    = rhid;
`ifdef G6LC_MUT_ROB_POSITIONAL_FREE
    assign ret_fire_w[r]     = retire_ack_i[r] && rob_q[rhid].valid && rob_q[rhid].complete;
`else
    assign ret_fire_w[r]     = |free_hit[r];
`endif
  end
  assign alloc_cnt_w = (ROB_W+1)'($countones(alloc_fire_w));
  assign ret_cnt_w   = (ROB_W+1)'($countones(ret_fire_w));
  assign tail_d  = flush_i ? '0 : (tail_q + alloc_cnt_w[ROB_W-1:0]);
  assign count_d = flush_i ? '0 : (count_q + alloc_cnt_w - ret_cnt_w);
`ifdef G6LC_MUT_ROB_POSITIONAL_FREE
  always_comb begin
    for (int unsigned r = 0; r < NR_RETIRE; r++) begin
      if (ret_fire_w[r]) rob_d[head_q + ROB_W'(r)].valid = 1'b0;
    end
  end
`endif

  // Constant-index next state. Alloc, complete, cancel, free, flush keep
  // the old priority (later steps win) without a variable rob_d[idx] write.
  for (genvar s = 0; s < ROB_ENTRIES; s++) begin : gen_slot
    logic [NR_RETIRE-1:0] claimed;
    logic [NR_ALLOC-1:0] ahit;
    logic [NR_COMPLETE-1:0] whit;
    logic any_a, any_w, slot_free;
    logic [ROB_W-1:0] a_pick;
    logic             c_exc;
    logic             do_alloc;
    logic [TID_W-1:0] tid_nx;
    logic             vld_nx, cmp_nx;
    for (genvar r = 0; r < NR_RETIRE; r++) begin : gen_fr
      if (r == 0) begin : gen_r0
        assign claimed[r] = 1'b0;
      end else begin : gen_rn
        assign claimed[r] = claimed[r-1] | free_hit[r-1][s];
      end
      assign free_hit[r][s] = retire_ack_i[r] && rob_q[s].valid &&
                              (rob_q[s].tid == retire_tid_i[r]) && !claimed[r];
    end
    logic [NR_RETIRE-1:0] hit_col;
    for (genvar r = 0; r < NR_RETIRE; r++) begin : gen_col
      assign hit_col[r] = free_hit[r][s];
    end
    assign slot_free = |hit_col;
    // Direct per-bit one-hot OR gather for alloc_tid_i/alloc_entry_i/c_exc + inline lowest_set (<15 FO4 vs 24.4 FO4!)
    for (genvar a = 0; a < NR_ALLOC; a++) begin : gen_ah
      assign ahit[a] = alloc_valid_i[a] && !full_o &&
                       ((tail_q + ROB_W'(a)) == ROB_W'(s));
    end
    for (genvar ab = 0; ab < ROB_W; ab++) begin : gen_apick_b
      wire [NR_ALLOC-1:0] acol;
      for (genvar a = 0; a < NR_ALLOC; a++) begin : gen_a
        assign acol[a] = (((a >> ab) & 1) == 1) ? ahit[a] : 1'b0;
      end
      assign a_pick[ab] = |acol;
    end
    assign any_a = |ahit;

    for (genvar w = 0; w < NR_COMPLETE; w++) begin : gen_wh
      assign whit[w] = complete_valid_i[w] && rob_q[s].valid && !rob_q[s].complete &&
                       (rob_q[s].tid == complete_tid_i[w]);
    end
    wire [NR_COMPLETE-1:0] cexc_col = whit & complete_exc_i;
    assign c_exc = |cexc_col;
    assign any_w = |whit;

    wire do_alloc_w = (|ahit) & ~flush_i;
    assign do_alloc = do_alloc_w;

    wire [TID_W-1:0] atid_sel;
    for (genvar tb = 0; tb < TID_W; tb++) begin : gen_atid_b
      wire [NR_ALLOC-1:0] tcol;
      for (genvar a = 0; a < NR_ALLOC; a++) begin : gen_a
        assign tcol[a] = ahit[a] & alloc_tid_i[a][tb];
      end
      assign atid_sel[tb] = |tcol;
    end
    localparam int unsigned ROB_E_BITS = $bits(rob_q[0].e);
    wire [ROB_E_BITS-1:0] aent_sel;
    for (genvar eb = 0; eb < ROB_E_BITS; eb++) begin : gen_aent_b
      wire [NR_ALLOC-1:0] ecol;
      for (genvar a = 0; a < NR_ALLOC; a++) begin : gen_a
        wire [ROB_E_BITS-1:0] ae_b = alloc_entry_i[a];
        assign ecol[a] = ahit[a] & ae_b[eb];
      end
      assign aent_sel[eb] = |ecol;
    end
    assign tid_nx = do_alloc_w ? atid_sel : rob_q[s].tid;

    logic held_kill, alloc_kill;
    logic [NR_ALLOC-1:0] alloc_kill_oh;
    assign held_kill = cancelled_mask_i[rob_q[s].tid];
    for (genvar a = 0; a < NR_ALLOC; a++) begin : gen_ak
      assign alloc_kill_oh[a] = ahit[a] && cancelled_mask_i[alloc_tid_i[a]];
    end
    assign alloc_kill = |alloc_kill_oh;
    wire vld_nx_w = flush_i ? 1'b0 : (slot_free ? 1'b0 : (do_alloc_w ? 1'b1 : rob_q[s].valid));
    wire cmp_nx_w = flush_i ? 1'b0 :
                    ((vld_nx_w && (do_alloc_w ? (|alloc_kill_oh) : held_kill)) || (|whit)) ? 1'b1 :
                    (do_alloc_w ? 1'b0 : rob_q[s].complete);
    assign vld_nx       = vld_nx_w;
    assign cmp_nx       = cmp_nx_w;
    assign rob_d[s].valid = vld_nx_w;
//pragma translate_off
    int unsigned  t2_rob_pick_n = 0;
    logic [ROB_W-1:0] ref_pick;
    logic             ref_exc;
    always_ff @(posedge clk_i) begin
      if (rst_ni) begin
        t2_rob_pick_n <= t2_rob_pick_n + 1;
        ref_pick = '0;
        ref_exc  = '0;
        for (int unsigned a = 0; a < NR_ALLOC; a++)
          if (ahit[a]) ref_pick = ROB_W'(a);
        for (int unsigned w = 0; w < NR_COMPLETE; w++)
          if (whit[w]) ref_exc = complete_exc_i[w];
        g6lc_t2_rob_pick_eq: assert (
          (a_pick === ref_pick) && (c_exc === ref_exc) &&
          (any_a === |ahit)      && (any_w === |whit))
          else $error("g6lc_rob: equiv pick slot=%0d", s);
      end
    end
    final begin
      if ($test$plusargs("equiv_report"))
        $display("[equiv] g6lc_rob pick[%0d]: checked=%0d", s, t2_rob_pick_n);
    end
//pragma translate_on
    assign rob_d[s].complete = cmp_nx_w;
    assign rob_d[s].exc      = flush_i ? 1'b0 : ((|whit) ? (|cexc_col) : (do_alloc_w ? 1'b0 : rob_q[s].exc));
    assign rob_d[s].tid      = flush_i ? '0 : tid_nx;
    assign rob_d[s].e        = flush_i ? '0 : (do_alloc_w ? aent_sel : rob_q[s].e);
  end

  for (genvar j = 0; j < ROB_ENTRIES; j++) begin : gen_anchor
    assign anchor_stop[j] = rob_d[j].valid || (ROB_W'(j) == tail_d);
  end
  // Inline 2-level lowest-set inside each QW=32 quarter replaces lowest_set FunctionTiming (<14 FO4!)
  for (genvar q = 0; q < NQ; q++) begin : gen_qstop
    wire [QW-1:0] qv, qoh;
    for (genvar k = 0; k < QW; k++) begin : gen_qk
      assign qv[k] = anchor_stop[q * QW + k];
      if (k == 0) begin : gen_0
        assign qoh[0] = qv[0];
      end else begin : gen_n
        localparam int unsigned KB = k / 8;
        localparam int unsigned KR = k % 8;
        localparam int unsigned KB_HI = (KB > 0) ? (KB * 8 - 1) : 0;
        localparam int unsigned KR_HI = (KR > 0) ? (k - 1) : (KB * 8);
        wire p_blk = (KB == 0) ? 1'b0 : (|qv[KB_HI:0]);
        wire p_rem = (KR == 0) ? 1'b0 : (|qv[KR_HI:KB*8]);
        assign qoh[k] = qv[k] & ~(p_blk | p_rem);
      end
    end
    for (genvar j = 0; j < ROB_ENTRIES; j++) begin : gen_qout
      if ((j >= q * QW) && (j < (q + 1) * QW)) begin : gen_in
        assign qstop_d[q][j] = flush_i ? 1'b0 : qoh[j - q * QW];
      end else begin : gen_out
        assign qstop_d[q][j] = 1'b0;
      end
    end
  end

  logic [NQ-1:0] cand_v, cand_ge, lo_oh, ge_oh;
  logic [NQ-1:0][ROB_W-1:0] qidx;
  logic have_ge;
  logic [ROB_W-1:0] sel_ge, sel_lo;
  for (genvar q = 0; q < NQ; q++) begin : gen_qidx
    for (genvar jb = 0; jb < ROB_W; jb++) begin : gen_jb
      wire [ROB_ENTRIES-1:0] jcol;
      for (genvar j = 0; j < ROB_ENTRIES; j++) begin : gen_j
        assign jcol[j] = (((j >> jb) & 1) == 1) ? qstop_q[q][j] : 1'b0;
      end
      assign qidx[q][jb] = |jcol;
    end
    assign cand_v[q]  = |qstop_q[q];
    assign cand_ge[q] = cand_v[q] && (qidx[q] >= head_q);
    if (q == 0) begin : gen_oh0
      assign lo_oh[q] = cand_v[q];
      assign ge_oh[q] = cand_ge[q];
    end else begin : gen_ohn
      assign lo_oh[q] = cand_v[q] && !(|cand_v[q-1:0]);
      assign ge_oh[q] = cand_ge[q] && !(|cand_ge[q-1:0]);
    end
  end
  assign have_ge = |cand_ge;
  always_comb begin
    sel_ge = '0;
    sel_lo = '0;
    for (int unsigned q = 0; q < NQ; q++) begin
      if (ge_oh[q]) sel_ge = qidx[q];
      if (lo_oh[q]) sel_lo = qidx[q];
    end
  end
  // rfix131a robfast: speculative increment fast path. During a cycle
  // where retirement fires, ret_cnt_w is combinationally known and the head
  // must advance past exactly the retired slots -- correct by construction
  // of in-order retire, no re-anchor latency. The registered 2-step
  // re-anchor remains for the no-retire cycles (cancel/flush recovery and
  // dead-slot correction). Without this path every retirement event cost a
  // following bubble cycle: the registered candidates lag one cycle, the
  // head stayed on the freed slot for a cycle, and sustained retire rate
  // capped far below the NR_RETIRE width (measured: aluunroll ipc 0.538
  // ceiling region with execution-side costs already minimized).
  // rfix131a poshead: the fast path may only engage for acks that are
  // verifiably positional -- channel r freeing exactly the entry at head+r.
  // Non-positional matches (cancel-drop holes, flush-boundary aliases) make
  // ret_cnt_w over-count the positional advance: head walked off the live
  // ring while count_q stayed correct (mc_l3_stride_scan abort at cyc 287235,
  // zero count_sync fires). Positional-prefix counting keeps the fast path
  // exact; anything uncertain falls back to the sound hole-aware re-anchor,
  // which corrects drift inside the head-stop tolerance window.
  // Direct positional head match avoids indexing 32-bit free_hit[r][head_q + r]
  // (ret_fire_w[r] && free_hit[r][idx] === free_hit[r][idx] by construction).
  logic [NR_RETIRE-1:0] posfire_w, pos_pref;
  for (genvar r = 0; r < NR_RETIRE; r++) begin : gen_posfire
    logic [ROB_W-1:0] rhid_p;
    logic [r:0]       dup_prev;
    assign rhid_p = head_q + ROB_W'(r);
    assign dup_prev[0] = 1'b0;
    for (genvar q = 0; q < r; q++) begin : gen_dp
      assign dup_prev[q+1] = retire_ack_i[q] && (retire_tid_i[q] == retire_tid_i[r]);
    end
    assign posfire_w[r] = retire_ack_i[r] && rob_q[rhid_p].valid &&
                          (rob_q[rhid_p].tid == retire_tid_i[r]) && !(|dup_prev);
    if (r == 0) assign pos_pref[0] = posfire_w[0];
    else        assign pos_pref[r] = pos_pref[r-1] & posfire_w[r];
  end

  // Precompute candidate head_q + (r+1) increments off registered head_q.
  logic [NR_RETIRE-1:0][ROB_W-1:0] head_step_cand, head_step_term;
  logic [NR_RETIRE-1:0]            pos_win;
  for (genvar r = 0; r < NR_RETIRE; r++) begin : gen_hstep
    assign head_step_cand[r] = head_q + ROB_W'(r + 1);
    if (r == NR_RETIRE - 1) assign pos_win[r] = pos_pref[r];
    else                    assign pos_win[r] = pos_pref[r] & ~pos_pref[r+1];
    assign head_step_term[r] = {ROB_W{pos_win[r]}} & head_step_cand[r];
  end
  logic [ROB_W-1:0] head_incr;
  always_comb begin
    head_incr = '0;
    for (int unsigned r = 0; r < NR_RETIRE; r++)
      head_incr |= head_step_term[r];
  end
  always_comb begin
    if (flush_i) begin
      head_d = '0;
    end else if (posfire_w[0]) begin
      head_d = head_incr;
    end else begin
      unique case (have_ge)
        1'b1:    head_d = sel_ge;
        default: head_d = sel_lo;
      endcase
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rob_q   <= '0;
      head_q  <= '0;
      tail_q  <= '0;
      count_q <= '0;
      qstop_q <= '0;
    end else begin
      rob_q   <= rob_d;
      head_q  <= head_d;
      tail_q  <= tail_d;
      count_q <= count_d;
      qstop_q <= qstop_d;
    end
  end

//pragma translate_off
  // Every retire ack must find its tid in the ROB — a miss means the free
  // bookkeeping silently dropped a slot (or the ack carries no allocation).
  // Exception: an instruction squashed before OoO dispatch is drained by the
  // scoreboard as a commit-drop whose tid was never allocated into the ROB;
  // cancelled_mask_i marks exactly those tids, so a miss is only legal there.
  for (genvar r = 0; r < NR_RETIRE; r++) begin : gen_retire_hit_chk
    logic rob_retire_hit;
    always_comb begin
      rob_retire_hit = 1'b0;
      for (int unsigned i = 0; i < ROB_ENTRIES; i++)
        if (rob_q[i].valid && (rob_q[i].tid == retire_tid_i[r])) rob_retire_hit = 1'b1;
    end
    assert property (@(posedge clk_i) disable iff (!rst_ni || flush_i)
      retire_ack_i[r] |-> (rob_retire_hit || cancelled_mask_i[retire_tid_i[r]]))
    else $fatal(1, "ROB_RETIRE_TID: retire ack found no matching ROB entry");
  end

  // The head must always rest on a live stop (or tail): the 2-step anchor
  // can point at a slot freed underneath it for one cycle, so the check
  // tolerates that single lag cycle by accepting a slot that is valid in
  // the pre-update view.
  logic [ROB_ENTRIES-1:0] chk_stop;
  always_comb begin
    for (int unsigned j = 0; j < ROB_ENTRIES; j++)
      chk_stop[j] = rob_q[j].valid || (ROB_W'(j) == tail_q);
  end
  // The 2-step anchor derives head_d from the quarter one-hots registered
  // LAST cycle, so a stop freed this cycle legitimately leaves head_q dead
  // for exactly one cycle (the next merge re-anchors past it; retire simply
  // stalls that cycle). Tolerate that single lag cycle by accepting a slot
  // that was a stop in the previous cycle's view.
  logic [ROB_ENTRIES-1:0] chk_stop_q;
  always_ff @(posedge clk_i) begin
    if (!rst_ni || flush_i) chk_stop_q <= '0;
    else                  chk_stop_q <= chk_stop;
  end
  logic [ROB_W:0] nv_popcount;
  always_comb begin
    nv_popcount = '0;
    for (int unsigned j = 0; j < ROB_ENTRIES; j++)
      nv_popcount = nv_popcount + (ROB_W+1)'(rob_q[j].valid);
  end
  always_ff @(posedge clk_i) begin
    if (rst_ni) begin
      for (int unsigned r = 0; r < NR_RETIRE; r++)
        ooo_rob_hit_onehot: assert ($onehot0(free_hit[r]))
          else $error("g6lc_rob: retire tid %0d names %0d entries", retire_tid_i[r], $countones(free_hit[r]));
      if (!flush_i)
        ooo_rob_head_stop: assert (chk_stop[head_q] || chk_stop_q[head_q] || count_q == '0)
          else $error("g6lc_rob: head %0d rests on no live stop", head_q);
      // rfix131a forensic: count_q must exactly track the live valid
      // population. The head-stop invariant fires thousands of cycles after
      // the originating desync; this one fires within one cycle of it.
      if (!flush_i)
        ooo_rob_count_sync: assert (nv_popcount == count_q)
          else $error("g6lc_rob: count %0d desyncs from %0d live valids", count_q, nv_popcount);
    end
  end
  //pragma translate_on
endmodule

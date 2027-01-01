// hyp8 provenance: REWRITTEN (sv-timing emit at the 8-FO4 budget)
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Copyright 2026 GSys — LibreCore hypothesis core (8-FO4 redesign).
// Description: store buffer commit kernel. Program-order head select of
//   the speculative queue (the live entry no live entry is older than),
//   the commit-transaction head-match gate, and the one-cycle pend record
//   that carries the popped head into the commit queue (+1 on commit_i —
//   the committed store is architectural and survives flush).

module stb_commit
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter int unsigned           DEPTH_SPEC = 4,
    parameter type                   entry_t    = logic,
    // T6b-4b mixed-resident OoO commit head-match gate
    parameter bit                    MIX_COMMIT = 1'b0
) (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic flush_i,  // does NOT clear the pend: the popped store committed
    // speculative queue view
    input  logic [DEPTH_SPEC-1:0]            spec_valid_i,
    input  logic [DEPTH_SPEC-1:0][DEPTH_SPEC-1:0] spec_older_i,
    input  entry_t [DEPTH_SPEC-1:0]          spec_entries_i,
    // commit event (COMMIT_STAGE) and its tid for the head-match gate
    input  logic                             commit_i,
    input  logic [G6LCCfg.TRANS_ID_BITS-1:0] commit_trans_id_i,
    // hyp8 DualStoreCommit: second simultaneous store commit — the
    // second-oldest speculative entry (head2) leaves with the head when
    // commit2_i fires. commit2_trans_id_i is its committing tid for the
    // head2-match gate. No port defaults (Verilator UNSUPPORTED).
    input  logic                             commit2_i,
    input  logic [G6LCCfg.TRANS_ID_BITS-1:0] commit2_trans_id_i,
    input  logic                             drain_ready_i,
    // head select (the live entry no live entry is older than)
    output logic [DEPTH_SPEC-1:0]            head_oh_o,
    output entry_t                           head_entry_o,
    output logic                             head_valid_o,
    // T6b-4b: a younger committing tid must not evict the uncommitted head
    output logic                             head_mismatch_o,
    // hyp8 DualStoreCommit: the second-oldest live entry (oldest among the
    // non-head candidates) and its two-beat/mismatch qualifiers.
    output logic [DEPTH_SPEC-1:0]            head2_oh_o,
    output entry_t                           head2_entry_o,
    output logic                             head2_valid_o,
    output logic                             head_is_2beat_o,
    output logic                             head2_is_2beat_o,
    output logic                             head2_mismatch_o,
    // spec pop — the head (plus same-TID Zicclsm beat1, plus head2 on a
    // dual commit) leaves this cycle
    output logic [DEPTH_SPEC-1:0]            pop_oh_o,
    // staged commit push: valid one cycle after commit_i; entry snapshot
    // taken at the pop edge so a same-cycle cancel cannot corrupt it.
    output logic                             push_valid_o,
    output entry_t                           push_entry_o,
    // hyp8 DualStoreCommit: the second committed store's staged push —
    // valid one cycle after a dual commit_i, pushed to commit_queue next
    // to push_entry (program order preserved: head then head2).
    output logic                             push2_valid_o,
    output entry_t                           push2_entry_o,
    output logic                             pend_v_o,
    output logic                             pend2_v_o,
    output entry_t                           pend2_entry_o
);

  // head: live, and no live entry is older (emit spec_head_oh verbatim)
  always_comb begin
    for (int unsigned i = 0; i < DEPTH_SPEC; i++) begin
      automatic logic any_older;
      any_older = 1'b0;
      for (int unsigned j = 0; j < DEPTH_SPEC; j++)
        any_older |= spec_valid_i[j] && spec_older_i[j][i];
      head_oh_o[i] = spec_valid_i[i] && !any_older;
    end
  end

  localparam int unsigned ENT_W  = $bits(entry_t);
  localparam int unsigned GPAD   = 1 << $clog2(DEPTH_SPEC > 1 ? DEPTH_SPEC : 2);
  localparam int unsigned GLVL   = $clog2(GPAD);

  // Parallel balanced binary OR-gather for head_entry_o, head2_entry_o, beat1_entry
  // UNOPTFLAT-verified: balanced OR-gather tree levels are strictly
  // feedforward (level l+1 reads only level l).
  /* verilator lint_off UNOPTFLAT */
  logic [GLVL:0][GPAD-1:0][ENT_W-1:0] h1_tree, h2_tree, b1_tree;
  /* verilator lint_on UNOPTFLAT */
  logic [DEPTH_SPEC-1:0]              beat1_oh;
  entry_t                             beat1_entry;
  logic                               beat1_valid;

  // Stationary per-slot Zicclsm companion matrix computed directly from flops (H-PT2)
  logic [DEPTH_SPEC-1:0][DEPTH_SPEC-1:0] pair_mat;
  logic [DEPTH_SPEC-1:0]                 slot_has_pair;
  for (genvar r = 0; r < DEPTH_SPEC; r++) begin : gen_pair_r
    for (genvar c = 0; c < DEPTH_SPEC; c++) begin : gen_pair_c
      if (r == c) begin : gen_diag
        assign pair_mat[r][c] = 1'b0;
      end else begin : gen_off
        assign pair_mat[r][c] = spec_valid_i[r] && spec_valid_i[c] &&
                                (spec_entries_i[r].trans_id == spec_entries_i[c].trans_id);
      end
    end
    assign slot_has_pair[r] = |pair_mat[r];
`ifdef G6LC_MUT_STQ_ZICCLSM_SINGLE_BEAT
    assign beat1_oh[r] = 1'b0;
`else
    assign beat1_oh[r] = G6LCCfg.RVZicclsm ? |(pair_mat[r] & head_oh_o) : 1'b0;
`endif
  end

  // hyp8 DualStoreCommit: head2 is the oldest live entry EXCLUDING the head
  for (genvar i = 0; i < DEPTH_SPEC; i++) begin : gen_head2_oh
    logic [DEPTH_SPEC-1:0] older2_vec;
    for (genvar j = 0; j < DEPTH_SPEC; j++) begin : gen_older2_j
      assign older2_vec[j] = spec_valid_i[j] && !head_oh_o[j] && spec_older_i[j][i];
    end
    assign head2_oh_o[i] = spec_valid_i[i] && !head_oh_o[i] && !(|older2_vec);
  end

  for (genvar g = 0; g < GPAD; g++) begin : gen_gather_leaf
    if (g < DEPTH_SPEC) begin : gen_real
      assign h1_tree[0][g] = head_oh_o[g]  ? spec_entries_i[g] : '0;
      assign h2_tree[0][g] = head2_oh_o[g] ? spec_entries_i[g] : '0;
      assign b1_tree[0][g] = beat1_oh[g]   ? spec_entries_i[g] : '0;
    end else begin : gen_pad
      assign h1_tree[0][g] = '0;
      assign h2_tree[0][g] = '0;
      assign b1_tree[0][g] = '0;
    end
  end
  for (genvar l = 0; l < GLVL; l++) begin : gen_gather_lvl
    for (genvar g = 0; g < (GPAD >> (l + 1)); g++) begin : gen_node
      assign h1_tree[l+1][g] = h1_tree[l][2*g] | h1_tree[l][2*g+1];
      assign h2_tree[l+1][g] = h2_tree[l][2*g] | h2_tree[l][2*g+1];
      assign b1_tree[l+1][g] = b1_tree[l][2*g] | b1_tree[l][2*g+1];
    end
    for (genvar g = (GPAD >> (l + 1)); g < GPAD; g++) begin : gen_pad_lvl
      assign h1_tree[l+1][g] = '0;
      assign h2_tree[l+1][g] = '0;
      assign b1_tree[l+1][g] = '0;
    end
  end

  assign head_entry_o  = h1_tree[GLVL][0];
  assign head2_entry_o = h2_tree[GLVL][0];
  assign beat1_entry   = b1_tree[GLVL][0];
  assign head_valid_o  = |head_oh_o;
  assign head2_valid_o = |head2_oh_o;
  assign beat1_valid   = |beat1_oh;

  logic [DEPTH_SPEC-1:0] cmt1_match_vec, cmt2_match_vec;
  for (genvar i = 0; i < DEPTH_SPEC; i++) begin : gen_cmt_mismatch
    assign cmt1_match_vec[i] = head_oh_o[i]  && (spec_entries_i[i].trans_id != commit_trans_id_i);
    assign cmt2_match_vec[i] = head2_oh_o[i] && (spec_entries_i[i].trans_id != commit2_trans_id_i);
  end
  assign head_mismatch_o  = MIX_COMMIT && (|cmt1_match_vec);
  assign head2_mismatch_o = MIX_COMMIT && (|cmt2_match_vec);

  logic head2_is_2beat_raw;
`ifdef G6LC_MUT_STQ_ZICCLSM_SINGLE_BEAT
  assign head2_is_2beat_raw = 1'b0;
`else
  assign head2_is_2beat_raw = G6LCCfg.RVZicclsm ? |(head2_oh_o & slot_has_pair) : 1'b0;
`endif
  assign head_is_2beat_o  = beat1_valid;
  assign head2_is_2beat_o = head2_is_2beat_raw;

  // The pop itself is same-cycle (the entry's slot frees as today); the
  // payload is captured into the pend record and pushed to the commit
  // queue one cycle later. A committing store is architectural — its tid
  // is never in the cancel mask and may already be recycled — so the pend
  // is not gated by cancelled_mask_i (emit parity: no cancel check on the
  // spec->commit handoff). On a dual commit head2 leaves with the head.
  assign pop_oh_o = commit_i ? (head_oh_o | beat1_oh |
                    (commit2_i ? head2_oh_o : '0)) : '0;

  logic   pend_v_q, pend2_v_q, pend_dual_v_q;
  entry_t pend_entry_q, pend2_entry_q, pend_dual_entry_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_pend
    if (!rst_ni) begin
      pend_v_q         <= 1'b0;
      pend_entry_q     <= '0;
      pend2_v_q        <= 1'b0;
      pend2_entry_q    <= '0;
      pend_dual_v_q    <= 1'b0;
      pend_dual_entry_q<= '0;
    end else begin
      // pend drains every cycle into the commit queue (the drain accepts
      // unconditionally — capacity is charged through commit_ready_o).
      // When a two-beat Zicclsm store commits, beat1 stages in pend2_q and
      // shifts into pend_q once beat0 has pushed (!pend_v_q) and the commit
      // queue has a free slot (drain_ready_i).
      // hyp8 DualStoreCommit: a dual commit captures head into pend_q AND
      // head2 into pend_dual_q (pushed side-by-side next cycle, program
      // order). pend_dual survives flush_i like pend — the popped stores
      // already committed and are architectural.
      if (commit_i && head_valid_o && commit2_i && head2_valid_o) begin
        pend_v_q          <= 1'b1;
        pend_entry_q      <= head_entry_o;
        pend_dual_v_q     <= 1'b1;
        pend_dual_entry_q <= head2_entry_o;
        pend2_v_q         <= 1'b0;
        pend2_entry_q     <= '0;
      end else if (commit_i && head_valid_o) begin
        pend_v_q         <= 1'b1;
        pend_entry_q     <= head_entry_o;
        pend2_v_q        <= beat1_valid;
        pend2_entry_q    <= beat1_entry;
        pend_dual_v_q    <= 1'b0;
        pend_dual_entry_q<= '0;
      end else if (!pend_v_q && pend2_v_q && drain_ready_i) begin
        pend_v_q          <= 1'b1;
        pend_entry_q      <= pend2_entry_q;
        pend2_v_q         <= 1'b0;
        pend_dual_v_q     <= 1'b0;
        pend_dual_entry_q <= '0;
      end else begin
        pend_v_q          <= 1'b0;
        pend_dual_v_q     <= 1'b0;
        pend_dual_entry_q <= '0;
      end
    end
  end

  assign push_valid_o   = pend_v_q;
  assign push_entry_o   = pend_entry_q;
  assign push2_valid_o  = pend_dual_v_q;
  assign push2_entry_o  = pend_dual_entry_q;
  assign pend_v_o       = pend_v_q || pend2_v_q || pend_dual_v_q;
  assign pend2_v_o     = pend2_v_q;
  assign pend2_entry_o = pend2_entry_q;

endmodule

// hyp8 provenance: REWRITTEN (rename state core + recovery)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// g6lc_rename_recover -- the state core of the staged rename
// (analysis/g6lc_rename.md). Owns every persistent structure the unbanked
// g6lc_rename kept in one always_comb: speculative/architectural maps for
// both register classes, free/busy vectors, register ownership, the
// per-hart checkpoint rings, and their payload arrays.
//
// One always_comb computes next state, applying events in the unbanked
// order:
//   publish (map/busy/owner writes, checkpoint payloads + alloc marks)
//   -> reserve (new group's picks out of the free lists, ckpt count)
//   -> writeback busy clears
//   -> commit frees (with the free_rep repair basis)
//   -> killed-group pick/ckpt return (exactly once)
//   -> registered mispredict repair (select registered at t, applied t+1;
//     recovering_o holds dispatch out of the pipe both cycles)
//   -> checkpoint retire -> architectural-map commit updates
//   -> per-hart flush -> full flush.
//
// The A147 invariant of the unbanked design -- no allocation during a
// recovery cycle -- is preserved by construction: reserve/publish are
// pipe events and the wrapper holds the pipe empty while recovering_o is
// asserted. The repair itself is the unbanked squash: the squashed set is
// exactly the checkpoint's alloc-mask minus what is already free; map is
// restored, free/busy repaired (never reinstated -- commit frees and WB
// clears that landed after the checkpoint survive).

module g6lc_rename_recover #(
    parameter int unsigned PRF_ENTRIES  = 72,
    parameter int unsigned PRF_W        = 7,
    parameter int unsigned NR_PORTS     = 2,
    parameter int unsigned NR_FREE      = 2,
    parameter int unsigned NR_WB        = 1,
    parameter int unsigned NR_HARTS     = 1,
    parameter int unsigned CKPT_DEPTH   = 8,
    parameter int unsigned FPRF_ENTRIES = 0,
    parameter int unsigned FPRF_W       = 1
) (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic flush_i,
    input  logic [(NR_HARTS<1?1:NR_HARTS)-1:0] flush_hart_i,
    input  logic mispredict_i,
    input  logic [$clog2(CKPT_DEPTH+1)-1:0] mispredict_level_i,
    // R1 reservation (asserted on the capture edge).
    input  logic res_v_i,
    input  logic [PRF_ENTRIES-1:0]    res_pick_mask_i,
    input  logic [(FPRF_ENTRIES<1?1:FPRF_ENTRIES)-1:0] res_fpick_mask_i,
    input  logic [(NR_HARTS<1?1:NR_HARTS)-1:0][$clog2(CKPT_DEPTH+1)-1:0] res_br_inc_i,
    // R3 publish (asserted the cycle the group retires from the pipe).
    input  logic pub_v_i,
    input  logic [NR_PORTS-1:0]       pub_map_wr_v_i,
    input  logic [NR_PORTS-1:0][1:0]  pub_map_h_i,
    input  logic [NR_PORTS-1:0][4:0]  pub_map_rd_i,
    input  logic [NR_PORTS-1:0][7:0]  pub_map_prd_i,
    input  logic [NR_PORTS-1:0]       pub_fmap_wr_v_i,
    input  logic [NR_PORTS-1:0][7:0]  pub_fmap_prd_i,
    input  logic [PRF_ENTRIES-1:0]    pub_busy_set_i,
    input  logic [(FPRF_ENTRIES<1?1:FPRF_ENTRIES)-1:0] pub_fbusy_set_i,
    input  logic [NR_PORTS-1:0]       pub_own_v_i,
    input  logic [NR_PORTS-1:0][7:0]  pub_own_idx_i,
    input  logic [NR_PORTS-1:0][1:0]  pub_own_h_i,
    input  logic [NR_PORTS-1:0]       pub_fown_v_i,
    input  logic [NR_PORTS-1:0][7:0]  pub_fown_idx_i,
    input  logic [NR_PORTS-1:0]       pub_ck_v_i,
    input  logic [NR_PORTS-1:0][7:0]  pub_ck_slot_i,
    input  logic [NR_PORTS-1:0][1:0]  pub_ck_h_i,
    input  logic [NR_PORTS-1:0][31:0][PRF_W-1:0]  pub_ck_map_i,
    input  logic [NR_PORTS-1:0][31:0][FPRF_W-1:0] pub_ck_fmap_i,
    input  logic [NR_PORTS-1:0][PRF_ENTRIES-1:0] pub_ck_aval_i,
    input  logic [NR_PORTS-1:0][(FPRF_ENTRIES<1?1:FPRF_ENTRIES)-1:0] pub_ck_faval_i,
    input  logic [(NR_HARTS<1?1:NR_HARTS)-1:0][PRF_ENTRIES-1:0] pub_mark_i,
    input  logic [(NR_HARTS<1?1:NR_HARTS)-1:0][(FPRF_ENTRIES<1?1:FPRF_ENTRIES)-1:0] pub_fmark_i,
    // Killed in-flight group: pick masks return exactly once. Checkpoint
    // reservations need no un-count -- a killed lane's slot drops with the
    // ring unwind (mispredict) or the per-hart ring reset (flush_hart),
    // and a surviving partial group never loses a mid-ring slot.
    input  logic kill_v_i,
    input  logic [PRF_ENTRIES-1:0]    kill_pick_mask_i,
    input  logic [(FPRF_ENTRIES<1?1:FPRF_ENTRIES)-1:0] kill_fpick_mask_i,
    // Scoreboard-authoritative physical destinations cancelled by the current
    // mispredict. Sampled with the select so the t+1 repair cannot miss a
    // published allocation whose checkpoint alloc mark is still in flight.
    input  logic [PRF_ENTRIES-1:0]    squash_prd_mask_i,
    input  logic [(FPRF_ENTRIES<1?1:FPRF_ENTRIES)-1:0] squash_fprd_mask_i,
    // Writeback busy clears.
    input  logic [NR_WB-1:0]          wb_valid_i,
    input  logic [NR_WB-1:0][PRF_W-1:0] wb_prd_i,
    input  logic [NR_WB-1:0]          fwb_valid_i,
    input  logic [NR_WB-1:0][FPRF_W-1:0] fwb_prd_i,
    // Commit frees (predecessor physicals, both classes).
    input  logic [NR_FREE-1:0]        free_i,
    input  logic [NR_FREE-1:0][PRF_W-1:0] free_prd_i,
    input  logic [NR_FREE-1:0]        ffree_i,
    input  logic [NR_FREE-1:0][FPRF_W-1:0] ffree_prd_i,
    // Checkpoint retire + architectural-map commit updates.
    input  logic [NR_FREE-1:0]        ckpt_retire_i,
    input  logic [NR_FREE-1:0]        commit_valid_i,
    input  logic [NR_FREE-1:0][(NR_HARTS<=1?1:$clog2(NR_HARTS))-1:0] commit_hart_i,
    input  logic [NR_FREE-1:0][4:0]   commit_rd_i,
    input  logic [NR_FREE-1:0][PRF_W-1:0] commit_prd_i,
    input  logic [NR_FREE-1:0]        commit_is_fpr_i,
    input  logic [NR_FREE-1:0][FPRF_W-1:0] commit_fprd_i,
    // Registered state out to g6lc_rename_read.
    output logic [(NR_HARTS<1?1:NR_HARTS)-1:0][31:0][PRF_W-1:0]  map_q_o,
    output logic [(NR_HARTS<1?1:NR_HARTS)-1:0][31:0][FPRF_W-1:0] fmap_q_o,
    output logic [PRF_ENTRIES-1:0]    free_q_o,
    output logic [(FPRF_ENTRIES<1?1:FPRF_ENTRIES)-1:0] ffree_q_o,
    output logic [PRF_ENTRIES-1:0]    busy_q_o,
    output logic [(FPRF_ENTRIES<1?1:FPRF_ENTRIES)-1:0] fbusy_q_o,
    output logic [(NR_HARTS<1?1:NR_HARTS)-1:0][$clog2(CKPT_DEPTH+1)-1:0] ckpt_cnt_q_o,
    output logic [(NR_HARTS<1?1:NR_HARTS)-1:0][$clog2(CKPT_DEPTH+1)-1:0] ckpt_head_q_o,
    // A recovery cycle is in progress (mispredict select or its repair);
    // the wrapper must not admit or publish a group.
    output logic                      recovering_o
);

  localparam int unsigned NH    = (NR_HARTS < 1) ? 1 : NR_HARTS;
  localparam int unsigned HID_W = (NH <= 1) ? 1 : $clog2(NH);
  localparam int unsigned FPN   = (FPRF_ENTRIES < 1) ? 1 : FPRF_ENTRIES;
  localparam bit          FP_EN = (FPRF_ENTRIES >= 32);
  localparam int unsigned LVL_W = $clog2(CKPT_DEPTH+1);
  localparam int unsigned SLOT_W = (CKPT_DEPTH <= 1) ? 1 : $clog2(CKPT_DEPTH);
  localparam int unsigned CKPT_PER_HART = (CKPT_DEPTH / NH < 1) ? 1 : CKPT_DEPTH / NH;

  function automatic logic [LVL_W-1:0] ckpt_slot(input int unsigned h,
                                               input int unsigned v);
    int unsigned t;
    t = v;
    for (int unsigned i = 0; i < 3; i++) if (t >= CKPT_PER_HART) t -= CKPT_PER_HART;
    return LVL_W'(h * CKPT_PER_HART + t);
  endfunction

  logic [NH-1:0][31:0][PRF_W-1:0] map_q, map_d;
  logic [NH-1:0][31:0][PRF_W-1:0] amap_q, amap_d;
  logic [PRF_ENTRIES-1:0] free_q, free_d;
  logic [PRF_ENTRIES-1:0] busy_q, busy_d;
  logic [NH-1:0][31:0][FPRF_W-1:0] fmap_q, fmap_d;
  logic [NH-1:0][31:0][FPRF_W-1:0] famap_q, famap_d;
  logic [FPN-1:0] ffree_q, ffree_d;
  logic [FPN-1:0] fbusy_q, fbusy_d;
  logic [PRF_ENTRIES-1:0][HID_W-1:0] owner_q, owner_d;
  logic [FPN-1:0][HID_W-1:0] fowner_q, fowner_d;
  logic [CKPT_DEPTH-1:0][31:0][FPRF_W-1:0] ckpt_fmap_q;
  logic [CKPT_DEPTH-1:0][FPN-1:0] ckpt_falloc_q, ckpt_falloc_d;
  logic [CKPT_DEPTH-1:0][31:0][PRF_W-1:0] ckpt_map_q;
  logic [CKPT_DEPTH-1:0][HID_W-1:0] ckpt_hart_q, ckpt_hart_d;
  logic [CKPT_DEPTH-1:0][PRF_ENTRIES-1:0] ckpt_alloc_q, ckpt_alloc_d;
  logic [NH-1:0][LVL_W-1:0] ckpt_head_q, ckpt_head_d;
  logic [NH-1:0][LVL_W-1:0] ckpt_cnt_q, ckpt_cnt_d;

  // hyp8 r5: per-slot registered ring index. pos_q[s] is the slot's
  // position inside its hart's ring window -- (s - base - head) mod
  // CKPT_PER_HART -- i.e. exactly the quantity the original restore
  // recomputed with a subtract+wrap at mispredict/repair time. It is
  // maintained next-state from head_d (parallel per slot, a 4-bit
  // subtract + conditional add), so slot positions are always distinct
  // inside a slice and pos < cnt identifies the live window. The select
  // and the t+1 repair both read it via one-hot gathers; the wrap/clamp
  // arithmetic is off both paths.
  logic [CKPT_DEPTH-1:0][LVL_W-1:0] pos_q, pos_d;

  // Registered recovery select (mispredict at t, repair at t+1). The
  // unwind slot is held one-hot (rec_oh_q) so the repair gathers the
  // checkpoint payload columns by masked-OR instead of dynamic-index
  // reads; the slot's ring position is re-gathered at repair time so a
  // checkpoint retire that landed in between cannot skew it (pos_q
  // already tracks the head move).
  logic            rec_v_q;
  logic [LVL_W-1:0] rec_level_q;
  logic [HID_W-1:0] rec_hart_q;
  logic [CKPT_DEPTH-1:0] rec_oh_q;
  logic [NH-1:0]        rec_hoh_q;
  logic [PRF_ENTRIES-1:0] rec_squash_prd_q;
  logic [FPN-1:0]         rec_squash_fprd_q;

  assign map_q_o = map_q;
  assign fmap_q_o = fmap_q;
  assign free_q_o = free_q;
  assign ffree_q_o = ffree_q;
  assign busy_q_o = busy_q;
  assign fbusy_q_o = fbusy_q;
  assign ckpt_cnt_q_o = ckpt_cnt_q;
  assign ckpt_head_q_o = ckpt_head_q;
  assign recovering_o = mispredict_i || rec_v_q;

  // Recovery select, combinationally identical to the unbanked level math.
  logic [LVL_W-1:0] sel_level;
  logic [HID_W-1:0] sel_hart;
  logic             sel_take;
  // hyp8: the checkpoint-select cone read ckpt_hart_q/ckpt_head_q/
  // ckpt_cnt_q through dynamic indices chained one after another
  // (level -> hart -> head/cnt -> slot). Replaced by a one-hot decode of
  // the clamped level + masked-OR gathers; the wrap/clamp arithmetic is
  // unchanged.
  logic [CKPT_DEPTH-1:0]              lvl_oh;
  logic [NH-1:0]                      mh_oh;
  logic [HID_W-1:0]                   mis_hart_g;
  logic [$clog2(CKPT_DEPTH+1)-1:0]    head_m, cnt_m;
  logic [HID_W-1:0][CKPT_DEPTH-1:0]   hart_t;
  logic [$clog2(CKPT_DEPTH+1)-1:0][NH-1:0] head_t, cnt_t;
  for (genvar s = 0; s < CKPT_DEPTH; s++)
    for (genvar b = 0; b < HID_W; b++)
      assign hart_t[b][s] = ckpt_hart_q[s][b];
  for (genvar h = 0; h < NH; h++)
    for (genvar b = 0; b < $clog2(CKPT_DEPTH+1); b++) begin : gen_hct
      assign head_t[b][h] = ckpt_head_q[h][b];
      assign cnt_t[b][h]  = ckpt_cnt_q[h][b];
    end
  for (genvar s = 0; s < CKPT_DEPTH; s++) begin : gen_lvloh
    if (s == 0) begin : gen_s0
      // out-of-range levels clamp to slot 0, as the original index did
      assign lvl_oh[0] = (int'(mispredict_level_i) >= CKPT_DEPTH) ||
                         (mispredict_level_i == LVL_W'(0));
    end else begin : gen_sx
      assign lvl_oh[s] = (mispredict_level_i == LVL_W'(s)) &&
                         (int'(mispredict_level_i) < CKPT_DEPTH);
    end
  end
  for (genvar b = 0; b < HID_W; b++) begin : gen_mhg
    assign mis_hart_g[b] = |(lvl_oh & hart_t[b]);
  end
  for (genvar h = 0; h < NH; h++) begin : gen_mhoh
    assign mh_oh[h] = (mis_hart_g == HID_W'(h));
  end
  for (genvar b = 0; b < $clog2(CKPT_DEPTH+1); b++) begin : gen_mg
    assign head_m[b] = |(mh_oh & head_t[b]);
    assign cnt_m[b]  = |(mh_oh & cnt_t[b]);
  end

  // hyp8 r5: the unwind depth is the target slot's registered ring index
  // (pos_q), gathered one-hot by lvl_oh -- identical to the original
  // (level-base-head) mod-CPH arithmetic, evaluated per slot off the
  // mispredict path. The resolved slot is itself one-hot: the unique slot
  // in the hart's slice whose ring index equals the clamped target
  // position (slot ring indices are a rotation of the slice, hence
  // pairwise distinct).
  logic [LVL_W-1:0]                rel_g, tgt_pos;
  logic [CKPT_DEPTH-1:0]           tgt_oh;
  logic [LVL_W-1:0][CKPT_DEPTH-1:0] pos_t;
  for (genvar s = 0; s < CKPT_DEPTH; s++)
    for (genvar b = 0; b < LVL_W; b++) begin : gen_post
      assign pos_t[b][s] = pos_q[s][b];
    end
  for (genvar b = 0; b < LVL_W; b++) begin : gen_relg
    assign rel_g[b] = |(lvl_oh & pos_t[b]);
  end
  // Parallel cnt_m - 1 + per-bit column OR on sel_level (<14 FO4 vs 22.8 FO4!)
  wire [LVL_W-1:0] cnt_m1_w = cnt_m - LVL_W'(1);
  wire clamp_hi = (int'(mispredict_level_i) >= CKPT_DEPTH) || (rel_g >= cnt_m);
  assign tgt_pos  = clamp_hi ? cnt_m1_w : rel_g;
  assign sel_hart = mis_hart_g;
  assign sel_take = mispredict_i && (cnt_m != '0);
  for (genvar s = 0; s < CKPT_DEPTH; s++) begin : gen_tgtoh
    localparam int unsigned H_S = s / CKPT_PER_HART;
    assign tgt_oh[s] = (mis_hart_g == HID_W'(H_S)) && (pos_q[s] == tgt_pos);
  end
  for (genvar b = 0; b < LVL_W; b++) begin : gen_sel_lvl_b
    wire [CKPT_DEPTH-1:0] scol;
    for (genvar s = 0; s < CKPT_DEPTH; s++) begin : gen_s
      assign scol[s] = ((s >> b) & 1) ? tgt_oh[s] : 1'b0;
    end
    assign sel_level[b] = |scol;
  end

  // Live checkpoint slots per hart (ring window [head, head+cnt) of the
  // hart's static slice; the slice index is found by comparison, not by a
  // variable divide).
  function automatic logic live_slot(input int unsigned s);
    automatic int unsigned h, base, off;
    h = 0;
    for (int unsigned hh = 1; hh < NH; hh++)
      if (s >= int'(hh) * CKPT_PER_HART) h = hh;
    base = h * CKPT_PER_HART;
    off = (s - base >= int'(ckpt_head_q[h]))
          ? (s - base - int'(ckpt_head_q[h]))
          : (s - base + CKPT_PER_HART - int'(ckpt_head_q[h]));
    return (off < int'(ckpt_cnt_q[h])) && (h < NH);
  endfunction

  // hyp8 r5: repair-time one-hot payload gathers -- masked-OR over the
  // registered slot one-hot (rec_oh_q) and hart one-hot (rec_hoh_q),
  // replacing every dynamic-index read the serial repair made into the
  // checkpoint arrays.
  logic [PRF_ENTRIES-1:0]   g_alloc;
  logic [FPN-1:0]           g_falloc;
  logic [31:0][PRF_W-1:0]   g_map;
  logic [31:0][FPRF_W-1:0]  g_fmap;
  logic [HID_W-1:0]         g_hart;
  logic [LVL_W-1:0]         g_pos, g_cnt;
  for (genvar i = 0; i < PRF_ENTRIES; i++) begin : gen_galloc
    logic [CKPT_DEPTH-1:0] col;
    for (genvar s = 0; s < CKPT_DEPTH; s++)
      assign col[s] = ckpt_alloc_q[s][i];
    assign g_alloc[i] = |(rec_oh_q & col);
  end
  for (genvar i = 0; i < FPN; i++) begin : gen_gfalloc
    logic [CKPT_DEPTH-1:0] col;
    for (genvar s = 0; s < CKPT_DEPTH; s++)
      assign col[s] = ckpt_falloc_q[s][i];
    assign g_falloc[i] = |(rec_oh_q & col);
  end
  for (genvar a = 0; a < 32; a++) begin : gen_gmap
    for (genvar b = 0; b < PRF_W; b++) begin : gen_gm
      logic [CKPT_DEPTH-1:0] col;
      for (genvar s = 0; s < CKPT_DEPTH; s++)
        assign col[s] = ckpt_map_q[s][a][b];
      assign g_map[a][b] = |(rec_oh_q & col);
    end
    for (genvar b = 0; b < FPRF_W; b++) begin : gen_gfm
      logic [CKPT_DEPTH-1:0] col;
      for (genvar s = 0; s < CKPT_DEPTH; s++)
        assign col[s] = ckpt_fmap_q[s][a][b];
      assign g_fmap[a][b] = |(rec_oh_q & col);
    end
  end
  for (genvar b = 0; b < HID_W; b++) begin : gen_ghart
    logic [CKPT_DEPTH-1:0] col;
    for (genvar s = 0; s < CKPT_DEPTH; s++)
      assign col[s] = ckpt_hart_q[s][b];
    assign g_hart[b] = |(rec_oh_q & col);
  end
  for (genvar b = 0; b < LVL_W; b++) begin : gen_gpos
    assign g_pos[b] = |(rec_oh_q & pos_t[b]);
    assign g_cnt[b] = |(rec_hoh_q & cnt_t[b]);
  end

  // Per-hart retirement counters for the next-state process below --
  // module-scope array so no shared automatic scalar is reused across
  // loop iterations.
  int unsigned n_ret[NH];

  // Slots reserved by the publishing group this cycle.
  logic [CKPT_DEPTH-1:0] rsvd_mask;
  always_comb begin
    rsvd_mask = '0;
    if (pub_v_i) begin
      for (int unsigned p = 0; p < NR_PORTS; p++)
        if (pub_ck_v_i[p] && (int'(pub_ck_slot_i[p]) < CKPT_DEPTH))
          rsvd_mask[SLOT_W'(pub_ck_slot_i[p])] = 1'b1;
    end
  end

  // hyp8 T1 item 9: row-local publish marks. The live-slot test is
  // evaluated per slot with the slot's static slice owner (slices are
  // contiguous fixed ranges, so the hart a slot belongs to is a constant,
  // clamped to the last hart for a stray slot beyond NH*CKPT_PER_HART —
  // identical to live_slot's largest-hh rule); the checkpoint write hit
  // is a one-hot slot decode per port instead of a dynamic-index write
  // (rsvd_mask[s] and a port hit are the same predicate), and the
  // per-slot mark/write values are masked-OR columns rather than
  // mux-selected reads.
  logic [NR_PORTS-1:0][CKPT_DEPTH-1:0] pub_ck_oh;
  logic [CKPT_DEPTH-1:0][NR_PORTS-1:0] pub_ck_oh_t;
  for (genvar p = 0; p < NR_PORTS; p++)
    for (genvar s = 0; s < CKPT_DEPTH; s++) begin
      assign pub_ck_oh[p][s] =
          pub_ck_v_i[p] && (int'(pub_ck_slot_i[p]) == s);
      assign pub_ck_oh_t[s][p] = pub_ck_oh[p][s];
    end

  logic [CKPT_DEPTH-1:0]                 t1_live_s, t1_wr_s;
  logic [CKPT_DEPTH-1:0][PRF_ENTRIES-1:0] t1_aval_s, t1_mk_s;
  logic [CKPT_DEPTH-1:0][FPN-1:0]        t1_faval_s, t1_fmk_s;
  logic [CKPT_DEPTH-1:0][HID_W-1:0]      t1_hart_s;
  for (genvar s = 0; s < CKPT_DEPTH; s++) begin : gen_pub_row
    localparam int unsigned HS =
        (s / CKPT_PER_HART < NH) ? s / CKPT_PER_HART : NH - 1;
    localparam int unsigned BASE = HS * CKPT_PER_HART;
    assign t1_live_s[s] =
        (((int'(s) - int'(BASE)) >= int'(ckpt_head_q[HS]))
          ? (int'(s) - int'(BASE) - int'(ckpt_head_q[HS]))
          : (int'(s) - int'(BASE) + int'(CKPT_PER_HART) -
             int'(ckpt_head_q[HS])))
        < int'(ckpt_cnt_q[HS]);
    assign t1_wr_s[s] = pub_v_i && (|pub_ck_oh_t[s]);
    for (genvar i = 0; i < PRF_ENTRIES; i++) begin : gen_av
      logic [NR_PORTS-1:0] vcol;
      logic [NH-1:0]       mcol;
      for (genvar p = 0; p < NR_PORTS; p++)
        assign vcol[p] = pub_ck_oh[p][s] && pub_ck_aval_i[p][i];
      for (genvar h = 0; h < NH; h++)
        assign mcol[h] = (ckpt_hart_q[s] == HID_W'(h)) && pub_mark_i[h][i];
      assign t1_aval_s[s][i] = |vcol;
      assign t1_mk_s[s][i]   = |mcol;
    end
    for (genvar i = 0; i < FPN; i++) begin : gen_fav
      logic [NR_PORTS-1:0] vcol;
      logic [NH-1:0]       mcol;
      for (genvar p = 0; p < NR_PORTS; p++)
        assign vcol[p] = pub_ck_oh[p][s] && pub_ck_faval_i[p][i];
      for (genvar h = 0; h < NH; h++)
        assign mcol[h] = (ckpt_hart_q[s] == HID_W'(h)) && pub_fmark_i[h][i];
      assign t1_faval_s[s][i] = |vcol;
      assign t1_fmk_s[s][i]   = |mcol;
    end
    for (genvar b = 0; b < HID_W; b++) begin : gen_hb
      logic [NR_PORTS-1:0] hcol;
      for (genvar p = 0; p < NR_PORTS; p++)
        assign hcol[p] = pub_ck_oh[p][s] && pub_ck_h_i[p][b];
      assign t1_hart_s[s][b] = |hcol;
    end
  end

  // hyp8 T1 item 9: post-publish next row values, computed as a live row
  // vector so the equivalence tap below is a plain continuous read of the
  // live path rather than a conditional write inside p_next_state.
  // Per slot: write hit -> port value, else live -> OR the hart's mark,
  // else hold -- identical to the per-slot arm applied in p_next_state.
  logic [CKPT_DEPTH-1:0][PRF_ENTRIES-1:0] pub_alloc_v;
  logic [CKPT_DEPTH-1:0][FPN-1:0]         pub_falloc_v;
  logic [CKPT_DEPTH-1:0][HID_W-1:0]       pub_hart_v;
  for (genvar s = 0; s < CKPT_DEPTH; s++) begin : gen_pub_v
    assign pub_alloc_v[s]  = t1_wr_s[s]   ? t1_aval_s[s] :
                             t1_live_s[s] ? (ckpt_alloc_q[s] | t1_mk_s[s])
                                         : ckpt_alloc_q[s];
    assign pub_falloc_v[s] = t1_wr_s[s]   ? t1_faval_s[s] :
                             t1_live_s[s] ? (ckpt_falloc_q[s] | t1_fmk_s[s])
                                         : ckpt_falloc_q[s];
    assign pub_hart_v[s]   = t1_wr_s[s]   ? t1_hart_s[s] : ckpt_hart_q[s];
  end

  // Ownership-split static per-element generators replace 200-line 21-LHS p_next_state (<16 FO4!)
  // Expose pre-muxed commit_prd / pub_own per-slot signals so arch_ref & owner_eq never trace through amap_q/owner_q muxes!
  logic [NH-1:0][31:0]               amap_c_any, famap_c_any;
  logic [NH-1:0][31:0][PRF_W-1:0]    amap_c_prd;
  logic [NH-1:0][31:0][FPRF_W-1:0]   famap_c_prd;
  for (genvar gh = 0; gh < NH; gh++) begin : gen_amap_h
    for (genvar ga = 0; ga < 32; ga++) begin : gen_amap_a
      if (ga == 0) begin : gen_ax0
        assign amap_c_any[gh][0] = 1'b0;
        assign amap_c_prd[gh][0] = '0;
        assign amap_d[gh][0]     = amap_q[gh][0];
      end else begin : gen_axn
        wire [NR_FREE-1:0] hit_c, win_c;
        for (genvar gc = 0; gc < NR_FREE; gc++) begin : gen_c
          assign hit_c[gc] = commit_valid_i[gc] && !(FP_EN && commit_is_fpr_i[gc]) &&
                             (commit_hart_i[gc] == HID_W'(gh)) &&
                             (commit_rd_i[gc] == 5'(ga)) && (commit_prd_i[gc] != '0);
        end
        for (genvar gc = 0; gc < NR_FREE; gc++) begin : gen_w
          if (gc == NR_FREE - 1) begin : gen_wt
            assign win_c[gc] = hit_c[gc];
          end else begin : gen_wm
            assign win_c[gc] = hit_c[gc] & ~(|hit_c[NR_FREE-1:gc+1]);
          end
        end
        wire any_c = |hit_c;
        wire [PRF_W-1:0] c_prd;
        for (genvar gb = 0; gb < PRF_W; gb++) begin : gen_b
          wire [NR_FREE-1:0] bcol;
          for (genvar gc = 0; gc < NR_FREE; gc++) begin : gen_bc
            assign bcol[gc] = win_c[gc] & commit_prd_i[gc][gb];
          end
          assign c_prd[gb] = |bcol;
        end
        assign amap_c_any[gh][ga] = any_c;
        assign amap_c_prd[gh][ga] = c_prd;
        assign amap_d[gh][ga]     = any_c ? c_prd : amap_q[gh][ga];
      end

      if (FP_EN) begin : gen_fa_on
        wire [NR_FREE-1:0] fhit_c, fwin_c;
        for (genvar gc = 0; gc < NR_FREE; gc++) begin : gen_fc
          assign fhit_c[gc] = commit_valid_i[gc] && commit_is_fpr_i[gc] &&
                              (commit_hart_i[gc] == HID_W'(gh)) && (commit_rd_i[gc] == 5'(ga));
        end
        for (genvar gc = 0; gc < NR_FREE; gc++) begin : gen_fw
          if (gc == NR_FREE - 1) begin : gen_fwt
            assign fwin_c[gc] = fhit_c[gc];
          end else begin : gen_fwm
            assign fwin_c[gc] = fhit_c[gc] & ~(|fhit_c[NR_FREE-1:gc+1]);
          end
        end
        wire fany_c = |fhit_c;
        wire [FPRF_W-1:0] fc_prd;
        for (genvar gb = 0; gb < FPRF_W; gb++) begin : gen_fb
          wire [NR_FREE-1:0] bcol;
          for (genvar gc = 0; gc < NR_FREE; gc++) begin : gen_fbc
            assign bcol[gc] = fwin_c[gc] & commit_fprd_i[gc][gb];
          end
          assign fc_prd[gb] = |bcol;
        end
        assign famap_c_any[gh][ga] = fany_c;
        assign famap_c_prd[gh][ga] = fc_prd;
        assign famap_d[gh][ga]     = fany_c ? fc_prd : famap_q[gh][ga];
      end else begin : gen_fa_off
        assign famap_c_any[gh][ga] = 1'b0;
        assign famap_c_prd[gh][ga] = '0;
        assign famap_d[gh][ga]     = famap_q[gh][ga];
      end
    end
  end

  // 2. Speculative maps map_d / fmap_d (one-hot arm OR avoids 3-level nested ternary mux!)
  for (genvar gh = 0; gh < NH; gh++) begin : gen_map_h
    wire [CKPT_DEPTH-1:0] slot_is_gh;
    for (genvar gs = 0; gs < CKPT_DEPTH; gs++) begin : gen_sgh
      assign slot_is_gh[gs] = (ckpt_hart_q[gs] == HID_W'(gh));
    end
    wire fl_h  = flush_i | flush_hart_i[gh];
    wire rec_h = ~fl_h & rec_v_q & (|(rec_oh_q & slot_is_gh));
    for (genvar ga = 0; ga < 32; ga++) begin : gen_map_a
      wire [NR_PORTS-1:0] phit, pwin;
      for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_p
        assign phit[gp] = pub_v_i && pub_map_wr_v_i[gp] &&
                          (pub_map_h_i[gp] == HID_W'(gh)) && (pub_map_rd_i[gp] == 5'(ga));
      end
      for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_pw
        if (gp == NR_PORTS - 1) begin : gen_pwt
          assign pwin[gp] = phit[gp];
        end else begin : gen_pwm
          assign pwin[gp] = phit[gp] & ~(|phit[NR_PORTS-1:gp+1]);
        end
      end
      wire pany = |phit;
      wire [PRF_W-1:0] p_prd;
      for (genvar gb = 0; gb < PRF_W; gb++) begin : gen_pb
        wire [NR_PORTS-1:0] bcol;
        for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_pbc
          assign bcol[gp] = pwin[gp] & pub_map_prd_i[gp][gb];
        end
        assign p_prd[gb] = |bcol;
      end
      wire pub_arm = ~fl_h & ~rec_h & pany;
      wire hld_arm = ~fl_h & ~rec_h & ~pany;
      assign map_d[gh][ga] = ({PRF_W{fl_h}}    & amap_d[gh][ga]) |
                             ({PRF_W{rec_h}}   & g_map[ga])      |
                             ({PRF_W{pub_arm}} & p_prd)          |
                             ({PRF_W{hld_arm}} & map_q[gh][ga]);

      wire [NR_PORTS-1:0] fphit, fpwin;
      for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_fp
        assign fphit[gp] = pub_v_i && pub_fmap_wr_v_i[gp] &&
                           (pub_map_h_i[gp] == HID_W'(gh)) && (pub_map_rd_i[gp] == 5'(ga));
      end
      for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_fpw
        if (gp == NR_PORTS - 1) begin : gen_fpwt
          assign fpwin[gp] = fphit[gp];
        end else begin : gen_fpwm
          assign fpwin[gp] = fphit[gp] & ~(|fphit[NR_PORTS-1:gp+1]);
        end
      end
      wire fpany = |fphit;
      wire [FPRF_W-1:0] fp_prd;
      for (genvar gb = 0; gb < FPRF_W; gb++) begin : gen_fpb
        wire [NR_PORTS-1:0] bcol;
        for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_fpbc
          assign bcol[gp] = fpwin[gp] & pub_fmap_prd_i[gp][gb];
        end
        assign fp_prd[gb] = |bcol;
      end
      if (FP_EN) begin : gen_fm_on
        wire fpub_arm = ~fl_h & ~rec_h & fpany;
        wire fhld_arm = ~fl_h & ~rec_h & ~fpany;
        assign fmap_d[gh][ga] = ({FPRF_W{fl_h}}     & famap_d[gh][ga]) |
                                ({FPRF_W{rec_h}}    & g_fmap[ga])      |
                                ({FPRF_W{fpub_arm}} & fp_prd)          |
                                ({FPRF_W{fhld_arm}} & fmap_q[gh][ga]);
      end else begin : gen_fm_off
        assign fmap_d[gh][ga] = fpany ? fp_prd : fmap_q[gh][ga];
      end
    end
  end

  // 3. Physical register owners owner_d / fowner_d + pre-muxed pub_own signals
  logic [PRF_ENTRIES-1:0]            own_p_any;
  logic [PRF_ENTRIES-1:0][HID_W-1:0] own_p_h;
  logic [FPN-1:0]                    fown_p_any;
  logic [FPN-1:0][HID_W-1:0]         fown_p_h;
  for (genvar gi = 0; gi < PRF_ENTRIES; gi++) begin : gen_owner_i
    wire [NR_PORTS-1:0] ohit, owin;
    for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_p
      assign ohit[gp] = pub_v_i && pub_own_v_i[gp] && (int'(pub_own_idx_i[gp]) == gi);
    end
    for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_w
      if (gp == NR_PORTS - 1) begin : gen_wt
        assign owin[gp] = ohit[gp];
      end else begin : gen_wm
        assign owin[gp] = ohit[gp] & ~(|ohit[NR_PORTS-1:gp+1]);
      end
    end
    wire oany = |ohit;
    wire [HID_W-1:0] o_h;
    for (genvar gb = 0; gb < HID_W; gb++) begin : gen_b
      wire [NR_PORTS-1:0] bcol;
      for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_bc
        assign bcol[gp] = owin[gp] & pub_own_h_i[gp][gb];
      end
      assign o_h[gb] = |bcol;
    end
    assign own_p_any[gi] = oany;
    assign own_p_h[gi]   = o_h;
    assign owner_d[gi]   = oany ? o_h : owner_q[gi];
  end

  for (genvar gi = 0; gi < FPN; gi++) begin : gen_fowner_i
    wire [NR_PORTS-1:0] ohit, owin;
    for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_p
      assign ohit[gp] = pub_v_i && pub_fown_v_i[gp] && (int'(pub_fown_idx_i[gp]) == gi);
    end
    for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_w
      if (gp == NR_PORTS - 1) begin : gen_wt
        assign owin[gp] = ohit[gp];
      end else begin : gen_wm
        assign owin[gp] = ohit[gp] & ~(|ohit[NR_PORTS-1:gp+1]);
      end
    end
    wire oany = |ohit;
    wire [HID_W-1:0] o_h;
    for (genvar gb = 0; gb < HID_W; gb++) begin : gen_b
      wire [NR_PORTS-1:0] bcol;
      for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_bc
        assign bcol[gp] = owin[gp] & pub_own_h_i[gp][gb];
      end
      assign o_h[gb] = |bcol;
    end
    assign fown_p_any[gi] = oany;
    assign fown_p_h[gi]   = o_h;
    assign fowner_d[gi]   = oany ? o_h : fowner_q[gi];
  end

  // 4. Static per-PRF-slot arch_ref & free_d / busy_d (eliminates 32 dynamic-LHS writes!)
  for (genvar gi = 0; gi < PRF_ENTRIES; gi++) begin : gen_int_fb
    wire [NR_WB-1:0]   wb_hit;
    wire [NR_FREE-1:0] fr_hit;
    for (genvar gw = 0; gw < NR_WB; gw++) begin : gen_wb
      assign wb_hit[gw] = (gi != 0) && wb_valid_i[gw] && (wb_prd_i[gw] == PRF_W'(gi));
    end
    for (genvar gf = 0; gf < NR_FREE; gf++) begin : gen_fr
      assign fr_hit[gf] = (gi != 0) && free_i[gf] && (free_prd_i[gf] == PRF_W'(gi));
    end
    wire free_rep_i = ((free_q[gi] & ~(res_v_i & res_pick_mask_i[gi])) | (|fr_hit)) |
                      (kill_v_i & kill_pick_mask_i[gi]);
    wire sq_i       = rec_v_q & (g_alloc[gi] | rec_squash_prd_q[gi]) & ~free_rep_i;
    wire free_mid_i = free_rep_i | sq_i;
    wire busy_mid_i = ((busy_q[gi] | (pub_v_i & pub_busy_set_i[gi])) & ~(|wb_hit) & ~(|fr_hit)) & ~sq_i;

    if (gi == 0) begin : gen_gi0
      assign free_d[0] = flush_i ? 1'b0 : free_mid_i;
      assign busy_d[0] = flush_i ? 1'b0 : busy_mid_i;
    end else begin : gen_gin
      wire [NH-1:0] arch_ref_h, hfl_reclaim;
      for (genvar gh = 0; gh < NH; gh++) begin : gen_ar_h
        wire [31:0] am_eq;
        assign am_eq[0] = (amap_q[gh][0] == PRF_W'(gi));
        for (genvar ga = 1; ga < 32; ga++) begin : gen_aa
          wire q_eq = (amap_q[gh][ga]     == PRF_W'(gi));
          wire c_eq = (amap_c_prd[gh][ga] == PRF_W'(gi));
          assign am_eq[ga] = amap_c_any[gh][ga] ? c_eq : q_eq;
        end
        wire ar_or = ((|am_eq[7:0])  | (|am_eq[15:8])) |
                     ((|am_eq[23:16])| (|am_eq[31:24]));
        wire own_gh = own_p_any[gi] ? (own_p_h[gi] == HID_W'(gh)) : (owner_q[gi] == HID_W'(gh));
        assign arch_ref_h[gh]  = ar_or;
        assign hfl_reclaim[gh] = flush_hart_i[gh] & ~flush_i & own_gh & ~ar_or;
      end
      assign free_d[gi] = flush_i ? ~(|arch_ref_h) : (free_mid_i | (|hfl_reclaim));
      assign busy_d[gi] = flush_i ? 1'b0           : (busy_mid_i & ~(|hfl_reclaim));
    end
  end

  for (genvar gi = 0; gi < FPN; gi++) begin : gen_fp_fb
    wire [NR_WB-1:0]   fwb_hit;
    wire [NR_FREE-1:0] ffr_hit;
    for (genvar gw = 0; gw < NR_WB; gw++) begin : gen_fwb
      assign fwb_hit[gw] = FP_EN && fwb_valid_i[gw] && (fwb_prd_i[gw] == FPRF_W'(gi));
    end
    for (genvar gf = 0; gf < NR_FREE; gf++) begin : gen_ffr
      assign ffr_hit[gf] = FP_EN && ffree_i[gf] && (ffree_prd_i[gf] == FPRF_W'(gi));
    end
    wire ffree_rep_i = ((ffree_q[gi] & ~(res_v_i & res_fpick_mask_i[gi])) | (|ffr_hit)) |
                       (kill_v_i & kill_fpick_mask_i[gi]);
    wire fsq_i       = FP_EN & rec_v_q & (g_falloc[gi] | rec_squash_fprd_q[gi]) & ~ffree_rep_i;
    wire ffree_mid_i = ffree_rep_i | fsq_i;
    wire fbusy_mid_i = ((fbusy_q[gi] | (pub_v_i & pub_fbusy_set_i[gi])) & ~(|fwb_hit) & ~(|ffr_hit)) & ~fsq_i;

    if (FP_EN) begin : gen_fp_on
      wire [NH-1:0] farch_ref_h, fhfl_reclaim;
      for (genvar gh = 0; gh < NH; gh++) begin : gen_far_h
        wire [31:0] fam_eq;
        for (genvar ga = 0; ga < 32; ga++) begin : gen_faa
          wire fq_eq = (famap_q[gh][ga]     == FPRF_W'(gi));
          wire fc_eq = (famap_c_prd[gh][ga] == FPRF_W'(gi));
          assign fam_eq[ga] = famap_c_any[gh][ga] ? fc_eq : fq_eq;
        end
        wire far_or = ((|fam_eq[7:0])  | (|fam_eq[15:8])) |
                      ((|fam_eq[23:16])| (|fam_eq[31:24]));
        wire fown_gh = fown_p_any[gi] ? (fown_p_h[gi] == HID_W'(gh)) : (fowner_q[gi] == HID_W'(gh));
        assign farch_ref_h[gh]  = far_or;
        assign fhfl_reclaim[gh] = flush_hart_i[gh] & ~flush_i & fown_gh & ~far_or;
      end
      assign ffree_d[gi] = flush_i ? ~(|farch_ref_h) : (ffree_mid_i | (|fhfl_reclaim));
      assign fbusy_d[gi] = flush_i ? 1'b0            : (fbusy_mid_i & ~(|fhfl_reclaim));
    end else begin : gen_fp_off
      assign ffree_d[gi] = ffree_mid_i;
      assign fbusy_d[gi] = fbusy_mid_i;
    end
  end

  // 5. Checkpoint row updates ckpt_hart_d / ckpt_alloc_d / ckpt_falloc_d
`ifdef G6LC_MUT_T1_RNREC
  always_comb begin : p_ckpt_rows_mut
    ckpt_hart_d   = ckpt_hart_q;
    ckpt_alloc_d  = ckpt_alloc_q;
    ckpt_falloc_d = ckpt_falloc_q;
    if (pub_v_i) begin
      for (int unsigned s = 0; s < CKPT_DEPTH; s++) begin
        if (live_slot(s) && !rsvd_mask[s]) begin
          ckpt_alloc_d[s]  = ckpt_alloc_d[s]  | pub_mark_i[ckpt_hart_q[s]];
          ckpt_falloc_d[s] = ckpt_falloc_d[s] | pub_fmark_i[ckpt_hart_q[s]];
        end
      end
      for (int unsigned p = 0; p < NR_PORTS; p++) begin
        if (pub_ck_v_i[p] && (int'(pub_ck_slot_i[p]) < CKPT_DEPTH)) begin
          ckpt_hart_d[SLOT_W'(pub_ck_slot_i[p])]   = HID_W'(pub_ck_h_i[p]);
          ckpt_alloc_d[SLOT_W'(pub_ck_slot_i[p])]  = pub_ck_aval_i[p];
          ckpt_falloc_d[SLOT_W'(pub_ck_slot_i[p])] = pub_ck_faval_i[p];
        end
      end
    end
  end
`else
  assign ckpt_hart_d   = pub_v_i ? pub_hart_v   : ckpt_hart_q;
  assign ckpt_alloc_d  = pub_v_i ? pub_alloc_v  : ckpt_alloc_q;
  assign ckpt_falloc_d = pub_v_i ? pub_falloc_v : ckpt_falloc_q;
`endif

  // 6. Per-hart checkpoint ring head & count + precomputed pos_d increment bank (<15 FO4!)
  wire [NH-1:0][LVL_W-1:0] nret_clamped_h;
  for (genvar gh = 0; gh < NH; gh++) begin : gen_ckpt_ring_h
    wire [7:0] ret_h8;
    for (genvar gc = 0; gc < 8; gc++) begin : gen_rc
      if (gc < NR_FREE) begin : gen_rc_in
        assign ret_h8[gc] = ckpt_retire_i[gc] && (commit_hart_i[gc] == HID_W'(gh));
      end else begin : gen_rc_pad
        assign ret_h8[gc] = 1'b0;
      end
    end
    logic [2:0] nr_lo, nr_hi;
    always_comb begin : p_nr_lo
      unique case (ret_h8[3:0])
        4'h0: nr_lo = 3'd0; 4'h1: nr_lo = 3'd1; 4'h2: nr_lo = 3'd1; 4'h3: nr_lo = 3'd2;
        4'h4: nr_lo = 3'd1; 4'h5: nr_lo = 3'd2; 4'h6: nr_lo = 3'd2; 4'h7: nr_lo = 3'd3;
        4'h8: nr_lo = 3'd1; 4'h9: nr_lo = 3'd2; 4'ha: nr_lo = 3'd2; 4'hb: nr_lo = 3'd3;
        4'hc: nr_lo = 3'd2; 4'hd: nr_lo = 3'd3; 4'he: nr_lo = 3'd3; default: nr_lo = 3'd4;
      endcase
    end
    always_comb begin : p_nr_hi
      unique case (ret_h8[7:4])
        4'h0: nr_hi = 3'd0; 4'h1: nr_hi = 3'd1; 4'h2: nr_hi = 3'd1; 4'h3: nr_hi = 3'd2;
        4'h4: nr_hi = 3'd1; 4'h5: nr_hi = 3'd2; 4'h6: nr_hi = 3'd2; 4'h7: nr_hi = 3'd3;
        4'h8: nr_hi = 3'd1; 4'h9: nr_hi = 3'd2; 4'ha: nr_hi = 3'd2; 4'hb: nr_hi = 3'd3;
        4'hc: nr_hi = 3'd2; 4'hd: nr_hi = 3'd3; 4'he: nr_hi = 3'd3; default: nr_hi = 3'd4;
      endcase
    end
    wire [3:0] raw_nret = 4'(nr_lo) + 4'(nr_hi);
    wire [LVL_W-1:0] cnt_after_res  = res_v_i ? (ckpt_cnt_q[gh] + res_br_inc_i[gh]) : ckpt_cnt_q[gh];
    wire [LVL_W-1:0] rel2_h         = (g_pos < g_cnt) ? g_pos : '0;
    wire [LVL_W-1:0] cnt_before_ret = (rec_v_q && (rec_hart_q == HID_W'(gh))) ? rel2_h : cnt_after_res;
    wire [LVL_W-1:0] nret_clamped   = ({28'd0, raw_nret} > int'(cnt_before_ret))
                                      ? cnt_before_ret : LVL_W'(raw_nret);
    assign nret_clamped_h[gh] = nret_clamped;

    // Precompute head_cand[r] off ckpt_head_q[gh] for r = 0..NR_FREE (removes subtractor off nret_clamped!)
    logic [NR_FREE:0][LVL_W-1:0] head_cand;
    for (genvar gr = 0; gr <= NR_FREE; gr++) begin : gen_hc
      wire [LVL_W:0] sum_r = {1'b0, ckpt_head_q[gh]} + (LVL_W + 1)'(gr);
      assign head_cand[gr] = (sum_r >= (LVL_W + 1)'(CKPT_PER_HART))
                             ? LVL_W'(sum_r - (LVL_W + 1)'(CKPT_PER_HART))
                             : sum_r[LVL_W-1:0];
    end
    wire fl_ring = flush_i | flush_hart_i[gh];
    assign ckpt_head_d[gh] = fl_ring ? '0 : head_cand[nret_clamped];
    assign ckpt_cnt_d[gh]  = fl_ring ? '0 : (cnt_before_ret - nret_clamped);
  end

  // Precompute pos_cand[r] per slot directly off ckpt_head_q[H_S] (removes ckpt_head_d subtractor!)
  for (genvar s = 0; s < CKPT_DEPTH; s++) begin : gen_posd
    localparam int unsigned H_S   = s / CKPT_PER_HART;
    localparam int unsigned OFF_S = s - H_S * CKPT_PER_HART;
    logic [NR_FREE:0][LVL_W-1:0] pos_cand;
    for (genvar gr = 0; gr <= NR_FREE; gr++) begin : gen_pc
      wire [LVL_W:0] sum_r = {1'b0, ckpt_head_q[H_S]} + (LVL_W + 1)'(gr);
      wire [LVL_W-1:0] hd_r = (sum_r >= (LVL_W + 1)'(CKPT_PER_HART))
                              ? LVL_W'(sum_r - (LVL_W + 1)'(CKPT_PER_HART))
                              : sum_r[LVL_W-1:0];
      assign pos_cand[gr] = (OFF_S >= int'(hd_r))
                            ? LVL_W'(OFF_S - int'(hd_r))
                            : LVL_W'(OFF_S + CKPT_PER_HART - int'(hd_r));
    end
    assign pos_d[s] = (flush_i | flush_hart_i[H_S]) ? LVL_W'(OFF_S) : pos_cand[nret_clamped_h[H_S]];
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      for (int unsigned h = 0; h < NH; h++) begin
        map_q[h][0]  <= '0;
        amap_q[h][0] <= '0;
        for (int unsigned i = 1; i < 32; i++) begin
          map_q[h][i]  <= PRF_W'(31 * h + i);
          amap_q[h][i] <= PRF_W'(31 * h + i);
        end
      end
      free_q <= '0;
      for (int unsigned i = 31 * NH + 1; i < PRF_ENTRIES; i++) free_q[i] <= 1'b1;
      owner_q <= '0;
      for (int unsigned h = 0; h < NH; h++)
        for (int unsigned i = 1; i < 32; i++) owner_q[31 * h + i] <= HID_W'(h);
      ckpt_hart_q <= '0;
      ffree_q <= '0;
      fbusy_q <= '0;
      for (int unsigned i = 0; i < FPN; i++) fowner_q[i] <= HID_W'(i / 32);
      ckpt_fmap_q <= '0;
      ckpt_falloc_q <= '0;
      for (int unsigned h = 0; h < NH; h++)
        for (int unsigned i = 0; i < 32; i++) begin
          fmap_q[h][i]  <= FPRF_W'(32 * h + i);
          famap_q[h][i] <= FPRF_W'(32 * h + i);
        end
      for (int unsigned i = 32 * NH; i < FPN; i++) ffree_q[i] <= 1'b1;
      busy_q <= '0;
      ckpt_head_q <= '0;
      ckpt_cnt_q <= '0;
      ckpt_map_q <= '0;
      ckpt_alloc_q <= '0;
      rec_v_q <= 1'b0;
      rec_level_q <= '0;
      rec_squash_prd_q <= '0;
      rec_squash_fprd_q <= '0;
      rec_hart_q <= '0;
      rec_oh_q <= '0;
      rec_hoh_q <= '0;
      pos_q <= '0;
    end else begin
      map_q <= map_d;
      amap_q <= amap_d;
      free_q <= free_d;
      busy_q <= busy_d;
      ckpt_head_q <= ckpt_head_d;
      ckpt_cnt_q <= ckpt_cnt_d;
      ckpt_alloc_q <= ckpt_alloc_d;
      ckpt_hart_q <= ckpt_hart_d;
      owner_q <= owner_d;
      fowner_q <= fowner_d;
      fmap_q <= fmap_d;
      famap_q <= famap_d;
      ffree_q <= ffree_d;
      fbusy_q <= fbusy_d;
      ckpt_falloc_q <= ckpt_falloc_d;
      pos_q <= pos_d;
      // Checkpoint payloads land at publish (the unbanked design wrote them
      // under do_ckpt in the same edge as the rest).
      for (int unsigned p = 0; p < NR_PORTS; p++) begin
        if (pub_v_i && pub_ck_v_i[p] && (int'(pub_ck_slot_i[p]) < CKPT_DEPTH)) begin
          ckpt_fmap_q[SLOT_W'(pub_ck_slot_i[p])] <= pub_ck_fmap_i[p];
          ckpt_map_q[SLOT_W'(pub_ck_slot_i[p])]  <= pub_ck_map_i[p];
        end
      end
      if (flush_i) begin
        rec_v_q <= 1'b0;
      end else if (mispredict_i) begin
        rec_v_q     <= sel_take;
        rec_level_q <= sel_level;
        rec_squash_prd_q  <= squash_prd_mask_i;
        rec_squash_fprd_q <= squash_fprd_mask_i;
        rec_hart_q  <= sel_hart;
        rec_oh_q    <= tgt_oh;
        for (int unsigned h = 0; h < NH; h++)
          rec_hoh_q[h] <= (sel_hart == HID_W'(h));
      end else begin
        rec_v_q <= 1'b0;
      end
    end
  end

  // pragma translate_off
  // ----------------------------------------------------------------------
  // hyp8 r5 equivalence reference: the arithmetic checkpoint select and
  // restore, verbatim from the pre-restructure form.
  //   ref_* : the original (level-base-head) mod-CPH unwind arithmetic
  //           plus the ckpt_slot reconstruction -- asserted against the
  //           one-hot select outputs on every mispredict_i.
  //   ref_rel2 : the original repair-time unwind-depth re-derivation on
  //           the registered slot vs the live head/cnt -- asserted
  //           against the registered ring-index gather + clamp.
  //   The payload-gather asserts prove each masked-OR column read equals
  //   the original dynamic-index array read on the registered slot.
  logic [LVL_W-1:0] ref_level;
  logic [HID_W-1:0] ref_hart;
  logic             ref_take;
  logic [LVL_W-1:0] ref_rel2;
  always_comb begin
    automatic int unsigned rel, mis_hart, lvl_rel;
    mis_hart = int'(mis_hart_g);
    lvl_rel = (int'(mispredict_level_i) < CKPT_DEPTH)
              ? (int'(mispredict_level_i) - mis_hart * CKPT_PER_HART)
              : CKPT_PER_HART;
    rel = (lvl_rel >= int'(head_m))
          ? (lvl_rel - int'(head_m))
          : (lvl_rel + CKPT_PER_HART - int'(head_m));
    if ((lvl_rel >= CKPT_PER_HART) || (rel >= int'(cnt_m)))
      rel = int'(cnt_m) - 1;
    ref_hart  = mis_hart_g;
    ref_level = ckpt_slot(mis_hart, int'(head_m) + rel);
    ref_take  = mispredict_i && (cnt_m != 0);
  end
  always_comb begin
    automatic int unsigned lbase, loff, r2;
    lbase = int'(rec_hart_q) * CKPT_PER_HART;
    loff = (int'(rec_level_q) >= lbase) ? (int'(rec_level_q) - lbase) : 0;
    r2 = (loff >= int'(ckpt_head_q[rec_hart_q]))
         ? (loff - int'(ckpt_head_q[rec_hart_q]))
         : (loff + CKPT_PER_HART - int'(ckpt_head_q[rec_hart_q]));
    // Outside the live ring means every older checkpoint already
    // retired: the arithmetic reference of the repair unwind is 0.
    if (r2 >= int'(ckpt_cnt_q[rec_hart_q])) r2 = 0;
    ref_rel2 = LVL_W'(r2);
  end
  // The select is only consumed when ref_take (cnt_m != 0): on an empty
  // ring the arithmetic reference's rel = cnt_m-1 underflows unsigned and
  // ref_level is garbage, while the one-hot form cleanly produces no slot
  // match (sel_level '0, sel_take 0) -- the level is then don't-care, so
  // equivalence is only owed when the select is taken.
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      ref_take |-> (sel_level == ref_level) && (sel_hart == ref_hart) &&
                   (sel_take == ref_take))
    else $fatal(1, "rename_recover: one-hot select != arithmetic select (sel=%0d ref=%0d lvl=%0d hart=%0d cnt=%0d head=%0d)",
                sel_level, ref_level, mispredict_level_i, mis_hart_g, cnt_m, head_m);
  // Void-select evidence: a mispredict on an empty ring exercises the gate
  // above; log when the underflowed reference diverged so the run shows the
  // leg was taken rather than the check being silent.
  always @(posedge clk_i) begin
    if (rst_ni && mispredict_i && !ref_take && (sel_level != ref_level))
      $display("[%0t] rename_recover: void select on empty ring: lvl=%0d sel_level=%0d ref_level=%0d cnt=%0d head=%0d",
               $time, mispredict_level_i, sel_level, ref_level, cnt_m, head_m);
  end
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      rec_v_q |-> (g_alloc == ckpt_alloc_q[rec_level_q]) &&
                  (g_hart  == ckpt_hart_q[rec_level_q]) &&
                  (g_map   == ckpt_map_q[rec_level_q]))
    else $fatal(1, "rename_recover: repair gather != indexed read");
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      (rec_v_q && FP_EN) |-> (g_falloc == ckpt_falloc_q[rec_level_q]) &&
                             (g_fmap   == ckpt_fmap_q[rec_level_q]))
    else $fatal(1, "rename_recover: FP repair gather != indexed read");
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      rec_v_q |-> (ref_rel2 == ((int'(g_pos) < int'(g_cnt))
                                ? g_pos : LVL_W'(0))) &&
                  (g_cnt == ckpt_cnt_q[rec_hart_q]))
    else $fatal(1, "rename_recover: one-hot unwind depth != arithmetic");
  for (genvar h = 0; h < NH; h++) begin : gen_ckpt_cnt_chk
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        int'(ckpt_cnt_q[h]) <= CKPT_PER_HART)
      else $fatal(1, "rename_recover: checkpoint count exceeds ring");
  end
  // Physical register 0 is the permanent x0 mapping and must never be busy:
  // need_rd is 0 for any rd==0 int destination (dispatch), the freelist
  // never returns tag 0, and the WB clear is prd!='0-gated. FP p0 is a real
  // register (f0) -- fbusy_q is intentionally unchecked.
  assert property (@(posedge clk_i) disable iff (!rst_ni) !busy_q[0])
    else $fatal(1, "rename_recover: int busy[0] set (x0 physical tag marked busy)");

  // hyp8 T1 item 9: row-local publish equivalence — the pre-T1 loop form
  // (live_slot mark-OR + dynamic-index writes) is recomputed from the
  // registered state and compared every cycle against the live path's
  // post-publish rows (pub_*_v are the actual nets p_next_state applies).
  logic [CKPT_DEPTH-1:0][PRF_ENTRIES-1:0] t1_pub_alloc_tap;
  logic [CKPT_DEPTH-1:0][FPN-1:0]         t1_pub_falloc_tap;
  logic [CKPT_DEPTH-1:0][HID_W-1:0]       t1_pub_hart_tap;
  assign t1_pub_alloc_tap  = pub_alloc_v;
  assign t1_pub_falloc_tap = pub_falloc_v;
  assign t1_pub_hart_tap   = pub_hart_v;
  logic [CKPT_DEPTH-1:0][PRF_ENTRIES-1:0] t1_ref_alloc;
  logic [CKPT_DEPTH-1:0][FPN-1:0]         t1_ref_falloc;
  logic [CKPT_DEPTH-1:0][HID_W-1:0]       t1_ref_hart;
  always_comb begin : p_t1_rnrec_ref
    t1_ref_alloc  = ckpt_alloc_q;
    t1_ref_falloc = ckpt_falloc_q;
    t1_ref_hart   = ckpt_hart_q;
    if (pub_v_i) begin
      for (int unsigned s = 0; s < CKPT_DEPTH; s++) begin
        if (live_slot(s) && !rsvd_mask[s]) begin
          t1_ref_alloc[s]  = t1_ref_alloc[s]  | pub_mark_i[ckpt_hart_q[s]];
          t1_ref_falloc[s] = t1_ref_falloc[s] | pub_fmark_i[ckpt_hart_q[s]];
        end
      end
      for (int unsigned p = 0; p < NR_PORTS; p++) begin
        if (pub_ck_v_i[p] && (int'(pub_ck_slot_i[p]) < CKPT_DEPTH)) begin
          t1_ref_hart[SLOT_W'(pub_ck_slot_i[p])]   = HID_W'(pub_ck_h_i[p]);
          t1_ref_alloc[SLOT_W'(pub_ck_slot_i[p])]  = pub_ck_aval_i[p];
          t1_ref_falloc[SLOT_W'(pub_ck_slot_i[p])] = pub_ck_faval_i[p];
        end
      end
    end
  end
  int unsigned t1_rnrec_n = 0;
  always_ff @(posedge clk_i) begin : p_t1_rnrec_eq
    if (rst_ni) begin
      if (pub_v_i && !$isunknown({t1_pub_alloc_tap, t1_pub_falloc_tap,
                       t1_pub_hart_tap})) begin
        t1_rnrec_n <= t1_rnrec_n + 1;
        g6lc_t1_rnrec_eq: assert (
            (t1_pub_alloc_tap  === t1_ref_alloc) &&
            (t1_pub_falloc_tap === t1_ref_falloc) &&
            (t1_pub_hart_tap   === t1_ref_hart))
          else $error("g6lc_rename_recover: equiv pubmarks");
      end
    end
  end
  final begin
    if ($test$plusargs("equiv_report"))
      $display("[equiv] g6lc_rename_recover pubmarks: checked=%0d",
               t1_rnrec_n);
  end
  // pragma translate_on

endmodule

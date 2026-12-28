// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// g6lc_axi_write_combiner — 2-slot ping-pong 64-byte AXI4 write-combining
// merger placed per core upstream of g6lc_coherence_hub.
//
// Coalesces contiguous single-beat cacheable RAM writes (aw.len == 0,
// aw.atop == '0, !aw.lock, aw.cache[1]) within a 64-byte cache line into a
// single contiguous AXI4 BURST_INCR transaction (1..8 64-bit beats).
//
// Ordering & coherence invariants:
//   1. FIFO slot drain: slot 0 and slot 1 drain in strict program allocation
//      order, preserving W->W line order across cache-line boundaries.
//   2. Contiguous word span [first_w .. last_w]: every emitted beat carries
//      at least one active byte strobe (|w.strb != 0); non-contiguous intra-
//      line offsets seal the current slot and start the next slot with zero
//      dummy strobe-zero beats.
//   3. Total Store->Load & Barrier drain: any incoming AR (load / LR / fetch)
//      or non-combinable AW (MMIO / ATOP / SC / multi-beat) immediately seals
//      the active slot and holds upstream ready until both combining slots and
//      all downstream posted combiner B responses have drained (wc_idle_o),
//      preserving TSO/RVWMO FENCE rw,rw, Dekker/SB, MP, and LR/SC semantics.
//   4. Snoop / CMO / WFI / idle-timeout bound: flush_i or IDLE_TIMEOUT cycles
//      without a new merge seals any partial line so buffered writes never
//      linger indefinitely.

module g6lc_axi_write_combiner #(
    parameter bit          Enable         = 1'b0,
    parameter int unsigned LINE_BYTES     = 64,
    parameter int unsigned AXI_ADDR_WIDTH = 64,
    parameter int unsigned AXI_DATA_WIDTH = 64,
    parameter int unsigned AXI_ID_WIDTH   = 4,
    parameter int unsigned AXI_USER_WIDTH = 1,
    parameter int unsigned IDLE_TIMEOUT   = 8,
    parameter logic [63:0] RamBase        = 64'h0000_0000_8000_0000,
    parameter logic [63:0] RamBytes       = 64'h0000_0000_4000_0000,
    parameter type         axi_req_t      = logic,
    parameter type         axi_resp_t     = logic
) (
    input  logic      clk_i,
    input  logic      rst_ni,
    input  logic      flush_i,
    input  axi_req_t  up_req_i,
    output axi_resp_t up_resp_o,
    output axi_req_t  dn_req_o,
    input  axi_resp_t dn_resp_i,
    output logic      wc_idle_o,
    output logic      wc_merge_o,
    output logic      wc_burst_o
);

  if (!Enable || (AXI_DATA_WIDTH != 64) ||
      !(LINE_BYTES == 16 || LINE_BYTES == 32 || LINE_BYTES == 64)) begin : gen_bypass
    assign dn_req_o   = up_req_i;
    assign up_resp_o  = dn_resp_i;
    assign wc_idle_o  = 1'b1;
    assign wc_merge_o = 1'b0;
    assign wc_burst_o = 1'b0;
    logic unused_sigs;
    assign unused_sigs = ^{clk_i, rst_ni, flush_i, RamBase, RamBytes};
  end else begin : gen_combiner

    localparam int unsigned STRB_W   = AXI_DATA_WIDTH / 8;       // 8
    localparam int unsigned WORDS    = LINE_BYTES / STRB_W;      // 8
    localparam int unsigned WORD_W   = $clog2(WORDS);            // 3
    localparam int unsigned LINE_OFF = $clog2(LINE_BYTES);       // 6
    localparam int unsigned TAG_W    = AXI_ADDR_WIDTH - LINE_OFF;
    localparam int unsigned BFIFO_D  = 4;
    localparam int unsigned IDLE_W   = $clog2(IDLE_TIMEOUT + 2);

    typedef logic [AXI_ID_WIDTH-1:0]   id_t;
    typedef logic [AXI_USER_WIDTH-1:0] user_t;
    typedef logic [TAG_W-1:0]          line_tag_t;
    typedef logic [WORD_W-1:0]         word_idx_t;

    // ------------------------------------------------------------------
    // 2-slot ping-pong combining storage
    // ------------------------------------------------------------------
    logic      [1:0]                     slot_valid_q, slot_valid_d;
    logic      [1:0]                     slot_sealed_q, slot_sealed_d;
    line_tag_t [1:0]                     slot_line_q, slot_line_d;
    word_idx_t [1:0]                     slot_first_q, slot_first_d;
    word_idx_t [1:0]                     slot_last_q, slot_last_d;
    logic      [1:0][WORDS-1:0][63:0]    slot_data_q, slot_data_d;
    logic      [1:0][WORDS-1:0][7:0]     slot_strb_q, slot_strb_d;
    id_t       [1:0]                     slot_id_q, slot_id_d;
    axi_pkg::cache_t [1:0]               slot_cache_q, slot_cache_d;
    axi_pkg::prot_t  [1:0]               slot_prot_q, slot_prot_d;
    axi_pkg::qos_t   [1:0]               slot_qos_q, slot_qos_d;
    axi_pkg::region_t [1:0]              slot_region_q, slot_region_d;
    user_t     [1:0]                     slot_user_q, slot_user_d;

    logic              wr_slot_q, wr_slot_d;
    logic              rd_slot_q, rd_slot_d;
    logic [IDLE_W-1:0] idle_cnt_q, idle_cnt_d;

    // Downstream burst drain state for slot[rd_slot_q]
    logic              dr_active_q, dr_active_d;
    logic              dr_aw_done_q, dr_aw_done_d;
    logic              dr_w_done_q, dr_w_done_d;
    word_idx_t         dr_beat_q, dr_beat_d;
    logic [4:0]        wc_ot_cnt_q, wc_ot_cnt_d;

    // Upstream early-B FIFO for absorbed single-beat writes
    id_t   [BFIFO_D-1:0] bf_id_q, bf_id_d;
    user_t [BFIFO_D-1:0] bf_user_q, bf_user_d;
    logic  [1:0]         bf_rd_q, bf_rd_d;
    logic  [1:0]         bf_wr_q, bf_wr_d;
    logic  [2:0]         bf_cnt_q, bf_cnt_d;

    // Decoupled AW capture (for AXI masters presenting AW ahead of W)
    logic                      aw_pend_v_q, aw_pend_v_d;
    logic [AXI_ADDR_WIDTH-1:0] aw_pend_addr_q, aw_pend_addr_d;
    id_t                       aw_pend_id_q, aw_pend_id_d;
    axi_pkg::cache_t           aw_pend_cache_q, aw_pend_cache_d;
    axi_pkg::prot_t            aw_pend_prot_q, aw_pend_prot_d;
    axi_pkg::qos_t             aw_pend_qos_q, aw_pend_qos_d;
    axi_pkg::region_t          aw_pend_region_q, aw_pend_region_d;
    user_t                     aw_pend_user_q, aw_pend_user_d;

    // Non-combinable write pass-through tracking (mutually exclusive with wc_ot)
    logic              byp_w_act_q, byp_w_act_d;
    logic [3:0]        byp_b_ot_q, byp_b_ot_d;

    // 4x16b chunked magnitude comparators for aw_in_ram replace two 64-bit comparators (<16 FO4 vs 36.12 FO4!)
    logic aw_in_ram, aw_elig_in;
    localparam logic [63:0] RAM_LO_C = RamBase;
    localparam logic [63:0] RAM_HI_C = RamBase + RamBytes;
    wire [63:0] aw_a64 = 64'(up_req_i.aw.addr);
    wire [3:0]  ge_eq, ge_gt, lt_eq, lt_lt;
    for (genvar rc = 0; rc < 4; rc++) begin : gen_ram_cmp
      assign ge_eq[rc] = (aw_a64[rc*16 +: 16] == RAM_LO_C[rc*16 +: 16]);
      assign ge_gt[rc] = (aw_a64[rc*16 +: 16] >  RAM_LO_C[rc*16 +: 16]);
      assign lt_eq[rc] = (aw_a64[rc*16 +: 16] == RAM_HI_C[rc*16 +: 16]);
      assign lt_lt[rc] = (aw_a64[rc*16 +: 16] <  RAM_HI_C[rc*16 +: 16]);
    end
    wire aw_ge_lo = ge_gt[3] | (ge_eq[3] & ge_gt[2]) | (ge_eq[3] & ge_eq[2] & ge_gt[1]) |
                    (ge_eq[3] & ge_eq[2] & ge_eq[1] & (ge_gt[0] | ge_eq[0]));
    wire aw_lt_hi = lt_lt[3] | (lt_eq[3] & lt_lt[2]) | (lt_eq[3] & lt_eq[2] & lt_lt[1]) |
                    (lt_eq[3] & lt_eq[2] & lt_eq[1] & lt_lt[0]);
    wire aw_hdr_elig = (up_req_i.aw.len == 8'd0) & (up_req_i.aw.size <= 3'd3) &
                       (up_req_i.aw.atop == '0)  & ~up_req_i.aw.lock & up_req_i.aw.cache[1];
    assign aw_in_ram  = aw_ge_lo & aw_lt_hi;
    wire   aw_elig_w  = aw_hdr_elig & aw_ge_lo & aw_lt_hi;
    assign aw_elig_in = aw_elig_w;

    logic wc_slots_empty, wc_all_drained;
    assign wc_slots_empty = !slot_valid_q[0] && !slot_valid_q[1];
    assign wc_all_drained = wc_slots_empty && (wc_ot_cnt_q == 5'd0) && (bf_cnt_q == 3'd0);
    assign wc_idle_o      = wc_all_drained && !aw_pend_v_q &&
                            !byp_w_act_q && (byp_b_ot_q == 4'd0);

    // Candidate address/metadata to merge (aw_pend_q takes priority over live aw)
    logic [AXI_ADDR_WIDTH-1:0] cand_addr;
    line_tag_t                 cand_line;
    word_idx_t                 cand_word;
    id_t                       cand_id;
    axi_pkg::cache_t           cand_cache;
    axi_pkg::prot_t            cand_prot;
    axi_pkg::qos_t             cand_qos;
    axi_pkg::region_t          cand_region;
    user_t                     cand_user;

    // 2-level <=4-load fanout tree on aw_pend_v_q AND cand_word!
    logic [7:0] apv_grp;
    for (genvar ag = 0; ag < 8; ag++) begin : gen_apv_g
      assign apv_grp[ag] = aw_pend_v_q;
    end
    wire [WORD_W-1:0] cand_word_raw = apv_grp[0] ? aw_pend_addr_q[LINE_OFF-1:3] : up_req_i.aw.addr[LINE_OFF-1:3];
    logic [5:0][WORD_W-1:0] cw_grp;
    for (genvar cg = 0; cg < 6; cg++) begin : gen_cw_g
      assign cw_grp[cg] = cand_word_raw;
    end
    assign cand_word   = cw_grp[0];
    assign cand_addr   = {cand_line, cw_grp[0], 3'b000};
    logic unused_cand_lsb;
    assign unused_cand_lsb = ^(aw_pend_addr_q[2:0] ^ up_req_i.aw.addr[2:0]);
    assign cand_id     = apv_grp[1] ? aw_pend_id_q     : up_req_i.aw.id;
    assign cand_cache  = apv_grp[1] ? aw_pend_cache_q  : up_req_i.aw.cache;
    assign cand_prot   = apv_grp[1] ? aw_pend_prot_q   : up_req_i.aw.prot;
    assign cand_qos    = apv_grp[2] ? aw_pend_qos_q    : up_req_i.aw.qos;
    assign cand_region = apv_grp[2] ? aw_pend_region_q : up_req_i.aw.region;
    assign cand_user   = apv_grp[2] ? aw_pend_user_q   : up_req_i.aw.user;
    for (genvar bg = 0; bg < ((AXI_ADDR_WIDTH - LINE_OFF + 7) / 8); bg++) begin : gen_cline_b
      localparam int unsigned LO = bg * 8;
      localparam int unsigned HI = ((LO + 7) < (AXI_ADDR_WIDTH - LINE_OFF)) ? (LO + 7) : (AXI_ADDR_WIDTH - LINE_OFF - 1);
      logic ap_b;
      assign ap_b = apv_grp[4 + (bg / 4)];
      assign cand_line[HI:LO] = ap_b ? aw_pend_addr_q[LINE_OFF + HI : LINE_OFF + LO]
                                     : up_req_i.aw.addr[LINE_OFF + HI : LINE_OFF + LO];
    end

    localparam word_idx_t LAST_WORD = WORD_W'(WORDS - 1);
    localparam int unsigned LINE_W = AXI_ADDR_WIDTH - LINE_OFF;
    localparam int unsigned LCHUNKS = (LINE_W + 15) / 16;

    logic [1:0] slot_open_s, slot_same_s, slot_contig_s, slot_hit_s;
    word_idx_t  slot_nfirst_s [2];
    word_idx_t  slot_nlast_s  [2];
    logic [1:0] slot_fullspan_s;

    for (genvar gs = 0; gs < 2; gs++) begin : gen_slot_cmp
      logic [LCHUNKS-1:0] leq_p, leq_l;
      word_idx_t          first_m1_s, last_p1_s;
      wire  [WORD_W-1:0]  pw_w = aw_pend_addr_q[LINE_OFF-1:3];
      wire  [WORD_W-1:0]  lw_w = up_req_i.aw.addr[LINE_OFF-1:3];
      for (genvar gc = 0; gc < LCHUNKS; gc++) begin : gen_lchk
        localparam int unsigned LO = gc * 16;
        localparam int unsigned HI = ((LO + 15) < LINE_W) ? (LO + 15) : (LINE_W - 1);
        assign leq_p[gc] = (slot_line_q[gs][HI:LO] == aw_pend_addr_q[LINE_OFF + HI : LINE_OFF + LO]);
        assign leq_l[gc] = (slot_line_q[gs][HI:LO] == up_req_i.aw.addr[LINE_OFF + HI : LINE_OFF + LO]);
      end
      assign first_m1_s  = slot_first_q[gs] - WORD_W'(1);
      assign last_p1_s   = slot_last_q[gs]  + WORD_W'(1);
      wire same_p = (&leq_p) && (slot_cache_q[gs] == aw_pend_cache_q) && (slot_prot_q[gs] == aw_pend_prot_q);
      wire same_l = (&leq_l) && (slot_cache_q[gs] == up_req_i.aw.cache) && (slot_prot_q[gs] == up_req_i.aw.prot);
      wire cntg_p = ((pw_w >= slot_first_q[gs]) && (pw_w <= slot_last_q[gs])) ||
                    ((slot_first_q[gs] != '0) && (pw_w == first_m1_s)) ||
                    ((slot_last_q[gs] != LAST_WORD) && (pw_w == last_p1_s));
      wire cntg_l = ((lw_w >= slot_first_q[gs]) && (lw_w <= slot_last_q[gs])) ||
                    ((slot_first_q[gs] != '0) && (lw_w == first_m1_s)) ||
                    ((slot_last_q[gs] != LAST_WORD) && (lw_w == last_p1_s));
      assign slot_open_s[gs]   = slot_valid_q[gs] && !slot_sealed_q[gs];
      assign slot_same_s[gs]   = apv_grp[3] ? same_p : same_l;
      assign slot_contig_s[gs] = apv_grp[3] ? cntg_p : cntg_l;
      assign slot_hit_s[gs]    = slot_open_s[gs] && (apv_grp[3] ? (same_p & cntg_p) : (same_l & cntg_l));
      assign slot_nfirst_s[gs] = (cw_grp[1] < slot_first_q[gs]) ? cw_grp[1] : slot_first_q[gs];
      assign slot_nlast_s[gs]  = (cw_grp[1] > slot_last_q[gs])  ? cw_grp[1] : slot_last_q[gs];
      assign slot_fullspan_s[gs] = (slot_nfirst_s[gs] == '0) && (slot_nlast_s[gs] == LAST_WORD);
    end

    // 2-level <=4-load fanout tree on hit_cur + per-word local merge_alloc_strb_w/rd_clear_w (<16 FO4 vs 34.4 FO4!)
    logic cur_open, hit_cur, alloc_cur, alloc_alt, can_take_cand;
    logic any_slot_free, slot_room_ok, base_take_ok;
    wire  hit_cur_raw = wr_slot_q ? slot_hit_s[1] : slot_hit_s[0];
    logic [5:0] hc_grp;
    for (genvar hg = 0; hg < 6; hg++) begin : gen_hc_grp
      assign hc_grp[hg] = hit_cur_raw;
    end
    assign cur_open      = wr_slot_q ? slot_open_s[1] : slot_open_s[0];
    assign hit_cur       = hc_grp[0];
    assign alloc_cur     = wr_slot_q ? !slot_valid_q[1] : !slot_valid_q[0];
    assign alloc_alt     = cur_open && (wr_slot_q ? !slot_valid_q[0] : !slot_valid_q[1]);
    assign any_slot_free = !slot_valid_q[0] || !slot_valid_q[1];
    assign slot_room_ok  = wr_slot_q ? (!slot_valid_q[1] || !slot_sealed_q[1])
                                     : (!slot_valid_q[0] || !slot_sealed_q[0]);
    wire bf_lt3       = ~(bf_cnt_q[2] | (bf_cnt_q[1] & bf_cnt_q[0]));
    assign base_take_ok  = ~byp_w_act_q & (byp_b_ot_q == 4'd0) & bf_lt3;
    assign can_take_cand = base_take_ok && (any_slot_free ? slot_room_ok : hc_grp[0]);

    logic dr_start, dr_done, wc_aw_fire, wc_b_ret, byp_aw_fire, byp_b_ret;
    logic do_merge, target_slot, bf_push, bf_pop, pend_cap;
    logic cur_fullspan, alloc_fullspan, seal_on_merge, seal_idle;
    logic merge_req_ready;

    // Wire-flattened dr_start_w & dr_done_w shave 4 FO4 off dr_aw_done_d / dr_w_done_d (<19 FO4 vs 23.25 FO4!)
    wire rd_slot_vld  = rd_slot_q ? slot_valid_q[1]  : slot_valid_q[0];
    wire rd_slot_sld  = rd_slot_q ? slot_sealed_q[1] : slot_sealed_q[0];
    wire rd_slot_end  = (dr_beat_q == (rd_slot_q ? slot_last_q[1] : slot_last_q[0]));
    wire dr_start_w   = ~dr_active_q & ~byp_w_act_q & (byp_b_ot_q == 4'd0) &
                        rd_slot_vld & rd_slot_sld & ~wc_ot_cnt_q[4];
    wire dr_done_w    = dr_active_q & (dr_aw_done_q | dn_resp_i.aw_ready) &
                        (dr_w_done_q | (dn_resp_i.w_ready & rd_slot_end));
    assign dr_start   = dr_start_w;
    assign wc_aw_fire = dr_active_q && !dr_aw_done_q && dn_resp_i.aw_ready;
    assign dr_done    = dr_done_w;

    // <=4-load fanout copies on merge_req_ready & pend_cap + bit-level <3 / <15 tests (<18 FO4 vs 24.02 FO4!)
    wire merge_req_raw = base_take_ok & up_req_i.w_valid &
                         (apv_grp[7] | (up_req_i.aw_valid & ~up_req_i.ar_valid & aw_elig_w));
    logic [3:0] mrr_grp;
    for (genvar mg = 0; mg < 4; mg++) begin : gen_mrr_g
      assign mrr_grp[mg] = merge_req_raw;
    end
    assign merge_req_ready = mrr_grp[0];
    assign do_merge = mrr_grp[0] & (any_slot_free ? slot_room_ok : hc_grp[0]);
    wire byp_idle_aw  = ~byp_w_act_q & ~apv_grp[7] & up_req_i.aw_valid & ~up_req_i.ar_valid;
    wire byp_ot_zero  = (byp_b_ot_q == 4'd0);
    wire pend_cap_raw = byp_idle_aw & aw_elig_w & byp_ot_zero & ~up_req_i.w_valid & bf_lt3;
    logic [2:0] pc_grp;
    for (genvar pg = 0; pg < 3; pg++) begin : gen_pc_g
      assign pc_grp[pg] = pend_cap_raw;
    end
    assign pend_cap    = pc_grp[0];
    assign byp_aw_fire = byp_idle_aw & ~(aw_elig_w & byp_ot_zero) &
                         wc_all_drained & ~dr_active_q & ~(&byp_b_ot_q) & dn_resp_i.aw_ready;

    assign target_slot    = (!hc_grp[1] && alloc_alt) ? ~wr_slot_q : wr_slot_q;
    assign cur_fullspan   = wr_slot_q ? slot_fullspan_s[1] : slot_fullspan_s[0];
    assign alloc_fullspan = (cand_word == '0) && (cand_word == LAST_WORD);
    wire   seal_mrg_w     = (hc_grp[1] ? cur_fullspan : alloc_fullspan) | flush_i | up_req_i.ar_valid;
    wire   seal_idl_w     = flush_i | up_req_i.ar_valid | (idle_cnt_q >= IDLE_W'(IDLE_TIMEOUT)) |
                            (apv_grp[7] ? ~hc_grp[1] : (up_req_i.aw_valid & (~aw_elig_w | ~hc_grp[1])));
    assign seal_on_merge  = seal_mrg_w;
    assign seal_idle      = seal_idl_w;

    assign bf_push   = mrr_grp[0] & (any_slot_free ? slot_room_ok : hc_grp[2]);
    assign bf_pop    = (bf_cnt_q != 3'd0) && up_req_i.b_ready;
    assign wc_b_ret  = (wc_ot_cnt_q != 5'd0) && dn_resp_i.b_valid;
    assign byp_b_ret = (wc_ot_cnt_q == 5'd0) && (byp_b_ot_q != 4'd0) &&
                       (bf_cnt_q == 3'd0) && dn_resp_i.b_valid && up_req_i.b_ready;

    logic do_merge_ptr;
    logic [1:0] do_merge_vld_s, do_merge_span_s, do_merge_w_lo_s, do_merge_w_hi_s;
    assign do_merge_ptr = mrr_grp[1] & (any_slot_free ? slot_room_ok : hc_grp[2]);
    for (genvar gs = 0; gs < 2; gs++) begin : gen_dm_copies
      assign do_merge_vld_s[gs]  = mrr_grp[1 + gs] & (any_slot_free ? slot_room_ok : hc_grp[2 + gs]);
      assign do_merge_span_s[gs] = mrr_grp[1 + gs] & (any_slot_free ? slot_room_ok : hc_grp[2 + gs]);
      assign do_merge_w_lo_s[gs] = mrr_grp[2 + gs] & (any_slot_free ? slot_room_ok : hc_grp[4 + gs]);
      assign do_merge_w_hi_s[gs] = mrr_grp[2 + gs] & (any_slot_free ? slot_room_ok : hc_grp[4 + gs]);
    end

    // Wire-flattened per-slot valid/sealed/first/last continuous assigns (<18 FO4 vs 26.05 FO4!)
    for (genvar gs = 0; gs < 2; gs++) begin : gen_slot_upd
      wire is_wr_s  = (wr_slot_q == 1'(gs));
      wire is_rd_s  = (rd_slot_q == 1'(gs));
      wire is_tgt_s = (~hc_grp[4 + gs] & alloc_alt) ? (wr_slot_q != 1'(gs)) : is_wr_s;
      wire rd_clear_s = dr_done & is_rd_s;
      wire dm_v_s     = do_merge_vld_s[gs];
      wire dm_sp_s    = do_merge_span_s[gs];
      wire m_hit_v_s  = dm_v_s  &  hc_grp[2 + gs] & is_wr_s;
      wire m_alc_v_s  = dm_v_s  & ~hc_grp[2 + gs] & is_tgt_s;
      wire m_hit_sp_s = dm_sp_s &  hc_grp[2 + gs] & is_wr_s;
      wire m_alc_sp_s = dm_sp_s & ~hc_grp[2 + gs] & is_tgt_s;
      wire merge_alloc_strb_s = dm_sp_s & ~hc_grp[4 + gs] & is_tgt_s;

      wire vld_after_clr = rd_clear_s ? 1'b0 : slot_valid_q[gs];
      assign slot_valid_d[gs] = m_alc_v_s ? 1'b1 : vld_after_clr;

      wire sld_after_clr = rd_clear_s ? 1'b0 : slot_sealed_q[gs];
      wire sld_mrg       = m_alc_v_s ? seal_mrg_w :
                           ((m_hit_v_s & seal_mrg_w) | (~hc_grp[2 + gs] & alloc_alt & is_wr_s) | sld_after_clr);
      assign slot_sealed_d[gs] = dm_v_s ? sld_mrg : ((cur_open & is_wr_s & seal_idl_w) ? 1'b1 : sld_after_clr);

      assign slot_first_d[gs] = m_hit_sp_s ? slot_nfirst_s[gs] : (m_alc_sp_s ? cw_grp[1] : slot_first_q[gs]);
      assign slot_last_d[gs]  = m_hit_sp_s ? slot_nlast_s[gs]  : (m_alc_sp_s ? cw_grp[1] : slot_last_q[gs]);

      // A146 byte-sliced slot_line_d + independent header assigns eliminate 7-LHS 64-load bundle!
      for (genvar bg = 0; bg < (LINE_W + 7) / 8; bg++) begin : gen_sline_b
        localparam int unsigned LO = bg * 8;
        localparam int unsigned HI = ((LO + 7) < LINE_W) ? (LO + 7) : (LINE_W - 1);
        logic sv_b;
        assign sv_b = slot_valid_q[gs];
        assign slot_line_d[gs][HI:LO] = sv_b ? slot_line_q[gs][HI:LO] : cand_line[HI:LO];
      end
      logic sv_hdr;
      assign sv_hdr = slot_valid_q[gs];
      assign slot_id_d[gs]     = sv_hdr ? slot_id_q[gs]     : cand_id;
      assign slot_cache_d[gs]  = sv_hdr ? slot_cache_q[gs]  : cand_cache;
      assign slot_prot_d[gs]   = sv_hdr ? slot_prot_q[gs]   : cand_prot;
      assign slot_qos_d[gs]    = sv_hdr ? slot_qos_q[gs]    : cand_qos;
      assign slot_region_d[gs] = sv_hdr ? slot_region_q[gs] : cand_region;
      assign slot_user_d[gs]   = sv_hdr ? slot_user_q[gs]   : cand_user;

      for (genvar gw = 0; gw < WORDS; gw++) begin : gen_word
        wire dm_w       = (gw < (WORDS / 2)) ? do_merge_w_lo_s[gs] : do_merge_w_hi_s[gs];
        wire word_wr_w  = dm_w & is_tgt_s & (cw_grp[2 + gs * 2 + ((gw >= (WORDS / 2)) ? 1 : 0)] == WORD_W'(gw));
        logic [3:0] ww_q;
        for (genvar wq = 0; wq < 4; wq++) begin : gen_wwq
          assign ww_q[wq] = word_wr_w;
        end
        logic [1:0] cs_q;
        assign cs_q[0] = merge_alloc_strb_s | rd_clear_s;
        assign cs_q[1] = merge_alloc_strb_s | rd_clear_s;
        for (genvar gb = 0; gb < 8; gb++) begin : gen_byte
          wire byte_we_d = ww_q[gb / 4]     & up_req_i.w.strb[gb];
          wire byte_we_s = ww_q[2 + gb / 4] & up_req_i.w.strb[gb];
          assign slot_data_d[gs][gw][gb*8 +: 8] =
              byte_we_d ? up_req_i.w.data[gb*8 +: 8] : slot_data_q[gs][gw][gb*8 +: 8];
          assign slot_strb_d[gs][gw][gb] =
              byte_we_s ? 1'b1 : (cs_q[gb / 4] ? 1'b0 : slot_strb_q[gs][gw][gb]);
        end
      end
    end

    // Independent continuous assigns for wr_slot_d / rd_slot_d / idle_cnt_d (<16 FO4 vs 36.12 FO4!)
    assign rd_slot_d  = dr_done ? ~rd_slot_q : rd_slot_q;
    assign idle_cnt_d = (!do_merge_ptr && cur_open && !seal_idle) ? (idle_cnt_q + IDLE_W'(1)) : '0;
    wire wr_flip_mrg  = seal_on_merge ? (target_slot == wr_slot_q) : (!hc_grp[1] && alloc_alt);
    assign wr_slot_d  = (do_merge_ptr ? wr_flip_mrg : (cur_open && seal_idle)) ? ~wr_slot_q : wr_slot_q;

    // Independent continuous assigns for p_drain_fsm eliminate 4-LHS dr_beat_d bundle!
    wire dr_w_step_done = ~dr_w_done_q & dn_resp_i.w_ready & rd_slot_end;
    wire dr_w_step_inc  = ~dr_w_done_q & dn_resp_i.w_ready & ~rd_slot_end;
    assign dr_active_d  = dr_start_w ? 1'b1 : (dr_active_q ? ~dr_done_w : 1'b0);
    assign dr_aw_done_d = (~dr_start_w & dr_active_q & ~dr_done_w) & (dr_aw_done_q | dn_resp_i.aw_ready);
    assign dr_w_done_d  = (~dr_start_w & dr_active_q & ~dr_done_w) & (dr_w_done_q  | dr_w_step_done);
    assign dr_beat_d    = dr_start_w ? (rd_slot_q ? slot_first_q[1] : slot_first_q[0]) :
                          ((dr_active_q && dr_w_step_inc) ? (dr_beat_q + WORD_W'(1)) : dr_beat_q);

    for (genvar bg = 0; bg < (AXI_ADDR_WIDTH + 7) / 8; bg++) begin : gen_awp_adr_b
      localparam int unsigned LO = bg * 8;
      localparam int unsigned HI = ((LO + 7) < AXI_ADDR_WIDTH) ? (LO + 7) : (AXI_ADDR_WIDTH - 1);
      logic pc_b;
      assign pc_b = pc_grp[1 + (bg / 4)];
      assign aw_pend_addr_d[HI:LO] = pc_b ? up_req_i.aw.addr[HI:LO] : aw_pend_addr_q[HI:LO];
    end
    logic pc_hdr;
    assign pc_hdr = pc_grp[0];
    assign aw_pend_id_d     = pc_hdr ? up_req_i.aw.id     : aw_pend_id_q;
    assign aw_pend_cache_d  = pc_hdr ? up_req_i.aw.cache  : aw_pend_cache_q;
    assign aw_pend_prot_d   = pc_hdr ? up_req_i.aw.prot   : aw_pend_prot_q;
    assign aw_pend_qos_d    = pc_hdr ? up_req_i.aw.qos    : aw_pend_qos_q;
    assign aw_pend_region_d = pc_hdr ? up_req_i.aw.region : aw_pend_region_q;
    assign aw_pend_user_d   = pc_hdr ? up_req_i.aw.user   : aw_pend_user_q;

    // Independent continuous assigns for aw_pend_v_d & byp_w_act_d!
    wire byp_w_last_fire = up_req_i.w_valid & dn_resp_i.w_ready & up_req_i.w.last;
    assign aw_pend_v_d   = (~byp_w_act_q & apv_grp[7] & up_req_i.w_valid & can_take_cand) ? 1'b0
                         : (pc_grp[0] ? 1'b1 : aw_pend_v_q);
    assign byp_w_act_d   = byp_w_act_q ? ~byp_w_last_fire : (byp_aw_fire & ~byp_w_last_fire);

    // Early-B FIFO slot `bf_wr_q` is unallocated whenever `bf_cnt_q < 3'd3`
    // (only `[bf_rd_q .. bf_rd_q + bf_cnt_q - 1]` are ever read), so capturing
    // `cand_id`/`cand_user` off flop-only `(bf_cnt_q < 3'd3) && (bf_wr_q == gf)`
    // detaches `bf_id_d`/`bf_user_d` completely from `hit_cur`/`do_merge`.
    for (genvar gf = 0; gf < 4; gf++) begin : gen_bf_row
      wire bf_slot_free_wr = (bf_cnt_q < 3'd3) && (bf_wr_q == 2'(gf));
      assign bf_id_d[gf]   = bf_slot_free_wr ? cand_id   : bf_id_q[gf];
      assign bf_user_d[gf] = bf_slot_free_wr ? cand_user : bf_user_q[gf];
    end

    always_comb begin : p_cnts
      bf_wr_d = bf_push ? (bf_wr_q + 2'd1) : bf_wr_q;
      bf_rd_d = bf_pop  ? (bf_rd_q + 2'd1) : bf_rd_q;
      unique case ({bf_push, bf_pop})
        2'b10:   bf_cnt_d = bf_cnt_q + 3'd1;
        2'b01:   bf_cnt_d = bf_cnt_q - 3'd1;
        default: bf_cnt_d = bf_cnt_q;
      endcase
      unique case ({wc_aw_fire, wc_b_ret})
        2'b10:   wc_ot_cnt_d = wc_ot_cnt_q + 5'd1;
        2'b01:   wc_ot_cnt_d = wc_ot_cnt_q - 5'd1;
        default: wc_ot_cnt_d = wc_ot_cnt_q;
      endcase
      unique case ({byp_aw_fire, byp_b_ret})
        2'b10:   byp_b_ot_d = byp_b_ot_q + 4'd1;
        2'b01:   byp_b_ot_d = byp_b_ot_q - 4'd1;
        default: byp_b_ot_d = byp_b_ot_q;
      endcase
    end

    // Independent per-channel AXI output assigns + A146 byte-sliced AW/W/AR muxes (<16 FO4 vs 22.07 FO4!)
    assign wc_merge_o        = do_merge & hc_grp[0];
    assign wc_burst_o        = wc_aw_fire;
    assign up_resp_o.r       = dn_resp_i.r;
    assign up_resp_o.r_valid = dn_resp_i.r_valid;
    assign dn_req_o.r_ready  = up_req_i.r_ready;

    wire ar_pass_en          = wc_all_drained & ~apv_grp[7];
    assign dn_req_o.ar_valid = ar_pass_en & up_req_i.ar_valid;
    assign up_resp_o.ar_ready= ar_pass_en & dn_resp_i.ar_ready;
    localparam int unsigned WC_AR_W = $bits(dn_req_o.ar);
    wire [WC_AR_W-1:0] up_ar_pk = up_req_i.ar;
    logic [WC_AR_W-1:0] dn_ar_pk;
    for (genvar bg = 0; bg < (WC_AR_W + 7) / 8; bg++) begin : gen_wc_ar_b
      localparam int unsigned LO = bg * 8;
      localparam int unsigned HI = ((LO + 7) < WC_AR_W) ? (LO + 7) : (WC_AR_W - 1);
      logic ap_b;
      assign ap_b = ar_pass_en;
      assign dn_ar_pk[HI:LO] = ap_b ? up_ar_pk[HI:LO] : '0;
    end
    assign dn_req_o.ar = dn_ar_pk;

    wire wc_ot_nz  = (wc_ot_cnt_q != 5'd0);
    wire byp_ot_nz = (byp_b_ot_q  != 4'd0);
    wire bf_nz     = (bf_cnt_q    != 3'd0);
    assign dn_req_o.b_ready = wc_ot_nz ? 1'b1 : ((byp_ot_nz & ~bf_nz) ? up_req_i.b_ready : 1'b0);

    wire b_from_byp         = ~bf_nz & ~wc_ot_nz & byp_ot_nz;
    assign up_resp_o.b_valid= bf_nz ? 1'b1 : (b_from_byp ? dn_resp_i.b_valid : 1'b0);
    assign up_resp_o.b.id   = bf_nz ? bf_id_q[bf_rd_q]   : (b_from_byp ? dn_resp_i.b.id   : '0);
    assign up_resp_o.b.resp = bf_nz ? axi_pkg::RESP_OKAY : (b_from_byp ? dn_resp_i.b.resp : '0);
    assign up_resp_o.b.user = bf_nz ? bf_user_q[bf_rd_q] : (b_from_byp ? dn_resp_i.b.user : '0);

    wire dr_aw_en   = dr_active_q & ~dr_aw_done_q;
    wire byp_aw_win = byp_idle_aw & ~(aw_elig_w & byp_ot_zero) & wc_all_drained & ~dr_active_q & ~(&byp_b_ot_q);
    wire byp_aw_en  = ~dr_aw_en & byp_aw_win;
    assign dn_req_o.aw_valid = dr_aw_en | byp_aw_win;

    // Static rd_slot_q muxes for drain AW/W!
    wire [WORD_W-1:0] rd_first = rd_slot_q ? slot_first_q[1] : slot_first_q[0];
    wire [WORD_W-1:0] rd_last  = rd_slot_q ? slot_last_q[1]  : slot_last_q[0];
    var type(dn_req_o.aw) dr_aw_pkt;
    always_comb begin : p_dr_aw_pkt
      dr_aw_pkt        = '0;
      dr_aw_pkt.id     = rd_slot_q ? slot_id_q[1]     : slot_id_q[0];
      dr_aw_pkt.addr   = {rd_slot_q ? slot_line_q[1] : slot_line_q[0], rd_first, 3'b000};
      dr_aw_pkt.len    = {{(8-WORD_W){1'b0}}, word_idx_t'(rd_last - rd_first)};
      dr_aw_pkt.size   = 3'd3;
      dr_aw_pkt.burst  = axi_pkg::BURST_INCR;
      dr_aw_pkt.cache  = rd_slot_q ? slot_cache_q[1]  : slot_cache_q[0];
      dr_aw_pkt.prot   = rd_slot_q ? slot_prot_q[1]   : slot_prot_q[0];
      dr_aw_pkt.qos    = rd_slot_q ? slot_qos_q[1]    : slot_qos_q[0];
      dr_aw_pkt.region = rd_slot_q ? slot_region_q[1] : slot_region_q[0];
      dr_aw_pkt.user   = rd_slot_q ? slot_user_q[1]   : slot_user_q[0];
    end
    localparam int unsigned WC_AW_W = $bits(dn_req_o.aw);
    wire [WC_AW_W-1:0] dr_aw_pk = dr_aw_pkt;
    wire [WC_AW_W-1:0] up_aw_pk = up_req_i.aw;
    logic [WC_AW_W-1:0] dn_aw_pk;
    for (genvar bg = 0; bg < (WC_AW_W + 7) / 8; bg++) begin : gen_wc_aw_b
      localparam int unsigned LO = bg * 8;
      localparam int unsigned HI = ((LO + 7) < WC_AW_W) ? (LO + 7) : (WC_AW_W - 1);
      logic da_b, ba_b;
      assign da_b = dr_aw_en;
      assign ba_b = byp_aw_en;
      assign dn_aw_pk[HI:LO] = da_b ? dr_aw_pk[HI:LO] : (ba_b ? up_aw_pk[HI:LO] : '0);
    end
    assign dn_req_o.aw = dn_aw_pk;

    wire dr_w_en   = dr_active_q & ~dr_w_done_q & ~byp_w_act_q;
    wire byp_w_en  = byp_w_act_q | (byp_aw_win & dn_resp_i.aw_ready);
    assign dn_req_o.w_valid = byp_w_en ? up_req_i.w_valid : dr_w_en;
    wire [63:0] dr_wdata = rd_slot_q ? slot_data_q[1][dr_beat_q] : slot_data_q[0][dr_beat_q];
    wire [7:0]  dr_wstrb = rd_slot_q ? slot_strb_q[1][dr_beat_q] : slot_strb_q[0][dr_beat_q];
    for (genvar gb = 0; gb < 8; gb++) begin : gen_wc_wd_b
      logic bw_b, dw_b;
      assign bw_b = byp_w_en;
      assign dw_b = dr_w_en;
      assign dn_req_o.w.data[gb*8 +: 8] = bw_b ? up_req_i.w.data[gb*8 +: 8] : (dw_b ? dr_wdata[gb*8 +: 8] : 8'h00);
    end
    assign dn_req_o.w.strb = byp_w_en ? up_req_i.w.strb : (dr_w_en ? dr_wstrb    : 8'h00);
    assign dn_req_o.w.last = byp_w_en ? up_req_i.w.last : (dr_w_en ? rd_slot_end : 1'b0);
    assign dn_req_o.w.user = byp_w_en ? up_req_i.w.user : '0;

    // Independent fast ready outputs (wire-flattened can_take_raw shaves 4 FO4 -> <18 FO4!)
    wire mrg_aw_elig_ok     = aw_elig_w & byp_ot_zero;
    wire can_take_out       = base_take_ok & (any_slot_free ? slot_room_ok : hit_cur_raw);
    wire byp_can_go         = wc_all_drained & ~dr_active_q & ~(&byp_b_ot_q) & dn_resp_i.aw_ready;
    assign up_resp_o.aw_ready = byp_idle_aw &
                                (mrg_aw_elig_ok ? (up_req_i.w_valid ? can_take_out : bf_lt3) : byp_can_go);
    assign up_resp_o.w_ready  = byp_w_act_q ? dn_resp_i.w_ready :
                                apv_grp[7]  ? (up_req_i.w_valid & can_take_out) :
                                (byp_idle_aw & (mrg_aw_elig_ok ? (up_req_i.w_valid & can_take_out)
                                                               : (byp_can_go & dn_resp_i.w_ready)));

    // Split 36-LHS sequential block into independent per-domain always_ff blocks!
    for (genvar gs = 0; gs < 2; gs++) begin : gen_wc_slot_ff
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_sv_ff
        if (!rst_ni) begin slot_valid_q[gs] <= 1'b0; slot_sealed_q[gs] <= 1'b0; end
        else         begin slot_valid_q[gs] <= slot_valid_d[gs]; slot_sealed_q[gs] <= slot_sealed_d[gs]; end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_sp_ff
        if (!rst_ni) begin slot_first_q[gs] <= '0; slot_last_q[gs] <= '0; end
        else         begin slot_first_q[gs] <= slot_first_d[gs]; slot_last_q[gs] <= slot_last_d[gs]; end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_sl_ff
        if (!rst_ni) slot_line_q[gs] <= '0;
        else         slot_line_q[gs] <= slot_line_d[gs];
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_sh_ff
        if (!rst_ni) begin
          slot_id_q[gs] <= '0; slot_cache_q[gs] <= '0; slot_prot_q[gs] <= '0;
          slot_qos_q[gs] <= '0; slot_region_q[gs] <= '0; slot_user_q[gs] <= '0;
        end else begin
          slot_id_q[gs] <= slot_id_d[gs]; slot_cache_q[gs] <= slot_cache_d[gs]; slot_prot_q[gs] <= slot_prot_d[gs];
          slot_qos_q[gs] <= slot_qos_d[gs]; slot_region_q[gs] <= slot_region_d[gs]; slot_user_q[gs] <= slot_user_d[gs];
        end
      end
      for (genvar gw = 0; gw < WORDS; gw++) begin : gen_wd_ff
        always_ff @(posedge clk_i or negedge rst_ni) begin : p_dt_ff
          if (!rst_ni) begin slot_data_q[gs][gw] <= '0; slot_strb_q[gs][gw] <= '0; end
          else         begin slot_data_q[gs][gw] <= slot_data_d[gs][gw]; slot_strb_q[gs][gw] <= slot_strb_d[gs][gw]; end
        end
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_wc_ptr_ff
      if (!rst_ni) begin wr_slot_q <= 1'b0; rd_slot_q <= 1'b0; idle_cnt_q <= '0; end
      else         begin wr_slot_q <= wr_slot_d; rd_slot_q <= rd_slot_d; idle_cnt_q <= idle_cnt_d; end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_wc_dr_ff
      if (!rst_ni) begin dr_active_q <= 1'b0; dr_aw_done_q <= 1'b0; dr_w_done_q <= 1'b0; dr_beat_q <= '0; end
      else         begin dr_active_q <= dr_active_d; dr_aw_done_q <= dr_aw_done_d; dr_w_done_q <= dr_w_done_d; dr_beat_q <= dr_beat_d; end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_wc_bf_ff
      if (!rst_ni) begin
        wc_ot_cnt_q <= '0; bf_id_q <= '0; bf_user_q <= '0; bf_rd_q <= '0; bf_wr_q <= '0; bf_cnt_q <= '0; byp_b_ot_q <= '0;
      end else begin
        wc_ot_cnt_q <= wc_ot_cnt_d; bf_id_q <= bf_id_d; bf_user_q <= bf_user_d; bf_rd_q <= bf_rd_d; bf_wr_q <= bf_wr_d; bf_cnt_q <= bf_cnt_d; byp_b_ot_q <= byp_b_ot_d;
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_wc_pnd_ff
      if (!rst_ni) begin
        aw_pend_v_q <= 1'b0; aw_pend_addr_q <= '0; aw_pend_id_q <= '0; aw_pend_cache_q <= '0;
        aw_pend_prot_q <= '0; aw_pend_qos_q <= '0; aw_pend_region_q <= '0; aw_pend_user_q <= '0; byp_w_act_q <= 1'b0;
      end else begin
        aw_pend_v_q <= aw_pend_v_d; aw_pend_addr_q <= aw_pend_addr_d; aw_pend_id_q <= aw_pend_id_d; aw_pend_cache_q <= aw_pend_cache_d;
        aw_pend_prot_q <= aw_pend_prot_d; aw_pend_qos_q <= aw_pend_qos_d; aw_pend_region_q <= aw_pend_region_d; aw_pend_user_q <= aw_pend_user_d; byp_w_act_q <= byp_w_act_d;
      end
    end

  end

endmodule

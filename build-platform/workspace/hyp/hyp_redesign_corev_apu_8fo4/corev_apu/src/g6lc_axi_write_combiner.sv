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

    // Eligibility predicate on live upstream AW
    logic aw_in_ram, aw_elig_in;
    assign aw_in_ram  = (64'(up_req_i.aw.addr) >= RamBase) &&
                        (64'(up_req_i.aw.addr) < (RamBase + RamBytes));
    assign aw_elig_in = (up_req_i.aw.len == 8'd0) &&
                        (up_req_i.aw.size <= 3'd3) &&
                        (up_req_i.aw.atop == '0) &&
                        !up_req_i.aw.lock &&
                        up_req_i.aw.cache[1] &&
                        aw_in_ram;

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

    assign cand_addr   = aw_pend_v_q ? aw_pend_addr_q   : up_req_i.aw.addr;
    assign cand_line   = cand_addr[AXI_ADDR_WIDTH-1:LINE_OFF];
    assign cand_word   = cand_addr[LINE_OFF-1:3];
    logic unused_cand_lsb;
    assign unused_cand_lsb = ^cand_addr[2:0];
    assign cand_id     = aw_pend_v_q ? aw_pend_id_q     : up_req_i.aw.id;
    assign cand_cache  = aw_pend_v_q ? aw_pend_cache_q  : up_req_i.aw.cache;
    assign cand_prot   = aw_pend_v_q ? aw_pend_prot_q   : up_req_i.aw.prot;
    assign cand_qos    = aw_pend_v_q ? aw_pend_qos_q    : up_req_i.aw.qos;
    assign cand_region = aw_pend_v_q ? aw_pend_region_q : up_req_i.aw.region;
    assign cand_user   = aw_pend_v_q ? aw_pend_user_q   : up_req_i.aw.user;

    // Parallel per-slot chunked tag + contiguity compare eliminates the 58-bit
    // dynamic `slot_line_q[wr_slot_q]` mux and splits the 2-slot ping-pong
    // storage into stationary per-slot/per-word domains.
    localparam word_idx_t LAST_WORD = WORD_W'(WORDS - 1);
    localparam int unsigned LINE_W = AXI_ADDR_WIDTH - LINE_OFF;
    localparam int unsigned LCHUNKS = (LINE_W + 15) / 16;

    logic [1:0] slot_open_s, slot_same_s, slot_contig_s, slot_hit_s;
    word_idx_t  slot_nfirst_s [2];
    word_idx_t  slot_nlast_s  [2];
    logic [1:0] slot_fullspan_s;

    for (genvar gs = 0; gs < 2; gs++) begin : gen_slot_cmp
      logic [LCHUNKS-1:0] leq_c;
      word_idx_t          first_m1_s, last_p1_s;
      for (genvar gc = 0; gc < LCHUNKS; gc++) begin : gen_lchk
        localparam int unsigned LO = gc * 16;
        localparam int unsigned HI = ((LO + 15) < LINE_W) ? (LO + 15) : (LINE_W - 1);
        assign leq_c[gc] = (slot_line_q[gs][HI:LO] == cand_line[HI:LO]);
      end
      assign first_m1_s        = slot_first_q[gs] - WORD_W'(1);
      assign last_p1_s         = slot_last_q[gs]  + WORD_W'(1);
      assign slot_open_s[gs]   = slot_valid_q[gs] && !slot_sealed_q[gs];
      assign slot_same_s[gs]   = (&leq_c) &&
                                 (slot_cache_q[gs] == cand_cache) &&
                                 (slot_prot_q[gs]  == cand_prot);
      assign slot_contig_s[gs] = ((cand_word >= slot_first_q[gs]) &&
                                  (cand_word <= slot_last_q[gs])) ||
                                 ((slot_first_q[gs] != '0) &&
                                  (cand_word == first_m1_s)) ||
                                 ((slot_last_q[gs] != LAST_WORD) &&
                                  (cand_word == last_p1_s));
      assign slot_hit_s[gs]    = slot_open_s[gs] && slot_same_s[gs] && slot_contig_s[gs];
      assign slot_nfirst_s[gs] = (cand_word < slot_first_q[gs]) ? cand_word : slot_first_q[gs];
      assign slot_nlast_s[gs]  = (cand_word > slot_last_q[gs])  ? cand_word : slot_last_q[gs];
      assign slot_fullspan_s[gs] = (slot_nfirst_s[gs] == '0) && (slot_nlast_s[gs] == LAST_WORD);
    end

    // Exact room identity: `(hit_cur || alloc_cur || alloc_alt)` reduces to
    // flop-only `slot_room_ok` whenever at least one slot is invalid, depending
    // on `hit_cur` ONLY when both slots are valid and wr_slot_q is unsealed.
    logic cur_open, hit_cur, alloc_cur, alloc_alt, can_take_cand;
    logic any_slot_free, slot_room_ok, base_take_ok;
    assign cur_open      = wr_slot_q ? slot_open_s[1] : slot_open_s[0];
    assign hit_cur       = wr_slot_q ? slot_hit_s[1]  : slot_hit_s[0];
    assign alloc_cur     = wr_slot_q ? !slot_valid_q[1] : !slot_valid_q[0];
    assign alloc_alt     = cur_open && (wr_slot_q ? !slot_valid_q[0] : !slot_valid_q[1]);
    assign any_slot_free = !slot_valid_q[0] || !slot_valid_q[1];
    assign slot_room_ok  = wr_slot_q ? (!slot_valid_q[1] || !slot_sealed_q[1])
                                     : (!slot_valid_q[0] || !slot_sealed_q[0]);
    assign base_take_ok  = !byp_w_act_q && (byp_b_ot_q == 4'd0) && (bf_cnt_q < 3'd3);
    assign can_take_cand = base_take_ok && (any_slot_free ? slot_room_ok : hit_cur);

    logic dr_start, dr_done, wc_aw_fire, wc_b_ret, byp_aw_fire, byp_b_ret;
    logic do_merge, target_slot, bf_push, bf_pop, pend_cap;
    logic cur_fullspan, alloc_fullspan, seal_on_merge, seal_idle;
    logic merge_req_ready;

    assign dr_start = !dr_active_q && !byp_w_act_q && (byp_b_ot_q == 4'd0) &&
                      slot_valid_q[rd_slot_q] && slot_sealed_q[rd_slot_q] &&
                      (wc_ot_cnt_q < 5'd16);
    assign wc_aw_fire = dr_active_q && !dr_aw_done_q && dn_resp_i.aw_ready;
    assign dr_done    = dr_active_q &&
                        (dr_aw_done_q || dn_resp_i.aw_ready) &&
                        (dr_w_done_q  || (dn_resp_i.w_ready && (dr_beat_q == slot_last_q[rd_slot_q])));

    assign merge_req_ready = base_take_ok && up_req_i.w_valid &&
                             (aw_pend_v_q || (up_req_i.aw_valid && !up_req_i.ar_valid && aw_elig_in));
    assign do_merge = merge_req_ready && (any_slot_free ? slot_room_ok : hit_cur);
    assign pend_cap = !byp_w_act_q && !aw_pend_v_q &&
                      up_req_i.aw_valid && !up_req_i.ar_valid &&
                      aw_elig_in && (byp_b_ot_q == 4'd0) &&
                      !up_req_i.w_valid && (bf_cnt_q < 3'd3);
    assign byp_aw_fire = !byp_w_act_q && !aw_pend_v_q &&
                         up_req_i.aw_valid && !up_req_i.ar_valid &&
                         !(aw_elig_in && (byp_b_ot_q == 4'd0)) &&
                         wc_all_drained && !dr_active_q && (byp_b_ot_q < 4'd15) &&
                         dn_resp_i.aw_ready;

    assign target_slot    = (!hit_cur && alloc_alt) ? ~wr_slot_q : wr_slot_q;
    assign cur_fullspan   = wr_slot_q ? slot_fullspan_s[1] : slot_fullspan_s[0];
    assign alloc_fullspan = (cand_word == '0) && (cand_word == LAST_WORD);
    assign seal_on_merge  = (hit_cur ? cur_fullspan : alloc_fullspan) || flush_i || up_req_i.ar_valid;
    assign seal_idle      = flush_i || up_req_i.ar_valid || (idle_cnt_q >= IDLE_W'(IDLE_TIMEOUT)) ||
                            (aw_pend_v_q && !hit_cur) ||
                            (!aw_pend_v_q && up_req_i.aw_valid && (!aw_elig_in || !hit_cur));

    assign bf_push   = merge_req_ready && (any_slot_free ? slot_room_ok : hit_cur);
    assign bf_pop    = (bf_cnt_q != 3'd0) && up_req_i.b_ready;
    assign wc_b_ret  = (wc_ot_cnt_q != 5'd0) && dn_resp_i.b_valid;
    assign byp_b_ret = (wc_ot_cnt_q == 5'd0) && (byp_b_ot_q != 4'd0) &&
                       (bf_cnt_q == 3'd0) && dn_resp_i.b_valid && up_req_i.b_ready;

    // Independent per-consumer merge strobes; furthermore, `slot_line_q[gs]..slot_user_q[gs]`
    // are ONLY allocated into a slot whose `slot_valid_q[gs] == 1'b0` (dead/unowned),
    // so gating header capture on `!slot_valid_q[gs]` is 100% observationally identical
    // while removing 140 bits of load from `hit_cur`/`do_merge`.
    logic do_merge_ptr;
    logic [1:0] do_merge_vld_s, do_merge_span_s, do_merge_w_lo_s, do_merge_w_hi_s;
    assign do_merge_ptr = merge_req_ready && (any_slot_free ? slot_room_ok : hit_cur);
    for (genvar gs = 0; gs < 2; gs++) begin : gen_dm_copies
      assign do_merge_vld_s[gs]  = merge_req_ready && (any_slot_free ? slot_room_ok : hit_cur);
      assign do_merge_span_s[gs] = merge_req_ready && (any_slot_free ? slot_room_ok : hit_cur);
      assign do_merge_w_lo_s[gs] = merge_req_ready && (any_slot_free ? slot_room_ok : hit_cur);
      assign do_merge_w_hi_s[gs] = merge_req_ready && (any_slot_free ? slot_room_ok : hit_cur);
    end

    // Stationary per-slot metadata + per-word payload domains
    for (genvar gs = 0; gs < 2; gs++) begin : gen_slot_upd
      logic is_wr_s, is_rd_s, is_tgt_s;
      logic rd_clear_s, merge_hit_vld_s, merge_alloc_vld_s;
      logic merge_hit_span_s, merge_alloc_span_s, merge_alloc_strb_s;
      assign is_wr_s            = (wr_slot_q == 1'(gs));
      assign is_rd_s            = (rd_slot_q == 1'(gs));
      assign is_tgt_s           = (target_slot == 1'(gs));
      assign rd_clear_s         = dr_done && is_rd_s;
      assign merge_hit_vld_s    = do_merge_vld_s[gs]  &&  hit_cur && is_wr_s;
      assign merge_alloc_vld_s  = do_merge_vld_s[gs]  && !hit_cur && is_tgt_s;
      assign merge_hit_span_s   = do_merge_span_s[gs] &&  hit_cur && is_wr_s;
      assign merge_alloc_span_s = do_merge_span_s[gs] && !hit_cur && is_tgt_s;
      assign merge_alloc_strb_s = do_merge_span_s[gs] && !hit_cur && is_tgt_s;

      always_comb begin : p_slot_vld_s
        slot_valid_d[gs]  = slot_valid_q[gs];
        slot_sealed_d[gs] = slot_sealed_q[gs];
        if (rd_clear_s) begin
          slot_valid_d[gs]  = 1'b0;
          slot_sealed_d[gs] = 1'b0;
        end
        if (do_merge_vld_s[gs]) begin
          if (!hit_cur && alloc_alt && is_wr_s) begin
            slot_sealed_d[gs] = 1'b1;
          end
          if (merge_hit_vld_s) begin
            if (seal_on_merge) slot_sealed_d[gs] = 1'b1;
          end else if (merge_alloc_vld_s) begin
            slot_valid_d[gs]  = 1'b1;
            slot_sealed_d[gs] = seal_on_merge;
          end
        end else if (cur_open && is_wr_s && seal_idle) begin
          slot_sealed_d[gs] = 1'b1;
        end
      end

      always_comb begin : p_slot_span_s
        slot_first_d[gs] = merge_hit_span_s   ? slot_nfirst_s[gs]
                         : merge_alloc_span_s ? cand_word
                         :                      slot_first_q[gs];
        slot_last_d[gs]  = merge_hit_span_s   ? slot_nlast_s[gs]
                         : merge_alloc_span_s ? cand_word
                         :                      slot_last_q[gs];
      end

      always_comb begin : p_slot_hdr_s
        slot_line_d[gs]   = !slot_valid_q[gs] ? cand_line   : slot_line_q[gs];
        slot_id_d[gs]     = !slot_valid_q[gs] ? cand_id     : slot_id_q[gs];
        slot_cache_d[gs]  = !slot_valid_q[gs] ? cand_cache  : slot_cache_q[gs];
        slot_prot_d[gs]   = !slot_valid_q[gs] ? cand_prot   : slot_prot_q[gs];
        slot_qos_d[gs]    = !slot_valid_q[gs] ? cand_qos    : slot_qos_q[gs];
        slot_region_d[gs] = !slot_valid_q[gs] ? cand_region : slot_region_q[gs];
        slot_user_d[gs]   = !slot_valid_q[gs] ? cand_user   : slot_user_q[gs];
      end

      for (genvar gw = 0; gw < WORDS; gw++) begin : gen_word
        logic dm_w, word_wr;
        assign dm_w    = (gw < (WORDS / 2)) ? do_merge_w_lo_s[gs] : do_merge_w_hi_s[gs];
        assign word_wr = dm_w && is_tgt_s && (cand_word == WORD_W'(gw));
        for (genvar gb = 0; gb < 8; gb++) begin : gen_byte
          logic byte_we;
          assign byte_we = word_wr && up_req_i.w.strb[gb];
          assign slot_data_d[gs][gw][gb*8 +: 8] =
              byte_we ? up_req_i.w.data[gb*8 +: 8]
                      : slot_data_q[gs][gw][gb*8 +: 8];
          assign slot_strb_d[gs][gw][gb] =
              byte_we ? 1'b1
              : (merge_alloc_strb_s || rd_clear_s) ? 1'b0
              :                                      slot_strb_q[gs][gw][gb];
        end
      end
    end

    // Pointer, drain, FIFO, and pending-AW state domains
    always_comb begin : p_ctrl_ptrs
      wr_slot_d  = wr_slot_q;
      rd_slot_d  = dr_done ? ~rd_slot_q : rd_slot_q;
      idle_cnt_d = '0;
      if (do_merge_ptr) begin
        if (seal_on_merge)          wr_slot_d = ~target_slot;
        else if (!hit_cur && alloc_alt) wr_slot_d = ~wr_slot_q;
      end else if (cur_open) begin
        if (seal_idle) wr_slot_d  = ~wr_slot_q;
        else           idle_cnt_d = idle_cnt_q + IDLE_W'(1);
      end
    end

    always_comb begin : p_drain_fsm
      dr_active_d  = dr_active_q;
      dr_aw_done_d = dr_aw_done_q;
      dr_w_done_d  = dr_w_done_q;
      dr_beat_d    = dr_beat_q;
      if (dr_start) begin
        dr_active_d  = 1'b1;
        dr_aw_done_d = 1'b0;
        dr_w_done_d  = 1'b0;
        dr_beat_d    = slot_first_q[rd_slot_q];
      end else if (dr_active_q) begin
        if (!dr_aw_done_q && dn_resp_i.aw_ready)
          dr_aw_done_d = 1'b1;
        if (!dr_w_done_q && dn_resp_i.w_ready) begin
          if (dr_beat_q == slot_last_q[rd_slot_q]) dr_w_done_d = 1'b1;
          else                                     dr_beat_d   = dr_beat_q + WORD_W'(1);
        end
        if (dr_done) begin
          dr_active_d  = 1'b0;
          dr_aw_done_d = 1'b0;
          dr_w_done_d  = 1'b0;
        end
      end
    end

    always_comb begin : p_pend_byp
      aw_pend_v_d      = aw_pend_v_q;
      aw_pend_addr_d   = pend_cap ? up_req_i.aw.addr   : aw_pend_addr_q;
      aw_pend_id_d     = pend_cap ? up_req_i.aw.id     : aw_pend_id_q;
      aw_pend_cache_d  = pend_cap ? up_req_i.aw.cache  : aw_pend_cache_q;
      aw_pend_prot_d   = pend_cap ? up_req_i.aw.prot   : aw_pend_prot_q;
      aw_pend_qos_d    = pend_cap ? up_req_i.aw.qos    : aw_pend_qos_q;
      aw_pend_region_d = pend_cap ? up_req_i.aw.region : aw_pend_region_q;
      aw_pend_user_d   = pend_cap ? up_req_i.aw.user   : aw_pend_user_q;
      if (!byp_w_act_q && aw_pend_v_q && up_req_i.w_valid && can_take_cand)
        aw_pend_v_d = 1'b0;
      else if (pend_cap)
        aw_pend_v_d = 1'b1;

      byp_w_act_d = byp_w_act_q;
      if (byp_w_act_q) begin
        if (up_req_i.w_valid && dn_resp_i.w_ready && up_req_i.w.last)
          byp_w_act_d = 1'b0;
      end else if (byp_aw_fire && !(up_req_i.w_valid && dn_resp_i.w_ready && up_req_i.w.last)) begin
        byp_w_act_d = 1'b1;
      end
    end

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

    always_comb begin : p_axi_out
      up_resp_o  = '0;
      dn_req_o   = '0;
      wc_merge_o = do_merge && hit_cur;
      wc_burst_o = wc_aw_fire;

      up_resp_o.r       = dn_resp_i.r;
      up_resp_o.r_valid = dn_resp_i.r_valid;
      dn_req_o.r_ready  = up_req_i.r_ready;

      if (wc_all_drained && !aw_pend_v_q) begin
        dn_req_o.ar        = up_req_i.ar;
        dn_req_o.ar_valid  = up_req_i.ar_valid;
        up_resp_o.ar_ready = dn_resp_i.ar_ready;
      end

      if (wc_ot_cnt_q != 5'd0) begin
        dn_req_o.b_ready = 1'b1;
      end else if (byp_b_ot_q != 4'd0) begin
        dn_req_o.b_ready = (bf_cnt_q == 3'd0) ? up_req_i.b_ready : 1'b0;
      end

      if (bf_cnt_q != 3'd0) begin
        up_resp_o.b_valid = 1'b1;
        up_resp_o.b.id    = bf_id_q[bf_rd_q];
        up_resp_o.b.resp  = axi_pkg::RESP_OKAY;
        up_resp_o.b.user  = bf_user_q[bf_rd_q];
      end else if ((wc_ot_cnt_q == 5'd0) && (byp_b_ot_q != 4'd0)) begin
        up_resp_o.b       = dn_resp_i.b;
        up_resp_o.b_valid = dn_resp_i.b_valid;
      end

      if (dr_active_q) begin
        if (!dr_aw_done_q) begin
          dn_req_o.aw_valid  = 1'b1;
          dn_req_o.aw.id     = slot_id_q[rd_slot_q];
          dn_req_o.aw.addr   = {slot_line_q[rd_slot_q], slot_first_q[rd_slot_q], 3'b000};
          dn_req_o.aw.len    = {{(8-WORD_W){1'b0}}, word_idx_t'(slot_last_q[rd_slot_q] - slot_first_q[rd_slot_q])};
          dn_req_o.aw.size   = 3'd3;
          dn_req_o.aw.burst  = axi_pkg::BURST_INCR;
          dn_req_o.aw.lock   = 1'b0;
          dn_req_o.aw.cache  = slot_cache_q[rd_slot_q];
          dn_req_o.aw.prot   = slot_prot_q[rd_slot_q];
          dn_req_o.aw.qos    = slot_qos_q[rd_slot_q];
          dn_req_o.aw.region = slot_region_q[rd_slot_q];
          dn_req_o.aw.atop   = '0;
          dn_req_o.aw.user   = slot_user_q[rd_slot_q];
        end
        if (!dr_w_done_q) begin
          dn_req_o.w_valid = 1'b1;
          dn_req_o.w.data  = slot_data_q[rd_slot_q][dr_beat_q];
          dn_req_o.w.strb  = slot_strb_q[rd_slot_q][dr_beat_q];
          dn_req_o.w.last  = (dr_beat_q == slot_last_q[rd_slot_q]);
          dn_req_o.w.user  = '0;
        end
      end

      if (byp_w_act_q) begin
        dn_req_o.w        = up_req_i.w;
        dn_req_o.w_valid  = up_req_i.w_valid;
        up_resp_o.w_ready = dn_resp_i.w_ready;
      end else if (aw_pend_v_q) begin
        if (up_req_i.w_valid && can_take_cand)
          up_resp_o.w_ready = 1'b1;
      end else if (up_req_i.aw_valid && !up_req_i.ar_valid) begin
        if (aw_elig_in && (byp_b_ot_q == 4'd0)) begin
          if (up_req_i.w_valid && can_take_cand) begin
            up_resp_o.aw_ready = 1'b1;
            up_resp_o.w_ready  = 1'b1;
          end else if (!up_req_i.w_valid && (bf_cnt_q < 3'd3)) begin
            up_resp_o.aw_ready = 1'b1;
          end
        end else if (wc_all_drained && !dr_active_q && (byp_b_ot_q < 4'd15)) begin
          dn_req_o.aw        = up_req_i.aw;
          dn_req_o.aw_valid  = 1'b1;
          up_resp_o.aw_ready = dn_resp_i.aw_ready;
          if (dn_resp_i.aw_ready) begin
            dn_req_o.w        = up_req_i.w;
            dn_req_o.w_valid  = up_req_i.w_valid;
            up_resp_o.w_ready = dn_resp_i.w_ready;
          end
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        slot_valid_q     <= '0;
        slot_sealed_q    <= '0;
        slot_line_q      <= '0;
        slot_first_q     <= '0;
        slot_last_q      <= '0;
        slot_data_q      <= '0;
        slot_strb_q      <= '0;
        slot_id_q        <= '0;
        slot_cache_q     <= '0;
        slot_prot_q      <= '0;
        slot_qos_q       <= '0;
        slot_region_q    <= '0;
        slot_user_q      <= '0;
        wr_slot_q        <= 1'b0;
        rd_slot_q        <= 1'b0;
        idle_cnt_q       <= '0;
        dr_active_q      <= 1'b0;
        dr_aw_done_q     <= 1'b0;
        dr_w_done_q      <= 1'b0;
        dr_beat_q        <= '0;
        wc_ot_cnt_q      <= '0;
        bf_id_q          <= '0;
        bf_user_q        <= '0;
        bf_rd_q          <= '0;
        bf_wr_q          <= '0;
        bf_cnt_q         <= '0;
        aw_pend_v_q      <= 1'b0;
        aw_pend_addr_q   <= '0;
        aw_pend_id_q     <= '0;
        aw_pend_cache_q  <= '0;
        aw_pend_prot_q   <= '0;
        aw_pend_qos_q    <= '0;
        aw_pend_region_q <= '0;
        aw_pend_user_q   <= '0;
        byp_w_act_q      <= 1'b0;
        byp_b_ot_q       <= '0;
      end else begin
        slot_valid_q     <= slot_valid_d;
        slot_sealed_q    <= slot_sealed_d;
        slot_line_q      <= slot_line_d;
        slot_first_q     <= slot_first_d;
        slot_last_q      <= slot_last_d;
        slot_data_q      <= slot_data_d;
        slot_strb_q      <= slot_strb_d;
        slot_id_q        <= slot_id_d;
        slot_cache_q     <= slot_cache_d;
        slot_prot_q      <= slot_prot_d;
        slot_qos_q       <= slot_qos_d;
        slot_region_q    <= slot_region_d;
        slot_user_q      <= slot_user_d;
        wr_slot_q        <= wr_slot_d;
        rd_slot_q        <= rd_slot_d;
        idle_cnt_q       <= idle_cnt_d;
        dr_active_q      <= dr_active_d;
        dr_aw_done_q     <= dr_aw_done_d;
        dr_w_done_q      <= dr_w_done_d;
        dr_beat_q        <= dr_beat_d;
        wc_ot_cnt_q      <= wc_ot_cnt_d;
        bf_id_q          <= bf_id_d;
        bf_user_q        <= bf_user_d;
        bf_rd_q          <= bf_rd_d;
        bf_wr_q          <= bf_wr_d;
        bf_cnt_q         <= bf_cnt_d;
        aw_pend_v_q      <= aw_pend_v_d;
        aw_pend_addr_q   <= aw_pend_addr_d;
        aw_pend_id_q     <= aw_pend_id_d;
        aw_pend_cache_q  <= aw_pend_cache_d;
        aw_pend_prot_q   <= aw_pend_prot_d;
        aw_pend_qos_q    <= aw_pend_qos_d;
        aw_pend_region_q <= aw_pend_region_d;
        aw_pend_user_q   <= aw_pend_user_d;
        byp_w_act_q      <= byp_w_act_d;
        byp_b_ot_q       <= byp_b_ot_d;
      end
    end

  end

endmodule

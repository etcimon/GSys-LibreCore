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

    // Can cand_addr merge into wr_slot_q, or allocate into ~wr_slot_q?
    logic cur_open, cur_same_line, cur_contig, hit_cur, alloc_cur, alloc_alt, can_take_cand;
    localparam word_idx_t LAST_WORD = WORD_W'(WORDS - 1);
    assign cur_open      = slot_valid_q[wr_slot_q] && !slot_sealed_q[wr_slot_q];
    assign cur_same_line = (slot_line_q[wr_slot_q] == cand_line) &&
                           (slot_cache_q[wr_slot_q] == cand_cache) &&
                           (slot_prot_q[wr_slot_q] == cand_prot);
    assign cur_contig    = ((cand_word >= slot_first_q[wr_slot_q]) &&
                            (cand_word <= slot_last_q[wr_slot_q])) ||
                           ((slot_first_q[wr_slot_q] != '0) &&
                            (cand_word == (slot_first_q[wr_slot_q] - WORD_W'(1)))) ||
                           ((slot_last_q[wr_slot_q] != LAST_WORD) &&
                            (cand_word == (slot_last_q[wr_slot_q] + WORD_W'(1))));

    assign hit_cur       = cur_open && cur_same_line && cur_contig;
    assign alloc_cur     = !slot_valid_q[wr_slot_q];
    assign alloc_alt     = cur_open && !slot_valid_q[~wr_slot_q];
    assign can_take_cand = (hit_cur || alloc_cur || alloc_alt) &&
                           !byp_w_act_q && (byp_b_ot_q == 4'd0) &&
                           (bf_cnt_q < 3'd3);

    always_comb begin
      logic bf_push, bf_pop;
      logic wc_aw_fire, wc_b_ret;
      logic byp_aw_fire, byp_b_ret;
      logic do_merge, target_slot;
      word_idx_t n_first, n_last;

      slot_valid_d     = slot_valid_q;
      slot_sealed_d    = slot_sealed_q;
      slot_line_d      = slot_line_q;
      slot_first_d     = slot_first_q;
      slot_last_d      = slot_last_q;
      slot_data_d      = slot_data_q;
      slot_strb_d      = slot_strb_q;
      slot_id_d        = slot_id_q;
      slot_cache_d     = slot_cache_q;
      slot_prot_d      = slot_prot_q;
      slot_qos_d       = slot_qos_q;
      slot_region_d    = slot_region_q;
      slot_user_d      = slot_user_q;
      wr_slot_d        = wr_slot_q;
      rd_slot_d        = rd_slot_q;
      idle_cnt_d       = idle_cnt_q;

      dr_active_d      = dr_active_q;
      dr_aw_done_d     = dr_aw_done_q;
      dr_w_done_d      = dr_w_done_q;
      dr_beat_d        = dr_beat_q;
      wc_ot_cnt_d      = wc_ot_cnt_q;

      bf_id_d          = bf_id_q;
      bf_user_d        = bf_user_q;
      bf_rd_d          = bf_rd_q;
      bf_wr_d          = bf_wr_q;
      bf_cnt_d         = bf_cnt_q;

      aw_pend_v_d      = aw_pend_v_q;
      aw_pend_addr_d   = aw_pend_addr_q;
      aw_pend_id_d     = aw_pend_id_q;
      aw_pend_cache_d  = aw_pend_cache_q;
      aw_pend_prot_d   = aw_pend_prot_q;
      aw_pend_qos_d    = aw_pend_qos_q;
      aw_pend_region_d = aw_pend_region_q;
      aw_pend_user_d   = aw_pend_user_q;

      byp_w_act_d      = byp_w_act_q;
      byp_b_ot_d       = byp_b_ot_q;

      up_resp_o        = '0;
      dn_req_o         = '0;
      wc_merge_o       = 1'b0;
      wc_burst_o       = 1'b0;

      bf_push          = 1'b0;
      bf_pop           = 1'b0;
      wc_aw_fire       = 1'b0;
      wc_b_ret         = 1'b0;
      byp_aw_fire      = 1'b0;
      byp_b_ret        = 1'b0;
      do_merge         = 1'b0;
      target_slot      = wr_slot_q;
      n_first          = cand_word;
      n_last           = cand_word;

      // ----------------------------------------------------------------
      // 1. R channel: unconditional zero-latency pass-through
      // ----------------------------------------------------------------
      up_resp_o.r       = dn_resp_i.r;
      up_resp_o.r_valid = dn_resp_i.r_valid;
      dn_req_o.r_ready  = up_req_i.r_ready;

      // ----------------------------------------------------------------
      // 2. AR channel: pass through when combiner drained; else wait for seal
      // ----------------------------------------------------------------
      if (wc_all_drained && !aw_pend_v_q) begin
        dn_req_o.ar        = up_req_i.ar;
        dn_req_o.ar_valid  = up_req_i.ar_valid;
        up_resp_o.ar_ready = dn_resp_i.ar_ready;
      end

      // ----------------------------------------------------------------
      // 3. Downstream B channel: absorbed when wc_ot_cnt_q > 0, else bypass
      // ----------------------------------------------------------------
      if (wc_ot_cnt_q != 5'd0) begin
        dn_req_o.b_ready = 1'b1;
        if (dn_resp_i.b_valid) wc_b_ret = 1'b1;
      end else if (byp_b_ot_q != 4'd0) begin
        dn_req_o.b_ready = (bf_cnt_q == 3'd0) ? up_req_i.b_ready : 1'b0;
        if (dn_resp_i.b_valid && dn_req_o.b_ready) byp_b_ret = 1'b1;
      end

      // Upstream B channel: early-B FIFO first, else bypass B
      if (bf_cnt_q != 3'd0) begin
        up_resp_o.b_valid = 1'b1;
        up_resp_o.b.id    = bf_id_q[bf_rd_q];
        up_resp_o.b.resp  = axi_pkg::RESP_OKAY;
        up_resp_o.b.user  = bf_user_q[bf_rd_q];
        if (up_req_i.b_ready) bf_pop = 1'b1;
      end else if ((wc_ot_cnt_q == 5'd0) && (byp_b_ot_q != 4'd0)) begin
        up_resp_o.b       = dn_resp_i.b;
        up_resp_o.b_valid = dn_resp_i.b_valid;
      end

      // ----------------------------------------------------------------
      // 4. Downstream burst drain (slot[rd_slot_q]) — flop-driven
      // ----------------------------------------------------------------
      if (!dr_active_q && !byp_w_act_q && (byp_b_ot_q == 4'd0) &&
          slot_valid_q[rd_slot_q] && slot_sealed_q[rd_slot_q] &&
          (wc_ot_cnt_q < 5'd16)) begin
        dr_active_d  = 1'b1;
        dr_aw_done_d = 1'b0;
        dr_w_done_d  = 1'b0;
        dr_beat_d    = slot_first_q[rd_slot_q];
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
          if (dn_resp_i.aw_ready) begin
            dr_aw_done_d = 1'b1;
            wc_aw_fire   = 1'b1;
            wc_burst_o   = 1'b1;
          end
        end

        if (!dr_w_done_q) begin
          dn_req_o.w_valid = 1'b1;
          dn_req_o.w.data  = slot_data_q[rd_slot_q][dr_beat_q];
          dn_req_o.w.strb  = slot_strb_q[rd_slot_q][dr_beat_q];
          dn_req_o.w.last  = (dr_beat_q == slot_last_q[rd_slot_q]);
          dn_req_o.w.user  = '0;
          if (dn_resp_i.w_ready) begin
            if (dr_beat_q == slot_last_q[rd_slot_q]) begin
              dr_w_done_d = 1'b1;
            end else begin
              dr_beat_d = dr_beat_q + WORD_W'(1);
            end
          end
        end

        if ((dr_aw_done_q || (dn_req_o.aw_valid && dn_resp_i.aw_ready)) &&
            (dr_w_done_q  || (dn_req_o.w_valid  && dn_resp_i.w_ready && dn_req_o.w.last))) begin
          dr_active_d              = 1'b0;
          dr_aw_done_d             = 1'b0;
          dr_w_done_d              = 1'b0;
          slot_valid_d[rd_slot_q]  = 1'b0;
          slot_sealed_d[rd_slot_q] = 1'b0;
          slot_strb_d[rd_slot_q]   = '0;
          rd_slot_d                = ~rd_slot_q;
        end
      end

      // ----------------------------------------------------------------
      // 5. Upstream AW/W acceptance (combining vs ordered bypass)
      // ----------------------------------------------------------------
      if (byp_w_act_q) begin
        dn_req_o.w        = up_req_i.w;
        dn_req_o.w_valid  = up_req_i.w_valid;
        up_resp_o.w_ready = dn_resp_i.w_ready;
        if (up_req_i.w_valid && dn_resp_i.w_ready && up_req_i.w.last) begin
          byp_w_act_d = 1'b0;
        end
      end else if (aw_pend_v_q) begin
        // Complete previously captured combinable AW once W and slot are ready.
        // Never gate on !up_req_i.ar_valid here: AR itself waits for aw_pend_v_q
        // to drain, so W must complete and immediately seal for the waiting AR.
        if (up_req_i.w_valid && can_take_cand) begin
          up_resp_o.w_ready = 1'b1;
          aw_pend_v_d       = 1'b0;
          do_merge          = 1'b1;
        end
      end else if (up_req_i.aw_valid && !up_req_i.ar_valid) begin
        if (aw_elig_in && (byp_b_ot_q == 4'd0)) begin
          if (up_req_i.w_valid && can_take_cand) begin
            up_resp_o.aw_ready = 1'b1;
            up_resp_o.w_ready  = 1'b1;
            do_merge           = 1'b1;
          end else if (!up_req_i.w_valid && (bf_cnt_q < 3'd3)) begin
            up_resp_o.aw_ready = 1'b1;
            aw_pend_v_d        = 1'b1;
            aw_pend_addr_d     = up_req_i.aw.addr;
            aw_pend_id_d       = up_req_i.aw.id;
            aw_pend_cache_d    = up_req_i.aw.cache;
            aw_pend_prot_d     = up_req_i.aw.prot;
            aw_pend_qos_d      = up_req_i.aw.qos;
            aw_pend_region_d   = up_req_i.aw.region;
            aw_pend_user_d     = up_req_i.aw.user;
          end
        end else begin
          // Non-combinable write (MMIO / ATOP / SC / multi-beat): drain first
          if (wc_all_drained && !dr_active_q && (byp_b_ot_q < 4'd15)) begin
            dn_req_o.aw        = up_req_i.aw;
            dn_req_o.aw_valid  = 1'b1;
            up_resp_o.aw_ready = dn_resp_i.aw_ready;
            if (dn_resp_i.aw_ready) begin
              byp_aw_fire       = 1'b1;
              dn_req_o.w        = up_req_i.w;
              dn_req_o.w_valid  = up_req_i.w_valid;
              up_resp_o.w_ready = dn_resp_i.w_ready;
              if (!(up_req_i.w_valid && dn_resp_i.w_ready && up_req_i.w.last)) begin
                byp_w_act_d = 1'b1;
              end
            end
          end
        end
      end

      // ----------------------------------------------------------------
      // 6. Apply slot merge + auto-seal rules
      // ----------------------------------------------------------------
      if (do_merge) begin
        bf_push    = 1'b1;
        idle_cnt_d = '0;
        if (hit_cur) begin
          target_slot = wr_slot_q;
          wc_merge_o  = 1'b1;
          n_first = (cand_word < slot_first_q[wr_slot_q]) ? cand_word : slot_first_q[wr_slot_q];
          n_last  = (cand_word > slot_last_q[wr_slot_q])  ? cand_word : slot_last_q[wr_slot_q];
          slot_first_d[target_slot] = n_first;
          slot_last_d[target_slot]  = n_last;
        end else begin
          if (alloc_alt) begin
            slot_sealed_d[wr_slot_q] = 1'b1;
            target_slot              = ~wr_slot_q;
            wr_slot_d                = ~wr_slot_q;
          end else begin
            target_slot              = wr_slot_q;
          end
          n_first                    = cand_word;
          n_last                     = cand_word;
          slot_valid_d[target_slot]  = 1'b1;
          slot_sealed_d[target_slot] = 1'b0;
          slot_line_d[target_slot]   = cand_line;
          slot_first_d[target_slot]  = cand_word;
          slot_last_d[target_slot]   = cand_word;
          slot_id_d[target_slot]     = cand_id;
          slot_cache_d[target_slot]  = cand_cache;
          slot_prot_d[target_slot]   = cand_prot;
          slot_qos_d[target_slot]    = cand_qos;
          slot_region_d[target_slot] = cand_region;
          slot_user_d[target_slot]   = cand_user;
          slot_strb_d[target_slot]   = '0;
        end

        for (int unsigned b = 0; b < 8; b++) begin
          if (up_req_i.w.strb[b]) begin
            slot_data_d[target_slot][cand_word][b*8 +: 8] = up_req_i.w.data[b*8 +: 8];
            slot_strb_d[target_slot][cand_word][b]        = 1'b1;
          end
        end

        // Full line span, flush, or waiting AR: seal immediately!
        if (((n_first == '0) && (n_last == LAST_WORD)) || flush_i || up_req_i.ar_valid) begin
          slot_sealed_d[target_slot] = 1'b1;
          wr_slot_d                  = ~target_slot;
        end
      end else if (cur_open) begin
        if (flush_i || up_req_i.ar_valid || (idle_cnt_q >= IDLE_W'(IDLE_TIMEOUT)) ||
            (aw_pend_v_q && !hit_cur) ||
            (!aw_pend_v_q && up_req_i.aw_valid && (!aw_elig_in || !hit_cur))) begin
          slot_sealed_d[wr_slot_q] = 1'b1;
          wr_slot_d                = ~wr_slot_q;
          idle_cnt_d               = '0;
        end else begin
          idle_cnt_d = idle_cnt_q + IDLE_W'(1);
        end
      end else begin
        idle_cnt_d = '0;
      end

      // ----------------------------------------------------------------
      // 7. FIFO & outstanding counter updates
      // ----------------------------------------------------------------
      if (bf_push) begin
        bf_id_d[bf_wr_q]   = cand_id;
        bf_user_d[bf_wr_q] = cand_user;
        bf_wr_d            = bf_wr_q + 2'd1;
      end
      if (bf_pop) begin
        bf_rd_d = bf_rd_q + 2'd1;
      end
      case ({bf_push, bf_pop})
        2'b10:   bf_cnt_d = bf_cnt_q + 3'd1;
        2'b01:   bf_cnt_d = bf_cnt_q - 3'd1;
        default: bf_cnt_d = bf_cnt_q;
      endcase

      case ({wc_aw_fire, wc_b_ret})
        2'b10:   wc_ot_cnt_d = wc_ot_cnt_q + 5'd1;
        2'b01:   wc_ot_cnt_d = wc_ot_cnt_q - 5'd1;
        default: wc_ot_cnt_d = wc_ot_cnt_q;
      endcase

      case ({byp_aw_fire, byp_b_ret})
        2'b10:   byp_b_ot_d = byp_b_ot_q + 4'd1;
        2'b01:   byp_b_ot_d = byp_b_ot_q - 4'd1;
        default: byp_b_ot_d = byp_b_ot_q;
      endcase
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

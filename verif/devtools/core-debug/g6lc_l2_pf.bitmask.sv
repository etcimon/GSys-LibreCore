// hyp8 provenance: witness experiment — bitmask stream-window prefetcher
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Witness-only rewrite of the demand-trained stream prefetcher front-end.
// Unlike the count+cursor implementation, each stream carries a small bitmask
// of pending stride positions relative to the last training line plus a mask
// of positions already emitted. This makes uniqueness structural: retraining
// can refill never-armed holes without duplicating an emitted candidate, and
// the emission priority can choose nearest-first or frontier-first without
// disturbing the window bookkeeping.

module g6lc_l2_pf #(
    parameter int unsigned NR_STREAMS   = 4,
    parameter int unsigned PF_DISTANCE  = 2,
    parameter bit          STRIDE_EN    = 1'b1,
    parameter int unsigned MAX_OUT      = 1,
    parameter int unsigned QUIET        = 8,
    parameter int unsigned LINE_BYTES   = 64,
    parameter int unsigned AXI_ADDR_WIDTH = 64
) (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic                        train_i,
    input  logic [AXI_ADDR_WIDTH-1:0]   train_line_i,
    input  logic                        train_miss_i,
    output logic                        cand_valid_o,
    output logic [AXI_ADDR_WIDTH-1:0]   cand_line_o,
    input  logic                        cand_take_i
);

  localparam int unsigned OFF_BITS   = $clog2(LINE_BYTES);
  localparam int unsigned PAGE_LBITS = 12 - OFF_BITS;
  localparam int unsigned LINE_BITS  = AXI_ADDR_WIDTH - OFF_BITS;
  localparam int unsigned PAGETAG_W  = LINE_BITS - PAGE_LBITS;
  localparam int unsigned SW         = (NR_STREAMS <= 1) ? 1 : $clog2(NR_STREAMS);
  localparam int unsigned PW         = (PF_DISTANCE <= 1) ? 1 : $clog2(PF_DISTANCE + 1);
  localparam int unsigned DLT_W      = PAGE_LBITS + 1;
  localparam int unsigned EM_W       = DLT_W + PW + 2;
  localparam int unsigned PEND_CAP   = (MAX_OUT < PF_DISTANCE) ? MAX_OUT : PF_DISTANCE;
  localparam int unsigned QW         = (QUIET <= 1) ? 1 : $clog2(QUIET + 1);
  localparam int unsigned LW         = 2;
`ifdef G6LC_PF_XPEND_FULL
  localparam int unsigned XPEND      = PEND_CAP;
`else
  localparam int unsigned XPEND      = (PEND_CAP > 4) ? 4 : PEND_CAP;
`endif

  // ORDER 0: lowest pending stride position first (nearest-first).
  // ORDER 1: highest pending stride position first (frontier-first).
  // ORDER 2: a small initial nearest-first lead, then frontier-first.
`ifdef G6LC_PF_ORDER_NEAR
  localparam int unsigned ORDER_MODE = 0;
`elsif G6LC_PF_ORDER_LEADFRONT
  localparam int unsigned ORDER_MODE = 2;
`else
  localparam int unsigned ORDER_MODE = 1;
`endif

`ifdef G6LC_PF_LEAD1
  localparam int unsigned LEAD = 1;
`elsif G6LC_PF_LEAD2
  localparam int unsigned LEAD = 2;
`else
  localparam int unsigned LEAD = 0;
`endif

`ifdef G6LC_PF_NO_WATERMARK
  localparam bit WM_EN = 1'b0;
`else
  localparam bit WM_EN = 1'b1;
`endif

  typedef struct packed {
    logic                      valid;
    logic [PAGETAG_W-1:0]      page;
    logic [LINE_BITS-1:0]      last;
    logic signed [DLT_W-1:0]   stride;
    logic                      seen;
    logic [1:0]                conf;
    logic [PEND_CAP-1:0]       pend_mask;
    logic [PEND_CAP-1:0]       done_mask;
    logic [LW-1:0]             lead_left;
  } stream_t;

  stream_t [NR_STREAMS-1:0] st_q, st_d;
  logic [SW-1:0]            rr_q, rr_d;
  logic [QW-1:0]            quiet_q, quiet_d;
  logic                     cnd_vld_q, cnd_vld_d;
  logic [LINE_BITS-1:0]     cnd_line_q, cnd_line_d;

  logic [LINE_BITS-1:0] train_line;
  assign train_line = train_line_i[AXI_ADDR_WIDTH-1:OFF_BITS];

  function automatic logic [PAGETAG_W-1:0] page_of(input logic [LINE_BITS-1:0] l);
    return l[LINE_BITS-1:PAGE_LBITS];
  endfunction

  function automatic logic signed [DLT_W-1:0] delta_of(
      input logic [LINE_BITS-1:0] cur, input logic [LINE_BITS-1:0] last);
    return DLT_W'($signed({1'b0, cur[PAGE_LBITS-1:0]}) -
                  $signed({1'b0, last[PAGE_LBITS-1:0]}));
  endfunction

  function automatic logic [PEND_CAP-1:0] low_bits_mask(input int unsigned n);
    logic [PEND_CAP-1:0] m;
    m = '0;
    for (int unsigned k = 0; k < PEND_CAP; k++)
      if (k < n) m[k] = 1'b1;
    return m;
  endfunction

  logic [NR_STREAMS-1:0] train_same, train_xcont, train_xcont_sel, train_match;
  logic                 train_hit;

  always_comb begin : p_train_match
    logic xsel_seen;
    xsel_seen = 1'b0;
    for (int unsigned s = 0; s < NR_STREAMS; s++) begin
      logic [DLT_W-1:0] xgap_s;
      xgap_s = DLT_W'(1 << PAGE_LBITS) -
               DLT_W'(st_q[s].last[PAGE_LBITS-1:0]) +
               DLT_W'(train_line[PAGE_LBITS-1:0]);
      train_xcont[s] = st_q[s].valid && (st_q[s].conf >= 2'd2) &&
                       (st_q[s].stride == DLT_W'(1)) &&
                       (page_of(train_line) == (st_q[s].page + PAGETAG_W'(1))) &&
                       (xgap_s <= DLT_W'(PF_DISTANCE) + DLT_W'(4));
      train_same[s] = st_q[s].valid && (st_q[s].page == page_of(train_line));
    end
    train_xcont_sel = '0;
    for (int unsigned s = 0; s < NR_STREAMS; s++) begin
      if (train_xcont[s] && !xsel_seen) begin
        train_xcont_sel[s] = 1'b1;
        xsel_seen = 1'b1;
      end
    end
    train_match = (train_same != '0) ? train_same : train_xcont_sel;
    train_hit = |train_match;
  end

  assign quiet_d = train_miss_i ? QW'(QUIET) :
                   ((quiet_q != '0) ? (quiet_q - 1'b1) : '0);
  wire cnd_vld_after_take = cnd_vld_q && !cand_take_i;
  wire emit_en = !cnd_vld_after_take && (quiet_d == '0);

  // Allocation victim one-hot, invalid entries first then round-robin victim.
  logic [NR_STREAMS-1:0] inv_v_s, first_inv_s, alloc_oh;
  logic any_inv_s;
  for (genvar gs = 0; gs < NR_STREAMS; gs++) begin : gen_alloc_oh
    assign inv_v_s[gs] = !st_q[gs].valid;
    if (gs == 0) begin : gen_s0
      assign first_inv_s[0] = inv_v_s[0];
    end else begin : gen_sn
      assign first_inv_s[gs] = inv_v_s[gs] && !(|inv_v_s[gs-1:0]);
    end
    assign alloc_oh[gs] = any_inv_s ? first_inv_s[gs] : (rr_q == SW'(gs));
  end
  assign any_inv_s = |inv_v_s;

  // Per-stream training arithmetic.
  logic signed [DLT_W-1:0] tr_d_s    [NR_STREAMS];
  logic signed [DLT_W-1:0] tr_str_s  [NR_STREAMS];
  logic [NR_STREAMS-1:0]   tr_confirm_s;
  logic [1:0]              tr_conf_inc_s [NR_STREAMS];
  logic [PEND_CAP-1:0]     tr_posmask_s [NR_STREAMS];

  always_comb begin : p_train_prep
    for (int unsigned s = 0; s < NR_STREAMS; s++) begin
      logic signed [DLT_W-1:0] d_s, str_s;
      d_s   = delta_of(train_line, st_q[s].last);
      str_s = train_xcont[s] ? st_q[s].stride : (STRIDE_EN ? d_s : DLT_W'(1));
      tr_d_s[s]       = d_s;
      tr_str_s[s]     = str_s;
      tr_confirm_s[s] = train_xcont[s] || (st_q[s].seen && (d_s == st_q[s].stride));
      tr_conf_inc_s[s]= (st_q[s].conf == 2'd3) ? 2'd3 : (st_q[s].conf + 2'd1);
      for (int unsigned k = 0; k < PEND_CAP; k++) begin
        logic signed [EM_W-1:0] pxs;
        pxs = $signed({{(EM_W-PAGE_LBITS){1'b0}}, train_line[PAGE_LBITS-1:0]}) +
              ($signed({{(EM_W-DLT_W){str_s[DLT_W-1]}}, str_s}) * $signed(EM_W'(k + 1)));
        tr_posmask_s[s][k] = !(|pxs[EM_W-1:PAGE_LBITS]);
      end
    end
  end

  // Per-stream priority position, round-robin position, and candidate line.
  logic [PW-1:0]        em_bit  [NR_STREAMS];
  logic [SW-1:0]        em_ps   [NR_STREAMS];
  logic [LINE_BITS-1:0] em_line [NR_STREAMS];
  logic [NR_STREAMS-1:0] em_req, em_blk, em_win;
  logic em_any;

  always_comb begin : p_emit_prep
    for (int unsigned s = 0; s < NR_STREAMS; s++) begin
      logic found;
      logic [PW-1:0] sel;
      logic nearest_first;
      logic signed [EM_W-1:0] cxs;
      logic [PW:0] pos;
      nearest_first = (ORDER_MODE == 0) ||
                      ((ORDER_MODE == 2) && (st_q[s].lead_left != '0));
      sel = '0;
      found = 1'b0;
      if (nearest_first) begin
        for (int unsigned k = 0; k < PEND_CAP; k++) begin
          if (!found && st_q[s].pend_mask[k]) begin
            sel = PW'(k);
            found = 1'b1;
          end
        end
      end else begin
        for (int kk = PEND_CAP-1; kk >= 0; kk--) begin
          if (!found && st_q[s].pend_mask[kk]) begin
            sel = PW'(kk);
            found = 1'b1;
          end
        end
      end
      em_bit[s] = sel;
      pos = (PW+1)'(sel) + 1'b1;
      cxs = $signed({{(EM_W-PAGE_LBITS){1'b0}}, st_q[s].last[PAGE_LBITS-1:0]}) +
            ($signed({{(EM_W-DLT_W){st_q[s].stride[DLT_W-1]}}, st_q[s].stride}) *
             $signed(EM_W'(pos)));
      em_line[s] = {st_q[s].page, cxs[PAGE_LBITS-1:0]};
      em_req[s] = emit_en && st_q[s].valid && (st_q[s].pend_mask != '0) &&
                  !(train_i && train_match[s]);
      em_ps[s]  = SW'((int'(s) >= int'(rr_q)) ?
                      (int'(s) - int'(rr_q)) :
                      (int'(s) - int'(rr_q) + NR_STREAMS));
    end

    em_blk = '0;
    em_win = '0;
    em_any = 1'b0;
    for (int unsigned s = 0; s < NR_STREAMS; s++) begin
      for (int unsigned t = 0; t < NR_STREAMS; t++) begin
        if (em_req[t] && (em_ps[t] < em_ps[s])) em_blk[s] = 1'b1;
      end
      em_win[s] = em_req[s] && !em_blk[s];
      if (em_win[s]) em_any = 1'b1;
    end
  end

  // Shifted/refill masks. A matching train blocks same-cycle emission for
  // that stream, so using st_q here is exact even though the state-update
  // block applies emission before training.
  logic [PEND_CAP-1:0] pend_shift_s  [NR_STREAMS];
  logic [PEND_CAP-1:0] done_shift_s  [NR_STREAMS];
  logic [PEND_CAP-1:0] initial_mask_s[NR_STREAMS];
  logic [PEND_CAP-1:0] wm_newbits_s  [NR_STREAMS];
  logic [PEND_CAP-1:0] fr_newbits_s  [NR_STREAMS];
  logic [NR_STREAMS-1:0] initial_arm_s;

  always_comb begin : p_mask_prep
    for (int unsigned s = 0; s < NR_STREAMS; s++) begin
      logic [PEND_CAP-1:0] count_mask;
      count_mask = low_bits_mask(train_xcont[s] ? XPEND : PEND_CAP);
      pend_shift_s[s]   = st_q[s].pend_mask >> 1;
      done_shift_s[s]   = st_q[s].done_mask >> 1;
      initial_mask_s[s] = tr_posmask_s[s] & count_mask;
      wm_newbits_s[s]   = tr_posmask_s[s] & ~pend_shift_s[s] & ~done_shift_s[s];
      fr_newbits_s[s]   = '0;
      if (tr_posmask_s[s][PEND_CAP-1] && !pend_shift_s[s][PEND_CAP-1] &&
          !done_shift_s[s][PEND_CAP-1])
        fr_newbits_s[s][PEND_CAP-1] = 1'b1;
      initial_arm_s[s]  = (st_q[s].conf < 2'd2) || train_xcont[s];
    end
  end

  always_comb begin : p_state_upd
    st_d       = st_q;
    rr_d       = rr_q;
    cnd_vld_d  = cnd_vld_after_take;
    cnd_line_d = cnd_line_q;

    // Emit at most one candidate. Clearing the pending bit and setting the
    // done bit are what make retraining idempotent: a later watermark refill
    // can close holes but cannot duplicate this already-emitted line.
    if (em_any) begin
      cnd_vld_d = 1'b1;
      for (int unsigned s = 0; s < NR_STREAMS; s++) begin
        if (em_win[s]) begin
          cnd_line_d = em_line[s];
          st_d[s].pend_mask[em_bit[s]] = 1'b0;
          st_d[s].done_mask[em_bit[s]] = 1'b1;
          if (st_q[s].lead_left != '0) st_d[s].lead_left = st_q[s].lead_left - 1'b1;
          rr_d = SW'((int'(s) + 1) % NR_STREAMS);
        end
      end
    end

    // Train after emission. Bit index zero is exactly one stride ahead of the
    // old training line; after a one-stride advance it is the current line and
    // shifts out. This avoids the stale-front special case entirely.
    for (int unsigned s = 0; s < NR_STREAMS; s++) begin
      if (train_i && train_match[s]) begin
        st_d[s].last = train_line;
        if (train_xcont[s]) st_d[s].page = page_of(train_line);
        if (tr_d_s[s] != '0) begin
          st_d[s].stride = tr_str_s[s];
          if (tr_confirm_s[s]) begin
            st_d[s].conf = tr_conf_inc_s[s];
            if (st_q[s].conf >= 2'd1) begin
              if (initial_arm_s[s]) begin
                st_d[s].pend_mask = initial_mask_s[s];
                st_d[s].done_mask = '0;
                st_d[s].lead_left = (ORDER_MODE == 2) ? LW'(LEAD) : '0;
              end else begin
                // Hit-gated watermark: installed-hit retraining may refill all
                // never-emitted holes out to the lookahead target. Demand-miss
                // retraining only adds the new frontier bit, avoiding the dense
                // always-full-window memory-pipeline collapse. The pure-watermark
                // mutation fills on every confirmed train for control.
`ifdef G6LC_PF_PURE_WATERMARK
                if (WM_EN) begin
                  st_d[s].pend_mask = pend_shift_s[s] | wm_newbits_s[s];
                end else begin
                  st_d[s].pend_mask = pend_shift_s[s] | fr_newbits_s[s];
                end
`else
                if (WM_EN && !train_miss_i) begin
                  st_d[s].pend_mask = pend_shift_s[s] | wm_newbits_s[s];
                end else begin
                  st_d[s].pend_mask = pend_shift_s[s] | fr_newbits_s[s];
                end
`endif
                st_d[s].done_mask = done_shift_s[s];
              end
            end
          end else begin
            st_d[s].seen      = 1'b1;
            st_d[s].conf      = '0;
            st_d[s].pend_mask = '0;
            st_d[s].done_mask = '0;
            st_d[s].lead_left = '0;
          end
        end
      end else if (train_i && !train_hit && alloc_oh[s]) begin
        st_d[s].valid     = 1'b1;
        st_d[s].page      = page_of(train_line);
        st_d[s].last      = train_line;
        st_d[s].stride    = '0;
        st_d[s].seen      = 1'b0;
        st_d[s].conf      = '0;
        st_d[s].pend_mask = '0;
        st_d[s].done_mask = '0;
        st_d[s].lead_left = '0;
        rr_d              = SW'((int'(s) + 1) % NR_STREAMS);
      end
    end
  end

  assign cand_valid_o = cnd_vld_q && (quiet_q == '0);
  assign cand_line_o  = {cnd_line_q, {OFF_BITS{1'b0}}};

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q       <= '{default: '0};
      rr_q       <= '0;
      quiet_q    <= '0;
      cnd_vld_q  <= 1'b0;
      cnd_line_q <= '0;
    end else begin
      st_q       <= st_d;
      rr_q       <= rr_d;
      quiet_q    <= quiet_d;
      cnd_vld_q  <= cnd_vld_d;
      cnd_line_q <= cnd_line_d;
    end
  end

endmodule

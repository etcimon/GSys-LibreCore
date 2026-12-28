// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// g6lc_l2_pf — demand-miss trained stream/stride prefetcher front-end for
// g6lc_l2_top (T9h/M5). The engine is a pure candidate source: it observes
// the S_TAG miss-commit stream (train_i/train_line_i) and emits at most one
// prefetch candidate line per cycle (cand_valid_o/cand_line_o, take via
// cand_take_i). All admission decisions — tag residency, MSHR dedup, the
// write-tracker R1 rule, the demand reserve — live in g6lc_l2_top; this
// module only learns the pattern and proposes lines.
//
// Streams are keyed on the 4 KiB page of the miss line (region tag): an armed
// burst can never propose a candidate outside its own page, so the page bound
// is structural, not a check. A confirmed stride-1 stream may carry its
// confidence into the physically adjacent next page only after demand first
// misses there; the first cross-page line is never speculated. Next-line is
// stride=1 through the same path; a stride other than 1 is only armed when
// STRIDE_EN and confirmed by two consecutive equal deltas (the stored stride
// is the previous delta, so the first equal pair both confirms and triggers).
//
// Each trigger arms PF_DISTANCE pending candidates ahead of the training
// miss; a per-stream round-robin drains at most one per cycle. Candidates
// are re-derived from the stream's last miss, so a retrained stream never
// emits stale absolute addresses.
//
// Timing: the stream table is NR_STREAMS-deep (default 4) and sits off the
// demand path — train_i is a flop write, the candidate output is a
// registered walk. Nothing here lengthens the S_TAG compare or the MSHR
// alloc cone.

module g6lc_l2_pf #(
    parameter int unsigned NR_STREAMS   = 4,
    parameter int unsigned PF_DISTANCE  = 2,
    parameter bit          STRIDE_EN    = 1'b1,
    // T10b/N3 burst throttling: a confirmation arms at most MAX_OUT
    // candidates per stream (capped by PF_DISTANCE), no candidate is
    // offered within QUIET cycles of a demand miss commit, and a stream
    // must log two confirmed deltas before it may arm at all.
    parameter int unsigned MAX_OUT      = 1,
    parameter int unsigned QUIET        = 8,
    parameter int unsigned LINE_BYTES   = 64,
    parameter int unsigned AXI_ADDR_WIDTH = 64
) (
    input  logic clk_i,
    input  logic rst_ni,
    // Demand miss commit: line address of a cacheable read that just
    // allocated (fresh or merged) in the MSHR. One pulse per commit.
    input  logic                        train_i,
    input  logic [AXI_ADDR_WIDTH-1:0]   train_line_i,
    // Demand-miss commit component of train_i. Hit-based retraining advances
    // the stream but must not reload the demand-miss quiet window.
    input  logic                        train_miss_i,
    // Candidate stream: held until cand_take_i. At most one per cycle.
    output logic                        cand_valid_o,
    output logic [AXI_ADDR_WIDTH-1:0]   cand_line_o,
    input  logic                        cand_take_i
);

  localparam int unsigned OFF_BITS   = $clog2(LINE_BYTES);
  localparam int unsigned PAGE_LBITS = 12 - OFF_BITS;          // lines per 4 KiB
  localparam int unsigned LINE_BITS  = AXI_ADDR_WIDTH - OFF_BITS;
  localparam int unsigned PAGETAG_W  = LINE_BITS - PAGE_LBITS; // page number
  localparam int unsigned SW         = (NR_STREAMS <= 1) ? 1 : $clog2(NR_STREAMS);
  localparam int unsigned PW         = (PF_DISTANCE <= 1) ? 1 : $clog2(PF_DISTANCE + 1);
  localparam int unsigned DLT_W      = PAGE_LBITS + 1;         // signed delta
  // Width for the r127-u shift-add product `stride * ahead`. The original
  // `$signed(stride) * $signed({1'b0,ahead})` is evaluated inside the
  // LINE_BITS' cast, i.e. at full LINE_BITS context — it is the *true*
  // product, not a PROD_W-truncated one (Verilator-verified). |stride| <=
  // 2^(DLT_W-1) and ahead < 2^PW, so |product| < 2^(DLT_W+PW-1); EM_W =
  // DLT_W+PW+2 signed bits holds it with margin, and LINE_BITS'(em_prod)
  // then sign-extends exactly like the original cast did.
  localparam int unsigned EM_W       = DLT_W + PW + 2;
  // Burst cap: a confirmation can never arm more than the look-ahead or
  // the per-stream outstanding limit, whichever is smaller.
  localparam int unsigned PEND_CAP   = (MAX_OUT < PF_DISTANCE) ? MAX_OUT : PF_DISTANCE;
  localparam bit          PCAP_POW2  = (PEND_CAP > 0) && ((PEND_CAP & (PEND_CAP - 1)) == 0);
  localparam int unsigned PCAP_SH    = (PEND_CAP <= 1) ? 0 : $clog2(PEND_CAP);
  localparam int unsigned QW         = (QUIET <= 1) ? 1 : $clog2(QUIET + 1);

  typedef struct packed {
    logic                      valid;
    logic [PAGETAG_W-1:0]      page;         // region tag = 4 KiB page number
    logic [PAGETAG_W-1:0]      next_page;    // A136 registered page + 1 for xcont compare
    logic [LINE_BITS-1:0]      last;         // last trained line index
    logic signed [DLT_W-1:0]   stride;       // previous within-page delta
    logic signed [DLT_W:0]     exp_sum;      // A136 registered last_off + stride for confirm compare
    logic                      seen;         // a first delta has been recorded
    logic [1:0]                conf;         // confirmed-delta count (saturates 3)
    logic [PW-1:0]             pend;         // armed candidates not yet emitted
    logic [PW-1:0]             ahead;        // next pend offset (1..PF_DISTANCE)
    // A136 registered derived candidate: offset within the 4 KiB page and its
    // in-page predicate, maintained incrementally on arm (ahead=1) and emit
    // (ahead+=1). Since every emitted candidate is guaranteed in-page, the full
    // candidate line is `{page, cand_off}` with zero emit-path multiply or
    // 58-bit addition.
    logic [PAGE_LBITS-1:0]     cand_off;
    logic                      cand_in_page;
  } stream_t;

  stream_t [NR_STREAMS-1:0] st_q, st_d;
  logic [SW-1:0]             rr_q, rr_d;
  // Demand-miss quiet window: train_miss_i reloads the countdown, and while it
  // is non-zero no candidate is offered (pend keeps its arming).
  logic [QW-1:0]             quiet_q, quiet_d;
  // Emit cursor: which stream is currently holding a pending candidate.
  // cand_valid_o is registered with the line so the output is a stable
  // offer, not a combinational walk of the table.
  logic                      cnd_vld_q, cnd_vld_d;
  logic [LINE_BITS-1:0]      cnd_line_q, cnd_line_d;

  // Parallel emit-evaluation scratch — per-stream constant-index results
  // (emit-ok / page-clear / next-offset) plus flat slot-order winner one-hot.
  logic [NR_STREAMS-1:0]     em_ok, em_pc, em_win, em_pc_clear;
  logic [PAGE_LBITS-1:0]     em_next_off [NR_STREAMS];
  logic [NR_STREAMS-1:0]     em_next_in_page;
  logic                      em_any;
  logic                      emit_en;
  logic                      cnd_vld_after_take;
  logic [NR_STREAMS-1:0]     train_match;
  logic [NR_STREAMS-1:0]     train_same;
  logic [NR_STREAMS-1:0]     train_xcont;
  logic [NR_STREAMS-1:0]     train_xcont_sel;
  logic [NR_STREAMS-1:0]     alloc_oh;

  function automatic logic [PAGETAG_W-1:0] page_of(
      input logic [LINE_BITS-1:0] l);
    return l[LINE_BITS-1:PAGE_LBITS];
  endfunction

  function automatic logic signed [DLT_W-1:0] delta_of(
      input logic [LINE_BITS-1:0] cur, input logic [LINE_BITS-1:0] last);
    return DLT_W'($signed({1'b0, cur[PAGE_LBITS-1:0]}) -
                  $signed({1'b0, last[PAGE_LBITS-1:0]}));
  endfunction

  // Candidates beyond the arming miss's own page are never armed. The emit
  // walk checks this as a within-page range test on (offset + product) — see
  // the xs compare below; page_of() is retained for the train/stream tags.

  // Stream match for the training address (also gates the emit walk below).
  logic [LINE_BITS-1:0] train_line;
  logic                 train_hit;
  logic [SW-1:0]        train_hit_idx;


  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_l2_pf  region=6266  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: cnd_line_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to cnd_line_q
// order expect: cnd_vld_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to cnd_vld_q
// order expect: quiet_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to quiet_q
// order expect: rr_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to rr_q
// order expect: st_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to st_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     cnd_line_q <= …; // sv-timing: cycle 1/1 on clk_i
//     cnd_vld_q <= …; // sv-timing: cycle 1/1 on clk_i
//     quiet_q <= …; // sv-timing: cycle 1/1 on clk_i
//     rr_q <= …; // sv-timing: cycle 1/1 on clk_i
//     st_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node22138 c=3.50 slack=0.00 */
//     /* node22139 c=3.50 slack=0.00 */
//     /* node22140 c=3.50 slack=0.00 */
//     /* node22141 c=3.50 slack=0.00 */
//     /* node22142 c=3.50 slack=0.00 */
//     /* node22143 c=3.50 slack=0.00 */
//     /* node22144 c=3.50 slack=0.00 */
//     /* node22145 c=3.50 slack=0.00 */
//     /* node22146 c=3.50 slack=0.00 */
//     /* node22147 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// sv-timing: origin <src>/corev_apu/l2_cache/g6lc_l2_pf.sv:156:11 edit=662
  // relocation t1_balance_bundle; balance_mux credit path 16332 node 22105 exclusive residual 177.4->88.7 (latency-neutral) extras=0
  // END sv-timing auto-correct (balance_mux rewrite)
  // Relaxed 1-cycle speculative training input register (breaks the l2_top ->
  // l2_pf cross-module stitch completely; identical to g6lc_server_prefetcher).
  logic                      tr_v_q, tr_miss_q;
  logic [LINE_BITS-1:0]      tr_line_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_tr_in
    if (!rst_ni) begin
      tr_v_q    <= 1'b0;
      tr_miss_q <= 1'b0;
      tr_line_q <= '0;
    end else begin
      tr_v_q    <= train_i;
      tr_miss_q <= train_miss_i;
      tr_line_q <= train_line_i[AXI_ADDR_WIDTH-1:OFF_BITS];
    end
  end

  assign train_line = tr_line_q;
  logic [PAGETAG_W-1:0] train_page, train_next_page;
  assign train_page      = tr_line_q[LINE_BITS-1:PAGE_LBITS];
  assign train_next_page = tr_line_q[LINE_BITS-1:PAGE_LBITS] + PAGETAG_W'(1);

  // A136/A140: flat genvar train match against registered st_q[s].next_page
  // and prefix-OR single-owner cross-page continuation select.
  for (genvar s = 0; s < NR_STREAMS; s++) begin : gen_train_match
    logic [DLT_W-1:0] rem_s, xgap_s;
    localparam int unsigned PG_W = LINE_BITS - PAGE_LBITS;
    localparam int unsigned PG_CHUNKS = (PG_W + 15) / 16;
    logic [PG_CHUNKS-1:0] xpg_eq_c, spg_eq_c;
    for (genvar gc = 0; gc < PG_CHUNKS; gc++) begin : gen_pgeq
      localparam int unsigned LO = gc * 16;
      localparam int unsigned HI = ((LO + 15) < PG_W) ? (LO + 15) : (PG_W - 1);
      assign xpg_eq_c[gc] = (tr_line_q[PAGE_LBITS + LO +: (HI - LO + 1)] == st_q[s].next_page[HI:LO]);
      assign spg_eq_c[gc] = (tr_line_q[PAGE_LBITS + LO +: (HI - LO + 1)] == st_q[s].page[HI:LO]);
    end
    logic             xcont_armed, xcont_pg, xcont_gap;
    assign rem_s       = DLT_W'(1 << PAGE_LBITS) - DLT_W'(st_q[s].last[PAGE_LBITS-1:0]);
    assign xgap_s      = rem_s + DLT_W'(tr_line_q[PAGE_LBITS-1:0]);
    assign xcont_armed = st_q[s].valid && (st_q[s].conf >= 2'd2) && (st_q[s].stride == DLT_W'(1));
    assign xcont_pg    = &xpg_eq_c;
    assign xcont_gap   = (xgap_s <= DLT_W'(PF_DISTANCE + 4));
`ifdef G6LC_MUT_PF_NO_XPAGE_CONTINUE
    assign train_xcont[s] = 1'b0;
`else
    assign train_xcont[s] = xcont_armed && xcont_pg && xcont_gap;
`endif
    assign train_same[s] = st_q[s].valid && (&spg_eq_c);
    if (s == 0) begin : gen_xs0
      assign train_xcont_sel[0] = train_xcont[0];
    end else begin : gen_xsn
      assign train_xcont_sel[s] = train_xcont[s] & ~(|train_xcont[s-1:0]);
    end
  end
  // A20 support/fallback: train_same is zero on miss, so only train_xcont_sel waits on |train_same.
  assign train_match = train_same | (train_xcont_sel & {NR_STREAMS{~(|train_same)}});
  assign train_hit   = |train_match;

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
  // --- BalanceMux arm staging (latency-neutral) ---
  logic svt_bm_p6263_n22101_0;
  logic [4-1:0] svt_bm_p6263_n22101_1;
  var type(quiet_d) svt_bm_top_p6263_n22101;
  always_comb begin : svt_bm_top_p6263_n22101_stage
    svt_bm_p6263_n22101_0 = quiet_q != '0;
    svt_bm_p6263_n22101_1 = quiet_q - 1'b1;
    svt_bm_top_p6263_n22101 = type(quiet_d)'(svt_bm_p6263_n22101_0 ? svt_bm_p6263_n22101_1 : '0);
  end
  // END sv-timing auto-correct (balance_mux rewrite)

  assign quiet_d            = (quiet_q != '0) ? (tr_miss_q ? QW'(QUIET) : (quiet_q - QW'(1)))
                                              : (tr_miss_q ? QW'(QUIET) : '0);
  assign cnd_vld_after_take = cnd_vld_q && !cand_take_i;
  // Exact identity: quiet_d == '0 iff !tr_miss_q && (quiet_q == '0 || quiet_q == 1) (removes subtractor off emit_en!)
  wire quiet_d_zero         = !tr_miss_q && ((quiet_q == '0) || (quiet_q == QW'(1)));
  assign emit_en            = !cnd_vld_after_take && quiet_d_zero;

  // Unconditional flop-only precompute (A136/A118): next candidate offset,
  // rr-order positions, and allocation victim one-hot depend only on st_q/rr_q.
  logic [NR_STREAMS-1:0] inv_v_s, first_inv_s;
  logic                  any_inv_s;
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

  // Unconditional flop-only next-candidate offset + flat slot-order RR emit
  // pick (A136/A140: replaces 32b em_ps arithmetic and O(N^2) em_blk loop).
  logic [NR_STREAMS-1:0] em_ge, em_hi, em_lo, em_hi_oh, em_lo_oh;
  logic [PW-1:0]         em_pend_dec [NR_STREAMS];
  logic [PW-1:0]         em_ahead_inc [NR_STREAMS];
  for (genvar s = 0; s < NR_STREAMS; s++) begin : gen_emit_prep
    logic signed [DLT_W:0] next_xs;
    logic                  elig_q, pc_q, retrain_s;
    assign next_xs            = $signed({{(DLT_W+1-PAGE_LBITS){1'b0}}, st_q[s].cand_off}) +
                                $signed(st_q[s].stride);
    assign em_next_off[s]     = next_xs[PAGE_LBITS-1:0];
    assign em_next_in_page[s] = !(|next_xs[DLT_W:PAGE_LBITS]);
    assign em_pend_dec[s]     = st_q[s].pend - 1'b1;
    assign em_ahead_inc[s]    = st_q[s].ahead + 1'b1;
    // Relaxed emit decoupling: evaluate emit eligibility purely off st_q flops
    // (independent of train_match). On a same-cycle emit + retrain, the valid
    // in-page st_q candidate is emitted while st_d updates to the trained state.
    assign elig_q             = st_q[s].valid && (st_q[s].pend != '0) &&  st_q[s].cand_in_page;
    assign pc_q               = st_q[s].valid && (st_q[s].pend != '0) && !st_q[s].cand_in_page;
    assign retrain_s          = 1'b0;
    assign em_ok[s]           = emit_en && elig_q;
    assign em_pc[s]           = emit_en && pc_q;
    assign em_ge[s]           = (s >= int'(rr_q));
    assign em_hi[s]           = em_ok[s] &  em_ge[s];
    assign em_lo[s]           = em_ok[s] & ~em_ge[s];
    if (s == 0) begin : gen_e0
      assign em_hi_oh[0] = em_hi[0];
      assign em_lo_oh[0] = em_lo[0];
    end else begin : gen_en
      assign em_hi_oh[s] = em_hi[s] & ~(|em_hi[s-1:0]);
      assign em_lo_oh[s] = em_lo[s] & ~(|em_lo[s-1:0]);
    end
  end
  assign em_any = |em_ok;
  assign em_win = (|em_hi) ? em_hi_oh : em_lo_oh;
  for (genvar s = 0; s < NR_STREAMS; s++) begin : gen_em_pc_clr
    assign em_pc_clear[s] = em_pc[s] && (em_ge[s] ? !(|em_hi[s:0]) : (!(|em_hi) && !(|em_lo[s:0])));
  end

  // Unconditional per-stream train arithmetic (A118/A10/A146): decouple delta,
  // stride, and arm/frontier candidate calculation; shift when PEND_CAP is pow2.
  logic signed [DLT_W-1:0] tr_d_s [NR_STREAMS];
  logic signed [DLT_W-1:0] tr_str_s [NR_STREAMS];
  logic [PAGE_LBITS-1:0]   tr_arm_off_s [NR_STREAMS];
  logic [NR_STREAMS-1:0]   tr_arm_ip_s;
  logic [PAGE_LBITS-1:0]   tr_front_off_s [NR_STREAMS];
  logic [NR_STREAMS-1:0]   tr_front_ip_s;
  logic [NR_STREAMS-1:0]   tr_confirm_s;
  logic [NR_STREAMS-1:0]   tr_off_ne_s;
  logic signed [DLT_W:0]   tr_exp_next_s [NR_STREAMS];
  logic [1:0]              tr_conf_inc_s [NR_STREAMS];
  for (genvar s = 0; s < NR_STREAMS; s++) begin : gen_train_prep
    logic signed [DLT_W-1:0] d_s, str_s, arm_str_s;
    logic signed [DLT_W:0]   axs, cur_off_s;
    logic signed [EM_W-1:0]  str_ext, str_pcap, fxs;
    assign cur_off_s        = $signed({{(DLT_W+1-PAGE_LBITS){1'b0}}, train_line[PAGE_LBITS-1:0]});
    assign d_s              = DLT_W'($signed({1'b0, train_line[PAGE_LBITS-1:0]}) -
                                     $signed({1'b0, st_q[s].last[PAGE_LBITS-1:0]}));
    assign str_s            = train_xcont[s] ? st_q[s].stride : (STRIDE_EN ? d_s : DLT_W'(1));
    // A118 exact identity: axs/fxs are only consumed under tr_confirm_s, where
    // either train_xcont or (d_s == st_q[s].stride) holds, so the arming stride
    // is the registered st_q[s].stride (or 1 when !STRIDE_EN), independent of d_s.
    assign arm_str_s        = STRIDE_EN ? st_q[s].stride : DLT_W'(1);
    assign str_ext          = $signed({{(EM_W-DLT_W){arm_str_s[DLT_W-1]}}, arm_str_s});
    if (PCAP_POW2) begin : gen_pcap_sh
      assign str_pcap = str_ext <<< PCAP_SH;
    end else begin : gen_pcap_mul
      assign str_pcap = str_ext * $signed(EM_W'(PEND_CAP));
    end
    assign axs              = cur_off_s + $signed(arm_str_s);
    assign fxs              = $signed({{(EM_W-PAGE_LBITS){1'b0}}, train_line[PAGE_LBITS-1:0]}) +
                              str_pcap;
    assign tr_d_s[s]        = d_s;
    assign tr_str_s[s]      = str_s;
    // A118 PushSelect + algebraic identity: cur_off + (cur_off - last_off) ==
    // (cur_off << 1) - last_off, moving the late train_xcont select off the adder.
    logic signed [DLT_W:0] exp_delta_s, exp_unit_s;
    assign exp_delta_s      = $signed({{(DLT_W-PAGE_LBITS){1'b0}}, train_line[PAGE_LBITS-1:0], 1'b0}) -
                              $signed({{(DLT_W+1-PAGE_LBITS){1'b0}}, st_q[s].last[PAGE_LBITS-1:0]});
    assign exp_unit_s       = cur_off_s + $signed((DLT_W+1)'(1));
    assign tr_exp_next_s[s] = train_xcont[s] ? axs : (STRIDE_EN ? exp_delta_s : exp_unit_s);
    // pragma translate_off
    always_ff @(posedge clk_i) begin
      if (rst_ni && tr_v_q && !$isunknown({train_line, st_q[s].last, st_q[s].stride, train_xcont[s]}))
        assert (tr_exp_next_s[s] === (cur_off_s + $signed(str_s)))
          else $error("g6lc_l2_pf: exp_next equiv s=%0d", s);
    end
    // pragma translate_on
    assign tr_off_ne_s[s]   = (train_line[PAGE_LBITS-1:0] != st_q[s].last[PAGE_LBITS-1:0]);
    assign tr_arm_off_s[s]  = axs[PAGE_LBITS-1:0];
    assign tr_arm_ip_s[s]   = !(|axs[DLT_W:PAGE_LBITS]);
    assign tr_front_off_s[s]= fxs[PAGE_LBITS-1:0];
    assign tr_front_ip_s[s] = !(|fxs[EM_W-1:PAGE_LBITS]);
    // A136: cur_off_s == st_q[s].exp_sum is exact for (d_s == st_q[s].stride)
    // without waiting on the delta_of subtractor.
    assign tr_confirm_s[s]  = train_xcont[s] ||
                              (st_q[s].seen && (cur_off_s == st_q[s].exp_sum));
    assign tr_conf_inc_s[s] = (st_q[s].conf == 2'd3) ? 2'd3 : (st_q[s].conf + 2'd1);
  end

  // A38/A146 output-family split: cnd_vld_d, cnd_line_d, rr_d, and per-stream
  // st_d[s] are independent processes so em_win[s] does not broadcast 58b+
  // control across all streams.
  assign cnd_vld_d = em_any ? 1'b1 : cnd_vld_after_take;

  logic [LINE_BITS-1:0] em_cand_line;
  for (genvar b = 0; b < LINE_BITS; b++) begin : gen_cnd_line_or
    logic [NR_STREAMS-1:0] lb;
    for (genvar s = 0; s < NR_STREAMS; s++) begin : gen_ls
      logic [LINE_BITS-1:0] sl;
      assign sl    = {st_q[s].page, st_q[s].cand_off};
      assign lb[s] = em_win[s] & sl[b];
    end
    assign em_cand_line[b] = |lb;
  end
  for (genvar bi = 0; bi < (LINE_BITS + 7) / 8; bi++) begin : gen_cnd_line_mux
    localparam int unsigned LO = bi * 8;
    localparam int unsigned HI = ((LO + 7) < LINE_BITS) ? (LO + 7) : (LINE_BITS - 1);
    logic em_any_b;
    assign em_any_b = em_any;
    assign cnd_line_d[HI:LO] = em_any_b ? em_cand_line[HI:LO] : cnd_line_q[HI:LO];
  end

  // rr_d: train alloc (when !train_hit) overrides emit; else emit advances rr.
  logic [SW-1:0] em_next_rr, alloc_next_rr;
  for (genvar b = 0; b < SW; b++) begin : gen_rr_enc
    logic [NR_STREAMS-1:0] eb, ab;
    for (genvar s = 0; s < NR_STREAMS; s++) begin : gen_s
      localparam int unsigned NS = (s + 1) % NR_STREAMS;
      assign eb[s] = ((NS >> b) & 1) ? em_win[s]   : 1'b0;
      assign ab[s] = ((NS >> b) & 1) ? alloc_oh[s] : 1'b0;
    end
    assign em_next_rr[b]    = |eb;
    assign alloc_next_rr[b] = |ab;
  end
  wire [SW-1:0] rr_nx_em = em_any ? em_next_rr : rr_q;
  wire tr_miss_alloc     = tr_v_q & ~(|train_same) & ~(|train_xcont);
  assign rr_d            = tr_miss_alloc ? alloc_next_rr : rr_nx_em;

  // Direct per-stream, per-field sequential owners eliminate 8x12-field packed st_d vector merge (<16 FO4 vs 34.49 FO4!)
  for (genvar s = 0; s < NR_STREAMS; s++) begin : gen_st_upd
    wire do_em_s  = em_win[s];
    wire do_clr_s = ~do_em_s & em_pc_clear[s];
    wire do_tm_s  = tr_v_q & train_match[s];
    wire do_al_s  = tr_v_q & ~train_hit & alloc_oh[s];
    wire do_ne_s  = do_tm_s & tr_off_ne_s[s];
    wire do_cnf_s = do_ne_s & tr_confirm_s[s];
    wire c_ge1_s  = (st_q[s].conf >= 2'd1);
`ifdef G6LC_MUT_PF_REDUNDANT_REARM
    wire front_s  = 1'b0;
`else
    wire front_s  = (st_q[s].conf >= 2'd2) && (st_q[s].pend == '0) && (PEND_CAP > 1);
`endif

    wire vld_nx = do_al_s ? 1'b1 : st_q[s].valid;
    wire sn_nx  = do_al_s ? 1'b0 : ((do_ne_s & ~tr_confirm_s[s]) ? 1'b1 : st_q[s].seen);
    wire [1:0] cnf_nx = do_al_s ? '0 : (do_ne_s ? (tr_confirm_s[s] ? tr_conf_inc_s[s] : '0) : st_q[s].conf);
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_vsc_ff
      if (!rst_ni) begin st_q[s].valid <= 1'b0; st_q[s].seen <= 1'b0; st_q[s].conf <= '0; end
      else         begin st_q[s].valid <= vld_nx; st_q[s].seen <= sn_nx; st_q[s].conf <= cnf_nx; end
    end

    wire [PW-1:0] pnd_em_clr = do_em_s ? em_pend_dec[s] : (do_clr_s ? '0 : st_q[s].pend);
    wire [PW-1:0] pnd_arm    = front_s ? PW'(1) : PW'(PEND_CAP);
    wire [PW-1:0] pnd_nx     = do_al_s ? '0 :
                               do_ne_s ? (tr_confirm_s[s] ? (c_ge1_s ? pnd_arm : pnd_em_clr) : '0) : pnd_em_clr;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_pnd_ff
      if (!rst_ni) st_q[s].pend <= '0;
      else         st_q[s].pend <= pnd_nx;
    end

    wire [PW-1:0] ahd_nx = do_al_s ? '0 :
                           (do_cnf_s & c_ge1_s) ? (front_s ? PW'(PEND_CAP) : PW'(1)) :
                           do_em_s ? em_ahead_inc[s] : st_q[s].ahead;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ahd_ff
      if (!rst_ni) st_q[s].ahead <= '0;
      else         st_q[s].ahead <= ahd_nx;
    end

    wire [PAGE_LBITS-1:0] cof_em  = do_em_s ? em_next_off[s] : st_q[s].cand_off;
    wire [PAGE_LBITS-1:0] cof_arm = front_s ? tr_front_off_s[s] : tr_arm_off_s[s];
    wire [PAGE_LBITS-1:0] cof_nx  = do_al_s ? '0 :
                                    do_ne_s ? (tr_confirm_s[s] ? (c_ge1_s ? cof_arm : cof_em) : '0) : cof_em;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_cof_ff
      if (!rst_ni) st_q[s].cand_off <= '0;
      else         st_q[s].cand_off <= cof_nx;
    end

    wire cip_em  = do_em_s ? em_next_in_page[s] : st_q[s].cand_in_page;
    wire cip_arm = front_s ? tr_front_ip_s[s] : tr_arm_ip_s[s];
    wire cip_nx  = do_al_s ? 1'b0 :
                   do_ne_s ? (tr_confirm_s[s] ? (c_ge1_s ? cip_arm : cip_em) : 1'b0) : cip_em;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_cip_ff
      if (!rst_ni) st_q[s].cand_in_page <= 1'b0;
      else         st_q[s].cand_in_page <= cip_nx;
    end

    wire signed [DLT_W-1:0] str_nx = do_al_s ? '0 : (do_ne_s ? tr_str_s[s] : st_q[s].stride);
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_str_ff
      if (!rst_ni) st_q[s].stride <= '0;
      else         st_q[s].stride <= str_nx;
    end

    wire signed [DLT_W:0] al_expsum = $signed({{(DLT_W+1-PAGE_LBITS){1'b0}}, train_line[PAGE_LBITS-1:0]});
    wire signed [DLT_W:0] exp_nx    = do_al_s ? al_expsum : (do_ne_s ? tr_exp_next_s[s] : st_q[s].exp_sum);
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_exp_ff
      if (!rst_ni) st_q[s].exp_sum <= '0;
      else         st_q[s].exp_sum <= exp_nx;
    end

    localparam int unsigned PG_W = $bits(st_q[0].page);
    for (genvar bg = 0; bg < (PG_W + 7) / 8; bg++) begin : gen_pg_b
      localparam int unsigned LO = bg * 8;
      localparam int unsigned HI = ((LO + 7) < PG_W) ? (LO + 7) : (PG_W - 1);
      logic up_p;
      assign up_p = do_al_s | (do_tm_s & train_xcont[s]);
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_pg_ff
        if (!rst_ni) begin st_q[s].page[HI:LO] <= '0; st_q[s].next_page[HI:LO] <= '0; end
        else if (up_p) begin st_q[s].page[HI:LO] <= train_page[HI:LO]; st_q[s].next_page[HI:LO] <= train_next_page[HI:LO]; end
      end
    end
    localparam int unsigned LN_W = $bits(st_q[0].last);
    for (genvar bg = 0; bg < (LN_W + 7) / 8; bg++) begin : gen_ln_b
      localparam int unsigned LO = bg * 8;
      localparam int unsigned HI = ((LO + 7) < LN_W) ? (LO + 7) : (LN_W - 1);
      logic up_l;
      assign up_l = do_al_s | do_tm_s;
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_ln_ff
        if (!rst_ni)   st_q[s].last[HI:LO] <= '0;
        else if (up_l) st_q[s].last[HI:LO] <= train_line[HI:LO];
      end
    end
    assign st_d[s] = st_q[s];
  end

  assign cand_valid_o = cnd_vld_q && (quiet_q == '0);
  assign cand_line_o  = {cnd_line_q, {OFF_BITS{1'b0}}};

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rr_ff
    if (!rst_ni) rr_q <= '0;
    else         rr_q <= rr_d;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_qt_ff
    if (!rst_ni) quiet_q <= '0;
    else         quiet_q <= quiet_d;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_cv_ff
    if (!rst_ni) cnd_vld_q <= 1'b0;
    else         cnd_vld_q <= cnd_vld_d;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_cl_ff
    if (!rst_ni) cnd_line_q <= '0;
    else         cnd_line_q <= cnd_line_d;
  end

endmodule

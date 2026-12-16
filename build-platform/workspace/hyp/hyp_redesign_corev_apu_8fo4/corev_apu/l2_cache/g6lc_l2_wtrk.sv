// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// T9b/M1b posted-write and bypass-read trackers for g6lc_l2_top.
//
// g6lc_l2_wtrk — write tracker. Every accepted write (posted and blocking
// alike) allocates one entry in slave-AW accept order, so memory B responses
// route uniformly: a B for downstream id X is absorbed by the oldest live
// entry with downstream id X that has not yet received its B (per-id B
// ordering is an AXI guarantee). Entries whose B has arrived are presented
// on the slave B channel oldest-first — carrying the recorded *slave* id —
// and popped on the slave handshake. Each entry therefore carries two ids:
// the slave-side id (`push_id_i`, returned on slave B and probed by the
// ATOP-load guard) and the downstream id (`push_dsid_i`, the id the write
// was forwarded on — the parent's reserved WR_ID for a posted write, the
// original id for a blocking one).
//
//   Ordering enforced by the parent FSM, not here:
//     R1  a cacheable read miss to a line with any live entry holds.
//     R2  AW acceptance requires a free slot and — when an entry for the
//         same line exists — the same *downstream* id, so same-id B order
//         alone routes same-line write completions. Posted writes all share
//         WR_ID, so posted-vs-posted never holds; only a posted write
//         meeting a blocking entry (or vice versa) still waits.
//
// g6lc_l2_rdtrk — bypass-read tracker. A forwarded non-FILL_ID bypass AR
// leaves an {id} entry; memory R beats are routed to the oldest entry with
// the matching id and the entry pops on the burst's last beat (AXI delivers
// bursts contiguously and per-id in order). R5: slave-side responses with a
// live entry's id hold until that entry pops.
//
// Ordering inside each tracker is an age matrix: older_q[i][j] means entry i
// was allocated before entry j — exact under out-of-order pops, which a
// plain position FIFO cannot express. DEPTH ≤ 8 keeps the matrix ≤ 64 bits.
//
// Timing note (contract): the hazard CAMs are DEPTH-entry (≤8) compares on
// registered request fields; the oldest-select adds one AND-reduce level.
// Neither the trackers nor the R arbiter sit on the S_TAG hit compare path.

module g6lc_l2_wtrk #(
    parameter int unsigned DEPTH          = 4,
    parameter int unsigned ID_WIDTH       = 4,
    parameter int unsigned ADDR_WIDTH     = 64,
    parameter int unsigned AXI_USER_WIDTH = 1,
    // Lever#1a early store-drain: when set, a posted write's slave-B is
    // presented once its W burst is forwarded downstream (elig_i) instead of
    // waiting for the memory B. The entry stays live until the memory B is
    // absorbed so R1/R2/ATOP same-line hazards are unchanged; it retires on
    // (slave-B sent) && (memory-B absorbed) rather than on the slave pop.
    parameter bit          EARLY_B        = 1'b0
) (
    input  logic     clk_i,
    input  logic     rst_ni,
    // Allocation on slave AW accept. push_id_i is the slave id (returned on
    // the slave B channel); push_dsid_i is the downstream id the write is
    // forwarded on (reserved WR_ID for posted writes, original id for
    // blocking ones) — memory B routing and the R2 admission compare use it.
    input  logic                        push_i,
    input  logic [ID_WIDTH-1:0]         push_id_i,
    input  logic [ID_WIDTH-1:0]         push_dsid_i,
    input  logic [ADDR_WIDTH-1:0]       push_line_i,
    input  logic                        push_blocking_i,
    // Entry's write carries an ATOP R response (atop[5]); the read tracker
    // must not take a same-id entry while such a write is live.
    input  logic                        push_need_r_i,
    // Write-update attribution (T9c/M1c): the parent pulses this once the
    // write-update decision of the entry at mark_idx_i resolves as a hit, so
    // an R1 hold against a live entry can be split write-around vs
    // write-update-hit (line0_wu_o).
    input  logic                        mark_i,
    input  logic [((DEPTH>1)?$clog2(DEPTH):1)-1:0] mark_idx_i,
    // Lever#1a: parent pulses elig_i with elig_idx_i in the cycle the named
    // entry's write data is fully forwarded downstream (last W beat accepted
    // by mst w_ready) — the data-safe point at which its slave-B may return
    // early. Only meaningful under EARLY_B; ignored (folded) otherwise.
    input  logic                        elig_i,
    input  logic [((DEPTH>1)?$clog2(DEPTH):1)-1:0] elig_idx_i,
    output logic                        full_o,
    output logic [((DEPTH>1)?$clog2(DEPTH):1)-1:0] alloc_idx_o,
    // Memory B channel: absorb a B into the oldest matching unserved entry
    // (matched on the downstream id).
    input  logic                        m_b_valid_i,
    input  logic [ID_WIDTH-1:0]         m_b_id_i,
    input  logic [1:0]                  m_b_resp_i,
    input  logic [AXI_USER_WIDTH-1:0]   m_b_user_i,
    output logic                        m_b_match_o,
    // Slave B channel: oldest entry with a pending B; pop on handshake.
    output logic                        s_b_valid_o,
    output logic [ID_WIDTH-1:0]         s_b_id_o,
    output logic [1:0]                  s_b_resp_o,
    output logic [AXI_USER_WIDTH-1:0]   s_b_user_o,
    output logic                        s_b_blocking_o,
    input  logic                        s_b_ready_i,
    output logic                        pop_o,
    output logic [((DEPTH>1)?$clog2(DEPTH):1)-1:0] pop_idx_o,
    // Line hazard probes (registered request fields compared in the
    // parent): probe 0 is the R1 in-flight-request line, probe 1 the R2
    // AW-admission line (whose matching entry's downstream id is also
    // reported for the same-downstream-id admission rule).
    input  logic [ADDR_WIDTH-1:0]       line0_i,
    output logic                        line0_match_o,
    // Any line0-matching entry was marked write-update-hit (vs write-around).
    output logic                        line0_wu_o,
    input  logic [ADDR_WIDTH-1:0]       line1_i,
    output logic                        line1_match_o,
    output logic [ID_WIDTH-1:0]         line1_match_id_o,
    // ATOP-load guard: a live entry carrying an ATOP R with this id.
    input  logic [ID_WIDTH-1:0]         need_r_id_i,
    output logic                        need_r_id_match_o,
    output logic                        empty_o
);

  localparam int unsigned IDX_W = (DEPTH <= 1) ? 1 : $clog2(DEPTH);

  logic [DEPTH-1:0]        valid_q, valid_d;
  logic [ID_WIDTH-1:0]     ent_id_q    [DEPTH];
  logic [ID_WIDTH-1:0]     ent_dsid_q  [DEPTH];
  logic [ADDR_WIDTH-1:0]   ent_line_q  [DEPTH];
  logic [DEPTH-1:0]        ent_block_q, ent_block_d;
  logic [DEPTH-1:0]        ent_needs_q, ent_needs_d;
  logic [DEPTH-1:0]        ent_wu_q,    ent_wu_d;
  logic [DEPTH-1:0]        b_pend_q,    b_pend_d;
  // Lever#1a early-B state (EARLY_B only): b_elig_q marks "W fully forwarded"
  // (data-safe, slave-B may return); b_sent_q marks "slave-B already
  // returned" so a later memory-B absorb does not re-present it. The entry
  // retires on b_sent && b_pend (memory-B absorbed), not on the slave pop.
  logic [DEPTH-1:0]        b_elig_q,    b_elig_d;
  logic [DEPTH-1:0]        b_sent_q,    b_sent_d;
  logic [1:0]              b_resp_q    [DEPTH];
  logic [AXI_USER_WIDTH-1:0] b_user_q  [DEPTH];
  // older_q[i][j] == 1: entry i was allocated before entry j.
  logic [DEPTH-1:0]        older_q [DEPTH], older_d [DEPTH];

  // --------------------
  // Allocation: first invalid slot keeps indices stable across out-of-order
  // pops; the age matrix records issue order.
  // --------------------
  logic [DEPTH-1:0] free_v;
  logic [IDX_W-1:0] free_idx;
  

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_l2_wtrk  region=6251  makespan=5.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: b_pend_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to b_pend_q
// order expect: b_resp_q  ready_cycle=1  ready_fo4=5.500  OpenSTA: report_timing -from clk_i -to b_resp_q
// order expect: b_user_q  ready_cycle=1  ready_fo4=5.500  OpenSTA: report_timing -from clk_i -to b_user_q
// order expect: ent_block_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to ent_block_q
// order expect: ent_dsid_q  ready_cycle=1  ready_fo4=5.500  OpenSTA: report_timing -from clk_i -to ent_dsid_q
// order expect: ent_id_q  ready_cycle=1  ready_fo4=5.500  OpenSTA: report_timing -from clk_i -to ent_id_q
// order expect: ent_line_q  ready_cycle=1  ready_fo4=5.500  OpenSTA: report_timing -from clk_i -to ent_line_q
// order expect: ent_needs_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to ent_needs_q
// order expect: ent_wu_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to ent_wu_q
// order expect: older_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to older_q
// order expect: valid_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to valid_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     b_pend_q <= …; // sv-timing: cycle 1/1 on clk_i
//     b_resp_q <= …; // sv-timing: cycle 1/1 on clk_i
//     b_user_q <= …; // sv-timing: cycle 1/1 on clk_i
//     ent_block_q <= …; // sv-timing: cycle 1/1 on clk_i
//     ent_dsid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     ent_id_q <= …; // sv-timing: cycle 1/1 on clk_i
//     ent_line_q <= …; // sv-timing: cycle 1/1 on clk_i
//     ent_needs_q <= …; // sv-timing: cycle 1/1 on clk_i
//     ent_wu_q <= …; // sv-timing: cycle 1/1 on clk_i
//     older_q <= …; // sv-timing: cycle 1/1 on clk_i
//     valid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node22035 c=3.50 slack=2.00 */
//     /* node22036 c=3.50 slack=2.00 */
//     /* node22037 c=3.50 slack=2.00 */
//     /* node22038 c=3.50 slack=2.00 */
//     /* node22039 c=3.50 slack=2.00 */
//     /* node22040 c=3.50 slack=2.00 */
//     /* node22041 c=3.50 slack=2.00 */
//     /* node22042 c=3.50 slack=2.00 */
//     /* node22043 c=3.50 slack=2.00 */
//     /* node22044 c=3.50 slack=2.00 */
//     /* node22045 c=3.50 slack=2.00 */
//     /* node22046 c=3.50 slack=2.00 */
//     /* node22047 c=3.50 slack=2.00 */
//     /* node22048 c=3.50 slack=2.00 */
//     /* node22049 c=3.50 slack=2.00 */
//     /* node22050 c=3.50 slack=2.00 */
//     /* node22051 c=5.50 slack=0.00 */
//     /* node22052 c=5.50 slack=0.00 */
//     /* node22053 c=5.50 slack=0.00 */
//     /* node22054 c=5.50 slack=0.00 */
//     /* node22055 c=5.50 slack=0.00 */
//     /* node22056 c=3.50 slack=2.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_l2_rdtrk  region=6260  makespan=5.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: ent_id_q  ready_cycle=1  ready_fo4=5.500  OpenSTA: report_timing -from clk_i -to ent_id_q
// order expect: older_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to older_q
// order expect: valid_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to valid_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     ent_id_q <= …; // sv-timing: cycle 1/1 on clk_i
//     older_q <= …; // sv-timing: cycle 1/1 on clk_i
//     valid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node22080 c=3.50 slack=2.00 */
//     /* node22081 c=3.50 slack=2.00 */
//     /* node22082 c=3.50 slack=2.00 */
//     /* node22083 c=3.50 slack=2.00 */
//     /* node22084 c=5.50 slack=0.00 */
//     /* node22085 c=3.50 slack=2.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
  // Parallel genvar lowest-index free slot (prefix-OR one-hot + OR encode)
  logic [DEPTH-1:0] free_oh;
  assign free_v  = ~valid_q;
  assign full_o  = ~(|free_v);
  assign empty_o = ~(|valid_q);
  for (genvar gi = 0; gi < DEPTH; gi++) begin : gen_wfree_oh
    if (gi == 0) begin : gen_wf0
      assign free_oh[0] = free_v[0];
    end else begin : gen_wfn
      assign free_oh[gi] = free_v[gi] & ~(|free_v[gi-1:0]);
    end
  end
  for (genvar gb = 0; gb < IDX_W; gb++) begin : gen_wfree_enc
    logic [DEPTH-1:0] fb;
    for (genvar gi = 0; gi < DEPTH; gi++) begin : gen_fb
      assign fb[gi] = ((gi >> gb) & 1) ? free_oh[gi] : 1'b0;
    end
    assign free_idx[gb] = |fb;
  end
  assign alloc_idx_o = free_idx;

  // Oldest select: pick the set-bit with no set-bit older than it.
  // r94: the two call sites are parallel age-column reductions below;
  // the function stays as the translate_off reference oracle only.
// pragma translate_off
  function automatic logic [DEPTH-1:0] oldest(
      input logic [DEPTH-1:0] match,
      input logic [DEPTH-1:0] older_col [DEPTH]  // read as matrix (row per j)
  );
    logic [DEPTH-1:0] res;
    for (int unsigned e = 0; e < DEPTH; e++) begin
      logic any_older;
      any_older = 1'b0;
      for (int unsigned j = 0; j < DEPTH; j++)
        any_older |= match[j] & older_col[j][e];
      res[e] = match[e] & ~any_older;
    end
    return res;
  endfunction
// pragma translate_on

  // age_column[e][j] is entry e's "j is older than me" view - the matrix
  // transpose, so each candidate e AND-reduces only the matches that
  // outrank it (one mask AND + one OR-reduce per candidate).
  logic [DEPTH-1:0] age_column [DEPTH];
  for (genvar e = 0; e < DEPTH; e++) begin : gen_age_col
    for (genvar j = 0; j < DEPTH; j++) begin : gen_age_bit
      assign age_column[e][j] = older_q[j][e];
    end
  end

  // --------------------
  // Memory B & Slave B: parallel genvar age-column oldest select + OR encode
  // (eliminates 6 procedural loops and 3 A120 OneHotEncodeDecode round-trips).
  // --------------------
  logic [DEPTH-1:0] m_match, m_sel;
  logic [DEPTH-1:0] p_match, p_sel;
  logic [IDX_W-1:0] p_sel_idx;
  for (genvar gi = 0; gi < DEPTH; gi++) begin : gen_mp_match
    assign m_match[gi] = valid_q[gi] && !b_pend_q[gi] && (ent_dsid_q[gi] == m_b_id_i);
    // Lever#1a: a slave-B candidate is an entry whose B is "ready" — either
    // the memory B already arrived (b_pend) or, under EARLY_B, its W burst
    // was fully forwarded (b_elig) — and whose slave-B was not yet returned
    // (b_sent). With EARLY_B=0 this reduces to valid && b_pend exactly.
    assign p_match[gi] = valid_q[gi] && !b_sent_q[gi] &&
                         (b_pend_q[gi] || (EARLY_B && b_elig_q[gi]));
    assign m_sel[gi]   = m_match[gi] && !(|(m_match & age_column[gi]));
    assign p_sel[gi]   = p_match[gi] && !(|(p_match & age_column[gi]));
  end
  for (genvar gb = 0; gb < IDX_W; gb++) begin : gen_psel_enc
    logic [DEPTH-1:0] pb;
    for (genvar gi = 0; gi < DEPTH; gi++) begin : gen_pb
      assign pb[gi] = ((gi >> gb) & 1) ? p_sel[gi] : 1'b0;
    end
    assign p_sel_idx[gb] = |pb;
  end
  assign m_b_match_o = |m_match;
// pragma translate_off
  always_ff @(posedge clk_i) begin
    if (rst_ni) begin
      assert (m_sel == oldest(m_match, older_q))
        else $error("wtrk m_sel oldest identity");
      assert (p_sel == oldest(p_match, older_q))
        else $error("wtrk p_sel oldest identity");
      assert ($onehot0(m_sel) && $onehot0(p_sel))
        else $error("wtrk oldest not onehot");
    end
  end
// pragma translate_on
  // One-hot AND-OR gather for Slave B outputs (avoids binary decode after encode)
  assign s_b_valid_o = |p_match;
  for (genvar gb = 0; gb < ID_WIDTH; gb++) begin : gen_sbid
    logic [DEPTH-1:0] v;
    for (genvar gi = 0; gi < DEPTH; gi++) assign v[gi] = p_sel[gi] & ent_id_q[gi][gb];
    assign s_b_id_o[gb] = |v;
  end
  for (genvar gb = 0; gb < 2; gb++) begin : gen_sbresp
    logic [DEPTH-1:0] v;
    for (genvar gi = 0; gi < DEPTH; gi++) assign v[gi] = p_sel[gi] & b_resp_q[gi][gb];
    assign s_b_resp_o[gb] = |v;
  end
  for (genvar gb = 0; gb < AXI_USER_WIDTH; gb++) begin : gen_sbuser
    logic [DEPTH-1:0] v;
    for (genvar gi = 0; gi < DEPTH; gi++) assign v[gi] = p_sel[gi] & b_user_q[gi][gb];
    assign s_b_user_o[gb] = |v;
  end
  assign s_b_blocking_o = |(p_sel & ent_block_q);
  assign pop_o          = s_b_valid_o && s_b_ready_i;
  assign pop_idx_o      = p_sel_idx;

  // Lever#1a retire: an entry frees once its slave-B has been returned
  // (b_sent, or this-cycle's pop handshake) AND its memory B has been
  // absorbed (b_pend). Under EARLY_B=0 b_sent stays 0 and this reduces to the
  // legacy "pop frees the entry" exactly (a slave-B candidate always has
  // b_pend set, so pop && p_sel implies b_pend). Under EARLY_B an entry that
  // was served on W-forward (b_sent, b_pend still 0) stays live until the
  // memory B lands — the hazard window is unchanged.
  logic [DEPTH-1:0] retire_v;
  for (genvar gi = 0; gi < DEPTH; gi++) begin : gen_retire
    assign retire_v[gi] = valid_q[gi] && b_pend_q[gi] &&
                          (b_sent_q[gi] || (pop_o && p_sel[gi]));
  end

  // --------------------
  // Hazard probes: parallel 16-bit chunk line compare + genvar ID match
  // --------------------
  localparam int unsigned LINE_CHUNKS = (ADDR_WIDTH + 15) / 16;
  logic [DEPTH-1:0] l0_match, l1_match, l1_oh, need_r_match_v;
  for (genvar gi = 0; gi < DEPTH; gi++) begin : gen_haz_probe
    logic [LINE_CHUNKS-1:0] l0_eq_c, l1_eq_c;
    for (genvar gc = 0; gc < LINE_CHUNKS; gc++) begin : gen_lc
      localparam int unsigned LO = gc * 16;
      localparam int unsigned HI = ((LO + 15) < ADDR_WIDTH) ? (LO + 15) : (ADDR_WIDTH - 1);
      assign l0_eq_c[gc] = (ent_line_q[gi][HI:LO] == line0_i[HI:LO]);
      assign l1_eq_c[gc] = (ent_line_q[gi][HI:LO] == line1_i[HI:LO]);
    end
    assign l0_match[gi]       = valid_q[gi] && (&l0_eq_c);
    assign l1_match[gi]       = valid_q[gi] && (&l1_eq_c);
    assign need_r_match_v[gi] = valid_q[gi] && ent_needs_q[gi] && (ent_id_q[gi] == need_r_id_i);
    if (gi == DEPTH - 1) begin : gen_l1top
      assign l1_oh[gi] = l1_match[gi];
    end else begin : gen_l1mid
      assign l1_oh[gi] = l1_match[gi] & ~(|l1_match[DEPTH-1:gi+1]);
    end
  end

  assign line0_match_o     = |l0_match;
  assign line0_wu_o        = |(l0_match & ent_wu_q);
  assign line1_match_o     = |l1_match;
  for (genvar gb = 0; gb < ID_WIDTH; gb++) begin : gen_l1dsid
    logic [DEPTH-1:0] v;
    for (genvar gi = 0; gi < DEPTH; gi++) assign v[gi] = l1_oh[gi] & ent_dsid_q[gi][gb];
    assign line1_match_id_o[gb] = |v;
  end
  assign need_r_id_match_o = |need_r_match_v;

  // --------------------
  // State: direct one-hot row-local per-entry updates (A120/A135)
  // --------------------
  wire mb_absorb = m_b_valid_i && m_b_match_o;
  for (genvar gi = 0; gi < DEPTH; gi++) begin : gen_wtrk_ff
    wire is_push = push_i && free_oh[gi];
    wire is_pop  = pop_o  && p_sel[gi];
    wire is_mb   = mb_absorb && m_sel[gi];
    wire is_mark = mark_i && (IDX_W'(gi) == mark_idx_i);
    // Lever#1a: the free event is retire_v (slave-B sent && memory-B
    // absorbed), not the raw slave-B pop. is_pop still marks "this entry's
    // slave-B handshake happened this cycle" for b_sent.
    wire is_retire = retire_v[gi];
    wire is_elig   = EARLY_B && elig_i && (IDX_W'(gi) == elig_idx_i);

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_wtrk_ent
      if (!rst_ni) begin
        valid_q[gi]     <= 1'b0;
        ent_block_q[gi] <= 1'b0;
        ent_needs_q[gi] <= 1'b0;
        ent_wu_q[gi]    <= 1'b0;
        b_pend_q[gi]    <= 1'b0;
        b_elig_q[gi]    <= 1'b0;
        b_sent_q[gi]    <= 1'b0;
        ent_id_q[gi]    <= '0;
        ent_dsid_q[gi]  <= '0;
        ent_line_q[gi]  <= '0;
        b_resp_q[gi]    <= '0;
        b_user_q[gi]    <= '0;
        older_q[gi]     <= '0;
      end else begin
        if (is_retire)     valid_q[gi] <= 1'b0;
        else if (is_push)  valid_q[gi] <= 1'b1;

        if (is_mb)         b_pend_q[gi] <= 1'b1;
        else if (is_retire) b_pend_q[gi] <= 1'b0;

        if (is_push)       b_elig_q[gi] <= 1'b0;
        else if (is_elig)  b_elig_q[gi] <= 1'b1;

        if (is_push)       b_sent_q[gi] <= 1'b0;
        else if (EARLY_B && is_pop) b_sent_q[gi] <= 1'b1;

        if (is_push) begin
          ent_block_q[gi] <= push_blocking_i;
          ent_needs_q[gi] <= push_need_r_i;
          ent_wu_q[gi]    <= 1'b0;
          ent_id_q[gi]    <= push_id_i;
          ent_dsid_q[gi]  <= push_dsid_i;
          ent_line_q[gi]  <= push_line_i;
        end else if (is_mark) begin
          ent_wu_q[gi] <= 1'b1;
        end

        if (is_mb) begin
          b_resp_q[gi] <= m_b_resp_i;
          b_user_q[gi] <= m_b_user_i;
        end

        // Age-matrix cleanup keys on the retire event (retire_v), not the raw
        // slave-B pop: an early-served entry stays in the age order until its
        // memory B lands and it actually frees. Under EARLY_B=0 retire_v ==
        // (pop_o ? p_sel : '0), so this is the legacy expression exactly.
        older_q[gi] <= (is_retire || is_push) ? '0 :
            ((older_q[gi] | ((push_i && valid_q[gi]) ? free_oh : '0)) &
             ~retire_v);
      end
    end
  end

  // A B with no tracker entry is a protocol violation: every write allocates
  // and Bs are only ever routed here. Fail fast in simulation.
  //pragma translate_off
  always_ff @(posedge clk_i) begin
    if (rst_ni && m_b_valid_i && !m_b_match_o)
      $error("%m: memory B id=%0h with no live write-tracker entry", m_b_id_i);
  end
  //pragma translate_on

  // N1d/T10g entry-age dump (+smt_stats): a live write-tracker entry must
  // never outlive ~65,536 cycles; birth-stamp each and dump the whole table
  // on age (bounded to 8 dumps) and at final while anything is live.
  //pragma translate_off
`ifndef SYNTHESIS
  bit                 pw_en;
  longint unsigned    pw_cyc;
  int unsigned        pw_dump_cnt;
  longint signed      pw_birth[DEPTH];
  function automatic void pw_dump(input string why);
    for (int unsigned e = 0; e < DEPTH; e++)
      if (valid_q[e])
        $display("[l2-stall] %s %m cyc=%0d wtrk[%0d] id=%0d dsid=%0d line=%h bpend=%0d block=%0d",
                 why, pw_cyc, e, ent_id_q[e], ent_dsid_q[e], ent_line_q[e],
                 b_pend_q[e], ent_block_q[e]);
  endfunction
  initial begin
    pw_en = $test$plusargs("smt_stats");
    pw_cyc = 0; pw_dump_cnt = 0;
    for (int e = 0; e < DEPTH; e++) pw_birth[e] = -1;
  end
  always @(posedge clk_i) begin
    if (!rst_ni) begin
      pw_cyc <= 0;
      for (int e = 0; e < DEPTH; e++) pw_birth[e] <= -1;
    end else if (pw_en) begin
      bit pw_fire;
      pw_cyc <= pw_cyc + 1;
      pw_fire = 0;
      for (int e = 0; e < DEPTH; e++) begin
        if (valid_q[e] && pw_birth[e] < 0) pw_birth[e] <= pw_cyc;
        if (!valid_q[e]) pw_birth[e] <= -1;
        if (pw_birth[e] >= 0 && pw_cyc - pw_birth[e] >= 65536) begin
          pw_fire = 1;
          pw_birth[e] <= pw_cyc;
        end
      end
      if (pw_fire && pw_dump_cnt < 8) begin
        pw_dump("wtrk-age");
        pw_dump_cnt <= pw_dump_cnt + 1;
      end
    end
  end
  final begin
    if (pw_en && |valid_q) pw_dump("final");
  end
`endif
  //pragma translate_on

endmodule


// ==========================================================================
// Bypass-read tracker — {valid, id} entries in forward order. The parent FSM
// returns to S_IDLE after the memory AR handshake; R beats are routed here
// by the parent's slave-R arbiter and the entry pops on the last beat.
// ==========================================================================
module g6lc_l2_rdtrk #(
    parameter int unsigned DEPTH    = 4,
    parameter int unsigned ID_WIDTH = 4,
    parameter int unsigned NPROBE   = 4
) (
    input  logic     clk_i,
    input  logic     rst_ni,
    input  logic                      push_i,
    input  logic [ID_WIDTH-1:0]       push_id_i,
    output logic                      full_o,
    // Head-beat routing: oldest live entry matching the memory R beat id.
    input  logic [ID_WIDTH-1:0]       r_id_i,
    output logic                      head_match_o,
    // Pop on the forwarded last beat.
    input  logic                      pop_i,
    // R5 hold probes: each probe id reports whether a live entry carries
    // it (hit-serve, fill-serve, waiter and AW-guard checks in the parent).
    input  logic [NPROBE-1:0][ID_WIDTH-1:0] probe_id_i,
    output logic [NPROBE-1:0]               probe_match_o,
    output logic                          empty_o
);

  localparam int unsigned IDX_W = (DEPTH <= 1) ? 1 : $clog2(DEPTH);

  logic [DEPTH-1:0]      valid_q, valid_d;
  logic [ID_WIDTH-1:0]   ent_id_q [DEPTH];
  logic [DEPTH-1:0]      older_q [DEPTH], older_d [DEPTH];

  logic [DEPTH-1:0] free_v, free_oh;
  assign free_v  = ~valid_q;
  assign full_o  = ~(|free_v);
  assign empty_o = ~(|valid_q);
  for (genvar gi = 0; gi < DEPTH; gi++) begin : gen_rfree_oh
    if (gi == 0) begin : gen_rf0
      assign free_oh[0] = free_v[0];
    end else begin : gen_rfn
      assign free_oh[gi] = free_v[gi] & ~(|free_v[gi-1:0]);
    end
  end

  // Parallel genvar age-column oldest select + R5 hold probes
  logic [DEPTH-1:0] age_col [DEPTH];
  logic [DEPTH-1:0] h_match, h_sel;
  for (genvar gi = 0; gi < DEPTH; gi++) begin : gen_rd_age
    for (genvar gj = 0; gj < DEPTH; gj++) begin : gen_rd_ab
      assign age_col[gi][gj] = older_q[gj][gi];
    end
    assign h_match[gi] = valid_q[gi] && (ent_id_q[gi] == r_id_i);
    assign h_sel[gi]   = h_match[gi] && !(|(h_match & age_col[gi]));
  end
  assign head_match_o = |h_match;

  for (genvar gp = 0; gp < NPROBE; gp++) begin : gen_rd_probe
    logic [DEPTH-1:0] pm;
    for (genvar gi = 0; gi < DEPTH; gi++) begin : gen_pe
      assign pm[gi] = valid_q[gi] && (ent_id_q[gi] == probe_id_i[gp]);
    end
    assign probe_match_o[gp] = |pm;
  end

  // Direct one-hot row-local per-entry updates (A120/A135)
  for (genvar gi = 0; gi < DEPTH; gi++) begin : gen_rdtrk_ff
    wire is_push = push_i && free_oh[gi];
    wire is_pop  = pop_i  && h_sel[gi];
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rdtrk_ent
      if (!rst_ni) begin
        valid_q[gi]  <= 1'b0;
        ent_id_q[gi] <= '0;
        older_q[gi]  <= '0;
      end else begin
        if (is_pop)       valid_q[gi] <= 1'b0;
        else if (is_push) valid_q[gi] <= 1'b1;

        if (is_push) ent_id_q[gi] <= push_id_i;

        older_q[gi] <= ((pop_i && h_sel[gi]) || is_push) ? '0 :
            ((older_q[gi] | ((push_i && valid_q[gi]) ? free_oh : '0)) &
             ~(pop_i ? h_sel : '0));
      end
    end
  end

  // N1d/T10g entry-age dump (+smt_stats): a live bypass-read entry must
  // never outlive ~65,536 cycles; birth-stamp each and dump the whole table
  // on age (bounded to 8 dumps) and at final while anything is live.
  //pragma translate_off
`ifndef SYNTHESIS
  bit                 pr_en;
  longint unsigned    pr_cyc;
  int unsigned        pr_dump_cnt;
  longint signed      pr_birth[DEPTH];
  function automatic void pr_dump(input string why);
    for (int unsigned e = 0; e < DEPTH; e++)
      if (valid_q[e])
        $display("[l2-stall] %s %m cyc=%0d rdtrk[%0d] id=%0d",
                 why, pr_cyc, e, ent_id_q[e]);
  endfunction
  initial begin
    pr_en = $test$plusargs("smt_stats");
    pr_cyc = 0; pr_dump_cnt = 0;
    for (int e = 0; e < DEPTH; e++) pr_birth[e] = -1;
  end
  always @(posedge clk_i) begin
    if (!rst_ni) begin
      pr_cyc <= 0;
      for (int e = 0; e < DEPTH; e++) pr_birth[e] <= -1;
    end else if (pr_en) begin
      bit pr_fire;
      pr_cyc <= pr_cyc + 1;
      pr_fire = 0;
      for (int e = 0; e < DEPTH; e++) begin
        if (valid_q[e] && pr_birth[e] < 0) pr_birth[e] <= pr_cyc;
        if (!valid_q[e]) pr_birth[e] <= -1;
        if (pr_birth[e] >= 0 && pr_cyc - pr_birth[e] >= 65536) begin
          pr_fire = 1;
          pr_birth[e] <= pr_cyc;
        end
      end
      if (pr_fire && pr_dump_cnt < 8) begin
        pr_dump("rdtrk-age");
        pr_dump_cnt <= pr_dump_cnt + 1;
      end
    end
  end
  final begin
    if (pr_en && |valid_q) pr_dump("final");
  end
`endif
  //pragma translate_on

endmodule

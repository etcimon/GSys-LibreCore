// hyp8 provenance: REWRITTEN (issue-queue cross-bank arbiter)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// g6lc_iq_arb -- ordered bank candidates -> NrIssuePorts issue ports
// (analysis/g6lc_iq.md sec.5, cut_minimization "g6lc_iq" rank-2 row).
// Pipeline:
//   T+1  bank candidates captured in cand_q; their pairwise order bits
//        are evaluated against commit_ptr_i at the same edge and held in
//        the registered age matrix aq_q. Combinational merge: each
//        adjacent bank pair -> two oldest candidates by matrix order bit,
//        then per-port select (port 0 = global oldest; port p = oldest
//        remaining, with the FP read-port reservation -- the group has one
//        shared FP read-port set, so only one FP consumer per cycle).
//        A selected candidate pulses take to its bank (mark issued +
//        speculative producer broadcast) and its (bank, entry) index drives
//        the synchronous payload read in g6lc_iq_payload; win_q captures
//        the select record.
//   T+2  payload data has landed: win_q is presented as issue_sbe_o /
//        issue_orig_o / issue_prd_o / issue_valid_o / issue_spec_o. This is
//        the "payload read the cycle after the bank grant" boundary -- the
//        PRF operand read in g6lc_ooo_dispatch shares it (rank 2, no added
//        cycle on issue->execute; it replaces the IRO operand latch).
//        issue_ack_i retires the bank entry (ack_v). An un-acked
//        presentation moves into pres_q with its payload snapshot and is
//        held -- never re-selected, and a cancelled held record is dropped
//        before it can be taken. A cancelled win is likewise dropped.
// Selection is admitted only when both presentation slots are free (a held
// presentation blocks the next grant by one bubble after a stall) -- the
// conservative direction, never an early release.
// HypCfg.IqArbStages==2 (r43-T T7) inserts a real register between the
// T+1 CTL decode (pv/a0/m1a/m1c/m_oh) and the GRN merge + port
// tournament, and snapshots cand_*_q/aq_q with it: take slides to the
// following cycle, so every take-relative distance below is unchanged
// while candidate->take latency grows by one.
//
// Kill identity: cancelled candidates are dropped before select (mask on
// cand_q), held/pending records drop on their tid appearing in
// cancelled_mask_i, and flush_i clears every register.
// hyp8 r47 sticky kill coverage (the mask names a tid only until its
// commit-drop, so a pulse shorter than the candidate->take flight must
// be accumulated on the held record, not re-polled at take):
//   C    capture        cand_cancl_q  (predecoded at CTL time)
//   C+1  CTL snapshot   kill_h        (ARB_STG==2 register beside CTL)
//   C+2  GRN/tournament mask_q        (whole-mask register, read at take)
//   C+3  take           cancelled_mask_i live
// win_s_kill ORs every sampled bit onto the tournament winner and
// carries while the same record is re-selected, so a take blocked in
// the window that retries on the stale snapshot stays dead; a drained
// or replaced winner self-cleans. Any sampled set bit folds into
// take_grant: a killed record is never taken and never reserves a WB
// slot. ARB_STG==1 covers C..C+2 with cand_cancl_q / mask_q / live --
// kill_h is not needed.

module g6lc_iq_arb
  import g6lc_ooo_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = g6lc_hyp_pkg::Hyp8,
    parameter int unsigned BANKS   = 8,
    parameter int unsigned ENTRIES = 4,
    parameter int unsigned TID_W   = 5,
    parameter int unsigned PRF_W   = 6,
    parameter int unsigned NPORTS  = 2,   // NrIssuePorts
    parameter type scoreboard_entry_t = logic
) (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic flush_i,
    input  logic [G6LCCfg.NR_SB_ENTRIES-1:0] cancelled_mask_i,
    input  logic [TID_W-1:0]                 commit_ptr_i,
    // Bank candidates (comb from g6lc_iq_bank).
    input  logic [BANKS-1:0][1:0]             cand_v_i,
    input  logic [BANKS-1:0][1:0][$clog2(ENTRIES > 1 ? ENTRIES : 2)-1:0] cand_i_i,
    input  logic [BANKS-1:0][1:0][TID_W-1:0]  cand_tid_i,
    input  logic [BANKS-1:0][1:0]             cand_fp_i,
    input  logic [BANKS-1:0][1:0]             cand_spec_i,
    // hyp8 g7: per-operand spec-arm bits + producer tids (forwarded to
    // the issue record) and the candidate resource needs for the
    // take-gate reservation table.
    input  logic [BANKS-1:0][1:0][1:0]        cand_spec_ab_i,
    input  logic [BANKS-1:0][1:0][1:0][TID_W-1:0] cand_ptid_i,
    input  logic [BANKS-1:0][1:0]             cand_fluin_i,
    input  logic [BANKS-1:0][1:0][1:0]        cand_wbport_i,
    input  logic [BANKS-1:0][1:0][4:0]        cand_wboff_i,
    input  logic [BANKS-1:0][1:0][3:0]        cand_gate_i,
    input  logic [BANKS-1:0][1:0]             cand_div_i,
    // Serial FU classes (CSR/AMO/CVXIF): port-0-only candidates.
    input  logic [BANKS-1:0][1:0]             cand_port0_i,
    // IqGrantWake: static early-wake flag + destination phys reg per
    // candidate (carried through the same registered select path).
    input  logic [BANKS-1:0][1:0]             cand_ewk_i,
    input  logic [BANKS-1:0][1:0][PRF_W-1:0]  cand_prd_i,
    // FU ready status for the take-gate ({lsu,fpu,csr,mult} order).
    input  logic                            lsu_ready_i,
    input  logic                            fpu_ready_i,
    input  logic                            csr_ready_i,
    input  logic                            mult_ready_i,
    // Payload read index out (winner per port) / payload back next cycle.
    output logic [NPORTS-1:0][$clog2(BANKS > 1 ? BANKS : 2)-1:0] pay_bank_o,
    output logic [NPORTS-1:0][$clog2(ENTRIES > 1 ? ENTRIES : 2)-1:0] pay_entry_o,
    input  scoreboard_entry_t [NPORTS-1:0]    pay_sbe_i,
    input  logic [NPORTS-1:0][31:0]           pay_orig_i,
    input  logic [NPORTS-1:0][PRF_W-1:0]      pay_prd_i,
    // Issue presentation (registered -- from win_q/pres_q + payload regs).
    output scoreboard_entry_t [NPORTS-1:0]    issue_sbe_o,
    output logic [NPORTS-1:0][31:0]           issue_orig_o,
    output logic [NPORTS-1:0][PRF_W-1:0]      issue_prd_o,
    output logic [NPORTS-1:0]                 issue_valid_o,
    output logic [NPORTS-1:0]                 issue_spec_o,
    // hyp8 g7: per-operand spec-arm bits + ALU-class producer tids for
    // the issue-stage in-ALU forward select.
    output logic [NPORTS-1:0][1:0]            issue_spec_ab_o,
    output logic [NPORTS-1:0][1:0][TID_W-1:0] issue_ptid_o,
    input  logic [NPORTS-1:0]                 issue_ack_i,
    // hyp8 H27: perf pulse — a port's selected (oldest ready) candidate was
    // not taken this cycle only because its FLU_IN/FLU_WB/FPU_WB/div
    // reservation slot was occupied (FU ready-gates would have passed).
    output logic                              hyp_wb_reserve_stall_o,
    // Back-signals to the banks.
    output logic [BANKS-1:0][NPORTS-1:0]      take_v_o,
    output logic [BANKS-1:0][NPORTS-1:0]      take_cand_o,
    // Entry captured with the grant. take_cand is only which ranked
    // slot it was; a one-cycle-late take must not follow a new cand one-hot.
    output logic [BANKS-1:0][NPORTS-1:0][$clog2(ENTRIES > 1 ? ENTRIES : 2)-1:0] take_idx_o,
    output logic [BANKS-1:0][NPORTS-1:0]      ack_v_o,
    output logic [BANKS-1:0][NPORTS-1:0][$clog2(ENTRIES > 1 ? ENTRIES : 2)-1:0] ack_idx_o,
    // IqGrantWake: grant-time early-wake. grant_ewk_v_o[p] pulses in the
    // cycle AFTER take_grant[p] (win_q registered, = consumer-flight T=0);
    // it is gated in parallel off take_grant and does NOT feed back into
    // the take cone, so the 32.91 FO4 critical path is untouched.
    // grant_ewk_prd_o[p] carries the op's destination phys reg; dispatch
    // tracks per-port grant_woke_q to suppress duplicate take/pop wakes.
    output logic [NPORTS-1:0]                 grant_ewk_v_o,
    output logic [NPORTS-1:0][PRF_W-1:0]      grant_ewk_prd_o
);

`ifdef G6LC_MUT_T3_IQ_ARB
  localparam int unsigned ARB_STG = 1;
`else
  localparam int unsigned ARB_STG = (HypCfg.IqArbStages == 2) ? 2 : 1;
`endif

  localparam int unsigned BW = (BANKS > 1) ? $clog2(BANKS) : 1;
  localparam int unsigned EW = (ENTRIES > 1) ? $clog2(ENTRIES) : 1;
  localparam int unsigned NPAIR = (BANKS + 1) / 2;
  localparam int unsigned NCAND = NPAIR * 2;    // merged candidates to select over

  typedef struct packed {
    logic               v;
    logic [BW-1:0]      bank;
    logic               ci;       // bank-local candidate index (0/1)
    logic [EW-1:0]      entry;
    logic [TID_W-1:0]   tid;
    logic               fp;
    logic               spec;
    logic [1:0]         spec_ab;  // {rs1,rs2} spec-armed
    logic [1:0][TID_W-1:0] ptid;  // ALU-class producer tid per operand
    logic               flu_in;
    logic [1:0]         wb_port;  // 0 FLU_WB, 1 FPU_WB, 2 none
    logic [4:0]         wb_off;
    logic [3:0]         gate;     // {lsu,fpu,csr,mult} ready-gates
    logic               div;
    logic               port0;    // serial class: issue port 0 only
    // IqGrantWake: static early-wake eligibility + destination phys reg,
    // carried through the same registered select path as the other fields.
    logic               ewk;
    logic [PRF_W-1:0]   prd;
  } sel_t;

  // Pending presentation: the select record captured at T+1, presented at
  // T+2 alongside the payload registers it addressed.
  typedef struct packed {
    logic               v;
    logic [BW-1:0]      bank;
    logic [EW-1:0]      entry;
    logic [TID_W-1:0]   tid;
    logic               spec;
    logic [1:0]         spec_ab;
    logic [1:0][TID_W-1:0] ptid;
    scoreboard_entry_t  sbe;
    logic [31:0]        orig;
    logic [PRF_W-1:0]   prd;
  } pres_t;

  // svt-stage: begin ARB
  // ----------------------------------------------------------------------
  // Registered bank candidates
  // ----------------------------------------------------------------------
  logic [BANKS-1:0][1:0]            cand_v_q;
  logic [BANKS-1:0][1:0][EW-1:0]    cand_i_q;
  logic [BANKS-1:0][1:0][TID_W-1:0] cand_tid_q;
  logic [BANKS-1:0][1:0]            cand_fp_q;
  logic [BANKS-1:0][1:0]            cand_spec_q;
  logic [BANKS-1:0][1:0][1:0]       cand_spec_ab_q;
  logic [BANKS-1:0][1:0][1:0][TID_W-1:0] cand_ptid_q;
  logic [BANKS-1:0][1:0]            cand_fluin_q;
  logic [BANKS-1:0][1:0][1:0]       cand_wbport_q;
  logic [BANKS-1:0][1:0][4:0]       cand_wboff_q;
  logic [BANKS-1:0][1:0][3:0]       cand_gate_q;
  logic [BANKS-1:0][1:0]            cand_div_q;
  logic [BANKS-1:0][1:0]            cand_port0_q;
  logic [BANKS-1:0][1:0]            cand_ewk_q;
  logic [BANKS-1:0][1:0][PRF_W-1:0] cand_prd_q;
  // r43-T T7: cancel-mask bit predecoded at candidate capture so CTL does
  // not index the live mask; the live mask stays authoritative at the
  // take gate and the issue presentation below.
  logic [BANKS-1:0][1:0]            cand_cancl_q;

  // Snapshot of the candidate the one-hot was computed from. The payload
  // mux and the tournament read these flops, so a new pair can be captured
  // every cycle while the previous pair is granted.
  logic [BANKS-1:0][1:0]            cand_v_h;
  logic [BANKS-1:0][1:0][EW-1:0]    cand_i_h;
  logic [BANKS-1:0][1:0][TID_W-1:0] cand_tid_h;
  logic [BANKS-1:0][1:0]            cand_fp_h;
  logic [BANKS-1:0][1:0]            cand_spec_h;
  logic [BANKS-1:0][1:0][1:0]       cand_spec_ab_h;
  logic [BANKS-1:0][1:0][1:0][TID_W-1:0] cand_ptid_h;
  logic [BANKS-1:0][1:0]            cand_fluin_h;
  logic [BANKS-1:0][1:0][1:0]       cand_wbport_h;
  logic [BANKS-1:0][1:0][4:0]       cand_wboff_h;
  logic [BANKS-1:0][1:0][3:0]       cand_gate_h;
  logic [BANKS-1:0][1:0]            cand_div_h;
  logic [BANKS-1:0][1:0]            cand_port0_h;
  logic [BANKS-1:0][1:0]            cand_ewk_h;
  logic [BANKS-1:0][1:0][PRF_W-1:0] cand_prd_h;

  logic [NPAIR-1:0][3:0] pv_d;
  logic [NPAIR-1:0][3:0] pv_q;
  logic [NPAIR-1:0]      a0_d;
  logic [NPAIR-1:0]      a0_q;
  logic [NPAIR-1:0]      m1a_d;
  logic [NPAIR-1:0]      m1a_q;
  logic [NPAIR-1:0]      m1c_d;
  logic [NPAIR-1:0]      m1c_q;
  logic [NCAND-1:0][3:0] m_oh_d;
  logic [NCAND-1:0][3:0] m_oh_q;

  // Presentation registers: win_q = selected at T+1, payload arrives T+2;
  // pres_q = un-acked hold (own sbe snapshot, payload regs may be reused).
  sel_t  [NPORTS-1:0] win_q;
  pres_t [NPORTS-1:0] pres_q;
  // r63: shared presentation predicates hoisted once per port so the
  // control and payload cones below read a single wire each.
  logic [NPORTS-1:0] pres_live, win_live;
  for (genvar gp = 0; gp < NPORTS; gp++) begin : gen_pres_live
    assign pres_live[gp] = pres_q[gp].v && !cancelled_mask_i[pres_q[gp].tid];
    assign win_live[gp]  = win_q[gp].v  && !cancelled_mask_i[win_q[gp].tid];
  end
  // Tournament winner, consumed by take one cycle later.
  sel_t [NPORTS-1:0] win_s;
  logic [NPORTS-1:0] win_s_v;
  // hyp8 r47: sticky kill coverage across the candidate->take window.
  // cancelled_mask_i is transient -- a tid is named only until its
  // commit-drop -- so a one-cycle pulse has to be sampled in EVERY
  // cycle the record spends in flight, not re-polled at take:
  //   C    capture        cand_cancl_q (predecoded, gates the CTL pick)
  //   C+1  CTL snapshot   kill_h (ARB_STG==2: live mask indexed by
  //                         cand_tid_q, registered beside the CTL bits)
  //   C+2  GRN/tournament mask_q (whole-mask register, read at take)
  //   C+3  take           cancelled_mask_i live
  // ARB_STG==1 merges C+1/C+2 into one comb cycle: C cand_cancl_q, C+1
  // mask_q at take, C+2 live -- kill_h stays 0.
  logic [G6LCCfg.NR_SB_ENTRIES-1:0] mask_q;
  logic [BANKS-1:0][1:0]            kill_h;
  logic [NPORTS-1:0]                win_s_kill;
  logic [NPORTS-1:0]                take_kill, take_grant;
  // One vector OR of the live and C+1 mask copies -- the staged-winner
  // kill accumulator reads it with a single indexed read instead of
  // two (identical coverage, one gate shallower). win_kill_next is the
  // accumulated "this record was killed in some sampled flight cycle"
  // verdict for the record the tournament just picked.
  logic [G6LCCfg.NR_SB_ENTRIES-1:0] mask_any;
  logic [NPORTS-1:0]                win_kill_next;
  assign mask_any = cancelled_mask_i | mask_q;
  // r43-T T7b countercase: a one-hot tid stored beside each record
  // (live cancel check as mask & tid_oh AND/OR-reduce) measured worse
  // than the index mux — 54.0 FO4 on the presentation path; reverted.
  // The live index read stays.

  function automatic logic age_older(input logic [TID_W-1:0] a,
                                     input logic [TID_W-1:0] b);
    return ooo_age_older(TID_W, 32'(a), 32'(b), 32'(commit_ptr_i));
  endfunction

  // ----------------------------------------------------------------------
  // hyp8 r5: registered cross-bank candidate-age matrix. The pairwise
  // order compare leaves the select cycle entirely: at the candidate
  // capture edge every (bank,ci) slot pair's order bit is evaluated and
  // registered alongside cand_*_q, so pair-merge and the port tournament
  // read static matrix bits instead of comparing tids. The matrix is
  // maintained on population change: a refreshed capture writes a new
  // candidate's row/column against the population it joins, and a
  // departed candidate's bits are never read (pool.v masks it before any
  // matrix bit is consumed). Order among scoreboard-live tids is
  // commit-pointer-drift stable (ooo_age_older's own soundness
  // precondition), so a captured bit stays valid for the whole compare
  // lifetime of the pair it was captured with.
  // ----------------------------------------------------------------------
  localparam int unsigned NSLOT = BANKS * 2;
  logic [NSLOT-1:0][NSLOT-1:0] aq_q;
  logic [NSLOT-1:0][NSLOT-1:0] aq_h;

  function automatic int unsigned slot_of(input logic [BW-1:0] b,
                                          input logic ci);
    return int'(b) * 2 + int'(ci);
  endfunction

  // The matrix is computed inside the capture flop (gen_aq below): a
  // combinational read of cand_tid_i feeding a same-edge register misses
  // the simulator's input-propagation settle for a leaf-driven port
  // (hyp8-control-issue-r33: cand_tid_i={1,2} at the edge yet the
  // generate/always_comb cone stayed at its time-0 value). A clocked
  // RHS read observes the freshly driven value, exactly like the
  // cand_tid_q capture next to it; the synthesized cone is identical.

  // ----------------------------------------------------------------------
  // Pair merge + port select over cand_q (cancelled dropped first)
  // ----------------------------------------------------------------------
  // A trans_id already held by a win or pres record is not re-selected.
  logic [BANKS-1:0][1:0] cand_owned;
  for (genvar b = 0; b < BANKS; b++) begin : gen_own_b
    for (genvar ci = 0; ci < 2; ci++) begin : gen_own_c
      logic [NPORTS-1:0] ow;
      for (genvar p = 0; p < NPORTS; p++) begin : gen_own_p
        assign ow[p] = (win_q[p].v && (win_q[p].tid == cand_tid_q[b][ci])) ||
                       (pres_q[p].v && (pres_q[p].tid == cand_tid_q[b][ci]));
      end
      assign cand_owned[b][ci] = |ow;
    end
  end

  sel_t [NCAND-1:0] merged;
  // svt-stage: begin CTL
  // One-bit pair order. No sel_t in this generate. The payload mux is
  // the next cycle, so both issue ports still grant every cycle.
  for (genvar pr = 0; pr < NPAIR; pr++) begin : gen_ctrl
    localparam int unsigned B0 = pr * 2;
    localparam int unsigned B1 = pr * 2 + 1;
    localparam int unsigned S00 = B0 * 2;
    localparam int unsigned S01 = B0 * 2 + 1;
    localparam int unsigned S10 = (B1 < BANKS) ? B1 * 2     : 0;
    localparam int unsigned S11 = (B1 < BANKS) ? B1 * 2 + 1 : 0;
    logic a0_old;
    logic m1a;
    logic m1c;
    logic oh1_0;
    logic oh1_1;
    logic oh1_2;
    logic oh1_3;

`ifdef G6LC_MUT_T3_IQ_ARB
    for (genvar ci = 0; ci < 2; ci++) begin : gen_pv0
      assign pv_d[pr][ci] = cand_v_q[B0][ci] &&
          !cancelled_mask_i[cand_tid_q[B0][ci]] && !cand_owned[B0][ci];
    end
    for (genvar ci = 0; ci < 2; ci++) begin : gen_pv1
      assign pv_d[pr][2+ci] = (B1 < BANKS) && cand_v_q[B1][ci] &&
          !cancelled_mask_i[cand_tid_q[B1][ci]] && !cand_owned[B1][ci];
    end
`else
    for (genvar ci = 0; ci < 2; ci++) begin : gen_pv0
      assign pv_d[pr][ci] = cand_v_q[B0][ci] &&
          !cand_cancl_q[B0][ci] && !cand_owned[B0][ci];
    end
    for (genvar ci = 0; ci < 2; ci++) begin : gen_pv1
      assign pv_d[pr][2+ci] = (B1 < BANKS) && cand_v_q[B1][ci] &&
          !cand_cancl_q[B1][ci] && !cand_owned[B1][ci];
    end
`endif
    assign a0_old = pv_d[pr][0] && (!pv_d[pr][2] || !aq_q[S10][S00]);
    assign m1a    = pv_d[pr][1] && (!pv_d[pr][2] || !aq_q[S10][S01]);
    assign m1c    = pv_d[pr][3] && (!pv_d[pr][0] || !aq_q[S00][S11]);
    assign a0_d[pr]  = a0_old;
    assign m1a_d[pr] = m1a;
    assign m1c_d[pr] = m1c;
    assign oh1_0 = !a0_old && !m1c;
    assign oh1_1 = a0_old && !m1a;
    assign oh1_2 = a0_old && m1a;
    assign oh1_3 = !a0_old && m1c;
    // {bit3 S11, bit2 S01, bit1 S10, bit0 S00}
    assign m_oh_d[pr*2]   = {1'b0, 1'b0, !a0_old, a0_old};
    assign m_oh_d[pr*2+1] = {oh1_3, oh1_2, oh1_1, oh1_0};
  end
  // svt-stage: end CTL
  // svt-stage: class CTL decision

  // svt-stage: begin GRN
  // Payload mux over the captured candidates.
  for (genvar pr = 0; pr < NPAIR; pr++) begin : gen_wide
    localparam int unsigned B0 = pr * 2;
    localparam int unsigned B1 = pr * 2 + 1;
    sel_t [3:0] pool;
    sel_t m0, m1;
    logic a0_old;
    logic m1a;
    logic m1c;
    logic [3:0] held_s;
    logic [3:0][TID_W-1:0] p_tid;
    assign a0_old = a0_q[pr];
    assign m1a    = m1a_q[pr];
    assign m1c    = m1c_q[pr];
    assign p_tid[0] = cand_tid_h[B0][0];
    assign p_tid[1] = cand_tid_h[B0][1];
    assign p_tid[2] = cand_tid_h[B1][0];
    assign p_tid[3] = cand_tid_h[B1][1];
    for (genvar s = 0; s < 4; s++) begin : gen_held
      logic [NPORTS-1:0] ow;
      for (genvar p = 0; p < NPORTS; p++) begin : gen_ow
        assign ow[p] = (win_s_v[p] && (win_s[p].tid == p_tid[s])) ||
                       (win_q[p].v && (win_q[p].tid == p_tid[s])) ||
                       (pres_q[p].v && (pres_q[p].tid == p_tid[s]));
      end
      assign held_s[s] = |ow;
    end
    for (genvar ci = 0; ci < 2; ci++) begin : gen_a
      logic vv;
      assign vv = pv_q[pr][ci] && !held_s[ci];
      assign pool[ci] = '{
        v: vv,
        bank: BW'(B0), ci: 1'(ci), entry: cand_i_h[B0][ci],
        tid: cand_tid_h[B0][ci], fp: cand_fp_h[B0][ci],
        spec: cand_spec_h[B0][ci], spec_ab: cand_spec_ab_h[B0][ci],
        ptid: cand_ptid_h[B0][ci], flu_in: cand_fluin_h[B0][ci],
        wb_port: cand_wbport_h[B0][ci], wb_off: cand_wboff_h[B0][ci],
        gate: cand_gate_h[B0][ci], div: cand_div_h[B0][ci],
        port0: cand_port0_h[B0][ci],
        ewk: cand_ewk_h[B0][ci], prd: cand_prd_h[B0][ci]};
    end
    for (genvar ci = 0; ci < 2; ci++) begin : gen_c
      logic vv;
      assign vv = pv_q[pr][2+ci] && !held_s[2+ci];
      assign pool[2+ci] = '{
        v: vv,
        bank: BW'(B1), ci: 1'(ci), entry: cand_i_h[B1][ci],
        tid: cand_tid_h[B1][ci], fp: cand_fp_h[B1][ci],
        spec: cand_spec_h[B1][ci], spec_ab: cand_spec_ab_h[B1][ci],
        ptid: cand_ptid_h[B1][ci], flu_in: cand_fluin_h[B1][ci],
        wb_port: cand_wbport_h[B1][ci], wb_off: cand_wboff_h[B1][ci],
        gate: cand_gate_h[B1][ci], div: cand_div_h[B1][ci],
        port0: cand_port0_h[B1][ci],
        ewk: cand_ewk_h[B1][ci], prd: cand_prd_h[B1][ci]};
    end
    assign m0 = a0_old ? pool[0] : pool[2];
    always_comb begin
      unique case ({a0_old, m1a, m1c})
        3'b110, 3'b111: m1 = pool[1];
        3'b100, 3'b101: m1 = pool[2];
        3'b001, 3'b011: m1 = pool[3];
        default:        m1 = pool[0];
      endcase
    end
    assign merged[pr*2+0] = m0.v ? m0 : sel_t'('0);
    assign merged[pr*2+1] = m1.v ? m1 : sel_t'('0);
  end
  // svt-stage: end GRN
  // svt-stage: class GRN decision
  // Port select: oldest eligible merged candidate per port; the first FP
  // consumer reserves the shared FP read-port set (later FP held).
  sel_t [NPORTS-1:0] win;
  logic [NPORTS-1:0] win_v;
  // r47: per-port accumulated kill verdict for the tournament output
  // (kill_h C+1, mask_any = live|mask_q for the current and previous
  // cycles, carried while the same record is re-selected).
  // r100 (issue 5, hyp8-osbi-scalar-r106b @42,044,921): the carry is
  // keyed on the whole record (bank, entry, tid), not the tid alone. With
  // no eligible candidate the tournament output is the all-zero record,
  // whose tid field is 0; it was staged into win_s and kill_h[0][0] (the
  // C+1 verdict of bank 0 slot 0's previous, cancelled occupant) marked
  // it killed. The next cycle the live tid 0 won port 0 and the tid-only
  // carry re-armed on the phantom every cycle: win_s_v stayed 0 with
  // win_v=1, take_kill=0, res_block=0 and the commit head never issued
  // (Linux at percpu init, 2000-cycle hang dump). The record below is
  // additionally only recorded for a real winner (win_kill_regs).
  for (genvar p = 0; p < NPORTS; p++) begin : gen_wkn
    assign win_kill_next[p] = kill_h[win[p].bank][win[p].ci] |
                              mask_any[win[p].tid] |
                              (win_s_kill[p] && win_v[p] &&
                               (win[p].tid   == win_s[p].tid) &&
                               (win[p].bank  == win_s[p].bank) &&
                               (win[p].entry == win_s[p].entry));
  end

  // hyp8: the serial best-scan fold is replaced by per-port compare
  // vectors. Port p's eligible set = merged[c].v not already used and not
  // FP-blocked; the winner is the eligible candidate no other eligible
  // candidate is older than (strict tid order -> unique one-hot). The
  // used/fp_taken prefix over ports is the only serial dependency left
  // (2 OR bits per hop). Payload select is a masked-OR pairwise tree.
  localparam int unsigned MLEV = (NCAND > 1) ? $clog2(NCAND) : 1;

  // hyp8 r7: aold[c][k] = aq_q[slot(c)][slot(k)], both slots a
  // one-hot of four constants. Each term is one AND of two predicates
  // and one matrix bit. No NSLOT-wide reduce, no variable index.
  logic [NCAND-1:0][NCAND-1:0] aold;
  for (genvar c = 0; c < NCAND; c++) begin : gen_am_r
    for (genvar k = 0; k < NCAND; k++) begin : gen_am_c
      if (k == c) begin : gen_diag
        assign aold[c][k] = 1'b0;
      end else begin : gen_bit
        localparam int unsigned PC = int'(c) / 2;
        localparam int unsigned PK = int'(k) / 2;
        localparam int unsigned C00 = (PC * 2) * 2;
        localparam int unsigned C01 = C00 + 1;
        localparam int unsigned C10 = ((PC * 2 + 1) < BANKS) ? (PC * 2 + 1) * 2 : 0;
        localparam int unsigned C11 = ((PC * 2 + 1) < BANKS) ? C10 + 1 : 0;
        localparam int unsigned K00 = (PK * 2) * 2;
        localparam int unsigned K01 = K00 + 1;
        localparam int unsigned K10 = ((PK * 2 + 1) < BANKS) ? (PK * 2 + 1) * 2 : 0;
        localparam int unsigned K11 = ((PK * 2 + 1) < BANKS) ? K10 + 1 : 0;
        // One group per source slot. The four groups do not depend on
        // each other; the age bit is their OR.
        logic ag0;
        logic ag1;
        logic ag2;
        logic ag3;
        assign ag0 =
            (m_oh_q[c][0] & m_oh_q[k][0] & aq_h[C00][K00]) |
            (m_oh_q[c][0] & m_oh_q[k][1] & aq_h[C00][K10]) |
            (m_oh_q[c][0] & m_oh_q[k][2] & aq_h[C00][K01]) |
            (m_oh_q[c][0] & m_oh_q[k][3] & aq_h[C00][K11]);
        assign ag1 =
            (m_oh_q[c][1] & m_oh_q[k][0] & aq_h[C10][K00]) |
            (m_oh_q[c][1] & m_oh_q[k][1] & aq_h[C10][K10]) |
            (m_oh_q[c][1] & m_oh_q[k][2] & aq_h[C10][K01]) |
            (m_oh_q[c][1] & m_oh_q[k][3] & aq_h[C10][K11]);
        assign ag2 =
            (m_oh_q[c][2] & m_oh_q[k][0] & aq_h[C01][K00]) |
            (m_oh_q[c][2] & m_oh_q[k][1] & aq_h[C01][K10]) |
            (m_oh_q[c][2] & m_oh_q[k][2] & aq_h[C01][K01]) |
            (m_oh_q[c][2] & m_oh_q[k][3] & aq_h[C01][K11]);
        assign ag3 =
            (m_oh_q[c][3] & m_oh_q[k][0] & aq_h[C11][K00]) |
            (m_oh_q[c][3] & m_oh_q[k][1] & aq_h[C11][K10]) |
            (m_oh_q[c][3] & m_oh_q[k][2] & aq_h[C11][K01]) |
            (m_oh_q[c][3] & m_oh_q[k][3] & aq_h[C11][K11]);
        assign aold[c][k] = ag0 | ag1 | ag2 | ag3;
      end
    end
  end

  logic [NPORTS:0][NCAND-1:0] usedp;      // used before port p
  logic [NPORTS:0]            fp_taken_p;
  assign usedp[0]     = '0;
  assign fp_taken_p[0] = 1'b0;

  logic [NPORTS-1:0][NCAND-1:0] elig, win_oh;
  for (genvar p = 0; p < NPORTS; p++) begin : gen_psel
    for (genvar c = 0; c < NCAND; c++) begin : gen_ec
      logic [NCAND-1:0] older_than_c;
      for (genvar k = 0; k < NCAND; k++) begin : gen_ot
        assign older_than_c[k] = elig[p][k] && aold[k][c];
      end
      assign elig[p][c]   = merged[c].v && !usedp[p][c] &&
                            !(fp_taken_p[p] && merged[c].fp) &&
                            !(merged[c].port0 && (p != 0));
      assign win_oh[p][c] = elig[p][c] && !(|older_than_c);
    end
    assign win_v[p] = |win_oh[p];
    logic [MLEV:0][NCAND-1:0][$bits(sel_t)-1:0] wt;
    for (genvar c = 0; c < NCAND; c++) begin : gen_wt0
      assign wt[0][c] = {$bits(sel_t){win_oh[p][c]}} & sel_t'(merged[c]);
    end
    for (genvar l = 0; l < MLEV; l++) begin : gen_lvl
      for (genvar i = 0; i < NCAND; i++) begin : gen_or
        if (i < ((NCAND + (1 << l) - 1) >> (l + 1))) begin : gen_cmp
          if ((2 * i + 1) < ((NCAND + (1 << l) - 1) >> l)) begin : gen_pair
            assign wt[l+1][i] = wt[l][2*i] | wt[l][2*i+1];
          end else begin : gen_odd
            assign wt[l+1][i] = wt[l][2*i];
          end
        end else begin : gen_pad
          assign wt[l+1][i] = '0;
        end
      end
    end
    assign win[p] = sel_t'(wt[MLEV][0]);
    assign usedp[p+1]     = usedp[p] | win_oh[p];
    assign fp_taken_p[p+1] = fp_taken_p[p] | (win_v[p] && win[p].fp);
  end
  // ----------------------------------------------------------------------
  // hyp8 g7: take-time resource gate (WbReserve). Sliding windows, one
  // bit per future cycle per shared resource: FLU_IN (the shared ALU0
  // operand register at take+4), FLU_WB (fixed-latency completions on
  // the FLU writeback port) and FPU_WB. A take reserves its slots only
  // when every needed slot is free and the candidate's FU ready-gates
  // hold, so a taken spec-broadcast producer can never stall between
  // the IQ grant and the FU input registers -- the precondition for the
  // take-relative wakeup countdowns. A divider take additionally
  // requires the FLU_WB window empty and no div already live; while a
  // div is live no FLU-lane candidate may take (its completion time is
  // unschedulable -- the fus_busy precedent).
  // ----------------------------------------------------------------------
  localparam int unsigned RES_WIN = 16;
  localparam int unsigned KIN     = 5;  // take -> ALU0 input register (A1)
  localparam logic [1:0] WB_FLU = 2'd0, WB_FPU = 2'd1;
  logic [RES_WIN-1:0] flu_in_q, flu_wb_q, fpu_wb_q;
  logic               div_live_q;
  logic [NPORTS-1:0]  take_ok;
  logic               div_take;
  logic [RES_WIN-1:0] flu_in_next, flu_wb_next, fpu_wb_next;

  // ALU2 is the non-zero port's LAT_ALU_LOW winner. The bank still marks
  // every ALU flu_in with FLU offset 6; that triple is the class, so the
  // tournament word does not grow. Port 0 stays on ALU0. ALU2 does not
  // use the shared one-cycle operand register or FLU_WB: ex_stage presents
  // it on FPU_WB two edges after fu_data (alu2_vld_q2), which is this same
  // offset. A second such winner shares that one FPU_WB bit and blocks.
  logic [NPORTS-1:0] alu2_p, eff_in, eff_flu, eff_fpu;
  for (genvar p = 0; p < NPORTS; p++) begin : gen_alu2cls
    assign alu2_p[p] = (G6LCCfg.MultiAluWbEn || (p != 0)) && win_s[p].flu_in &&
                       (win_s[p].wb_port == WB_FLU) &&
                       (win_s[p].wb_off == 5'd6);
    assign eff_in[p]  = win_s[p].flu_in && !alu2_p[p];
    assign eff_flu[p] = (win_s[p].wb_port == WB_FLU) && !alu2_p[p];
    assign eff_fpu[p] = (win_s[p].wb_port == WB_FPU) ||
                        (!G6LCCfg.MultiAluWbEn && alu2_p[p]);
  end

  // hyp8: port p's block conditions are evaluated directly against the
  // window registers plus "an earlier port took the same resource this
  // cycle" compare terms; the only serial dependence is the take_ok
  // prefix itself (one AND/OR hop per port). The final table next-state
  // ORs every successful reservation's decoded slot in one pass.
  logic [NPORTS-1:0][RES_WIN-1:0] dec_off;
  logic [NPORTS-1:0]            res_block, gate_ok;
  logic [NPORTS-1:0]            w_flu_tk, w_fpu_tk, w_in_tk;
  for (genvar p = 0; p < NPORTS; p++) begin : gen_dec
    assign dec_off[p] = RES_WIN'(1) << win_s[p].wb_off;
  end
  for (genvar p = 0; p < NPORTS; p++) begin : gen_gate
    logic blk_in, blk_flu, blk_fpu, blk_xalu, blk_div, blk_dliv;
    logic flu_self_busy, fpu_self_busy;
    logic [NPORTS-1:0] ein, eflu, efpu, exalu, ediv;
    logic [NPORTS-1:0] exalu_rem1, exalu_rem2;
    // A118: evaluate flop-only window matches in parallel with earlier-port take_grant.
    assign flu_self_busy = |(flu_wb_q & dec_off[p]);
    assign fpu_self_busy = |(fpu_wb_q & dec_off[p]);
    for (genvar q = 0; q < NPORTS; q++) begin : gen_earl
      if (q < p) begin : gen_q
        logic same_off_qp, q_flu_hit, q_fpu_hit;
        assign same_off_qp = (win_s[q].wb_off == win_s[p].wb_off);
        assign q_flu_hit   = eff_flu[q] && same_off_qp;
        assign q_fpu_hit   = eff_fpu[q] && same_off_qp;
        // r47: only a granted take reserves -- a killed winner must not
        // consume an earlier-port slot on the way out.
        assign ein[q]   = take_grant[q] && eff_in[q];
        assign eflu[q]  = take_grant[q] && q_flu_hit;
        assign efpu[q]  = take_grant[q] && q_fpu_hit;
        assign exalu[q] = take_grant[q] && alu2_p[q];
        assign ediv[q]  = take_grant[q] && eff_flu[q];
      end else begin : gen_nq
        assign ein[q]   = 1'b0;
        assign eflu[q]  = 1'b0;
        assign efpu[q]  = 1'b0;
        assign exalu[q] = 1'b0;
        assign ediv[q]  = 1'b0;
      end
    end
    // MultiAluWbEn provides 3 dedicated low-ALU pipes/WB ports (ALU2..ALU4):
    // block only when >=3 earlier ports already claimed an xalu slot.
    assign exalu_rem1 = exalu & (exalu - 1'b1);
    assign exalu_rem2 = exalu_rem1 & (exalu_rem1 - 1'b1);
    assign blk_xalu = G6LCCfg.MultiAluWbEn && alu2_p[p] && (|exalu_rem2);
    assign blk_in   = eff_in[p] && (flu_in_q[KIN] || (|ein));
    assign blk_flu  = eff_flu[p] && (flu_self_busy || (|eflu));
    assign blk_fpu  = eff_fpu[p] && (fpu_self_busy || (|efpu));
    assign blk_div  = win_s[p].div && ((|flu_wb_q) || (|ediv) || div_live_q);
    assign blk_dliv = div_live_q && (eff_in[p] || eff_flu[p]);
    assign res_block[p] = blk_in | blk_flu | blk_fpu | blk_xalu | blk_div | blk_dliv;
    assign gate_ok[p]   = !(win_s[p].gate[0] && !lsu_ready_i) &&
                          !(win_s[p].gate[1] && !fpu_ready_i) &&
                          !(win_s[p].gate[2] && !csr_ready_i) &&
                          !(win_s[p].gate[3] && !mult_ready_i);
    assign take_ok[p] = win_s_v[p] && !res_block[p] && gate_ok[p];
    // hyp8 r47: a winner whose tid was named by the mask at ANY
    // sampled cycle since its capture never reaches win_s_v at all
    // (the accumulate lives in the win_s register) -- the take gate
    // still reads the live mask for a kill landing in the take cycle
    // itself. All take-decision consumers (take_v, win_q capture,
    // w_*_tk -> window masks, div_tk, earlier-port block terms) derive
    // from this point.
    assign take_kill[p]  = cancelled_mask_i[win_s[p].tid];
    assign take_grant[p] = !pres_q[p].v && take_ok[p] && !take_kill[p];
    assign w_in_tk[p]  = take_grant[p] && eff_in[p];
    assign w_flu_tk[p] = take_grant[p] && eff_flu[p];
    assign w_fpu_tk[p] = take_grant[p] && eff_fpu[p];
  end
  logic [NPORTS-1:0] stall_p, div_tk;
  for (genvar p = 0; p < NPORTS; p++) begin : gen_stall
    // hyp8 H27: declined ONLY by a reservation slot (the port could
    // take and every FU ready-gate passed).
    assign stall_p[p] = win_s_v[p] && res_block[p] && gate_ok[p] &&
                        !pres_q[p].v;
    assign div_tk[p]  = take_grant[p] && win_s[p].div;
  end
  assign hyp_wb_reserve_stall_o = |stall_p;
  assign div_take = |div_tk;

  // IqGrantWake: grant-time early-wake. grant_ewk_v_o[p] pulses in the
  // take_grant cycle itself (combinational off win_s, in parallel with the
  // take cone -- it does NOT feed back into take_grant, so the 32.91 FO4
  // critical path is untouched). The op's static ewk flag + prd ride the
  // same registered select record; dispatch samples them at T=0 and arms
  // the PRF live-WB bypass ~2 cycles before the normal iqi_early_wake.
  // All NPORTS lanes are eligible (port 3 is a full ALU lane under
  // MultiAluWbEn/NrALUs>=4 with its own dedicated WB port).
  for (genvar p = 0; p < NPORTS; p++) begin : gen_grant_ewk
    assign grant_ewk_v_o[p]   = HypCfg.IqGrantWake &&
                               take_grant[p] && win_s[p].ewk;
    assign grant_ewk_prd_o[p] = win_s[p].prd;
  end
  // Next window images: q register contents OR every taken reservation
  // (each port contributes at most one decoded bit; disjoint masks ORed).
  logic [NPORTS-1:0][RES_WIN-1:0] in_mk, flu_mk, fpu_mk;
  for (genvar p = 0; p < NPORTS; p++) begin : gen_mk
    assign in_mk[p]  = {RES_WIN{w_in_tk[p]}}  & (RES_WIN'(1) << KIN);
    assign flu_mk[p] = {RES_WIN{w_flu_tk[p]}} & dec_off[p];
    assign fpu_mk[p] = {RES_WIN{w_fpu_tk[p]}} & dec_off[p];
  end
  always_comb begin : res_next
    flu_in_next  = flu_in_q;
    flu_wb_next  = flu_wb_q;
    fpu_wb_next  = fpu_wb_q;
    for (int unsigned p = 0; p < NPORTS; p++) begin
      flu_in_next  = flu_in_next  | in_mk[p];
      flu_wb_next  = flu_wb_next  | flu_mk[p];
      fpu_wb_next  = fpu_wb_next  | fpu_mk[p];
    end
  end

  // Age tree ends here. Take, stall, and the reservation window read
  // win_s, so they are a different reg-to-reg cone. A held presentation
  // drops the staged winner; the next tournament fills it again.
  always_ff @(posedge clk_i or negedge rst_ni) begin : win_s_regs
    if (!rst_ni) begin
      win_s_v    <= '0;
      win_s_kill <= '0;
      for (int unsigned p = 0; p < NPORTS; p++) win_s[p] <= '0;
    end else if (flush_i) begin
      win_s_v    <= '0;
      win_s_kill <= '0;
    end else begin
      for (int unsigned p = 0; p < NPORTS; p++) begin
        if (pres_q[p].v) begin
          win_s_v[p]    <= 1'b0;
        end else begin
          win_s[p]      <= win[p];
          // r47: kills ACCUMULATE on the held record, T35-style -- the
          // mask is transient, so a pulse caught at any flight cycle
          // marks the record dead for the rest of its in-flight life
          // (see win_kill_next for the accumulated verdict). The
          // verdict squashes win_s_v at staging rather than gating the
          // take: a killed record is never a staged winner, so
          // take_grant's cone is unchanged from pre-r47.
`ifdef G6LC_MUT_IQ_ARB_NO_STICKY_KILL
          // Bug form: no sticky coverage -- only the live mask read at
          // the take gate (the transient-miss defect).
          win_s_v[p]    <= win_v[p];
`else
          win_s_v[p]    <= win_v[p] && !win_kill_next[p];
`endif
        end
      end
    end
  end

  // r47 kill accumulator in its own register (kept out of win_s_regs:
  // the analyzer bills per-block write bundles).
  always_ff @(posedge clk_i or negedge rst_ni) begin : win_kill_regs
    if (!rst_ni) begin
      win_s_kill <= '0;
    end else if (flush_i) begin
      win_s_kill <= '0;
    end else begin
      for (int unsigned p = 0; p < NPORTS; p++) begin
        if (pres_q[p].v) begin
          win_s_kill[p] <= 1'b0;
        end else begin
          // r100 (issue 5): a kill verdict exists only for a real winner;
          // the no-winner zero record must not carry one.
          win_s_kill[p] <= win_v[p] && win_kill_next[p];
        end
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : res_regs
    if (!rst_ni) begin
      flu_in_q  <= '0;
      flu_wb_q  <= '0;
      fpu_wb_q  <= '0;
      div_live_q <= 1'b0;
    end else if (flush_i) begin
      flu_in_q  <= '0;
      flu_wb_q  <= '0;
      fpu_wb_q  <= '0;
      div_live_q <= 1'b0;
    end else begin
      // Bit k holds a reservation k cycles out; the window slides so a
      // reservation made at offset o arrives at bit 0 when its slot is
      // consumed by the WB presentation.
      flu_in_q  <= {1'b0, flu_in_next[RES_WIN-1:1]};
      flu_wb_q  <= {1'b0, flu_wb_next[RES_WIN-1:1]};
      fpu_wb_q  <= {1'b0, fpu_wb_next[RES_WIN-1:1]};
      if (mult_ready_i) div_live_q <= 1'b0;
      if (div_take)     div_live_q <= 1'b1;
    end
  end

  // ----------------------------------------------------------------------
  // Presentation: held record wins over a fresh win_q. Payload registers
  // (addressed at T+1 by the winning indices) supply win_q's sbe/orig/prd.
  // ----------------------------------------------------------------------
  // r43-T T7: one block per presentation port — each output column is an
  // independent cone instead of one serial always_comb sweep (independent-
  // LHS bundle recipe). The per-port logic is unchanged.
  // r43-T T7b countercase: the pres>win>take chain written as plain
  // assigns measured 58.3 FO4 in this model vs 36.3 for the per-port
  // always_comb — the procedural form stays.
  for (genvar p = 0; p < NPORTS; p++) begin : gen_pres
    // r52-B5: the presentation cone and the take cone are independent
    // outputs — split into two always_comb so the analyzer bills them
    // as separate bundles instead of one shared makespan. The ack
    // dynamic-index writes are per-bank decodes (bank==b compare), the
    // same selects the indexed write produced.
    always_comb begin
      issue_valid_o[p] = 1'b0;
      issue_spec_o[p] = '0;
      issue_spec_ab_o[p] = '0;
      issue_ptid_o[p] = '0;
      issue_sbe_o[p] = '0;
      issue_orig_o[p] = '0;
      issue_prd_o[p] = '0;
      for (int unsigned b = 0; b < BANKS; b++) begin
        ack_v_o[b][p] = 1'b0;
        ack_idx_o[b][p] = '0;
      end
      // control: valid + ack from the live record's position
      issue_valid_o[p] = pres_live[p] | win_live[p];
      for (int unsigned b = 0; b < BANKS; b++) begin
        ack_v_o[b][p] = issue_ack_i[p] && issue_valid_o[p]
                        && ((pres_live[p] ? pres_q[p].bank : win_q[p].bank) == b);
        ack_idx_o[b][p] = ack_v_o[b][p]
                            ? (pres_live[p] ? pres_q[p].entry : win_q[p].entry)
                            : '0;
      end
      // narrow payload fields: local pres_live copies keep 300b SBE fanout
      // off issue_spec_o / issue_spec_ab_o / issue_ptid_o / issue_prd_o.
      issue_spec_o[p]    = pres_live[p] ? pres_q[p].spec    : win_q[p].spec;
      issue_spec_ab_o[p] = pres_live[p] ? pres_q[p].spec_ab : win_q[p].spec_ab;
      issue_ptid_o[p]    = pres_live[p] ? pres_q[p].ptid    : win_q[p].ptid;
      issue_prd_o[p]     = pres_live[p] ? pres_q[p].prd     : pay_prd_i[p];
    end
    // A146: byte-sliced payload muxes for wide issue_sbe_o and issue_orig_o
    // (removes 20.3-FO4 >64-load broadcast on pres_live[p]).
    localparam int unsigned SBE_BITS = $bits(scoreboard_entry_t);
    logic [SBE_BITS-1:0] pres_sbe_bits, pay_sbe_bits, iss_sbe_bits;
    assign pres_sbe_bits = pres_q[p].sbe;
    assign pay_sbe_bits  = pay_sbe_i[p];
    for (genvar bi = 0; bi < (SBE_BITS + 7) / 8; bi++) begin : gen_iss_sbe_b
      localparam int unsigned LO = bi * 8;
      localparam int unsigned HI = ((LO + 7) < SBE_BITS) ? (LO + 7) : (SBE_BITS - 1);
      logic pl_b;
      assign pl_b = pres_q[p].v && !cancelled_mask_i[pres_q[p].tid];
      assign iss_sbe_bits[HI:LO] = pl_b ? pres_sbe_bits[HI:LO] : pay_sbe_bits[HI:LO];
    end
    assign issue_sbe_o[p] = scoreboard_entry_t'(iss_sbe_bits);
    for (genvar bi = 0; bi < 4; bi++) begin : gen_iss_orig_b
      logic pl_o;
      assign pl_o = pres_q[p].v && !cancelled_mask_i[pres_q[p].tid];
      assign issue_orig_o[p][bi*8 +: 8] = pl_o ? pres_q[p].orig[bi*8 +: 8] : pay_orig_i[p][bi*8 +: 8];
    end

    always_comb begin
      for (int unsigned b = 0; b < BANKS; b++) begin
        take_v_o[b][p] = 1'b0;
        take_cand_o[b][p] = 1'b0;
        take_idx_o[b][p] = '0;
      end
      pay_bank_o[p] = '0;
      pay_entry_o[p] = '0;
      // Select for the NEXT presentation whenever no held record owns the
      // port: win_q is either empty, being acknowledged, or about to move
      // into pres_q, so the port never loses a cycle in steady state.
      // hyp8 g7: a selected candidate takes only when the resource gate
      // admits it; a declined candidate simply stays in the cand
      // registers and is re-evaluated against the next capture.
      // hyp8 r47: the grant carries the sticky kill terms -- live mask,
      // mask_q and the C+1 kill_h hop -- so a pulse in any flight cycle
      // kills the take, not just one coincident with this read.
      if (take_grant[p]) begin
        take_v_o[win_s[p].bank][p] = 1'b1;
        take_cand_o[win_s[p].bank][p] = win_s[p].ci;
        take_idx_o[win_s[p].bank][p] = win_s[p].entry;
        pay_bank_o[p] = win_s[p].bank;
        pay_entry_o[p] = win_s[p].entry;
      end
    end
  end

  // Candidate snapshot stays combinational: the tournament still sees
  // the just-captured candidates. win_s is the real cut, one cycle
  // before take. ARB_TAKE_P0_TID1 therefore sees take one tick later
  // than the capture edge.
  // r43-T T7: HypCfg.IqArbStages==2 makes the CTL outputs and the
  // candidate snapshot real registers — the pair-order/cancel/owned cone
  // (CTL) evaluates in the capture cycle and is frozen at this edge, and
  // GRN + the port tournament + win_s run one cycle later. The live
  // re-checks are unchanged: held_s excludes win_s/win_q/pres_q tids at
  // GRN time and the take grant folds cancelled_mask_i on win_s.tid
  // with the r47 sticky samples (kill_h for the CTL-snapshot cycle,
  // mask_q for the tournament cycle), so a stale frozen bit or a
  // mid-flight kill pulse can only waste a grant cycle, never issue a
  // dead or duplicate op. Cost: +1 cycle candidate->take. Mutant
  // G6LC_MUT_T3_IQ_ARB forces the single-cycle form; mutant
  // G6LC_MUT_IQ_ARB_NO_STICKY_KILL keeps only the live take read.
  if (ARB_STG == 2) begin : gen_arb_stg
    always_ff @(posedge clk_i or negedge rst_ni) begin : arb_stg_regs
      if (!rst_ni) begin
        pv_q <= '0; a0_q <= '0; m1a_q <= '0; m1c_q <= '0; m_oh_q <= '0;
        aq_h <= '0;
        cand_v_h <= '0; cand_i_h <= '0; cand_tid_h <= '0; cand_fp_h <= '0;
        cand_spec_h <= '0; cand_spec_ab_h <= '0; cand_ptid_h <= '0;
        cand_fluin_h <= '0; cand_wbport_h <= '0; cand_wboff_h <= '0;
        cand_gate_h <= '0; cand_div_h <= '0; cand_port0_h <= '0;
        cand_ewk_h <= '0; cand_prd_h <= '0;
        kill_h <= '0;
      end else if (flush_i) begin
        // Only the control bits gate a GRN pick; payload regs are dead
        // while every pv bit is 0.
        pv_q <= '0; a0_q <= '0; m1a_q <= '0; m1c_q <= '0; m_oh_q <= '0;
        kill_h <= '0;
      end else begin
        pv_q <= pv_d; a0_q <= a0_d; m1a_q <= m1a_d; m1c_q <= m1c_d;
        m_oh_q <= m_oh_d; aq_h <= aq_q;
        cand_v_h <= cand_v_q; cand_i_h <= cand_i_q;
        cand_tid_h <= cand_tid_q; cand_fp_h <= cand_fp_q;
        cand_spec_h <= cand_spec_q; cand_spec_ab_h <= cand_spec_ab_q;
        cand_ptid_h <= cand_ptid_q; cand_fluin_h <= cand_fluin_q;
        cand_wbport_h <= cand_wbport_q; cand_wboff_h <= cand_wboff_q;
        cand_gate_h <= cand_gate_q; cand_div_h <= cand_div_q;
        cand_port0_h <= cand_port0_q;
        cand_ewk_h <= cand_ewk_q; cand_prd_h <= cand_prd_q;
        // r47: the C+1 sticky sample -- the live mask indexed by the
        // candidate tids, a register-indexed read landing in a register.
        for (int unsigned b = 0; b < BANKS; b++)
          for (int unsigned ci = 0; ci < 2; ci++)
            kill_h[b][ci] <= cancelled_mask_i[cand_tid_q[b][ci]];
      end
    end
  end else begin : gen_arb_comb
    // Independent LHS so each snapshot alias is billed as its own cone
    // instead of one serial always_comb sweep (iq_bank e_d emit recipe).
    assign pv_q   = pv_d;
    assign a0_q   = a0_d;
    assign m1a_q  = m1a_d;
    assign m1c_q  = m1c_d;
    assign m_oh_q = m_oh_d;
    assign cand_v_h      = cand_v_q;
    assign cand_i_h      = cand_i_q;
    assign cand_tid_h    = cand_tid_q;
    assign cand_fp_h     = cand_fp_q;
    assign cand_spec_h   = cand_spec_q;
    assign cand_spec_ab_h = cand_spec_ab_q;
    assign cand_ptid_h   = cand_ptid_q;
    assign cand_fluin_h  = cand_fluin_q;
    assign cand_wbport_h = cand_wbport_q;
    assign cand_wboff_h  = cand_wboff_q;
    assign cand_gate_h   = cand_gate_q;
    assign cand_div_h    = cand_div_q;
    assign cand_port0_h  = cand_port0_q;
    assign cand_ewk_h    = cand_ewk_q;
    assign cand_prd_h    = cand_prd_q;
    assign aq_h   = aq_q;
    // r47: ARB_STG==1 has no C+1 register stage; mask_q at the take
    // covers the only unsampled middle cycle, so kill_h stays 0.
    assign kill_h = '0;
  end

  // ----------------------------------------------------------------------
  // Registers
  // ----------------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      cand_v_q <= '0;
      cand_i_q <= '0;
      cand_tid_q <= '0;
      cand_fp_q <= '0;
      cand_spec_q <= '0;
      cand_spec_ab_q <= '0;
      cand_ptid_q <= '0;
      cand_fluin_q <= '0;
      cand_wbport_q <= '0;
      cand_wboff_q <= '0;
      cand_gate_q <= '0;
      cand_div_q <= '0;
      cand_port0_q <= '0;
      cand_ewk_q <= '0;
      cand_prd_q <= '0;
      cand_cancl_q <= '0;
      mask_q <= '0;
      aq_q <= '0;
      for (int unsigned p = 0; p < NPORTS; p++) begin
        win_q[p] <= '{v: 1'b0, default: '0};
        pres_q[p] <= '0;
      end
    end else if (flush_i) begin
      cand_v_q <= '0;
      cand_cancl_q <= '0;
      mask_q <= '0;
      aq_q <= '0;
      for (int unsigned p = 0; p < NPORTS; p++) begin
        win_q[p].v <= 1'b0;
        pres_q[p].v <= 1'b0;
      end
    end else begin
      cand_v_q <= cand_v_i;
      cand_i_q <= cand_i_i;
      cand_tid_q <= cand_tid_i;
      cand_fp_q <= cand_fp_i;
      cand_spec_q <= cand_spec_i;
      cand_spec_ab_q <= cand_spec_ab_i;
      cand_ptid_q <= cand_ptid_i;
      cand_fluin_q <= cand_fluin_i;
      cand_wbport_q <= cand_wbport_i;
      cand_wboff_q <= cand_wboff_i;
      cand_gate_q <= cand_gate_i;
      cand_div_q <= cand_div_i;
      cand_port0_q <= cand_port0_i;
      cand_ewk_q <= cand_ewk_i;
      cand_prd_q <= cand_prd_i;
      for (int unsigned b = 0; b < BANKS; b++)
        for (int unsigned ci = 0; ci < 2; ci++)
          cand_cancl_q[b][ci] <= cancelled_mask_i[cand_tid_i[b][ci]];
      // r47: whole-mask register -- covers the GRN/tournament cycle at
      // take time. Cleared on flush with every record.
      mask_q <= cancelled_mask_i;
      begin : gen_aq
        for (int unsigned a = 0; a < NSLOT; a++) begin
          for (int unsigned b = 0; b < NSLOT; b++) begin
            if (a == b) aq_q[a][b] <= 1'b0;
            else        aq_q[a][b] <= age_older(cand_tid_i[a/2][a%2],
                                                cand_tid_i[b/2][b%2]);
          end
        end
      end
      for (int unsigned p = 0; p < NPORTS; p++) begin
        // Held record: acked or cancelled -> free the port.
        if (pres_q[p].v &&
            (issue_ack_i[p] || cancelled_mask_i[pres_q[p].tid]))
          pres_q[p].v <= 1'b0;
        // Pending presentation: presented this cycle only while no held
        // record owns the port; on no-ack it moves into pres_q (payload
        // snapshot), on ack/cancel it is simply done.
        if (win_q[p].v) begin
          if (cancelled_mask_i[win_q[p].tid]) begin
            win_q[p].v <= 1'b0;
          end else if (!pres_q[p].v) begin
            if (issue_ack_i[p]) begin
              win_q[p].v <= 1'b0;
            end else begin
              pres_q[p].v <= 1'b1;
              pres_q[p].bank <= win_q[p].bank;
              pres_q[p].entry <= win_q[p].entry;
              pres_q[p].tid <= win_q[p].tid;
              pres_q[p].spec <= win_q[p].spec;
              pres_q[p].spec_ab <= win_q[p].spec_ab;
              pres_q[p].ptid <= win_q[p].ptid;
              pres_q[p].sbe <= pay_sbe_i[p];
              pres_q[p].orig <= pay_orig_i[p];
              pres_q[p].prd <= pay_prd_i[p];
              win_q[p].v <= 1'b0;
            end
          end
        end
        // Fresh select: pres_q free (win_q is empty, acked, or moving)
        // and the grant admits the take; a winner killed in any
        // sampled cycle of its flight is dropped before it can hold
        // the port.
        if (take_grant[p]) begin
          win_q[p] <= win_s[p];
        end
      end
    end
  end

  // svt-stage: end ARB
  // svt-stage: class ARB decision
  // svt-stage: absorb ARB by=spec-wakeup cond="registered age row is a static 2:1 or 4:1; ack addresses the held candidate"

  // pragma translate_off
  // ----------------------------------------------------------------------
  // hyp8 r5 equivalence reference: the registered age matrix bit must
  // equal the original same-cycle tid compare (ooo_age_older on the
  // registered candidate tids) for every slot pair whose candidates are
  // valid. Order among scoreboard-live tids is commit-pointer-drift
  // stable (ooo_age_older's soundness precondition), so the captured bit
  // matches the live compare for the pair's whole compare lifetime.
  for (genvar a = 0; a < NSLOT; a++) begin : gen_ref_r
    for (genvar b = 0; b < NSLOT; b++) begin : gen_ref_c
      if (a != b) begin : gen_ref_p
        assert property (@(posedge clk_i) disable iff (!rst_ni)
            (cand_v_q[a/2][a%2] && cand_v_q[b/2][b%2])
            |-> (aq_q[a][b] ==
                 age_older(cand_tid_q[a/2][a%2], cand_tid_q[b/2][b%2])))
          else $fatal(1, "iq_arb ARB: age matrix bit mismatch slots %0d/%0d",
                      a, b);
      end
    end
  end

  // r43-T T7 (IqArbStages==2): the frozen CTL/snapshot registers must be
  // exactly the previous cycle's combinational values — the staged GRN
  // then reads the same operands the single-cycle form would have.
  // The reference copies are shadow registers, never a $past of a
  // combinational signal: under Verilator that lowers to a __Vsampled
  // copy written in the NBA region, which is the POST-edge settled
  // value — the check then compares the stage register against the
  // next cycle's comb and misfires on every input change (hyp8-l3-r1
  // cycle-14 g6lc_t3_iq_arb_moh fire).  A shadow captured in the same
  // clocked region reads the same pre-edge settle as arb_stg_regs
  // itself, so the compare is exact.
  if (ARB_STG == 2) begin : gen_arbstg_eq
    int unsigned t3_iq_arb_n = 0;
    logic                             flush_eq_q;
    logic [NPAIR-1:0][3:0]            pv_eq_q;
    logic [NCAND-1:0][3:0]            m_oh_eq_q;
    logic [NSLOT-1:0][NSLOT-1:0]      aq_eq_q;
    logic [BANKS-1:0][1:0][TID_W-1:0] cand_tid_eq_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin : gen_arbstg_eq_regs
      if (!rst_ni) begin
        t3_iq_arb_n  <= 0;
        flush_eq_q   <= 1'b1;
        pv_eq_q      <= '0;
        m_oh_eq_q    <= '0;
        aq_eq_q      <= '0;
        cand_tid_eq_q <= '0;
      end else begin
        t3_iq_arb_n  <= t3_iq_arb_n + 1;
        flush_eq_q   <= flush_i;
        pv_eq_q      <= pv_d;
        m_oh_eq_q    <= m_oh_d;
        aq_eq_q      <= aq_q;
        cand_tid_eq_q <= cand_tid_q;
        if (!flush_eq_q) begin
          g6lc_t3_iq_arb_pv: assert (pv_q == pv_eq_q)
            else $error("g6lc_iq_arb: staged pv drift");
          g6lc_t3_iq_arb_moh: assert (m_oh_q == m_oh_eq_q)
            else $error("g6lc_iq_arb: staged m_oh drift");
          g6lc_t3_iq_arb_aq: assert (aq_h == aq_eq_q)
            else $error("g6lc_iq_arb: staged aq drift");
          g6lc_t3_iq_arb_tid: assert (cand_tid_h == cand_tid_eq_q)
            else $error("g6lc_iq_arb: staged cand_tid drift");
        end else begin
          // The edge after a flush must hold the flush value, not a
          // frozen comb: arb_stg_regs zeroes the CTL bits while
          // aq_h/cand_*_h hold (dead while pv is 0).
          g6lc_t3_iq_arb_flc: assert (pv_q == '0 && m_oh_q == '0)
            else $error("g6lc_iq_arb: staged flush clear drift");
        end
      end
    end
    final begin
      if ($test$plusargs("equiv_report"))
        $display("[equiv] g6lc_iq_arb arbstg: checked=%0d", t3_iq_arb_n);
    end
  end
  // pragma translate_on
endmodule

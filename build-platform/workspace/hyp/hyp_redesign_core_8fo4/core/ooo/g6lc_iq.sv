// hyp8 provenance: REWRITTEN (banked issue-queue wrapper)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// U5.3 unified issue queue, banked form (analysis/g6lc_iq.md): HypCfg.IqBanks
// banks of HypCfg.IqBankEntries stationary entries each (8 x 4 = 32 in the
// hyp8 configuration) replace the flat DEPTH-entry queue. The single-cycle
// cone that measured worst in the flat design -- wake -> ready -> oldest
// select over every entry -- is split per bank; g6lc_iq_arb merges the
// per-bank ranked candidates and presents the issue record from registered
// state (payload + PRF read land the cycle after the bank grant -- the
// rank-2 IRO-latch replacement, cut_minimization.md "g6lc_iq" row).
//
// Modules: g6lc_iq_bank (entries, age, wakeup, spec countdown),
// g6lc_iq_xbar (+1 cross-bank wake tags), g6lc_iq_legal (registered N1d /
// T24 / head-only / may_bypass / mem_stall legality), g6lc_iq_arb
// (candidate registers, pair merge, FP read-port reservation, take/ack),
// g6lc_iq_payload ((bank, entry) payload read after grant).
//
// Public ports are the unbanked queue's, plus: replay_valid_i/replay_tid_i
// (LSU-side replay arrives later; dispatch ties low for now), steer_hint_i
// (dispatch's producer-locality bank hint) and issue_spec_o (the granted
// candidate was woken speculatively). HypCfg.IqBanks==1 degenerates to one
// bank of DEPTH entries, which preserves the unbanked organization.

module g6lc_iq
  import g6lc_ooo_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = g6lc_hyp_pkg::Hyp8,
    parameter int unsigned DEPTH  = 16,
    parameter int unsigned PRF_W  = 6,
    parameter int unsigned NR_WB = G6LCCfg.NrWbPorts,
    // Split FP register class: FP sources wake on the FP writeback and the FP
    // physical tag, which lives in a different file from the integer one.
    // FPRF_W=1 with the FP ports tied low reproduces the integer-only IQ.
    parameter int unsigned FPRF_W = 1,
    parameter type scoreboard_entry_t = logic,
    // Confirmed-load wake bypass: WB-tag index of the single-cycle load
    // publication admitted to candidate ranking. NR_WB (the DATA_WB_NR
    // sentinel) is out of range and disables the bypass.
    parameter int unsigned LOAD_WAKE_PORT = NR_WB
) (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic flush_i,
    // U5 production: invalidate IQ entries whose SB slot is cancelled
    input  logic [G6LCCfg.NR_SB_ENTRIES-1:0]             cancelled_mask_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0]              disp_valid_i,
    input  scoreboard_entry_t [G6LCCfg.NrIssuePorts-1:0] disp_sbe_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0][31:0]        disp_orig_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0][PRF_W-1:0]   disp_prs1_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0][PRF_W-1:0]   disp_prs2_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0][PRF_W-1:0]   disp_prd_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0]               disp_rs1_ready_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0]               disp_rs2_ready_i,
    // Dispatch-time memdep verdict: a load predicted independent may issue
    // past an older store whose address is still unresolved.
    input  logic [G6LCCfg.NrIssuePorts-1:0]               disp_may_bypass_i,
    // FP source tags + per-source class. rs3 is FP-only (FMA), so it has no
    // integer counterpart and its readiness is tracked separately.
    input  logic [G6LCCfg.NrIssuePorts-1:0][FPRF_W-1:0]  disp_fprs1_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0][FPRF_W-1:0]  disp_fprs2_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0][FPRF_W-1:0]  disp_fprs3_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0]               disp_fpr_rs1_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0]               disp_fpr_rs2_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0]               disp_fpr_rs3_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0]               disp_rs3_ready_i,
    // hyp8: dispatch's bank hint -- the bank of the most recent producer of
    // the lane's rs1 tag, so a likely consumer wakes same-bank (the local
    // same-cycle path) instead of through the +1 xbar.
    input  logic [G6LCCfg.NrIssuePorts-1:0][($clog2((HypCfg.IqBanks>1)?HypCfg.IqBanks:2))-1:0] steer_hint_i,
    // r127 B2 (HypCfg.IqSteerStages==2): next cycle's group lanes and hints,
    // so the first-fit steer is evaluated one cycle early and registered.
    // Unused (tie to '0) when IqSteerStages==1.
    input  logic [G6LCCfg.NrIssuePorts-1:0]              steer_pre_valid_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0][($clog2((HypCfg.IqBanks>1)?HypCfg.IqBanks:2))-1:0] steer_pre_hint_i,
    // hyp8: LSU replay/kill by trans_id -- re-arms speculative wakeups.
    input  logic                                         replay_valid_i,
    input  logic [G6LCCfg.TRANS_ID_BITS-1:0]             replay_tid_i,
    output logic [G6LCCfg.NrIssuePorts-1:0]              disp_ack_o,
    output logic                                         full_o,
    // Drained-handoff seam (T6a): the thread selector may switch only when
    // empty_o holds.
    output logic                                         empty_o,
    input  logic [NR_WB-1:0]                 wb_valid_i,
    input  logic [NR_WB-1:0][PRF_W-1:0]      wb_prd_i,
    input  logic [NR_WB-1:0]                 fwb_valid_i,
    input  logic [NR_WB-1:0][FPRF_W-1:0]     fwb_prd_i,
    output scoreboard_entry_t [G6LCCfg.NrIssuePorts-1:0] issue_sbe_o,
    output logic [G6LCCfg.NrIssuePorts-1:0][31:0]        issue_orig_o,
    output logic [G6LCCfg.NrIssuePorts-1:0][PRF_W-1:0]   issue_prd_o,
    output logic [G6LCCfg.NrIssuePorts-1:0]               issue_valid_o,
    // hyp8: the presented candidate was woken speculatively (observability;
    // a speculative issue still honours every legality gate).
    output logic [G6LCCfg.NrIssuePorts-1:0]               issue_spec_o,
    // hyp8 g7: per-operand spec-arm bits + ALU-class producer tids for
    // the issue-stage in-ALU forward select.
    output logic [G6LCCfg.NrIssuePorts-1:0][1:0]           issue_spec_ab_o,
    output logic [G6LCCfg.NrIssuePorts-1:0][1:0][G6LCCfg.TRANS_ID_BITS-1:0] issue_ptid_o,
    // hyp8 g7: FU ready status consumed by the arb take-gate, so a
    // spec-broadcast producer can never stall after the IQ grant.
    input  logic                                         lsu_ready_i,
    input  logic                                         fpu_ready_i,
    input  logic                                         csr_ready_i,
    input  logic                                         mult_ready_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0]               issue_ack_i,
    input  logic                                         mem_stall_i,
    // occupancy observability
    input  logic [G6LCCfg.NR_SB_ENTRIES-1:0]              st_live_mask_i,
    // Store age gate: live store trans_ids whose address is still UNRESOLVED
    // (one bit per scoreboard slot) and the commit pointer anchoring the
    // circular age order. A load waits only for unresolved stores OLDER than
    // itself; resolved stores are the store_buffer's forwarding domain.
    input  logic [G6LCCfg.NR_SB_ENTRIES-1:0]              st_unresolved_mask_i,
    // T6b: the live-store mask partitioned by owning hart. Under mixed
    // residency a load waits only on ITS hart's unresolved stores; the mask
    // is an AND in front of the existing age gate, never part of selection.
    // When NrHarts==1 the term constant-folds away.
    input  logic [(G6LCCfg.NrHarts < 1 ? 1 : G6LCCfg.NrHarts)-1:0][G6LCCfg.NR_SB_ENTRIES-1:0] st_hart_mask_i,
    input  logic [G6LCCfg.TRANS_ID_BITS-1:0]              commit_ptr_i,
    // Scoreboard issued mask (assertions only)
    input  logic [G6LCCfg.NR_SB_ENTRIES-1:0]              sb_live_i,
    // hyp8 H27: perf pulse from the arb take-gate — a selected ready
    // candidate declined only by a WB/FLU reservation slot.
    output logic                                          hyp_wb_reserve_stall_o,
    // IqGrantWake: grant-time early-wake export. grant_ewk_v_o[p] pulses in
    // the take_grant cycle (T=0) for an ewk-eligible op on port p; the op's
    // prd rides grant_ewk_prd_o[p]. Dispatch tracks per-port grant_woke_q
    // to suppress the duplicate take/pop early-wake for a pre-woken op.
    output logic [G6LCCfg.NrIssuePorts-1:0]               grant_ewk_v_o,
    output logic [G6LCCfg.NrIssuePorts-1:0][PRF_W-1:0]    grant_ewk_prd_o
);

  localparam int unsigned NP    = G6LCCfg.NrIssuePorts;
  localparam int unsigned NH    = (G6LCCfg.NrHarts < 1) ? 1 : G6LCCfg.NrHarts;
  localparam int unsigned HID_W = (NH <= 1) ? 1 : $clog2(NH);
  localparam int unsigned TID_W = G6LCCfg.TRANS_ID_BITS;
  localparam int unsigned BANKS   = (HypCfg.IqBanks < 1) ? 1 : HypCfg.IqBanks;
  localparam int unsigned ENTRIES = (BANKS <= 1) ? DEPTH
                                  : ((HypCfg.IqBankEntries < 1) ? 1
                                     : HypCfg.IqBankEntries);
  localparam int unsigned BW = (BANKS > 1) ? $clog2(BANKS) : 1;
  localparam int unsigned EW = (ENTRIES > 1) ? $clog2(ENTRIES) : 1;
  localparam int unsigned FCNT_W = $clog2(ENTRIES + 1);

  // One countdown width for every spec-wakeup timer (bank, xbar, wrapper
  // wires): sized to the longest producer latency class the countdown can
  // carry. With IqSpecWakeup==0 the fields are inert but still sized
  // correctly -- retained speculation is not silently truncated.
  localparam int unsigned WAKE_MULT =
      g6lc_hyp_pkg::hyp_mult_stages(HypCfg, int'(G6LCCfg.MultStages));
  localparam int unsigned WAKE_LD = 2 + HypCfg.DcacheHitExtra +
      HypCfg.LoadUseExtra + (HypCfg.LoadPubStages - 1);
  localparam int unsigned WAKE_A  = (WAKE_MULT > int'(HypCfg.AluStages))
                                    ? WAKE_MULT : int'(HypCfg.AluStages);
  localparam int unsigned WAKE_B  = (10 > WAKE_LD) ? 10 : WAKE_LD;
  localparam int unsigned WAKE_MAX = (WAKE_A > WAKE_B) ? WAKE_A : WAKE_B;
  localparam int unsigned WAKE_W0 = $clog2(WAKE_MAX + 1);
  localparam int unsigned WAKE_W  = (WAKE_W0 < 1) ? 1 : WAKE_W0;

  // cls bit layout shared with g6lc_iq_bank / g6lc_iq_legal:
  //   {fp_consumer, cvxif, amo, csr_system, csr, store, load}
  localparam int unsigned C_LD = 0, C_ST = 1, C_CSR = 2, C_CSYS = 3,
                          C_AMO = 4, C_CVXI = 5, C_FP = 6, C_ACCL = 7;

  // ----------------------------------------------------------------------
  // Per-lane class encoding (the unbanked ready[] predicate's class tests)
  // ----------------------------------------------------------------------
  logic [NP-1:0][7:0] alloc_cls;
  g6lc_hyp_pkg::hyp_lat_class_e [NP-1:0] alloc_lat;
  // hyp8 g7: the bank needs the raw FU class for the arb resource gate.
  logic [NP-1:0][3:0] alloc_fu;
  always_comb begin
    for (int unsigned p = 0; p < NP; p++) begin
      alloc_fu[p] = 4'(disp_sbe_i[p].fu);
      alloc_cls[p][C_LD]   = (disp_sbe_i[p].fu == g6lc_core_pkg::LOAD);
      alloc_cls[p][C_ST]   = (disp_sbe_i[p].fu == g6lc_core_pkg::STORE);
      alloc_cls[p][C_CSR]  = (disp_sbe_i[p].fu == g6lc_core_pkg::CSR);
      alloc_cls[p][C_CSYS] = (disp_sbe_i[p].fu == g6lc_core_pkg::CSR) &&
          !(disp_sbe_i[p].op inside {g6lc_core_pkg::CSR_READ,
                                     g6lc_core_pkg::CSR_WRITE,
                                     g6lc_core_pkg::CSR_SET,
                                     g6lc_core_pkg::CSR_CLEAR});
      alloc_cls[p][C_AMO]  = G6LCCfg.RVA &&
          (disp_sbe_i[p].fu == g6lc_core_pkg::STORE) &&
          g6lc_core_pkg::is_amo(disp_sbe_i[p].op);
      alloc_cls[p][C_CVXI] = G6LCCfg.CvxifEn &&
          (disp_sbe_i[p].fu == g6lc_core_pkg::CVXIF);
      // Ara/RVV uses the same non-speculative contract as CVXIF: the
      // accelerator is forwarded only after commit, so an ACCEL op must
      // hold at the commit head (head-only) and issue on port 0 only.
      alloc_cls[p][C_ACCL] = G6LCCfg.EnableAccelerator &&
          (disp_sbe_i[p].fu == g6lc_core_pkg::ACCEL);
      alloc_cls[p][C_FP]   = G6LCCfg.FpPresent &&
          (disp_fpr_rs1_i[p] | disp_fpr_rs2_i[p] | disp_fpr_rs3_i[p]);
      alloc_lat[p] = ooo_lat_class(disp_sbe_i[p].fu, disp_sbe_i[p].op);
    end
  end

  // Kill identity at the IQ boundary: the scoreboard cancellation mask names
  // a wrong-path slot only until that slot is commit-dropped, while a pipelined
  // dispatch/entry or a held arbitration record can still be in flight when the
  // drop lands. Treat loss of scoreboard liveness as the same kill evidence.
  // Correct entries are downstream of allocation, so live entries are unchanged;
  // unused slots being low is harmless because every consumer indexes a valid
  // record's tid. Folding the OR once here keeps one dynamic-indexed kill mask
  // inside the banks/arbiter instead of adding a second index per consumer.
  logic [G6LCCfg.NR_SB_ENTRIES-1:0] iq_kill_mask;
  assign iq_kill_mask = cancelled_mask_i | ~sb_live_i;

  // ----------------------------------------------------------------------
  // Bank steering: first fit starting at the lane's hint; lane 0 (oldest)
  // claims first. A group is admitted only if every lane fits (dispatch is
  // all-or-nothing), so disp_ack_o only asserts for a fully-placed group.
  // ----------------------------------------------------------------------
  logic [BANKS-1:0][FCNT_W-1:0] bank_free;
  logic [NP-1:0][BW-1:0]        asgn;
  logic                          group_fits;
  logic [BANKS-1:0][NP-1:0]     balloc;
  logic [BANKS-1:0][NP-1:0]     back;
  logic [BANKS-1:0][NP-1:0][EW-1:0] bslot;
  // r69 P1: first-fit steer as a one-hot rotate (analyze-r68 :216, 182.4
  // into->out -- the `(hint + k) % BANKS` on a non-power-of-two expression
  // was billed as a divider and the k-scan as a BANKS-deep priority chain).
  // Per lane, in lane order: eligible banks (free entries > entries already
  // taken by earlier lanes this cycle) as a one-hot vector, rotated right by
  // the hint so the first fit is the lowest set bit, isolated with x & -x,
  // rotated back. BANKS is a power of two (asserted), so the rotate is the
  // modulo. Exact vs the scan (equivalence kept under translate_off).
  logic [NP-1:0] steer_found;
  function automatic logic [BANKS-1:0] rotr(input logic [BANKS-1:0] x,
                                            input logic [BW-1:0] s);
    return (x >> s) | (x << (BW'(BANKS) - s));
  endfunction
  function automatic logic [BANKS-1:0] rotl(input logic [BANKS-1:0] x,
                                            input logic [BW-1:0] s);
    return (x << s) | (x >> (BW'(BANKS) - s));
  endfunction
  logic [BANKS-1:0][BW-1:0] bank_idx_c;
  for (genvar b = 0; b < BANKS; b++) begin : gen_bidx
    assign bank_idx_c[b] = BW'(b);
  end
  // r77: lane-serial steer rewritten per output family (P6) with
  // early-prepared eligibility (A120). ge[k][b] = "bank b can take a
  // k-th entry" is a continuous compare off the registered bank_free,
  // so each lane's eligibility muxes the precomputed compares by the
  // count of earlier lanes' picks at that bank — the compare leaves
  // the lane-serial chain entirely.
  logic [NP:1][BANKS-1:0]  ge;
  logic [NP-1:0][BANKS-1:0] pick_oh;
  localparam int unsigned CW = $clog2(NP + 1);
  for (genvar k = 1; k <= NP; k++) begin : gen_ge
    for (genvar b = 0; b < BANKS; b++) begin : gen_ge_b
      assign ge[k][b] = (int'(bank_free[b]) >= k);
    end
  end
  // r127 B2: the lane logic below computes the steer of the group named by
  // (sv, sh). IqSteerStages==1: (sv, sh) are this cycle's lanes and hints
  // and the result is used directly (the pre-r127 netlist). IqSteerStages==2:
  // (sv, sh) are NEXT cycle's lanes and hints; the result is registered and,
  // at use, each lane rechecks its bank against the current free counts
  // (ge[used+1][bank]), so a record that no longer fits makes the group
  // wait instead of allocating -- the all-or-nothing ack is unchanged.
  // Thermometer shift recurrence `rem_ge` replaces per-lane nused popcount + ge[nused+1] mux (<18 FO4!)
  localparam bit STEER2 = (HypCfg.IqSteerStages == 2);
  wire [NP-1:0]         sv = STEER2 ? steer_pre_valid_i : disp_valid_i;
  wire [NP-1:0][BW-1:0] sh = STEER2 ? steer_pre_hint_i  : steer_hint_i;
  logic [NP-1:0]         c_found;
  logic [NP-1:0][BW-1:0] c_asgn;
  logic [NP-1:0][CW-1:0] c_used;

  wire [BANKS-1:0] rem_s0 [NP:1];
  for (genvar k = 1; k <= NP; k++) begin : gen_rem0
    assign rem_s0[k] = ge[k];
  end

  wire [NP-1:0][BANKS-1:0] v_pick_w;
  wire [BANKS-1:0] elig_lane [NP];
  assign elig_lane[0] = rem_s0[1];

  if (NP > 1) begin : gen_rem_s1
    wire [BANKS-1:0] rem_s1 [NP-1:1];
    for (genvar k = 1; k <= NP - 1; k++) begin : gen_k
      for (genvar b = 0; b < BANKS; b++) begin : gen_b
        assign rem_s1[k][b] = v_pick_w[0][b] ? rem_s0[k+1][b] : rem_s0[k][b];
      end
    end
    assign elig_lane[1] = rem_s1[1];
    if (NP > 2) begin : gen_rem_s2
      wire [BANKS-1:0] rem_s2 [NP-2:1];
      for (genvar k = 1; k <= NP - 2; k++) begin : gen_k
        for (genvar b = 0; b < BANKS; b++) begin : gen_b
          assign rem_s2[k][b] = v_pick_w[1][b] ? rem_s1[k+1][b] : rem_s1[k][b];
        end
      end
      assign elig_lane[2] = rem_s2[1];
      if (NP > 3) begin : gen_rem_s3
        wire [BANKS-1:0] rem_s3 [NP-3:1];
        for (genvar k = 1; k <= NP - 3; k++) begin : gen_k
          for (genvar b = 0; b < BANKS; b++) begin : gen_b
            assign rem_s3[k][b] = v_pick_w[2][b] ? rem_s2[k+1][b] : rem_s2[k][b];
          end
        end
        assign elig_lane[3] = rem_s3[1];
        if (NP > 4) begin : gen_rem_s4
          wire [BANKS-1:0] rem_s4 [NP-4:1];
          for (genvar k = 1; k <= NP - 4; k++) begin : gen_k
            for (genvar b = 0; b < BANKS; b++) begin : gen_b
              assign rem_s4[k][b] = v_pick_w[3][b] ? rem_s3[k+1][b] : rem_s3[k][b];
            end
          end
          assign elig_lane[4] = rem_s4[1];
          if (NP > 5) begin : gen_rem_s5
            wire [BANKS-1:0] rem_s5 [NP-5:1];
            for (genvar k = 1; k <= NP - 5; k++) begin : gen_k
              for (genvar b = 0; b < BANKS; b++) begin : gen_b
                assign rem_s5[k][b] = v_pick_w[4][b] ? rem_s4[k+1][b] : rem_s4[k][b];
              end
            end
            assign elig_lane[5] = rem_s5[1];
            if (NP > 6) begin : gen_rem_s6
              wire [BANKS-1:0] rem_s6 [NP-6:1];
              for (genvar k = 1; k <= NP - 6; k++) begin : gen_k
                for (genvar b = 0; b < BANKS; b++) begin : gen_b
                  assign rem_s6[k][b] = v_pick_w[5][b] ? rem_s5[k+1][b] : rem_s5[k][b];
                end
              end
              assign elig_lane[6] = rem_s6[1];
              if (NP > 7) begin : gen_rem_s7
                for (genvar b = 0; b < BANKS; b++) begin : gen_b
                  assign elig_lane[7][b] = v_pick_w[6][b] ? rem_s6[2][b] : rem_s6[1][b];
                end
              end
            end
          end
        end
      end
    end
  end

  for (genvar p = 0; p < NP; p++) begin : gen_steer_lane
    wire [BANKS-1:0] elig = elig_lane[p];
    wire [BANKS-1:0] ge_p, hi_p, lo_p, hi_oh, lo_oh, pk_p;
    for (genvar b = 0; b < BANKS; b++) begin : gen_pick_abs
      assign ge_p[b] = (BW'(b) >= sh[p]);
      assign hi_p[b] = elig[b] &  ge_p[b];
      assign lo_p[b] = elig[b] & ~ge_p[b];
      if (b == 0) begin : gen_p0
        assign hi_oh[0] = hi_p[0];
        assign lo_oh[0] = lo_p[0];
      end else begin : gen_pn
        assign hi_oh[b] = hi_p[b] & ~(|hi_p[b-1:0]);
        assign lo_oh[b] = lo_p[b] & ~(|lo_p[b-1:0]);
      end
    end
    assign pk_p       = hi_oh | (lo_oh & {BANKS{~(|hi_p)}});
    assign pick_oh[p] = pk_p;
    assign v_pick_w[p]= pk_p & {BANKS{sv[p]}};
    assign c_found[p] = sv[p] & (|elig);
    for (genvar bit_i = 0; bit_i < BW; bit_i++) begin : gen_asgn_bit
      wire [BANKS-1:0] ab_m;
      for (genvar b = 0; b < BANKS; b++) begin : gen_ab
        assign ab_m[b] = (((b >> bit_i) & 1) == 1) ? v_pick_w[p][b] : 1'b0;
      end
      assign c_asgn[p][bit_i] = |ab_m;
    end
    if (!STEER2 || (p == 0)) begin : gen_cu0
      assign c_used[p] = '0;
    end else begin : gen_cun
      wire [7:0] sb8;
      for (genvar j = 0; j < 8; j++) begin : gen_sb
        if (j < p) begin : gen_j_lt
          assign sb8[j] = sv[p] & sv[j] & (|(pk_p & pick_oh[j]));
        end else begin : gen_j_ge
          assign sb8[j] = 1'b0;
        end
      end
      wire [CW-1:0] u01 = CW'(sb8[0]) + CW'(sb8[1]);
      wire [CW-1:0] u23 = CW'(sb8[2]) + CW'(sb8[3]);
      wire [CW-1:0] u45 = CW'(sb8[4]) + CW'(sb8[5]);
      wire [CW-1:0] u67 = CW'(sb8[6]) + CW'(sb8[7]);
      assign c_used[p] = (u01 + u23) + (u45 + u67);
    end
  end
  if (STEER2) begin : gen_steer2
    logic [NP-1:0]         found_q, lane_q;
    logic [NP-1:0][BW-1:0] asgn_q;
    logic [NP-1:0][CW-1:0] used_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        found_q <= '0; lane_q <= '0; asgn_q <= '0; used_q <= '0;
      end else begin
        found_q <= c_found; lane_q <= sv; asgn_q <= c_asgn; used_q <= c_used;
      end
    end
    for (genvar p = 0; p < NP; p++) begin : gen_use
      // the record must be for exactly this lane set; then one compare per
      // lane against the current counts
      assign steer_found[p] = disp_valid_i[p] && (lane_q == disp_valid_i) && found_q[p] &&
                              ge[used_q[p] + 1][asgn_q[p]];
      assign asgn[p]        = disp_valid_i[p] ? asgn_q[p] : '0;
    end
  end else begin : gen_steer1
    assign steer_found = c_found;
    assign asgn        = c_asgn;
  end
  assign group_fits = &(~disp_valid_i | steer_found);

  //pragma translate_off
  // r69 P1 equivalence: the pre-r69 modulo scan, recomputed every cycle.
  logic [NP-1:0][BW-1:0] ref_asgn;
  logic                  ref_fits;
  function automatic logic [NP*BW:0] ref_steer();
    int unsigned used [BANKS];
    logic [NP-1:0] found, fits;
    logic [NP-1:0][BW-1:0] a;
    for (int unsigned b = 0; b < BANKS; b++) used[b] = 0;
    a = '0; found = '0; fits = '1;
    for (int unsigned p = 0; p < NP; p++) begin
      if (disp_valid_i[p]) begin
        for (int unsigned k = 0; k < BANKS; k++) begin
          int unsigned bk;
          bk = (int'(steer_hint_i[p]) + k) % BANKS;
          if (!found[p] && (int'(bank_free[bk]) > used[bk])) begin
            a[p] = BW'(bk); used[bk] = used[bk] + 1; found[p] = 1'b1;
          end
        end
        if (!found[p]) fits[p] = 1'b0;
      end
    end
    return {&fits, a};
  endfunction
  assign {ref_fits, ref_asgn} = ref_steer();
  int unsigned r69_steer_n = 0;
  always_ff @(posedge clk_i) begin
    if (rst_ni && !$isunknown({disp_valid_i, bank_free, steer_hint_i})) begin
      r69_steer_n <= r69_steer_n + 1;
      g6lc_r69_steer_eq: assert (STEER2 || group_fits === ref_fits &&
                                 (!group_fits || asgn === ref_asgn))
        else $error("g6lc_iq: equiv steer");
    end
  end
  initial begin
    assert ((BANKS & (BANKS - 1)) == 0)
      else $fatal(1, "g6lc_iq: steer rotate needs power-of-two BANKS");
    assert (NP <= BANKS)
      else $fatal(1, "g6lc_iq: more issue lanes than steer banks");
  end
  final begin
    if ($test$plusargs("equiv_report"))
      $display("[equiv] g6lc_iq r69 steer: checked=%0d", r69_steer_n);
  end
  //pragma translate_on

  // ----------------------------------------------------------------------
  // Banks
  // ----------------------------------------------------------------------
  logic [BANKS-1:0][1:0]            cand_v;
  logic [BANKS-1:0][1:0][EW-1:0]    cand_i;
  logic [BANKS-1:0][1:0][TID_W-1:0] cand_tid;
  logic [BANKS-1:0][1:0]            cand_fp;
  logic [BANKS-1:0][1:0]            cand_spec;
  logic [BANKS-1:0][1:0][1:0]       cand_spec_ab;
  logic [BANKS-1:0][1:0][1:0][TID_W-1:0] cand_ptid;
  logic [BANKS-1:0][1:0][3:0]       cand_fu;
  logic [BANKS-1:0][1:0]            cand_fluin;
  logic [BANKS-1:0][1:0][1:0]       cand_wbport;
  logic [BANKS-1:0][1:0][4:0]       cand_wboff;
  logic [BANKS-1:0][1:0][3:0]       cand_gate;
  logic [BANKS-1:0][1:0]            cand_div;
  logic [BANKS-1:0][1:0]            cand_port0;
  // IqGrantWake: static early-wake eligibility + destination phys reg per
  // candidate, carried bank -> arb on the same select record.
  logic [BANKS-1:0][1:0]            cand_ewk;
  logic [BANKS-1:0][1:0][PRF_W-1:0] cand_prd;
  logic [BANKS-1:0][NP-1:0]         take_v;
  logic [BANKS-1:0][NP-1:0]         take_cand;
  logic [BANKS-1:0][NP-1:0][EW-1:0] take_idx;
  logic [BANKS-1:0][NP-1:0]         aack;
  logic [BANKS-1:0][NP-1:0][EW-1:0] aack_idx;
  logic [BANKS-1:0][ENTRIES-1:0]    legal;
  // Debug: per-hart oldest-store frontier from g6lc_iq_legal.
  logic [NH-1:0]                     dbg_st_front_v;
  logic [NH-1:0][TID_W-1:0]          dbg_st_front_tid;
  logic [BANKS-1:0][NP-1:0]         bcast_v;
  logic [BANKS-1:0][NP-1:0][PRF_W-1:0]  bcast_prd;
  logic [BANKS-1:0][NP-1:0][FPRF_W-1:0] bcast_fprd;
  logic [BANKS-1:0][NP-1:0]         bcast_fp;
  logic [BANKS-1:0][NP-1:0][WAKE_W-1:0] bcast_cnt;
  // hyp8 g7: producer tid + ALU/low-half class flags ride the
  // broadcast/xbar so consumers can arm the in-ALU forward path.
  logic [BANKS-1:0][NP-1:0][TID_W-1:0] bcast_tid;
  logic [BANKS-1:0][NP-1:0]         bcast_alu, bcast_lo;
  logic [BANKS*NP-1:0]              xw_v;
  logic [BANKS*NP-1:0][PRF_W-1:0]   xw_prd;
  logic [BANKS*NP-1:0][FPRF_W-1:0]  xw_fprd;
  logic [BANKS*NP-1:0]              xw_fp;
  logic [BANKS*NP-1:0][WAKE_W-1:0]  xw_cnt;
  logic [BANKS*NP-1:0][TID_W-1:0]   xw_tid;
  logic [BANKS*NP-1:0]              xw_alu, xw_lo;
  logic [BANKS-1:0][ENTRIES-1:0]    info_v;
  logic [BANKS-1:0][ENTRIES-1:0][TID_W-1:0] info_tid;
  // r68: next-state tid per entry (g6lc_iq_legal registers per-entry
  // facts for the occupant present at the next edge).
  logic [BANKS-1:0][ENTRIES-1:0][TID_W-1:0] info_tid_d;
  logic [BANKS-1:0][ENTRIES-1:0][HID_W-1:0] info_hart;
  logic [BANKS-1:0][ENTRIES-1:0][7:0] info_cls;
  logic [BANKS-1:0][ENTRIES-1:0]    info_bypass;
  // hyp8 g10: rdy/prs exports for the top-level sim debug windows.
  logic [BANKS-1:0][ENTRIES-1:0][2:0]     info_rdy;
  logic [BANKS-1:0][ENTRIES-1:0][PRF_W-1:0] info_prs1;
  logic [BANKS-1:0][ENTRIES-1:0][PRF_W-1:0] info_prs2;
  // hyp8 iqdump2: deep entry state for the hang dump (bank-aggregated).
  logic [BANKS-1:0][ENTRIES-1:0]          info_iss;
  logic [BANKS-1:0][ENTRIES-1:0][PRF_W-1:0] info_prd;
  logic [BANKS-1:0][ENTRIES-1:0][TID_W-1:0] info_pt1;
  logic [BANKS-1:0][ENTRIES-1:0][TID_W-1:0] info_pt2;
  logic [BANKS-1:0][ENTRIES-1:0]          info_sp1;
  logic [BANKS-1:0][ENTRIES-1:0]          info_sp2;
  logic [BANKS-1:0][ENTRIES-1:0]          info_sp3;
  logic [BANKS-1:0][ENTRIES-1:0]          info_ord;
  // hyp8 g10: occupancy mirror for the emit's flat i_iq.count_q debug
  // references (occupancy = BANKS*ENTRIES - total free).
  logic [31:0]                         dbg_occ;
  logic [BANKS-1:0]                 csr_oldest_v, st_oldest_v;
  logic [BANKS-1:0][TID_W-1:0]      csr_oldest_tid, st_oldest_tid;
  logic [NP-1:0][HID_W-1:0]         alloc_hart;

  // Dispatch-side fields the bank ports do not carry directly.
  logic [NP-1:0][TID_W-1:0]  disp_tid;
  logic [NP-1:0][FPRF_W-1:0] disp_fprd;
  logic [NP-1:0]             disp_is_fprd;
  // IqGrantWake: static early-wake eligibility captured at alloc -- the
  // same predicate the dispatch recomputes at take time (ALU +
  // LAT_ALU_LOW + renamed + int-file + prd!=0 + !ex.valid), stored as a
  // pure entry field so the arb candidate select gains zero delay.
  logic [NP-1:0]             alloc_ewk;
  always_comb begin
    for (int unsigned p = 0; p < NP; p++) begin
      disp_tid[p]     = disp_sbe_i[p].trans_id;
      // The FP destination tag arrives in the scoreboard entry's p_frd
      // field (dispatch sets it at publish); fall back to the prd port so
      // integer-only configurations still elaborate.
      disp_fprd[p]    = FPRF_W'(disp_sbe_i[p].p_frd);
      disp_is_fprd[p] = G6LCCfg.FpPresent &&
                        g6lc_core_pkg::is_rd_fpr(disp_sbe_i[p].op);
      alloc_ewk[p]    = (disp_sbe_i[p].fu == g6lc_core_pkg::ALU) &&
                        (alloc_lat[p] == g6lc_hyp_pkg::LAT_ALU_LOW) &&
                        !disp_sbe_i[p].ex.valid &&
                        disp_sbe_i[p].ooo_renamed &&
                        !disp_is_fprd[p] &&
                        (disp_prd_i[p] != '0);
    end
  end

  always_comb begin
    for (int unsigned p = 0; p < NP; p++)
      alloc_hart[p] = HID_W'(disp_sbe_i[p].hart_id);
    for (int unsigned b = 0; b < BANKS; b++) begin
      for (int unsigned p = 0; p < NP; p++)
        balloc[b][p] = disp_valid_i[p] && group_fits && (asgn[p] == BW'(b));
    end
    // Acknowledge the steered bank's acceptance, gated by the group fit.
    for (int unsigned p = 0; p < NP; p++) begin
      disp_ack_o[p] = 1'b0;
      for (int unsigned b = 0; b < BANKS; b++)
        if (asgn[p] == BW'(b)) disp_ack_o[p] = back[b][p];
      disp_ack_o[p] = disp_ack_o[p] && group_fits;
    end
  end

  for (genvar b = 0; b < BANKS; b++) begin : gen_bank
    g6lc_iq_bank #(
        .G6LCCfg  (G6LCCfg),
        .HypCfg   (HypCfg),
        .ENTRIES  (ENTRIES),
        .PRF_W    (PRF_W),
        .FPRF_W   (FPRF_W),
        .NR_WB    (NR_WB),
        .NR_FWB   (NR_WB),
        .TID_W    (TID_W),
        .NLANES   (NP),
        .NTAKE    (NP),
        .NXW      (BANKS*NP),
        .HID_W    (HID_W),
        .WAKE_W   (WAKE_W),
        .LOAD_WAKE_PORT(LOAD_WAKE_PORT)
    ) i_bank (
        .clk_i, .rst_ni, .flush_i,
        .cancelled_mask_i(iq_kill_mask),
        .alloc_i          (balloc[b]),
        .alloc_cls_i      (alloc_cls),
        .alloc_lat_i      (alloc_lat),
        .alloc_fu_i       (alloc_fu),
        .alloc_tid_i      (disp_tid),
        .alloc_hart_i     (alloc_hart),
        .alloc_prs1_i     (disp_prs1_i),
        .alloc_prs2_i     (disp_prs2_i),
        .alloc_prd_i      (disp_prd_i),
        .alloc_fprs1_i    (disp_fprs1_i),
        .alloc_fprs2_i    (disp_fprs2_i),
        .alloc_fprs3_i    (disp_fprs3_i),
        .alloc_fprd_i     (disp_fprd),
        .alloc_fpr_rs1_i  (disp_fpr_rs1_i),
        .alloc_fpr_rs2_i  (disp_fpr_rs2_i),
        .alloc_fpr_rs3_i  (disp_fpr_rs3_i),
        .alloc_is_fprd_i  (disp_is_fprd),
        .alloc_may_bypass_i(disp_may_bypass_i),
        .alloc_rs1_rdy_i  (disp_rs1_ready_i),
        .alloc_rs2_rdy_i  (disp_rs2_ready_i),
        .alloc_rs3_rdy_i  (disp_rs3_ready_i),
        .alloc_ewk_i      (alloc_ewk),
        .alloc_ack_o      (back[b]),
        .alloc_slot_o     (bslot[b]),
        .free_cnt_o       (bank_free[b]),
        .wb_valid_i, .wb_prd_i, .fwb_valid_i, .fwb_prd_i,
        .xw_v_i    (xw_v),
        .xw_prd_i  (xw_prd),
        .xw_fprd_i (xw_fprd),
        .xw_fp_i   (xw_fp),
        .xw_cnt_i  (xw_cnt),
        .xw_tid_i  (xw_tid),
        .xw_alu_i  (xw_alu),
        .xw_lo_i   (xw_lo),
        .bcast_v_o   (bcast_v[b]),
        .bcast_prd_o (bcast_prd[b]),
        .bcast_fprd_o(bcast_fprd[b]),
        .bcast_fp_o  (bcast_fp[b]),
        .bcast_cnt_o (bcast_cnt[b]),
        .bcast_tid_o (bcast_tid[b]),
        .bcast_alu_o (bcast_alu[b]),
        .bcast_lo_o  (bcast_lo[b]),
        .legal_i     (legal[b]),
        .cand_v_o    (cand_v[b]),
        .cand_i_o    (cand_i[b]),
        .cand_tid_o  (cand_tid[b]),
        .cand_fp_o   (cand_fp[b]),
        .cand_spec_o (cand_spec[b]),
        .cand_spec_ab_o(cand_spec_ab[b]),
        .cand_ptid_o (cand_ptid[b]),
        .cand_fu_o   (cand_fu[b]),
        .cand_fluin_o(cand_fluin[b]),
        .cand_wbport_o(cand_wbport[b]),
        .cand_wboff_o(cand_wboff[b]),
        .cand_gate_o (cand_gate[b]),
        .cand_div_o  (cand_div[b]),
        .cand_port0_o(cand_port0[b]),
        .cand_ewk_o  (cand_ewk[b]),
        .cand_prd_o  (cand_prd[b]),
        .take_v_i    (take_v[b]),
        .take_cand_i (take_cand[b]),
        .take_idx_i  (take_idx[b]),
        .ack_v_i     (aack[b]),
        .ack_idx_i   (aack_idx[b]),
        .replay_i    (replay_valid_i),
        .info_v_o    (info_v[b]),
        .info_tid_o  (info_tid[b]),
        .info_tid_d_o(info_tid_d[b]),
        .info_hart_o (info_hart[b]),
        .info_cls_o  (info_cls[b]),
        .info_bypass_o(info_bypass[b]),
        .info_rdy_o    (info_rdy[b]),
        .info_prs1_o   (info_prs1[b]),
        .info_prs2_o   (info_prs2[b]),
        .info_iss_o    (info_iss[b]),
        .info_prd_o    (info_prd[b]),
        .info_pt1_o    (info_pt1[b]),
        .info_pt2_o    (info_pt2[b]),
        .info_sp1_o    (info_sp1[b]),
        .info_sp2_o    (info_sp2[b]),
        .info_sp3_o    (info_sp3[b]),
        .info_ord_o    (info_ord[b]),
        .csr_oldest_v_o  (csr_oldest_v[b]),
        .csr_oldest_tid_o(csr_oldest_tid[b]),
        .st_oldest_v_o   (st_oldest_v[b]),
        .st_oldest_tid_o (st_oldest_tid[b])
    );
  end

  // ----------------------------------------------------------------------
  // Cross-bank wakeup interconnect (+1)
  // ----------------------------------------------------------------------
  g6lc_iq_xbar #(
      .BANKS (BANKS),
      .NTAKE (NP),
      .PRF_W (PRF_W),
      .FPRF_W(FPRF_W),
      .TID_W (TID_W),
      .WAKE_W(WAKE_W)
  ) i_xbar (
      .clk_i, .rst_ni, .flush_i,
      .b_v_i    (bcast_v),
      .b_prd_i  (bcast_prd),
      .b_fprd_i (bcast_fprd),
      .b_fp_i   (bcast_fp),
      .b_cnt_i  (bcast_cnt),
      .b_tid_i  (bcast_tid),
      .b_alu_i  (bcast_alu),
      .b_lo_i   (bcast_lo),
      .xw_v_o   (xw_v),
      .xw_prd_o (xw_prd),
      .xw_fprd_o(xw_fprd),
      .xw_fp_o  (xw_fp),
      .xw_cnt_o (xw_cnt),
      .xw_tid_o (xw_tid),
      .xw_alu_o (xw_alu),
      .xw_lo_o  (xw_lo)
  );

  // ----------------------------------------------------------------------
  // Registered legality
  // ----------------------------------------------------------------------
  g6lc_iq_legal #(
      .G6LCCfg(G6LCCfg),
      .BANKS  (BANKS),
      .ENTRIES(ENTRIES),
      .TID_W  (TID_W),
      .HID_W  (HID_W),
      .NH     (NH)
  ) i_legal (
      .clk_i, .rst_ni, .flush_i,
      .info_v_i           (info_v),
      .info_tid_i         (info_tid),
      .info_tid_d_i       (info_tid_d),
      .info_hart_i        (info_hart),
      .info_cls_i         (info_cls),
      .info_bypass_i      (info_bypass),
      .csr_oldest_v_i     (csr_oldest_v),
      .csr_oldest_tid_i   (csr_oldest_tid),
      .st_oldest_v_i      (st_oldest_v),
      .st_oldest_tid_i    (st_oldest_tid),
      .commit_ptr_i       (commit_ptr_i),
      .st_unresolved_mask_i(st_unresolved_mask_i),
      .st_hart_mask_i     (st_hart_mask_i),
      .mem_stall_i        (mem_stall_i),
      .sb_live_i          (sb_live_i),
      .legal_o            (legal),
      .dbg_st_front_v_o   (dbg_st_front_v),
      .dbg_st_front_tid_o (dbg_st_front_tid)
  );

  // ----------------------------------------------------------------------
  // Payload array: written at allocation on the steered bank's slot index,
  // read the cycle after the arb grant.
  // ----------------------------------------------------------------------
  logic [NP-1:0][BW-1:0] pay_bank;
  logic [NP-1:0][EW-1:0] pay_entry;
  scoreboard_entry_t [NP-1:0] pay_sbe;
  logic [NP-1:0][31:0]   pay_orig;
  logic [NP-1:0][PRF_W-1:0] pay_prd;
  // Registered payload read: the port's accept is any bank's take on it.
  logic [NP-1:0]         pay_read_en;
  always_comb begin
    pay_read_en = '0;
    for (int unsigned p = 0; p < NP; p++)
      for (int unsigned b = 0; b < BANKS; b++)
        pay_read_en[p] |= take_v[b][p];
  end

  logic [NP-1:0][BW-1:0] wr_bank;
  logic [NP-1:0][EW-1:0] wr_entry;
  always_comb begin
    for (int unsigned p = 0; p < NP; p++) begin
      wr_bank[p]  = asgn[p];
      wr_entry[p] = '0;
      for (int unsigned b = 0; b < BANKS; b++)
        if (asgn[p] == BW'(b)) wr_entry[p] = bslot[b][p];
    end
  end

  g6lc_iq_payload #(
      .BANKS  (BANKS),
      .ENTRIES(ENTRIES),
      .PRF_W  (PRF_W),
      .NLANES (NP),
      .NPORTS (NP),
      .scoreboard_entry_t(scoreboard_entry_t)
  ) i_payload (
      .clk_i, .rst_ni,
      .wr_v_i    ({NP{group_fits}} & disp_valid_i),
      .wr_bank_i (wr_bank),
      .wr_entry_i(wr_entry),
      .wr_sbe_i  (disp_sbe_i),
      .wr_orig_i (disp_orig_i),
      .wr_prd_i  (disp_prd_i),
      .rd_enable_i(pay_read_en),
      .rd_bank_i (pay_bank),
      .rd_entry_i(pay_entry),
      .rd_sbe_o  (pay_sbe),
      .rd_orig_o (pay_orig),
      .rd_prd_o  (pay_prd)
  );

  // ----------------------------------------------------------------------
  // Arbiter: candidate registers -> pair merge -> port select -> take/ack
  // ----------------------------------------------------------------------
  g6lc_iq_arb #(
      .G6LCCfg(G6LCCfg),
      .HypCfg (HypCfg),
      .BANKS  (BANKS),
      .ENTRIES(ENTRIES),
      .TID_W  (TID_W),
      .PRF_W  (PRF_W),
      .NPORTS (NP),
      .scoreboard_entry_t(scoreboard_entry_t)
  ) i_arb (
      .clk_i, .rst_ni, .flush_i,
      .cancelled_mask_i(iq_kill_mask),
      .commit_ptr_i,
      .cand_v_i   (cand_v),
      .cand_i_i   (cand_i),
      .cand_tid_i (cand_tid),
      .cand_fp_i  (cand_fp),
      .cand_spec_i(cand_spec),
      .cand_spec_ab_i(cand_spec_ab),
      .cand_ptid_i(cand_ptid),
      .cand_fluin_i(cand_fluin),
      .cand_wbport_i(cand_wbport),
      .cand_wboff_i(cand_wboff),
      .cand_gate_i(cand_gate),
      .cand_div_i (cand_div),
      .cand_port0_i(cand_port0),
      .cand_ewk_i (cand_ewk),
      .cand_prd_i (cand_prd),
      .lsu_ready_i, .fpu_ready_i, .csr_ready_i, .mult_ready_i,
      .pay_bank_o (pay_bank),
      .pay_entry_o(pay_entry),
      .pay_sbe_i  (pay_sbe),
      .pay_orig_i (pay_orig),
      .pay_prd_i  (pay_prd),
      .issue_sbe_o, .issue_orig_o, .issue_prd_o, .issue_valid_o,
      .issue_spec_o,
      .issue_spec_ab_o, .issue_ptid_o,
      .issue_ack_i,
      .hyp_wb_reserve_stall_o,
      .take_v_o   (take_v),
      .take_cand_o(take_cand),
      .take_idx_o (take_idx),
      .ack_v_o    (aack),
      .ack_idx_o  (aack_idx),
      .grant_ewk_v_o   (grant_ewk_v_o),
      .grant_ewk_prd_o (grant_ewk_prd_o)
  );

  // ----------------------------------------------------------------------
  // Occupancy (narrow balanced binary sum instead of 32-bit int loop)
  // ----------------------------------------------------------------------
  localparam int unsigned TOT_CAP = BANKS * ENTRIES;
  localparam int unsigned TOT_W   = $clog2(TOT_CAP + 1);
  localparam int unsigned BPAD    = (BANKS <= 2) ? 2 : ((BANKS <= 4) ? 4 : 8);
  logic [BPAD-1:0][TOT_W-1:0] bfree_pad;
  logic [TOT_W-1:0]           tot_free;
  for (genvar b = 0; b < BPAD; b++) begin : gen_bfree_pad
    if (b < BANKS) assign bfree_pad[b] = TOT_W'(bank_free[b]);
    else           assign bfree_pad[b] = '0;
  end
  if (BPAD == 2) begin : gen_tot2
    assign tot_free = bfree_pad[0] + bfree_pad[1];
  end else if (BPAD == 4) begin : gen_tot4
    assign tot_free = (bfree_pad[0] + bfree_pad[1]) + (bfree_pad[2] + bfree_pad[3]);
  end else begin : gen_tot8
    assign tot_free = ((bfree_pad[0] + bfree_pad[1]) + (bfree_pad[2] + bfree_pad[3])) +
                      ((bfree_pad[4] + bfree_pad[5]) + (bfree_pad[6] + bfree_pad[7]));
  end
  assign full_o  = (tot_free < TOT_W'(NP));
  assign empty_o = (tot_free == TOT_W'(TOT_CAP));
  assign dbg_occ = int'(TOT_CAP) - int'(tot_free);

  // st_live_mask_i remains an observability-only input carried over from the
  // unbanked queue. sb_live_i is part of the IQ kill identity through
  // iq_kill_mask above.

  //pragma translate_off
  // The countdown can represent every producer latency class (the width is
  // derived from the largest one, so this is a construction check).
  initial begin
    assert ((1 << WAKE_W) > WAKE_MAX)
      else $fatal(1, "g6lc_iq: WAKE_W=%0d cannot represent WAKE_MAX=%0d",
                  WAKE_W, WAKE_MAX);
  end

  // r68 L3 contract at the IQ -> issue promise ("I deliver program order
  // for the classes that require it"): a head-only entry (AMO/LR/SC,
  // system CSR, CVXIF) is granted only while its tid is the commit head.
  // The grant is one cycle after candidacy and the head cannot move past
  // an un-executed head-only op, so the check is strict. Names the owner
  // of a non-head serial issue on the grant cycle (r62 D1).
  int unsigned r68_take_n = 0;
  always_ff @(posedge clk_i) begin : p_r68_take
    if (rst_ni && !flush_i) begin
      for (int unsigned b = 0; b < BANKS; b++) begin
        for (int unsigned p = 0; p < NP; p++) begin
          if (take_v[b][p] &&
              !$isunknown({info_tid[b][take_idx[b][p]],
                           info_cls[b][take_idx[b][p]]})) begin
            r68_take_n <= r68_take_n + 1;
            g6lc_r68_take_head_only: assert (
                !(info_cls[b][take_idx[b][p]][C_CVXI] |
                  info_cls[b][take_idx[b][p]][C_AMO] |
                  info_cls[b][take_idx[b][p]][C_CSYS] |
                  info_cls[b][take_idx[b][p]][C_ACCL]) ||
                (info_tid[b][take_idx[b][p]] == commit_ptr_i))
              else $error("g6lc_iq: head-only tid=%0d granted (bank %0d port %0d) while commit_ptr=%0d",
                          info_tid[b][take_idx[b][p]], b, p, commit_ptr_i);
          end
        end
      end
    end
  end
  final begin
    if ($test$plusargs("equiv_report"))
      $display("[equiv] g6lc_iq r68 head-only grants: checked=%0d", r68_take_n);
  end
  //pragma translate_on

//pragma translate_off
  // PHANTOM PROBE (`+phantom_probe`): the IQ zombie is e_q[e].valid=1 with
  // i_payload.mem_q[e].sbe left at reset (pc=0/fu=NONE/op=0). Three views:
  //  (A) an empty sbe presented as a valid dispatch (upstream bug),
  //  (B) a payload write landing on slot 0 / carrying an empty sbe
  //      (steer-full or wr_entry desync),
  //  (C) the zombie condition itself, to catch formation + coords.
  logic ph_iq_en;
  int unsigned ph_iq_hits;
  int unsigned ph_wr_n;
  logic [BANKS-1:0][ENTRIES-1:0] ph_vq;
  initial begin
    ph_iq_en = $test$plusargs("phantom_probe");
    ph_iq_hits = 0;
    ph_wr_n = 0;
    ph_vq = '0;
  end
  always @(posedge clk_i) begin
    if (rst_ni && ph_iq_en) begin
      // (C) zombie detector: valid entry whose payload sbe is still reset.
      // Detect the valid 0->1 edge so we catch formation, not persistence.
      for (int unsigned b = 0; b < BANKS; b++) begin
        for (int unsigned e = 0; e < ENTRIES; e++) begin
          if (info_v[b][e] && !ph_vq[b][e] &&
              (i_payload.mem_q[b][e].sbe.pc == '0) &&
              (i_payload.mem_q[b][e].sbe.fu == g6lc_core_pkg::NONE)) begin
            if (ph_iq_hits < 48) begin
              ph_iq_hits = ph_iq_hits + 1;
              $display("[PHANTOM-ZOMB] t=%0t bank=%0d ent=%0d tid=%0d cls=%h | sbe.pc=%h fu=%0d op=%0d sbe.tid=%0d",
                       $time, b, e, info_tid[b][e], info_cls[b][e],
                       i_payload.mem_q[b][e].sbe.pc, i_payload.mem_q[b][e].sbe.fu,
                       i_payload.mem_q[b][e].sbe.op, i_payload.mem_q[b][e].sbe.trans_id);
            end
          end
          ph_vq[b][e] <= info_v[b][e];
        end
      end
      // (A) empty sbe presented valid to the IQ.
      for (int unsigned p = 0; p < NP; p++) begin
        if (disp_valid_i[p] &&
            ((disp_sbe_i[p].fu == g6lc_core_pkg::NONE) || (disp_sbe_i[p].pc == '0))) begin
          if (ph_iq_hits < 48) begin
            ph_iq_hits = ph_iq_hits + 1;
            $display("[PHANTOM-DISP] t=%0t p=%0d fu=%0d pc=%h op=%0d tid=%0d | asgn=%0d grpfits=%b",
                     $time, p, disp_sbe_i[p].fu, disp_sbe_i[p].pc, disp_sbe_i[p].op,
                     disp_sbe_i[p].trans_id, asgn[p], group_fits);
          end
        end
        // (B) payload write targeting slot 0 or carrying empty sbe.
        if (group_fits && disp_valid_i[p] &&
            ((wr_entry[p] == '0) || (disp_sbe_i[p].fu == g6lc_core_pkg::NONE))) begin
          if (ph_iq_hits < 48) begin
            ph_iq_hits = ph_iq_hits + 1;
            $display("[PHANTOM-WR] t=%0t p=%0d wbank=%0d went=%0d | sbe.pc=%h fu=%0d tid=%0d asgn=%0d",
                     $time, p, wr_bank[p], wr_entry[p],
                     disp_sbe_i[p].pc, disp_sbe_i[p].fu, disp_sbe_i[p].trans_id, asgn[p]);
          end
        end
        // (B2) full write trace: every accepted payload write, so a zombie's
        // (bank,entry) can be checked for a matching write offline.
        if (group_fits && disp_valid_i[p]) begin
          if (ph_wr_n < 4000) begin
            ph_wr_n = ph_wr_n + 1;
            $display("[PHANTOM-WRALL] t=%0t p=%0d wbank=%0d went=%0d pc=%h fu=%0d op=%0d tid=%0d",
                     $time, p, wr_bank[p], wr_entry[p],
                     disp_sbe_i[p].pc, disp_sbe_i[p].fu, disp_sbe_i[p].op,
                     disp_sbe_i[p].trans_id);
          end
        end
      end
    end else begin
      ph_vq <= '0;
    end
  end
//pragma translate_on

endmodule

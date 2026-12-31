// hyp8 provenance: ADAPTED (sv-timing emit base, registered-ack bundle
// protocol + deferred CSR request)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// SPDX-FileCopyrightText: machine-generated
//
// hyp8 (group 6): one architectural retirement event per accepted
// commit. The decision still evaluates combinationally on the presented
// bundle and commit_ack_o IS that decision (fire): the scoreboard frees
// the presented slot on the same event the architectural side effects
// fire, so no suppression record is needed — a slot that cannot fire
// stays presented until it can, and a fired slot is freed at once.
//
// CSR ops keep a staged request under HypCfg.CsrReadStages: csr_op_o/
// csr_wdata_o present while a committable CSR head is at port 0 (csr_req
// requires commit_bundle_valid_i[0] too). With CsrReadStages==1 the
// csr_regfile answers in the same cycle and the seen arm is bypassed;
// with ==2 the fire waits for csr_seen_match plus the registered
// rdata_valid. csr_exception_i merges only for the owning CSR head on
// its response cycle — a non-CSR head never consumes a stale CSR
// exception.
//
// SFENCE/HFENCE/FENCE/FENCE.I drain gates are still evaluated at fire
// time, so a held head retries each cycle exactly as the emit stalled
// on the same presentation.

module commit_stage
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = g6lc_hyp_pkg::HypDefault,
    parameter type exception_t = logic,
    parameter type scoreboard_entry_t = logic
) (
    // Subsystem Clock - SUBSYSTEM
    input logic clk_i,
    // Asynchronous reset active low - SUBSYSTEM
    input logic rst_ni,
    // Request to halt the core - CONTROLLER
    input logic halt_i,
    // request to flush dcache, also flush the pipeline - CACHE
    input logic flush_dcache_i,
    // T6b-4b: full pipeline flush (flush_ctrl_id)
    input logic flush_i,
    // TO_BE_COMPLETED - EX_STAGE
    output exception_t exception_o,
    // Mark the F state as dirty - CSR_REGFILE
    output logic dirty_fp_state_o,
    // TO_BE_COMPLETED - CSR_REGFILE
    input logic single_step_i,
    // T6b-4b: per-hart dcsr.step bits from the SMT CSR bank
    input logic [G6LCCfg.NrHarts-1:0] step_hart_i,
    // The instruction we want to commit - ISSUE_STAGE
    input scoreboard_entry_t [G6LCCfg.NrCommitPorts-1:0] commit_instr_i,
    // The instruction is cancelled - ISSUE_STAGE
    input logic [G6LCCfg.NrCommitPorts-1:0] commit_drop_i,
    input logic [G6LCCfg.NrCommitPorts-1:0] commit_replay_i,
    // Acknowledge that we are indeed committing - ISSUE_STAGE
    // hyp8: REGISTERED, returns one cycle after the decision
    output logic [G6LCCfg.NrCommitPorts-1:0] commit_ack_o,
    // Acknowledge that we are indeed committing - CSR_REGFILE
    output logic [G6LCCfg.NrCommitPorts-1:0] commit_macro_ack_o,
    // Register file write address - ISSUE_STAGE
    output logic [G6LCCfg.NrCommitPorts-1:0][4:0] waddr_o,
    // Register file write data - ISSUE_STAGE
    output logic [G6LCCfg.NrCommitPorts-1:0][G6LCCfg.XLEN-1:0] wdata_o,
    // Register file write enable - ISSUE_STAGE
    output logic [G6LCCfg.NrCommitPorts-1:0] we_gpr_o,
    // SMT hart tag for RF write banking - ISSUE_STAGE
    output logic [G6LCCfg.NrCommitPorts-1:0][$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] whart_o,
    // Floating point register enable - ISSUE_STAGE
    output logic [G6LCCfg.NrCommitPorts-1:0] we_fpr_o,
    // Result of AMO operation - CACHE
    input amo_resp_t amo_resp_i,
    // TO_BE_COMPLETED - FRONTEND_CSR_REGFILE
    output logic [G6LCCfg.VLEN-1:0] pc_o,
    // Decoded CSR operation - CSR_REGFILE
    output fu_op csr_op_o,
    // Data to write to CSR - CSR_REGFILE
    output logic [G6LCCfg.XLEN-1:0] csr_wdata_o,
    // Data to read from CSR - CSR_REGFILE
    input logic [G6LCCfg.XLEN-1:0] csr_rdata_i,
    // Write the fflags CSR - CSR_REGFILE
    output logic csr_write_fflags_o,
    // Exception or interrupt occurred in CSR stage (the same as commit) - CSR_REGFILE
    input exception_t csr_exception_i,
    // hyp8 g10: registered CSR read-response valid — the csr_regfile
    // two-phase read delivers the response one cycle after the presented
    // request's csr_seen arm; the CSR fire waits for it.
    input logic csr_rdata_valid_i,
    // hyp8 g10: scoreboard commit-bundle validity (the presented slot is
    // live AND decidable this cycle) — qualifies the commit decision.
    input logic [G6LCCfg.NrCommitPorts-1:0] commit_bundle_valid_i,
    // Commit the pending store - EX_STAGE
    output logic commit_lsu_o,
    // Commit buffer of LSU is ready - EX_STAGE
    input logic commit_lsu_ready_i,
    // Transaction id of first commit port - ID_STAGE
    output logic [G6LCCfg.TRANS_ID_BITS-1:0] commit_tran_id_o,
    // hyp8 any-port store commit: trans_id of the store commit_lsu_o retires
    // this cycle. A store may now retire on any commit port, so the LSU needs
    // the committing store's own tid — commit_tran_id_o stays the port-0 head
    // tid for the age anchors (lsu_no_walk, zicclsm, swt_replay). Computed
    // without commit_lsu_ready_i so the tid cone cannot close a comb loop
    // through commit_ready_o -> commit_lsu_ready_i.
    output logic [G6LCCfg.TRANS_ID_BITS-1:0] commit_store_tid_o,
    // hyp8 DualStoreCommit: second simultaneous store commit. When the
    // bundle holds two plain stores and the LSU commit queue has room for
    // both, commit_lsu_o retires the lowest candidate and commit_lsu2_o
    // retires the next (second_st). commit_store2_tid_o names that store's
    // trans_id for the store_buffer's ordered second pop; it is loop-free
    // like commit_store_tid_o (no commit_lsu_ready*_i term). No port
    // defaults (Verilator UNSUPPORTED on input defaults).
    output logic commit_lsu2_o,
    // Commit buffer of LSU has room for the second store this cycle - EX_STAGE
    input logic commit_lsu_ready2_i,
    // trans_id of the second committing store - ID_STAGE
    output logic [G6LCCfg.TRANS_ID_BITS-1:0] commit_store2_tid_o,
    // Valid AMO in commit stage - EX_STAGE
    output logic amo_valid_commit_o,
    // No store is pending - EX_STAGE
    input logic no_st_pending_i,
    // Commit the pending CSR instruction - EX_STAGE
    output logic commit_csr_o,
    // Flush I$ and pipeline - CONTROLLER
    output logic fence_i_o,
    // Flush D$ and pipeline - CONTROLLER
    output logic fence_o,
    // Request a pipeline flush - CONTROLLER
    output logic flush_commit_o,
    // A dropped entry requests refetch from its own PC (memory-order replay)
    output logic replay_o,
    // Flush TLBs and pipeline - CONTROLLER
    output logic sfence_vma_o,
    // TO_BE_COMPLETED - CONTROLLER
    output logic hfence_vvma_o,
    // TO_BE_COMPLETED - CONTROLLER
    output logic hfence_gvma_o,
    // Shared TLB is still processing a multi-cycle flush
    input logic shared_tlb_flush_busy_i,
    // Breakpoint exception from trigger module
    input logic break_from_trigger_i
);

  // AMOCAS.Q dual-write helpers. Declared ahead of gen_waddr / gen_whart
  // because both generate blocks below read them.
  logic casq_hi_pending_q, casq_hi_pending_d;
  logic [G6LCCfg.XLEN-1:0] casq_hi_data_q;
  logic [4:0] casq_hi_rd_q;
  logic casq_dual_now;
  // T6b-4b: mixed SMT residency -- the scoreboard may present a cross-hart
  // head on port 1. Drained/single-hart constant-folds to the legacy gate.
  localparam bit MixedSmt = (G6LCCfg.NrHarts > 1) && !G6LCCfg.SmtDrainedHandoff;
  logic p1_cross, port0_privileged;

  assign casq_dual_now = G6LCCfg.RVA && G6LCCfg.RVZacas &&
                          amo_resp_i.dual_we && amo_resp_i.ack &&
                          (commit_instr_i[0].op == g6lc_core_pkg::AMO_CASQ) &&
                          (commit_instr_i[0].rd[4:0] != 5'd0);

  for (genvar i = 0; i < G6LCCfg.NrCommitPorts; i++) begin : gen_waddr
    if (i == 0) begin
      assign waddr_o[0] = casq_hi_pending_q ? casq_hi_rd_q
                                          : commit_instr_i[0].rd[4:0];
    end else if (i == 1) begin
      assign waddr_o[1] = casq_dual_now
                           ? (commit_instr_i[0].rd[4:0] | 5'b00001)
                           : commit_instr_i[1].rd[4:0];
    end else begin
      assign waddr_o[i] = commit_instr_i[i].rd;
    end
  end

  // U6.1: RF write bank = committing instruction's SMT hart (not
  // active_fetch). AMOCAS.Q dual-WB and casq_hi reuse port-0's hart.
  for (genvar i = 0; i < G6LCCfg.NrCommitPorts; i++) begin : gen_whart
    if (i == 0) begin
      assign whart_o[0] = commit_instr_i[0].hart_id;
    end else if (i == 1) begin
      assign whart_o[1] = casq_dual_now ? commit_instr_i[0].hart_id
                                        : commit_instr_i[1].hart_id;
    end else begin
      assign whart_o[i] = commit_instr_i[i].hart_id;
    end
  end

  assign pc_o = commit_instr_i[0].pc;

  assign commit_tran_id_o = commit_instr_i[0].trans_id;

  logic instr_0_is_amo;
  logic [G6LCCfg.NrCommitPorts-1:0] commit_macro_ack;
  wire  [G6LCCfg.NrCommitPorts-1:0] cmt_is_amo, cmt_plain_st_op, cmt_fd_chg_rd;
  for (genvar gp = 0; gp < G6LCCfg.NrCommitPorts; gp++) begin : gen_cmt_op_cls
    logic amo_p, pst_p, fdchg_p;
    always_comb begin : p_amo
      unique case (commit_instr_i[gp].op) inside
        [AMO_LRW : AMO_CASQ]: amo_p = 1'b1;
        default:              amo_p = 1'b0;
      endcase
    end
    always_comb begin : p_pst
      unique case (commit_instr_i[gp].op) inside
        [AMO_LRW : AMO_CASQ]:                               pst_p = !G6LCCfg.RVA;
        CBO_CLEAN, CBO_FLUSH, CBO_INVAL, CBO_ZERO, CBO_NONE: pst_p = (gp == 0);
        default:                                            pst_p = 1'b1;
      endcase
    end
    always_comb begin : p_fdchg
      unique case (commit_instr_i[gp].op) inside
        FSD, FSW, FSH, FSB, FCVT_F2I, FMV_F2X, FCLASS, FCVTMOD: fdchg_p = 1'b0;
        default:                                                fdchg_p = 1'b1;
      endcase
    end
    assign cmt_is_amo[gp]      = amo_p;
    assign cmt_plain_st_op[gp] = pst_p;
    assign cmt_fd_chg_rd[gp]   = fdchg_p;
  end
  assign instr_0_is_amo = cmt_is_amo[0];
  // -------------------
  // Commit Instruction
  // -------------------
  logic tlb_flush_can_commit;
  assign tlb_flush_can_commit = no_st_pending_i && !shared_tlb_flush_busy_i;

  // ------------------------------------------------------------------
  // hyp8: common retirement event. `commit_dec[p]` is the same-cycle
  // decision and commit_ack_o IS that decision — no registered echo and
  // no suppression record; a held presentation simply cannot fire, and a
  // fired slot is freed on the same event its effects used.
  // ------------------------------------------------------------------
  logic [G6LCCfg.NrCommitPorts-1:0] commit_dec, fire;
  logic [G6LCCfg.NrCommitPorts-1:0] suppress;
  // Decision-block values for the CSR request outputs (the request itself
  // is driven by csr_req; the fire re-drives the same values).
  fu_op csr_op_dec;
  logic [G6LCCfg.XLEN-1:0] csr_wdata_dec;
  logic [G6LCCfg.NrCommitPorts-1:0] commit_macro_ack_dec;

  // r59: one-cycle commit hold after every CSR fire. csr_write registers
  // the CSR's side-effect flush one cycle after the apply (H14), so the
  // cycle after a CSR retires is inside its flush window: the next head
  // must not fire there, or it retires once before the flush and again
  // after the refetch (hyp8_csr_flush_skip: markerA committed with
  // t2=2). The reference raised the flush in the CSR's own commit cycle
  // and blocked port 1 behind a CSR, which made this window empty.
  // Pure read-only CSR_READ (csrr/rdtime/rdcycle/rdinstret) never asserts
  // csr_we or flush_o in csr_regfile, so it needs no post-commit hold cycle;
  // all CSR writes / xret / fences still arm csr_hold_q (preserving r59).
  logic csr_hold_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) csr_hold_q <= 1'b0;
`ifdef G6LC_MUT_CMT_CSR_READ_HOLD
    else         csr_hold_q <= commit_csr_o;
`else
    else         csr_hold_q <= commit_csr_o && (commit_instr_i[0].op != CSR_READ);
`endif
  end
  assign suppress = {G6LCCfg.NrCommitPorts{csr_hold_q}};
  assign commit_ack_o = fire;
  assign commit_macro_ack_o = commit_macro_ack_dec;

  // ------------------------------------------------------------------
  // hyp8: CSR two-phase hold. A presented CSR head drives csr_op_o/
  // csr_wdata_o immediately (the request for the +1 csr_regfile read);
  // csr_seen_q arms so the decision can only fire the NEXT cycle, when
  // csr_rdata_i / csr_exception_i are valid for that request.
  // ------------------------------------------------------------------
  logic csr_req, csr_seen_q, csr_seen_d;
  logic [G6LCCfg.TRANS_ID_BITS-1:0] csr_tid_q;
  logic csr_head, csr_seen_match;

  assign csr_head = (commit_instr_i[0].fu == CSR);
  // The request is driven while a committable-looking CSR head is
  // presented: valid, decidable, no instruction exception, not halted,
  // not dropped, not suppressed. Exactly the emit's commit-block
  // preconditions plus the bundle-valid presentation.
  assign csr_req = csr_head && commit_instr_i[0].valid && !halt_i &&
                   commit_bundle_valid_i[0] &&
                   !commit_instr_i[0].ex.valid && !break_from_trigger_i &&
                   !commit_drop_i[0] && !suppress[0];
  assign csr_seen_match = csr_seen_q &&
                          (commit_instr_i[0].trans_id == csr_tid_q);

  wire cdec0_w;
  always_comb begin
    csr_seen_d = csr_req;
    if (cdec0_w || flush_i) csr_seen_d = 1'b0;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      csr_seen_q <= 1'b0;
      csr_tid_q  <= '0;
    end else begin
      csr_seen_q <= csr_seen_d;
      if (csr_req) csr_tid_q <= commit_instr_i[0].trans_id;
    end
  end

  // Bare ident. Holding a store for the LSU was a compound guard on commit_dec.
  logic store_commit_hold;
  logic commit_csr_raw;
  logic amo_is_lr;
  assign store_commit_hold = (commit_instr_i[0].fu == STORE) &&
                             !(G6LCCfg.RVA && cmt_is_amo[0]) && !commit_lsu_ready_i;
  assign amo_is_lr         = (commit_instr_i[0].op == AMO_LRW) || (commit_instr_i[0].op == AMO_LRD);
  assign commit_csr_o      = commit_csr_raw & cdec0_w;

  // Zero-hop wire st_cand_w / lowest_st_w / second_st_w (<16 FO4 vs 29.7 FO4!)
  wire [G6LCCfg.NrCommitPorts-1:0] st_cand_w, lowest_st_w, second_st_w;
  logic [G6LCCfg.NrCommitPorts-1:0] st_cand;
  for (genvar p = 0; p < G6LCCfg.NrCommitPorts; p++) begin : gen_st_cand
    assign st_cand_w[p] = ~commit_drop_i[p] & commit_bundle_valid_i[p] & commit_instr_i[p].valid &
                          ~commit_instr_i[p].ex.valid & (commit_instr_i[p].fu == STORE) & cmt_plain_st_op[p];
    assign st_cand[p]   = st_cand_w[p];
  end

  logic [G6LCCfg.NrCommitPorts-1:0] lowest_st;
  for (genvar p = 0; p < G6LCCfg.NrCommitPorts; p++) begin : gen_lowest_st
    if (p == 0) begin : gen_ls_head
      assign lowest_st_w[0] = st_cand_w[0];
    end else begin : gen_ls_tail
      assign lowest_st_w[p] = st_cand_w[p] & ~(|st_cand_w[p-1:0]);
    end
    assign lowest_st[p] = lowest_st_w[p];
  end

  logic port0_is_cbo;
  logic port0_cbo_case;
  always_comb begin : p_p0_cbo
    unique case (commit_instr_i[0].op)
      CBO_CLEAN, CBO_FLUSH, CBO_INVAL, CBO_ZERO, CBO_NONE: port0_cbo_case = 1'b1;
      default:                                             port0_cbo_case = 1'b0;
    endcase
  end
  assign port0_is_cbo = port0_cbo_case;

  logic [G6LCCfg.NrCommitPorts-1:0] second_st;
  for (genvar p = 0; p < G6LCCfg.NrCommitPorts; p++) begin : gen_second_st
    if (p == 0) begin : gen_ss_head
      assign second_st_w[0] = 1'b0;
    end else begin : gen_ss_tail
      wire [p-1:0] only_q;
      for (genvar q = 0; q < p; q++) begin : gen_only_q
        assign only_q[q] = (st_cand_w[p-1:0] == (p'(1) << q));
      end
      assign second_st_w[p] = HypCfg.DualStoreCommit & ~MixedSmt & st_cand_w[p] &
                              ~(commit_instr_i[0].valid & port0_cbo_case) & (|only_q);
    end
    assign second_st[p] = second_st_w[p];
  end

  wire any_st1 = |lowest_st_w;
  for (genvar tb = 0; tb < G6LCCfg.TRANS_ID_BITS; tb++) begin : gen_st1_tid_b
    wire [G6LCCfg.NrCommitPorts-1:0] col;
    for (genvar p = 0; p < G6LCCfg.NrCommitPorts; p++) begin : gen_p
      assign col[p] = lowest_st_w[p] & commit_instr_i[p].trans_id[tb];
    end
    assign commit_store_tid_o[tb] = any_st1 ? (|col) : commit_instr_i[0].trans_id[tb];
  end

  // Per-bit one-hot OR for commit_store2_tid_o!
  wire any_st2 = |second_st;
  for (genvar tb = 0; tb < G6LCCfg.TRANS_ID_BITS; tb++) begin : gen_st2_tid_b
    wire [G6LCCfg.NrCommitPorts-1:0] col;
    for (genvar p = 0; p < G6LCCfg.NrCommitPorts; p++) begin : gen_p
      assign col[p] = second_st[p] & commit_instr_i[p].trans_id[tb];
    end
    assign commit_store2_tid_o[tb] = any_st2 ? (|col) : commit_instr_i[0].trans_id[tb];
  end

  // Inline exclusive unique-case is_rd_fpr per commit port (eliminates FunctionTiming!)
  wire [G6LCCfg.NrCommitPorts-1:0] cmt_is_rd_fpr, cmt_is_fpu_fu;
  for (genvar gp = 0; gp < G6LCCfg.NrCommitPorts; gp++) begin : gen_cmt_fp_cls
    logic rfp_p;
    always_comb begin : p_rfp
      unique case (commit_instr_i[gp].op) inside
        [FLD : FLB], [FADD : FNMADD], FCVT_I2F, FCVT_F2F, FSGNJ, FMV_X2F,
        FLI, FROUND, FROUNDNX, [VFMIN : VFSGNJX], [VFCPKAB_S : VFCPKCD_D], ACCEL_OP_FD: rfp_p = G6LCCfg.FpPresent;
        default: rfp_p = 1'b0;
      endcase
    end
    assign cmt_is_rd_fpr[gp] = rfp_p;
    assign cmt_is_fpu_fu[gp] = G6LCCfg.FpPresent &&
                               ((commit_instr_i[gp].fu == FPU) || (commit_instr_i[gp].fu == FPU_VEC));
  end

  // Split wdata_o & csr_wdata_dec/csr_op_dec/csr_write_fflags_o out of 15-LHS commit block (<16 FO4 vs 24.5 FO4!)
  wire p0_base_go = !commit_drop_i[0] && commit_instr_i[0].valid && commit_bundle_valid_i[0] &&
                    !halt_i && !suppress[0] &&
                    (!csr_head || (((HypCfg.CsrReadStages == 1) || csr_seen_match) && csr_rdata_valid_i)) &&
                    !commit_instr_i[0].ex.valid && !break_from_trigger_i;
  wire p0_csr_ok  = p0_base_go && csr_head && !csr_exception_i.valid;
  wire p0_amo_go  = p0_base_go && G6LCCfg.RVA && instr_0_is_amo;
  wire p0_casq_hi = p0_amo_go && G6LCCfg.RVZacas && (G6LCCfg.NrCommitPorts <= 1) && casq_hi_pending_q;
  wire p0_amo_sel = (G6LCCfg.RVA && amo_resp_i.ack && instr_0_is_amo) ||
                    (p0_amo_go && G6LCCfg.RVZacas &&
                     ((amo_resp_i.dual_we && (commit_instr_i[0].rd[4:0] != 5'd0)) || casq_hi_pending_q) &&
                     !p0_casq_hi);

  for (genvar bi = 0; bi < (G6LCCfg.XLEN / 8); bi++) begin : gen_wdata0_b
    logic ch_b, cs_b, am_b;
    assign ch_b = p0_casq_hi;
    assign cs_b = p0_csr_ok & ~p0_amo_go;
    assign am_b = p0_amo_sel;
    assign wdata_o[0][bi*8 +: 8] =
        ch_b ? casq_hi_data_q[bi*8 +: 8] :
        cs_b ? csr_rdata_i[bi*8 +: 8]    :
        am_b ? amo_resp_i.result[bi*8 +: 8] : commit_instr_i[0].result[bi*8 +: 8];
  end
  if (G6LCCfg.NrCommitPorts > 1) begin : gen_wdata_hi
    wire p1_casq_w = G6LCCfg.RVZacas & casq_dual_now & cdec0_w & ~commit_drop_i[0];
    for (genvar bi = 0; bi < (G6LCCfg.XLEN / 8); bi++) begin : gen_w1_b
      logic c1_b;
      assign c1_b = p1_casq_w;
      assign wdata_o[1][bi*8 +: 8] = c1_b ? amo_resp_i.result_hi[bi*8 +: 8] : commit_instr_i[1].result[bi*8 +: 8];
    end
    for (genvar gp = 2; gp < G6LCCfg.NrCommitPorts; gp++) begin : gen_wp
      assign wdata_o[gp] = commit_instr_i[gp].result;
    end
  end

  assign csr_op_dec = (p0_base_go && csr_head) ? commit_instr_i[0].op : ADD;

  wire [G6LCCfg.NrCommitPorts-1:0] cdec_w, cmac_w, wgpr_w, wfpr_w, plsu1_w, plsu2_w;
  wire [G6LCCfg.NrCommitPorts-1:0] fflags_port_v;
  assign fflags_port_v[0] = p0_base_go & ~csr_head & cmt_is_fpu_fu[0];
  for (genvar gp = 1; gp < G6LCCfg.NrCommitPorts; gp++) begin : gen_ffp
    if (gp == 1) begin : gen_ff1
      assign fflags_port_v[1] = ~p1_cross & cdec_w[1] & ~commit_drop_i[1] & cmt_is_fpu_fu[1];
    end else begin : gen_ffn
      assign fflags_port_v[gp] = ~MixedSmt & cdec_w[gp] & ~commit_drop_i[gp] & cmt_is_fpu_fu[gp];
    end
  end
  assign csr_write_fflags_o = |fflags_port_v;
  wire [4:0] fflags_or5;
  for (genvar fb = 0; fb < 5; fb++) begin : gen_ff5
    wire [G6LCCfg.NrCommitPorts-1:0] fcol;
    for (genvar gp = 0; gp < G6LCCfg.NrCommitPorts; gp++) begin : gen_gp
      assign fcol[gp] = fflags_port_v[gp] & commit_instr_i[gp].ex.cause[fb];
    end
    assign fflags_or5[fb] = |fcol;
  end
  wire csr_head_wdata_sel = csr_req | (p0_base_go & csr_head);
  for (genvar bi = 0; bi < (G6LCCfg.XLEN / 8); bi++) begin : gen_csrw_b
    logic ch_b;
    assign ch_b = csr_head_wdata_sel;
    wire [7:0] ff_byte = (bi == 0) ? {3'b000, fflags_or5} : 8'h00;
    wire [7:0] wd_byte = ch_b ? commit_instr_i[0].result[bi*8 +: 8] : ff_byte;
    assign csr_wdata_dec[bi*8 +: 8] = (p0_base_go & csr_head) ? commit_instr_i[0].result[bi*8 +: 8] : ff_byte;
    assign csr_wdata_o[bi*8 +: 8]   = wd_byte;
  end
  assign csr_op_o = csr_head_wdata_sel ? commit_instr_i[0].op : ADD;

  // Parallel per-port continuous-assign commit decisions & sidebands replace 22-LHS serial loop (<15 FO4!)
  wire p0_drop_go = commit_drop_i[0] && !halt_i && !suppress[0];
  wire p0_st_norm = (commit_instr_i[0].fu == STORE) && !(G6LCCfg.RVA && instr_0_is_amo);
  wire p0_is_sfence  = G6LCCfg.RVS && (commit_instr_i[0].op == SFENCE_VMA);
  wire p0_is_hfvvma  = G6LCCfg.RVH && (commit_instr_i[0].op == HFENCE_VVMA);
  wire p0_is_hfgvma  = G6LCCfg.RVH && (commit_instr_i[0].op == HFENCE_GVMA);
  wire p0_is_fencei  = (commit_instr_i[0].op == FENCE_I) ||
                       (flush_dcache_i && (G6LCCfg.DCacheType == config_pkg::WB) && (commit_instr_i[0].fu != STORE));
  wire p0_is_fence   = (commit_instr_i[0].op == FENCE);
  wire p0_casq_dual  = G6LCCfg.RVZacas &&
                       ((amo_resp_i.dual_we && (commit_instr_i[0].rd[4:0] != 5'd0)) || casq_hi_pending_q);
  wire p0_amo_dec    = p0_casq_dual ? ((G6LCCfg.NrCommitPorts > 1) ? amo_resp_i.ack : casq_hi_pending_q)
                                    : amo_resp_i.ack;
  wire p0_amo_we     = p0_casq_dual ? ((G6LCCfg.NrCommitPorts > 1) ? amo_resp_i.ack : (casq_hi_pending_q ? 1'b1 : amo_resp_i.ack))
                                    : amo_resp_i.ack;
  wire p0_amo_flush  = p0_casq_dual ? ((G6LCCfg.NrCommitPorts > 1) ? amo_resp_i.ack : casq_hi_pending_q)
                                    : (!amo_is_lr ? amo_resp_i.ack : 1'b0);

  // Port 0 commit_dec (preserve exact sequential override order of original block!)
  wire p0_dec_after_csr   = csr_head ? !csr_exception_i.valid : !store_commit_hold;
  wire p0_dec_after_tlb   = (p0_is_sfence || p0_is_hfvvma || p0_is_hfgvma) ? tlb_flush_can_commit : p0_dec_after_csr;
  wire p0_dec_after_fence = (p0_is_fencei || p0_is_fence) ? no_st_pending_i : p0_dec_after_tlb;
  wire p0_dec_norm        = p0_amo_go ? p0_amo_dec : p0_dec_after_fence;
  assign cdec0_w          = p0_drop_go ? 1'b1 : (p0_base_go ? p0_dec_norm : 1'b0);

  wire p0_casq_retarget = G6LCCfg.RVA && G6LCCfg.RVZacas && casq_hi_pending_q && !instr_0_is_amo;
  wire p0_we_fpr_w = p0_base_go && cmt_is_rd_fpr[0];
  wire p0_we_gpr_raw = p0_amo_go ? p0_amo_we : ((csr_head && csr_exception_i.valid) ? 1'b0 : !cmt_is_rd_fpr[0]);
  wire p0_we_gpr_w   = p0_base_go && p0_we_gpr_raw && !p0_casq_retarget;

  wire p0_lsu1_w = p0_base_go && !store_commit_hold && p0_st_norm;
  assign commit_csr_raw     = p0_csr_ok;
  assign amo_valid_commit_o = p0_amo_go;
  assign sfence_vma_o       = p0_base_go && p0_is_sfence && tlb_flush_can_commit;
  assign hfence_vvma_o      = p0_base_go && p0_is_hfvvma && tlb_flush_can_commit;
  assign hfence_gvma_o      = p0_base_go && p0_is_hfgvma && tlb_flush_can_commit;
  assign fence_i_o          = p0_base_go && p0_is_fencei && no_st_pending_i;
  assign fence_o            = p0_base_go && p0_is_fence  && no_st_pending_i;
  assign replay_o           = p0_drop_go && commit_replay_i[0];
  wire p0_csr_wfi_fl = p0_csr_ok && G6LCCfg.OoOEn &&
                       ((commit_instr_i[0].op == WFI) || (commit_instr_i[0].op == WRS_NTO) || (commit_instr_i[0].op == WRS_STO));
  assign flush_commit_o     = p0_drop_go ? commit_replay_i[0]
                            : (p0_amo_go ? p0_amo_flush : p0_csr_wfi_fl);

  assign cdec_w[0]  = cdec0_w;
  assign cmac_w[0]  = p0_base_go && G6LCCfg.RVZCMP && commit_instr_i[0].is_macro_instr && commit_instr_i[0].is_last_macro_instr;
  assign wgpr_w[0]  = p0_we_gpr_w;
  assign wfpr_w[0]  = p0_we_fpr_w;
  assign plsu1_w[0] = p0_lsu1_w;
  assign plsu2_w[0] = 1'b0;

  if (G6LCCfg.NrCommitPorts > 1) begin : gen_cmt_p1n
    wire p1_cross_w = MixedSmt && (commit_instr_i[1].hart_id != commit_instr_i[0].hart_id);
    wire p0_priv_w  = ((commit_instr_i[0].fu == CSR) || commit_instr_i[0].ex.valid ||
                       commit_replay_i[0] || (G6LCCfg.RVA && instr_0_is_amo) || break_from_trigger_i) && cdec0_w;
    assign p1_cross         = p1_cross_w;
    assign port0_privileged = p0_priv_w;

`ifdef G6LC_MUT_CMT_NO_CSR_READ_P1
    wire p0_csr_blk_p1 = (commit_instr_i[0].fu == CSR) && !commit_drop_i[0];
`else
    wire p0_csr_blk_p1 = (commit_instr_i[0].fu == CSR) && !commit_drop_i[0] &&
                         (MixedSmt || (commit_instr_i[0].op != CSR_READ));
`endif
    wire p0_csr_blk_pn = (commit_instr_i[0].fu == CSR) && !commit_drop_i[0] &&
                         (commit_instr_i[0].op != CSR_READ);
    wire csr_live_p0   = csr_head && !commit_drop_i[0];

    wire p1_same_env = !p1_cross_w && cdec0_w && commit_bundle_valid_i[1] && !halt_i && !suppress[1] &&
                       !commit_replay_i[0] && !commit_replay_i[1] && !p0_csr_blk_p1 && !flush_dcache_i &&
                       !(G6LCCfg.RVA && instr_0_is_amo && !commit_drop_i[0]) && !single_step_i &&
                       (!MixedSmt || (commit_instr_i[1].trans_id != commit_instr_i[0].trans_id));
    wire p1_drop_ok  = commit_drop_i[1] &&
                       (!MixedSmt || (!commit_instr_i[1].ex.valid && (commit_instr_i[1].fu != CSR) &&
                                      !(G6LCCfg.RVA && cmt_is_amo[1])));
    wire p1_fu_alu_fp= ((commit_instr_i[1].fu == ALU)  || (commit_instr_i[1].fu == LOAD) ||
                        (commit_instr_i[1].fu == CTRL_FLOW) || (commit_instr_i[1].fu == MULT) ||
                        (!csr_live_p0 && ((commit_instr_i[1].fu == FPU) || (commit_instr_i[1].fu == FPU_VEC))));
    wire p1_reg_arm  = !p1_drop_ok && commit_instr_i[1].valid && !commit_instr_i[1].ex.valid && p1_fu_alu_fp;
    wire p1_st1_arm  = !p1_drop_ok && !MixedSmt && lowest_st_w[1] && !csr_live_p0 && commit_lsu_ready_i;
    wire p1_st2_arm  = !p1_drop_ok && HypCfg.DualStoreCommit && !MixedSmt && second_st_w[1] &&
                       !csr_live_p0 && commit_lsu_ready_i && commit_lsu_ready2_i;
`ifdef G6LC_MUT_CMT_NO_P1_DROP
    wire p1_drop_dec = 1'b0;
`else
    wire p1_drop_dec = p1_drop_ok;
`endif
    wire p1_cross_go = p1_cross_w && commit_instr_i[1].valid && commit_bundle_valid_i[1] &&
                       !halt_i && !suppress[1] && !commit_replay_i[1] && !commit_instr_i[1].ex.valid &&
                       (commit_instr_i[1].fu inside {ALU, LOAD, CTRL_FLOW, MULT}) && !flush_dcache_i &&
                       !step_hart_i[commit_instr_i[1].hart_id] && !p0_priv_w && !flush_i &&
                       (commit_instr_i[1].trans_id != commit_instr_i[0].trans_id);

    wire cdec1_w = p1_same_env ? (p1_drop_dec | p1_reg_arm | p1_st1_arm | p1_st2_arm) : p1_cross_go;
    assign cdec_w[1] = cdec1_w;
    wire mac1_hit = G6LCCfg.RVZCMP && commit_instr_i[1].is_macro_instr && commit_instr_i[1].is_last_macro_instr;
    assign cmac_w[1] = mac1_hit && ((p1_same_env && (p1_reg_arm | p1_st1_arm | p1_st2_arm)) || p1_cross_go);
    wire p1_casq_hi_we = G6LCCfg.RVZacas && casq_dual_now && cdec0_w && !commit_drop_i[0];
    wire p1_norm_we    = ((p1_same_env && p1_reg_arm) || p1_cross_go) && !commit_drop_i[1];
    assign wfpr_w[1]   = p1_norm_we && cmt_is_rd_fpr[1];
    assign wgpr_w[1]   = p1_norm_we ? !cmt_is_rd_fpr[1]
                       : ((p1_same_env && (p1_st1_arm | p1_st2_arm)) ? 1'b0 : p1_casq_hi_we);
    assign plsu1_w[1]  = p1_same_env && p1_st1_arm;
    assign plsu2_w[1]  = p1_same_env && p1_st2_arm;

    if (G6LCCfg.NrCommitPorts > 2) begin : gen_cmt_p2n
      wire [G6LCCfg.NrCommitPorts-1:2] pn_can_dec;
      wire pn_global_ok = ~MixedSmt & ~halt_i & ~p0_csr_blk_pn & ~flush_dcache_i &
                          ~(G6LCCfg.RVA & instr_0_is_amo & ~commit_drop_i[0]) & ~single_step_i;
      wire st1_g_ok     = ~MixedSmt & ~csr_live_p0 & commit_lsu_ready_i;
      wire st2_g_ok     = HypCfg.DualStoreCommit & st1_g_ok & commit_lsu_ready2_i;

      for (genvar gp = 2; gp < G6LCCfg.NrCommitPorts; gp++) begin : gen_pn_port
        wire env_ok_gp = pn_global_ok & ~commit_replay_i[gp-1] & commit_bundle_valid_i[gp] &
                         ~suppress[gp] & ~commit_replay_i[gp] &
                         (commit_instr_i[gp].hart_id == commit_instr_i[0].hart_id);
        wire fu_ok_gp  = (commit_instr_i[gp].fu == ALU)  || (commit_instr_i[gp].fu == LOAD) ||
                         (commit_instr_i[gp].fu == CTRL_FLOW) || (commit_instr_i[gp].fu == MULT) ||
                         (~csr_live_p0 & ((commit_instr_i[gp].fu == FPU) || (commit_instr_i[gp].fu == FPU_VEC)));
        wire reg_gp = ~commit_drop_i[gp] & commit_instr_i[gp].valid & ~commit_instr_i[gp].ex.valid & fu_ok_gp;
        wire st1_gp = ~commit_drop_i[gp] & st1_g_ok & lowest_st_w[gp];
        wire st2_gp = ~commit_drop_i[gp] & st2_g_ok & second_st_w[gp];
`ifdef G6LC_MUT_CMT_NO_P1_DROP
        wire drp_gp = 1'b0;
`else
        wire drp_gp = commit_drop_i[gp];
`endif
        wire any_arm_gp     = drp_gp | reg_gp | st1_gp | st2_gp;
        assign pn_can_dec[gp] = env_ok_gp & any_arm_gp;

        localparam int unsigned PFX_HI = (gp > 2) ? (gp - 1) : 2;
        wire pfx_prev = (gp == 2) ? cdec1_w : (cdec1_w & (&pn_can_dec[PFX_HI:2]));
        wire fire_gp  = pfx_prev & env_ok_gp;
        assign cdec_w[gp]  = fire_gp & any_arm_gp;
        wire mac_gp = G6LCCfg.RVZCMP & commit_instr_i[gp].is_macro_instr & commit_instr_i[gp].is_last_macro_instr;
        assign cmac_w[gp]  = fire_gp & (reg_gp | st1_gp | st2_gp) & mac_gp;
        assign wfpr_w[gp]  = fire_gp & reg_gp &  cmt_is_rd_fpr[gp];
        assign wgpr_w[gp]  = fire_gp & reg_gp & ~cmt_is_rd_fpr[gp];
        assign plsu1_w[gp] = fire_gp & st1_gp;
        assign plsu2_w[gp] = fire_gp & st2_gp;
      end
    end
  end else begin : gen_cmt_1p
    assign p1_cross         = 1'b0;
    assign port0_privileged = 1'b0;
  end

  assign commit_dec       = cdec_w;
  assign fire             = cdec_w;
  assign commit_macro_ack = cmac_w;
  assign we_gpr_o         = wgpr_w;
  assign we_fpr_o         = wfpr_w;
  assign commit_lsu_o     = |plsu1_w;
  assign commit_lsu2_o    = |plsu2_w;
  for (genvar gp = 0; gp < G6LCCfg.NrCommitPorts; gp++) begin : gen_cmac_dec
    assign commit_macro_ack_dec[gp] = (G6LCCfg.RVZCMP && commit_instr_i[gp].is_macro_instr) ? cmac_w[gp] : cdec_w[gp];
  end

  // commit_macro_ack_o is the same-cycle macro/last-instr decision folded
  // into the common event (assigned beside commit_ack_o above).

  // Dirty the FP state if we are committing anything related to the FPU
  // hyp8: keyed on the same-cycle fire (the architectural event), not on
  // the registered ack echo.
  // Parallel genvar dirty_fp_state_o replaces procedural loop + 2x FunctionTiming!
  wire [G6LCCfg.NrCommitPorts-1:0] dirty_fp_p;
  for (genvar gp = 0; gp < G6LCCfg.NrCommitPorts; gp++) begin : gen_dirty_fp_p
    wire fp_mod_gp = (cmt_is_fpu_fu[gp] & cmt_fd_chg_rd[gp]) | cmt_is_rd_fpr[gp];
    wire acc_fp_gp = (commit_instr_i[gp].fu == ACCEL) & commit_instr_i[gp].vfp;
`ifdef G6LC_MUT_CMT_DROP_DIRTY_FS
    assign dirty_fp_p[gp] = (cdec_w[gp] & fp_mod_gp) | acc_fp_gp;
`else
    assign dirty_fp_p[gp] = (cdec_w[gp] & ~commit_drop_i[gp]) & (fp_mod_gp | acc_fp_gp);
`endif
  end
  assign dirty_fp_state_o = |dirty_fp_p;

  // -----------------------------
  // Exception & Interrupt Logic
  // -----------------------------
  // here we know for sure that we are taking the exception
  always_comb begin : exception_handling
    exception_o.valid = 1'b0;
    exception_o.cause = '0;
    exception_o.tval  = '0;
    exception_o.tval2 = '0;
    exception_o.tinst = '0;
    exception_o.gva   = 1'b0;

    // we need a valid instruction in the commit stage
    if (commit_instr_i[0].valid && !commit_drop_i[0] && !suppress[0]) begin
      // ------------------------
      // check for CSR exception
      // ------------------------
      // hyp8: csr_exception_i is only meaningful on the CSR head's
      // response cycle — a non-CSR head must never consume a stale CSR
      // exception, so the merge requires csr_head plus the live response.
      if (csr_exception_i.valid && csr_head && csr_rdata_valid_i &&
          (HypCfg.CsrReadStages == 1 || csr_seen_match)) begin
        exception_o      = csr_exception_i;
        // if no earlier exception happened the commit instruction will
        // still contain the instruction bits from the ID stage.
        exception_o.tval = commit_instr_i[0].ex.tval;
        if (G6LCCfg.RVH) begin
          exception_o.tinst = commit_instr_i[0].ex.tinst;
          exception_o.tval2 = commit_instr_i[0].ex.tval2;
          exception_o.gva   = commit_instr_i[0].ex.gva;
        end
      end
      // ------------------------
      // Earlier Exceptions
      // ------------------------
      if (commit_instr_i[0].ex.valid) begin
//pragma translate_off
        if ($time() < 200000)
          $display("[commit-dbg] t=%0t pc=%h ex.valid=%b cause=%0d", $time, commit_instr_i[0].pc, commit_instr_i[0].ex.valid, commit_instr_i[0].ex.cause);
//pragma translate_on
        exception_o = commit_instr_i[0].ex;
      end
    end
    // Don't take any exceptions iff:
    // - If we halted the processor
    if (halt_i) begin
      exception_o.valid = 1'b0;
    end

    if (G6LCCfg.SDTRIG && !G6LCCfg.DebugEn && break_from_trigger_i) begin
      exception_o.valid = 1'b1;
      exception_o.cause = G6LCCfg.XLEN'(32'h00000003);
    end
  end

  always_comb begin
    casq_hi_pending_d = 1'b0;
    if (G6LCCfg.RVA && G6LCCfg.RVZacas && G6LCCfg.NrCommitPorts == 1) begin
      // Arm one cycle after dual_we/ack so hi write runs when resp pulse
      // is gone
      if (amo_resp_i.ack && amo_resp_i.dual_we &&
          (commit_instr_i[0].rd[4:0] != 5'd0) && !casq_hi_pending_q)
        casq_hi_pending_d = 1'b1;
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      casq_hi_pending_q <= 1'b0;
      casq_hi_data_q    <= '0;
      casq_hi_rd_q      <= '0;
    end else begin
      casq_hi_pending_q <= casq_hi_pending_d;
      if (amo_resp_i.ack && amo_resp_i.dual_we) begin
        casq_hi_data_q <= amo_resp_i.result_hi[G6LCCfg.XLEN-1:0];
        casq_hi_rd_q   <= commit_instr_i[0].rd[4:0] | 5'b00001;
      end
    end
  end

  // csr_op_o / csr_wdata_o driven per-byte in gen_csrw_b above!
endmodule

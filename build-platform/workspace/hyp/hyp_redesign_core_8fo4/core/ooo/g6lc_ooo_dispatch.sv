// hyp8 provenance: ADAPTED (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// U5 production OoO dispatch (config-gated; OoOEn=0 is netlist identity):
// staged rename + banked IQ + ROB + LSQ/CAM + PRF operands for the IRO
// cutover + live AGU.
//
// Recovery timeline (FSE S3 -- single ordering for mispredict vs full flush):
//   1. Same cycle as branch resolve mispredict:
//        - controller: flush_if + flush_unissued (not full flush_i)
//        - scoreboard: SpeculativeSb cancels younger TIDs -> cancelled_mask_i
//        - rename: mispredict_i restores map/free/busy from branch ckpt
//          (registered select, repair next cycle -- the rename pipe is empty
//          by then because no group can be in flight across a mispredict)
//        - IQ / ROB / LSQ: squash entries whose TID is in cancelled_mask_i
//        - PRF: WB gated by !cancelled_mask[wb_tid]
//        - memdep: flush_i | mispredict_i clears store-set table
//   2. Exception / fence / CSR side-effect:
//        - controller asserts flush_i (and more) -> full structure clear
//        - rename full reset; IQ/ROB/LSQ flush_i; memdep flush
//   3. commit_drop retires cancelled SB slots without architectural write.
//
// hyp8 (group 4/5, analysis/t1_rest.md g6lc_ooo_dispatch, cut_minimization
// "g6lc_ooo_dispatch"): two departures from the emit base, both rank 2/4
// front-end-depth cuts, neither touching architectural semantics:
//   A. The rename group is registered. can_go still derives from
//      registered counts only; the group now enters g6lc_rename's R1
//      stage, and the dispatch-side record (tagged sbe + orig +
//      classification) is latched on the rename's group_valid_o strobe.
//      IQ/ROB/LSQ allocation and the tid_* side tables are written at the
//      registered group's accept, so ROB/rename/LSQ allocation stays
//      contiguous, in-order and recoverable exactly as before -- just two
//      cycles later.
//   B. The IQ presents registered candidates. Dispatch stages each
//      presented candidate one cycle (iss_q) while the PRF does its
//      2-step read, so issue_sbe_o/issue_orig_o and issue_op_* are all
//      registered-derived -- the rank-2 replacement for the IRO operand
//      latch. The FP read-port reservation lives in the IQ arbiter; the
//      legacy fp_port_sel mux still runs at take time so the FP file's
//      three read ports are driven correctly.
//   The dispatch-time memdep query (port 0) is unchanged: the predictor's
//      verdict is now registered inside g6lc_memdep and is sampled into
//      the group record at publish. No issue-time combinational predictor
//      feedback exists.

module g6lc_ooo_dispatch
  import g6lc_core_pkg::*;
  import g6lc_ooo_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    // hyp8: staged rename / banked IQ configuration.
    parameter g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = g6lc_hyp_pkg::Hyp8,
    parameter type scoreboard_entry_t = logic
) (
    input  logic clk_i,
    input  logic rst_ni,
    input logic [1:0] phys_valid_i,
    input logic [1:0][G6LCCfg.PLEN-1:0] phys_addr_i,
    input logic [1:0][G6LCCfg.TRANS_ID_BITS-1:0] phys_id_i,
    input logic [1:0][$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] phys_hart_i,
    input logic [1:0][1:0] phys_size_i,
    input logic [1:0] mod_valid_i,
    input logic [1:0][G6LCCfg.PLEN-1:0] mod_addr_i,
    output logic [G6LCCfg.NR_SB_ENTRIES-1:0] phys_pending_o,
    output logic [G6LCCfg.NR_SB_ENTRIES-1:0] phys_replay_o,
    input  logic flush_i,
    input  logic flush_unissued_i,
    input  logic [G6LCCfg.NR_SB_ENTRIES-1:0]                   cancelled_mask_i,
    // Exact same-cycle branch-mispredict kill window. Unlike cancelled_mask_i,
    // this never includes memory-order/LSU replay cancellations.
    input  logic [G6LCCfg.NR_SB_ENTRIES-1:0]                   cancel_kill_mask_i,
    input  logic [G6LCCfg.NR_SB_ENTRIES-1:0]                   sb_live_i,
    input  scoreboard_entry_t [G6LCCfg.NrIssuePorts-1:0]       dispatch_sbe_i,
    input  logic              [G6LCCfg.NrIssuePorts-1:0][31:0] dispatch_orig_i,
    input  logic              [G6LCCfg.NrIssuePorts-1:0]       dispatch_valid_i,
    // rfix131a-46: unquiesced publish-side view of the same lanes. The
    // rename publish mask and grp_need/grp_is/sbe_pub state describe the
    // captured group, so they use this (scoreboard-live, no quiesce term);
    // dispatch_valid_i stays quiesced for NEW captures (ren_capture).
    input  logic              [G6LCCfg.NrIssuePorts-1:0]       dispatch_valid_pub_i,
    output logic              [G6LCCfg.NrIssuePorts-1:0]       dispatch_ack_o,
    // G6LC_HYP8_DISPPIPE (rfix131a Fix#2): pipelined-dispatch seams toward
    // sb_lifecycle. capture_pop_o strobes the captured lanes at the capture
    // edge so the decode side pops early and the presentation can advance
    // while the group is still traversing the rename pipe; alloc_valid_o/
    // alloc_sbe_o re-present the allocating group's frozen record at the
    // alloc-ack edge for the slot writes. Unused (tied off) in the legacy
    // fall-through contract.
    output logic              [G6LCCfg.NrIssuePorts-1:0]       capture_pop_o,
    output logic              [G6LCCfg.NrIssuePorts-1:0]       alloc_valid_o,
    output scoreboard_entry_t [G6LCCfg.NrIssuePorts-1:0]       alloc_sbe_o,
    // Live alloc-time issue ids (scoreboard issue_pointer per lane). The
    // head group is always the oldest unallocated group, so when it loads
    // (publish direct-load or tail reload) all older groups have already
    // allocated and these lanes are exactly its final trans_ids.
    input  logic              [G6LCCfg.NrIssuePorts-1:0][G6LCCfg.TRANS_ID_BITS-1:0] rvfi_issue_pointer_i,
    // Captured-but-unallocated lane count: RVFI records decode pops ahead of
    // the allocation pointer by this many slots (see issue_stage rvfi_issue_pointer_o).
    output logic              [G6LCCfg.TRANS_ID_BITS-1:0]             rvfi_reserved_o,
    // Live scoreboard free-slot count for the lane-exact slot credit.
    input  logic              [$clog2(G6LCCfg.NR_SB_ENTRIES+1)-1:0] sb_free_cnt_i,
    output scoreboard_entry_t [G6LCCfg.NrIssuePorts-1:0]       issue_sbe_o,
    output logic              [G6LCCfg.NrIssuePorts-1:0][31:0] issue_orig_o,
    output logic              [G6LCCfg.NrIssuePorts-1:0]       issue_valid_o,
    input  logic              [G6LCCfg.NrIssuePorts-1:0]       issue_ack_i,
    // hyp8 g7: per-operand spec-arm bits + ALU-class producer tids of the
    // staged issue record (drives the in-ALU forward select in the IRO).
    output logic              [G6LCCfg.NrIssuePorts-1:0][1:0]  issue_spec_ab_o,
    output logic              [G6LCCfg.NrIssuePorts-1:0][1:0][G6LCCfg.TRANS_ID_BITS-1:0] issue_ptid_o,
    // hyp8 g7: FU ready status for the IQ arb take-gate -- a spec-broadcast
    // producer must never stall between the IQ grant and the FU input
    // registers, so the grant is gated on the ready line itself.
    input  logic                                             lsu_ready_i,
    input  logic                                             fpu_ready_i,
    input  logic                                             csr_ready_i,
    input  logic                                             mult_ready_i,
    // hyp8 r33: CSR address-table credit (free entries after the buffer's
    // sweeps). A group is consumed only when the table can hold every
    // CSR-class lane it carries — a resource released in commit order is
    // allocated in program order, so the group waits, never partially.
    input  logic [g6lc_ooo_pkg::ooo_csr_credit_bits(G6LCCfg)-1:0] csr_credit_i,
    // Allocation strobes for csr_buffer: one per lane the cycle the lane
    // is consumed into the IQ (dispatch_ack_o && CSR class).
    output logic [G6LCCfg.NrIssuePorts-1:0]                      csr_disp_valid_o,
    output logic [G6LCCfg.NrIssuePorts-1:0][G6LCCfg.TRANS_ID_BITS-1:0] csr_disp_tid_o,
    output logic [G6LCCfg.NrIssuePorts-1:0][11:0]                  csr_disp_addr_o,
    output logic [G6LCCfg.NrIssuePorts-1:0][G6LCCfg.XLEN-1:0] issue_op_a_o,
    output logic [G6LCCfg.NrIssuePorts-1:0][G6LCCfg.XLEN-1:0] issue_op_b_o,
    output logic [G6LCCfg.NrIssuePorts-1:0]                   issue_op_a_valid_o,
    output logic [G6LCCfg.NrIssuePorts-1:0]                   issue_op_b_valid_o,
    output logic [G6LCCfg.NrIssuePorts-1:0][G6LCCfg.FLen-1:0] issue_op_c_o,
    output logic [G6LCCfg.NrIssuePorts-1:0]                   issue_op_c_valid_o,
    input  logic [G6LCCfg.NrWbPorts-1:0]                            wb_valid_i,
    input  logic [G6LCCfg.NrWbPorts-1:0][G6LCCfg.TRANS_ID_BITS-1:0] wb_id_i,
    input  logic [G6LCCfg.NrWbPorts-1:0][G6LCCfg.XLEN-1:0]          wb_data_i,
    input  logic [G6LCCfg.NrWbPorts-1:0]                            wb_exc_i,
    input  logic [G6LCCfg.NrCommitPorts-1:0]                        commit_we_i,
    input  logic [G6LCCfg.NrCommitPorts-1:0][G6LCCfg.XLEN-1:0]      commit_wdata_i,
    input  logic [G6LCCfg.NrCommitPorts-1:0]                        commit_ack_i,
    input  scoreboard_entry_t [G6LCCfg.NrCommitPorts-1:0]           commit_instr_i,
    input  logic [G6LCCfg.TRANS_ID_BITS-1:0]                        commit_ptr_i,
    input  logic                                                    mispredict_i,
    input  logic [G6LCCfg.TRANS_ID_BITS-1:0]                        mispredict_id_i,
    output logic freelist_empty_o,
    output logic rob_full_o,
    output logic iq_full_o,
    output logic ooo_drained_o,
    output logic lsq_stall_o,
    output logic rename_stall_o,
    output logic stl_forward_o,
    output logic mem_violation_o,
    output logic [G6LCCfg.TRANS_ID_BITS-1:0]             mem_violation_id_o,
    // hyp8: LSQ checked bits — a load may publish only once its verdict
    // is final (group 8/9). Routed to scoreboard.ld_checked_i through
    // issue_stage/g6lc_core in the group-10 integration.
    output logic [G6LCCfg.NR_SB_ENTRIES-1:0]             ld_checked_o,
    // hyp8 g10: LSU-side replay (load-unit replay_o/replay_tid_o routed
    // through issue_stage). Merged with the LSQ violation pulse into the
    // IQ re-arm broadcast below; a losing tid queues in rp_mask_q.
    input  logic                                       lsu_replay_i,
    input  logic [G6LCCfg.TRANS_ID_BITS-1:0]           lsu_replay_tid_i,
    input  logic                                       load_early_valid_i,
    input  logic [G6LCCfg.TRANS_ID_BITS-1:0]           load_early_tid_i,
    // IqGrantWake: second early-load wake, fired by load_unit on the dcache
    // data_rvalid pulse — one cycle before load_early_valid_i. Occupies its
    // own early-WB slot so it can never collide with a same-cycle ld_valid
    // for a different load.
    input  logic                                       load_rvalid_early_valid_i,
    input  logic [G6LCCfg.TRANS_ID_BITS-1:0]           load_rvalid_early_tid_i,
    // hyp8 H27: perf pulse — IQ arb take-gate declined a selected ready
    // candidate only for a WB/FLU reservation slot.
    output logic                                       hyp_wb_reserve_stall_o
);

  localparam int unsigned ROB_N = (G6LCCfg.RobEntries == 0) ? G6LCCfg.NR_SB_ENTRIES
                                                            : G6LCCfg.RobEntries;
  localparam int unsigned NH = G6LCCfg.NrHarts < 1 ? 1 : G6LCCfg.NrHarts;
  localparam int unsigned HID_W = NH <= 1 ? 1 : $clog2(NH);
  localparam int unsigned NP    = G6LCCfg.NrIssuePorts;
  // rfix131a-11: free-list liveness floor. Rename lane p allocates only from
  // free-list bank p % FreelistBanks, and a retirement frees the register the
  // destination was mapped to BEFORE -- whichever bank that is in. Lanes are
  // filled in order, so lane 0's bank does most of the allocating and the
  // architectural map drifts into it. If that bank is not larger than the
  // architectural state of every hart, it can end up entirely mapped: empty,
  // with nothing in flight to free into it, and rename stalls for good while
  // the other bank holds every spare register. One hart fits by construction
  // (72 entries, 36 per bank, 31 + x0 mapped at most); the configured size is
  // not scaled by NrHarts, and with two harts (62 mapped registers, 36 per
  // bank) the core stopped about thirty instructions after reset. Each bank
  // holds every architectural register of every hart plus one group of
  // spares; a larger configured pool is kept as it is.
  localparam int unsigned FL_NB = (HypCfg.FreelistBanks < 1) ? 1 : HypCfg.FreelistBanks;
  localparam int unsigned PRF_REQ = (G6LCCfg.PrfEntries == 0) ? (1 + 31 * NH + ROB_N + 8)
                                                              : G6LCCfg.PrfEntries;
  localparam int unsigned PRF_LIVE = FL_NB * (1 + 31 * NH) + NP * 4;
  localparam int unsigned PRF_N = (PRF_REQ > PRF_LIVE) ? PRF_REQ : PRF_LIVE;
  localparam int unsigned IQ_N  = (G6LCCfg.IqEntries == 0) ? ROB_N : G6LCCfg.IqEntries;
  localparam int unsigned LD_N  = (G6LCCfg.LsqLoadEntries == 0) ? 8 : G6LCCfg.LsqLoadEntries;
  localparam int unsigned ST_N  = (G6LCCfg.LsqStoreEntries == 0) ? 8 : G6LCCfg.LsqStoreEntries;
  localparam int unsigned PRF_W = ooo_prf_w(PRF_N);
  localparam int unsigned FPRF_REQ  = 32 * NH + ROB_N + 8;
  localparam int unsigned FPRF_LIVE = FL_NB * 32 * NH + NP * 4;
  localparam int unsigned FPRF_N = !G6LCCfg.FpPresent ? 1 :
                                   (FPRF_REQ > FPRF_LIVE) ? FPRF_REQ : FPRF_LIVE;
  localparam int unsigned FPRF_W = G6LCCfg.FpPresent ? ooo_prf_w(FPRF_N) : 1;
  localparam int unsigned ROB_W = ooo_rob_w(ROB_N);
  localparam int unsigned CKPT  = (G6LCCfg.BPCkptDepth == 0) ? 8 : G6LCCfg.BPCkptDepth;
  localparam int unsigned CSR_W = g6lc_ooo_pkg::ooo_csr_credit_bits(G6LCCfg);

  localparam int unsigned CKPT_W = $clog2(CKPT+1);
  localparam int unsigned PRF_MIRROR =
      (G6LCCfg.RVZacas && G6LCCfg.NrCommitPorts > 1) ? 2 : 1;
  // Only lanes p < 3 are guaranteed stall-free at IRO for LAT_ALU_LOW under
  // MultiAluWbEn (3 xalu lanes -> a2_ge3[0..2]==0, ref_cyc==0 -> res_admit==1);
  // lanes p >= 3 can stall on a2_ge3 and wake only at iss_pop (T=2).
  localparam int unsigned TAKE_EWB_NR = (NP < 3) ? NP : 3;
  // Early-load WB slots: the ld_valid-tapped load_early (always, under
  // IqEarlyWake) plus the IqGrantWake data_rvalid-tapped rvalid_early.
  localparam int unsigned LOAD_EWB_NR = 1 + (HypCfg.IqGrantWake ? 1 : 0);
  localparam int unsigned EARLY_WB_NR = HypCfg.IqEarlyWake ? (NP + TAKE_EWB_NR + LOAD_EWB_NR) : 0;
  localparam int unsigned DATA_WB_NR = G6LCCfg.NrWbPorts + PRF_MIRROR + EARLY_WB_NR;
  localparam int unsigned NB   = (HypCfg.IqBanks < 1) ? 1 : HypCfg.IqBanks;
  localparam int unsigned BW   = (NB > 1) ? $clog2(NB) : 1;

  // Elaboration guards, not simulation assertions. The legality checks in
  // config_pkg::check_cfg sit under `pragma translate_off`, so an unsound
  // configuration still ELABORATES AND SYNTHESISES and only complains in
  // simulation. Refuse to build instead. These are duplicated in check_cfg;
  // both copies must move together.
  // Integer multi-hart OoO is legal under the drained handoff; FP under
  // mixed residency is legal since FP-2 -- see the emit-base comment for the
  // full qualification history.
  if (ST_N > ooo_spec_store_depth(G6LCCfg)) begin : gen_err_ooo_st_credits
    $error("LSQ store credits exceed the speculative store queue: reservation unsound");
  end

  logic [NP-1:0] need_rd, is_br, is_ld, is_st;
  logic [NP-1:0] is_br_p, is_ld_p, is_st_p;
  logic [NP-1:0][HID_W-1:0] dispatch_hart;
  logic [G6LCCfg.NrCommitPorts-1:0][HID_W-1:0] commit_hart;

  if (PRF_N < 1 + 31 * NH || PRF_W > 8 || FPRF_W > 8 || CKPT < NH) begin : gen_err_ooo_geometry
    $error("OoO physical pool or checkpoint geometry cannot represent every hart.");
  end

  // Raw IQ presentation, before the dispatch-side staging + FP read-port
  // mux below.
  logic [NP-1:0] iqi_valid, iqi_take, iq_issue_ack;
  logic [NP-1:0][4:0] rs1_a, rs2_a, rd_a, rs3_a;
  logic [NP-1:0] is_fpr_rd_c, is_fpr_rs1_c, is_fpr_rs2_c, is_fpr_rs3_c;
  logic [NP-1:0] is_fpr_rd_p, is_fpr_rs1_p, is_fpr_rs2_p, is_fpr_rs3_p;
  logic [NP-1:0][FPRF_W-1:0] fprs1, fprs2, fprs3, fprd, fprd_old;
  logic ren_stall, can_go, lsq_disp_block, lsq_grp_block;
  logic [NP-1:0][PRF_W-1:0] prs1, prs2, prd, prd_old;
  logic [NP-1:0][CKPT_W-1:0] ren_ckpt_id;
  logic [NP-1:0] ren_group_valid;
  logic [G6LCCfg.NrWbPorts-1:0][PRF_W-1:0] wb_prd;
  logic [G6LCCfg.NR_SB_ENTRIES-1:0][PRF_W-1:0] tid_prd_q, tid_prd_d;
  logic [G6LCCfg.NR_SB_ENTRIES-1:0][PRF_W-1:0] tid_old_q, tid_old_d;
  logic [G6LCCfg.NR_SB_ENTRIES-1:0] tid_is_st_q, tid_is_st_d;
  logic [G6LCCfg.NR_SB_ENTRIES-1:0] tid_late_result_q, tid_late_result_d;
  logic [DATA_WB_NR-1:0] data_wb_valid, fdata_wb_valid;
  logic [DATA_WB_NR-1:0][PRF_W-1:0] data_wb_prd;
  logic [DATA_WB_NR-1:0][FPRF_W-1:0] fdata_wb_prd;
  logic [G6LCCfg.NR_SB_ENTRIES-1:0] tid_is_fpr_q, tid_is_fpr_d;
  logic [G6LCCfg.NR_SB_ENTRIES-1:0] tid_dst_alloc_q, tid_dst_alloc_d;
  logic [G6LCCfg.NR_SB_ENTRIES-1:0][FPRF_W-1:0] tid_fprd_q, tid_fprd_d;
  logic [G6LCCfg.NR_SB_ENTRIES-1:0][FPRF_W-1:0] tid_fold_q, tid_fold_d;
  logic [G6LCCfg.NrWbPorts-1:0][FPRF_W-1:0] fwb_prd;
  logic [G6LCCfg.NrWbPorts-1:0] fwb_value_valid;
  logic [G6LCCfg.NR_SB_ENTRIES-1:0][CKPT_W-1:0] tid_ckpt_q, tid_ckpt_d;
  logic [PRF_N-1:0] squash_prd_mask;
  logic [FPRF_N-1:0] squash_fprd_mask;

  // Publish-time group record source. Legacy: the live presentation
  // (re-read at the publish strobe; zombie-masked by dispatch_valid_pub_i).
  // G6LC_HYP8_DISPPIPE: the frozen capture FIFO entry. Assigned near the
  // capture FIFO below; both are the publish view of the captured group.
  scoreboard_entry_t [NP-1:0] pub_sbe_src;
  logic [NP-1:0][31:0]        pub_orig_src;
  logic [NP-1:0]              pub_valid_src;
  logic [NP-1:0]              pub_bypass_src;

  for (genvar p = 0; p < NP; p++) begin : gen_ports
    assign dispatch_hart[p] = NH > 1 ? HID_W'(dispatch_sbe_i[p].hart_id) : '0;
    assign rs1_a[p] = dispatch_sbe_i[p].rs1[4:0];
    assign rs2_a[p] = dispatch_sbe_i[p].rs2[4:0];
    assign rd_a[p]  = dispatch_sbe_i[p].rd;
    // There is no rs3 field: FP compute ops carry the third register number in
    // result[4:0] (is_imm_fpr covers FADD:FSUB as well as FMADD:FNMADD). The
    // overload is disjoint by FU -- the AGU below reads result as the immediate
    // only for LOAD/STORE, and FP loads are is_rd_fpr without being is_imm_fpr.
    assign rs3_a[p] = dispatch_sbe_i[p].result[4:0];
    assign is_fpr_rd_c[p]  = G6LCCfg.FpPresent && is_rd_fpr(dispatch_sbe_i[p].op);
    // Publish-time variants read the group record source (frozen cfifo under
    // DISPPIPE, live presentation in legacy) — the capture-time _c wires above
    // describe the ADVANCING input and must not be sampled at the publish edge.
    assign is_fpr_rd_p[p]  = G6LCCfg.FpPresent && is_rd_fpr(pub_sbe_src[p].op);
    assign is_fpr_rs1_p[p] = G6LCCfg.FpPresent && is_rs1_fpr(pub_sbe_src[p].op);
    assign is_fpr_rs2_p[p] = G6LCCfg.FpPresent && is_rs2_fpr(pub_sbe_src[p].op);
    assign is_fpr_rs3_p[p] = G6LCCfg.FpPresent && is_imm_fpr(pub_sbe_src[p].op);
    assign is_fpr_rs1_c[p] = G6LCCfg.FpPresent && is_rs1_fpr(dispatch_sbe_i[p].op);
    assign is_fpr_rs2_c[p] = G6LCCfg.FpPresent && is_rs2_fpr(dispatch_sbe_i[p].op);
    assign is_fpr_rs3_c[p] = G6LCCfg.FpPresent && is_imm_fpr(dispatch_sbe_i[p].op);
    // Ara writes the VRF; scalar results (vsetvl) land through the
    // commit-mirror into the PRF, same as CSR/AMO. Renaming ACCEL.rd as an
    // integer dest would alias vector register indices onto the GPR map.
    assign need_rd[p] = dispatch_valid_i[p] &&
                        (dispatch_sbe_i[p].fu == ACCEL ? 1'b0 :
                         (is_fpr_rd_c[p] ? 1'b1 : (rd_a[p] != 5'd0)));
    assign is_br[p] = dispatch_valid_i[p] && (dispatch_sbe_i[p].fu == CTRL_FLOW);
    assign is_ld[p] = dispatch_valid_i[p] && (dispatch_sbe_i[p].fu == LOAD);
    assign is_st[p] = dispatch_valid_i[p] && (dispatch_sbe_i[p].fu == STORE);
    // rfix131a-46: publish-side classification on the UNQUIESCED valid. The
    // grp_is_*/grp_need_*/grp_may_bypass_q/sbe_pub.ooo_renamed state is
    // registered at ren_pub to describe the captured group; it must reflect
    // lanes that were alive at capture even if quiesce has since masked
    // dispatch_valid_i. Capture-path consumers (need_rd/.is_branch_i/
    // lsq_disp_block via need_ld/need_st) keep the quiesced is_* above.
    assign is_br_p[p] = pub_valid_src[p] && (pub_sbe_src[p].fu == CTRL_FLOW);
    assign is_ld_p[p] = pub_valid_src[p] && (pub_sbe_src[p].fu == LOAD);
    assign is_st_p[p] = pub_valid_src[p] && (pub_sbe_src[p].fu == STORE);
  end

  logic rob_full, iq_full, ld_full, st_full;
  logic rob_empty, iq_empty;
  logic [$clog2(G6LCCfg.LsqLoadEntries+1)-1:0] ld_free;
  logic [$clog2(G6LCCfg.LsqStoreEntries+1)-1:0] st_free;
  logic store_pend, stl_fwd, stl_stall, lsq_busy, mem_stall;
  logic head_ld_unchecked;
  logic [NP-1:0] md_stall_v, md_predict_v, md_predict_early;
  logic [G6LCCfg.NR_SB_ENTRIES-1:0] st_live_mask, st_unresolved_mask;
  logic [NH-1:0][G6LCCfg.NR_SB_ENTRIES-1:0] st_hart_mask;
  logic [G6LCCfg.VLEN-1:0] mem_violation_pc;
  logic [NP-1:0] may_bypass;

  // ----------------------------------------------------------------------
  // hyp8: the registered rename group. The scoreboard holds the group on
  // the input until dispatch_ack_o; rename takes it when can_go permits
  // (enable_i), the group_valid_o strobe announces the resolved record two
  // cycles later, and grp_q then drives IQ/ROB/LSQ allocation.
  // grp_pend_q covers the rename-pipe occupancy; grp_v_q covers the
  // latched record awaiting its alloc edge. Both are bookkeeping copies --
  // the state that matters lives in g6lc_rename's own stages.
  // ----------------------------------------------------------------------
  logic                    grp_pend_q;
  logic [NP-1:0]           grp_v_q;
  scoreboard_entry_t [NP-1:0] grp_sbe_q;
  logic [NP-1:0][31:0]     grp_orig_q;
  logic [NP-1:0][PRF_W-1:0] grp_prs1_q, grp_prs2_q, grp_prd_q;
  // Allocation readiness comes from rename's CURRENT busy bitmaps looked
  // up by the final held-group physical tags -- a WB that lands between
  // R1 capture and IQ allocation is visible here; the R1 ready snapshot
  // is not consulted at this seam.
  logic [PRF_N-1:0]        ren_int_busy;
  logic [FPRF_N-1:0]       ren_fp_busy;
  logic [NP-1:0][FPRF_W-1:0] grp_fprs1_q, grp_fprs2_q, grp_fprs3_q;
  logic [NP-1:0][FPRF_W-1:0] grp_fprd_q;
  logic [NP-1:0]           grp_is_fpr_rs1_q, grp_is_fpr_rs2_q, grp_is_fpr_rs3_q;
  logic [NP-1:0]           grp_rs1_ready, grp_rs2_ready, grp_rs3_ready;
  for (genvar p = 0; p < NP; p++) begin : gen_group_ready
    assign grp_rs1_ready[p] = grp_is_fpr_rs1_q[p]
        ? !ren_fp_busy[grp_fprs1_q[p]] : !ren_int_busy[grp_prs1_q[p]];
    assign grp_rs2_ready[p] = grp_is_fpr_rs2_q[p]
        ? !ren_fp_busy[grp_fprs2_q[p]] : !ren_int_busy[grp_prs2_q[p]];
    assign grp_rs3_ready[p] = !grp_is_fpr_rs3_q[p] ||
                              !ren_fp_busy[grp_fprs3_q[p]];
  end
  logic [NP-1:0][CKPT_W-1:0] grp_ckpt_q;
  logic [NP-1:0]           grp_may_bypass_q;
  logic [NP-1:0]           grp_is_st_q, grp_is_ld_q, grp_is_br_q;
  logic [NP-1:0]           grp_is_fpr_rd_q;

  logic ren_capture, ren_pub;
  assign ren_capture = can_go && (|dispatch_valid_i);
  assign ren_pub     = |ren_group_valid;

  // Allocation of the latched group: all-or-nothing, re-evaluated at
  // publish time against registered counts exactly as can_go was.
  // hyp8: balanced popcounts instead of serial accumulates. The need
  // count sits in the free counter's own unsigned width so the capacity
  // compare is a plain same-width unsigned relation.
  localparam int unsigned LDW = $clog2(G6LCCfg.LsqLoadEntries+1);
  localparam int unsigned STW = $clog2(G6LCCfg.LsqStoreEntries+1);
  logic [LDW-1:0] need_ld, grp_need_ld;
  logic [STW-1:0] need_st, grp_need_st;
  // r42-T item 21: legality predecoded at ren_pub — grp_go reads these
  // registered counts instead of same-cycle popcounts over the group
  // registers. Stale after a kill/consume, but grp_go then reads
  // grp_v_q==0 (or the kill terms), so they are unobservable there.
  logic [LDW-1:0]          grp_need_ld_q;
  logic [STW-1:0]          grp_need_st_q;
  logic [CSR_W-1:0]         grp_csr_need_q;
  assign need_ld      = LDW'($countones(is_ld));
  assign need_st      = STW'($countones(is_st));
`ifdef G6LC_MUT_T2_DISP_GRPGO
  // Review mutant: the pre-r42 same-cycle popcounts on grp_go's cone.
  assign grp_need_ld  = LDW'($countones(grp_is_ld_q));
  assign grp_need_st  = STW'($countones(grp_is_st_q));
`else
  // r42-T item 21: the held group's LSQ demand and CSR credit need are
  // predecoded at the ren_pub edge — grp_go's grant cone reads
  // registered counts against the live free counters; kill still
  // dominates as the last AND in grp_go (and through grp_v_q itself).
  assign grp_need_ld  = grp_need_ld_q;
  assign grp_need_st  = grp_need_st_q;
`endif
  assign lsq_disp_block = (need_ld > ld_free) || (need_st > st_free);
  assign lsq_grp_block  = (grp_need_ld > ld_free) || (grp_need_st > st_free);

  localparam int unsigned CF_CAP = 6;
  logic [3:0] cf_cnt_q;
  logic       slot_credit_ok;
  logic [NP-1:0][G6LCCfg.TRANS_ID_BITS-1:0] grp_tid;

  // can_go: registered counts only, plus "no group already in flight".
`ifndef G6LC_MUT_OOO_DISP_SERIAL
  // Credit-based capture overlap: a new group may enter the rename pipe
  // whenever the cfifo ring has room for it — the pipe's own backpressure
  // arrives through ren_stall (g6lc_rename stall_o includes !can_capture),
  // and the alloc head/tail drain in capture order. CF_CAP=6 leaves two
  // entries of margin against the depth-8 ring. Decode pops at the capture
  // edge (capture_pop_o), so overlap cannot double-capture: the lanes are
  // gone from the presentation the cycle after they enter the pipe.
  assign can_go = !ren_stall && !flush_i && !flush_unissued_i &&
                  (cf_cnt_q < 4'(CF_CAP)) && slot_credit_ok;
`else
  assign can_go = !rob_full && !iq_full && !ren_stall && !flush_i &&
                  !flush_unissued_i && !lsq_disp_block &&
                  !grp_pend_q && !(|grp_v_q);
`endif
  assign rename_stall_o = (|dispatch_valid_i) && !can_go;
  assign freelist_empty_o = ren_stall;
  assign rob_full_o = rob_full;
  assign iq_full_o  = iq_full;
`ifndef G6LC_MUT_OOO_DISP_SERIAL
  // cfifo occupancy spans pipe + tail + head exactly (birth at capture,
  // death at the alloc-consume edge), so it is the precise pre-dispatch
  // residency test under overlap; the single-bit pend cannot count.
  assign ooo_drained_o = rob_empty && iq_empty && !lsq_busy && (cf_cnt_q == '0);
`else
  assign ooo_drained_o = rob_empty && iq_empty && !lsq_busy && !grp_pend_q &&
                        !(|grp_v_q);
`endif
  assign stl_forward_o = stl_fwd;

  logic grp_go;
  logic [NP-1:0] iqdisp_ack;
  // r33: CSR-class lanes of the held group (same predicate as
  // alloc_cls[C_CSR]: fu == CSR covers MRET/WFI/fences/system CSRs). The
  // group is consumed only when the address table can hold every CSR
  // lane — kill-dominates ordering and the all-or-nothing ack are
  // untouched: a credit-short group simply waits in grp_v_q.
  logic [NP-1:0] grp_csr;
  logic [CSR_W-1:0] csr_need;
  for (genvar p = 0; p < NP; p++) begin : gen_grp_csr
    assign grp_csr[p] = grp_v_q[p] && (grp_sbe_q[p].fu == CSR);
  end
`ifdef G6LC_MUT_T2_DISP_GRPGO
  assign csr_need = CSR_W'($countones(grp_csr));
`else
  assign csr_need = grp_csr_need_q;
`endif
  assign grp_go = (|grp_v_q) && !rob_full && !iq_full && !lsq_grp_block &&
                  !flush_i && !flush_unissued_i &&
                  (csr_credit_i >= csr_need);
  // The scoreboard consumes the group when the IQ confirms the whole
  // placement -- disp_ack_o on the IQ is already all-or-nothing over the
  // lanes it is shown (dead lanes stay off the bus and need no ack).
  assign dispatch_ack_o = iqdisp_ack & grp_v_q & {NP{grp_go}};
  // Program-order table ownership: the consume strobes carry the held
  // lane's trans_id and the CSR immediate the decoder left in result.
  for (genvar p = 0; p < NP; p++) begin : gen_csr_disp
    assign csr_disp_valid_o[p] = dispatch_ack_o[p] && grp_csr[p];
    assign csr_disp_tid_o[p]   = grp_tid[p];
    assign csr_disp_addr_o[p]  = grp_sbe_q[p].result[11:0];
  end
  // The group retires when every LIVE lane was acknowledged.
  logic grp_done;
  assign grp_done = &(iqdisp_ack | ~grp_v_q) && (|grp_v_q);

  // ----------------------------------------------------------------------
  // WB gating (unchanged from the emit base).
  // ----------------------------------------------------------------------
  // Precompute combined 1-bit per-TID int-WB eligibility off flops (20.00 -> <16 FO4!)
  wire [G6LCCfg.NR_SB_ENTRIES-1:0] tid_int_wb_elig = ~tid_is_fpr_q & ~tid_late_result_q;
  logic [G6LCCfg.NrWbPorts-1:0] wb_value_valid;
  for (genvar w = 0; w < G6LCCfg.NrWbPorts; w++) begin : gen_wb_tag
    assign wb_prd[w]  = tid_prd_q[wb_id_i[w]];
    assign fwb_prd[w] = tid_fprd_q[wb_id_i[w]];
    assign wb_value_valid[w] =
        (wb_valid_i[w] & ~wb_exc_i[w]) &
        (~cancelled_mask_i[wb_id_i[w]] & tid_int_wb_elig[wb_id_i[w]]);
    assign fwb_value_valid[w] =
        G6LCCfg.FpPresent && (wb_valid_i[w] & ~wb_exc_i[w]) &&
        (~cancelled_mask_i[wb_id_i[w]] & tid_is_fpr_q[wb_id_i[w]]);
  end

  // Multi-port freelist free on all commit ports
  logic [G6LCCfg.NrCommitPorts-1:0] free_en;
  logic [G6LCCfg.NrCommitPorts-1:0][PRF_W-1:0] free_prd;
  logic [G6LCCfg.NrCommitPorts-1:0] ckpt_retire;
  logic [G6LCCfg.NrCommitPorts-1:0] commit_wr, commit_arch;
  logic [G6LCCfg.NrCommitPorts-1:0][4:0] commit_rd;
  logic [G6LCCfg.NrCommitPorts-1:0][PRF_W-1:0] commit_prd;
  // FP counterparts. Every `rd != 0` filter on the integer side is absent
  // here on purpose: f0 is an ordinary register, so an f0 commit updates
  // the architectural map and an f0 predecessor is freed like any other.
  logic [G6LCCfg.NrCommitPorts-1:0] ffree_en, commit_is_fpr;
  logic [G6LCCfg.NrCommitPorts-1:0][FPRF_W-1:0] ffree_prd, commit_fprd;

  // The FP PRF has NO commit-write mirror (commit_stage never substitutes
  // an FP value -- see the emit-base comment for the derivation).
  //pragma translate_off
  // r42-T item 21 equivalence: while a group is held (|grp_v_q), the
  // predecoded legality counts must equal the same-cycle popcounts they
  // replaced. Kill/consume edges clear grp_v_q, which is exactly where
  // the registered counts may stale — the guard bounds the check to the
  // observable window.
  int unsigned t2_grpgo_n = 0;
  always_ff @(posedge clk_i) begin
    if (rst_ni && (|grp_v_q)) begin
      t2_grpgo_n <= t2_grpgo_n + 1;
      g6lc_t2_grpgo_eq: assert (
          grp_need_ld === LDW'($countones(grp_is_ld_q)) &&
          grp_need_st === STW'($countones(grp_is_st_q)) &&
          csr_need === CSR_W'($countones(grp_csr)))
        else $error("g6lc_ooo_dispatch: equiv grp_go legality");
    end
  end
  final begin
    if ($test$plusargs("equiv_report"))
      $display("[equiv] g6lc_ooo_dispatch grpgo: checked=%0d", t2_grpgo_n);
  end
  always_ff @(posedge clk_i) begin
    if (rst_ni && G6LCCfg.FpPresent) begin
      for (int unsigned c = 0; c < G6LCCfg.NrCommitPorts; c++) begin
        if (commit_we_i[c] && commit_is_fpr[c]) begin
          $error("OOO_COMMIT_CLASS port=%0d claims both a GPR write and an FP destination", c);
        end
        if (commit_arch[c] &&
            (tid_is_fpr_q[commit_instr_i[c].trans_id] !=
             (G6LCCfg.FpPresent && is_rd_fpr(commit_instr_i[c].op)))) begin
          $error("OOO_COMMIT_CLASS_STALE port=%0d tid=%0d tracked=%b opcode_fpr=%b",
                 c, commit_instr_i[c].trans_id,
                 tid_is_fpr_q[commit_instr_i[c].trans_id],
                 (G6LCCfg.FpPresent && is_rd_fpr(commit_instr_i[c].op)));
        end
      end
    end
  end
  always_ff @(posedge clk_i) begin
    if (rst_ni) begin
      assert ((iq_issue_ack & ~iqi_valid) == '0)
        else $fatal(1, "OOO_ISSUE_ACCEPT_WITHOUT_OFFER");
      if (flush_i || flush_unissued_i) begin
        assert (issue_valid_o == '0 && iq_issue_ack == '0 && dispatch_ack_o == '0)
          else $fatal(1, "OOO_RECOVERY_ACCEPT");
      end
    end
  end
  //pragma translate_on

  // hyp8: per-commit-port independent assigns (no serial loop billing).
  for (genvar c = 0; c < G6LCCfg.NrCommitPorts; c++) begin : gen_commit
    assign commit_arch[c] =
        commit_ack_i[c] && !cancelled_mask_i[commit_instr_i[c].trans_id];
    assign commit_is_fpr[c] =
        G6LCCfg.FpPresent && commit_arch[c] &&
        tid_is_fpr_q[commit_instr_i[c].trans_id];
    assign commit_fprd[c] = tid_fprd_q[commit_instr_i[c].trans_id];
    assign ffree_en[c]  = commit_is_fpr[c];
    assign ffree_prd[c] = tid_fold_q[commit_instr_i[c].trans_id];
    assign free_en[c]  = commit_arch[c] && !commit_is_fpr[c] &&
                         (commit_instr_i[c].rd != 5'd0) &&
                         (tid_old_q[commit_instr_i[c].trans_id] != '0);
    assign free_prd[c] = tid_old_q[commit_instr_i[c].trans_id];
    assign ckpt_retire[c] =
        commit_arch[c] && (tid_ckpt_q[commit_instr_i[c].trans_id] != '1);
    assign commit_wr[c]  = commit_arch[c] &&
        (commit_is_fpr[c] || commit_instr_i[c].rd != 5'd0);
    assign commit_hart[c] = NH > 1 ? HID_W'(commit_instr_i[c].hart_id) : '0;
    assign commit_rd[c]  = commit_instr_i[c].rd[4:0];
    assign commit_prd[c] = tid_prd_q[commit_instr_i[c].trans_id];
  end

  // hyp8: independent per-port assigns.
  for (genvar w = 0; w < G6LCCfg.NrWbPorts; w++) begin : gen_dwb
    assign data_wb_valid[w]  = wb_value_valid[w];
    assign data_wb_prd[w]    = wb_prd[w];
    assign fdata_wb_valid[w] = fwb_value_valid[w];
    assign fdata_wb_prd[w]   = fwb_prd[w];
  end
  // Zacas AMOCAS.Q odd-destination architectural PRF mirror: when AMOCAS.Q
  // retires on port 0, commit_stage dual-writes rd+1 on port 1 without
  // asserting commit_ack_i[1] (and raises flush_commit_o so rename restores
  // map_q from amap_d). Track the committed physical tag of odd GPRs so
  // PRF_MIRROR slot 1 writes result_hi to amap[hart][rd|1] rather than to an
  // unrelated unretired instruction sitting on commit_instr_i[1].
  logic [PRF_MIRROR-1:0][PRF_W-1:0] mirror_prd;
  logic [PRF_MIRROR-1:0]            mirror_valid;
  if (G6LCCfg.RVZacas && (PRF_MIRROR > 1)) begin : gen_casq_odd_amap
    logic [NH-1:0][15:0][PRF_W-1:0] arch_odd_prd_q;
    logic                           casq_commit_hi;
    logic [PRF_W-1:0]               casq_hi_prd;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        for (int unsigned h = 0; h < NH; h++)
          for (int unsigned k = 0; k < 16; k++)
            arch_odd_prd_q[h][k] <= PRF_W'(31 * h + (2 * k + 1));
      end else begin
        for (int unsigned c = 0; c < G6LCCfg.NrCommitPorts; c++) begin
          if (commit_wr[c] && !commit_is_fpr[c] && commit_rd[c][0] &&
              (commit_prd[c] != '0))
            arch_odd_prd_q[commit_hart[c]][commit_rd[c][4:1]] <= commit_prd[c];
        end
      end
    end
    assign casq_commit_hi = commit_arch[0] &&
                            (commit_instr_i[0].op == AMO_CASQ) &&
                            (commit_instr_i[0].rd[4:0] != 5'd0);
    assign casq_hi_prd    = arch_odd_prd_q[commit_hart[0]][commit_instr_i[0].rd[4:1]];
    assign mirror_prd[0]   = commit_prd[0];
    assign mirror_valid[0] = commit_arch[0] && commit_we_i[0] && (commit_prd[0] != '0);
    assign mirror_prd[1]   = casq_commit_hi ? casq_hi_prd : commit_prd[1];
    assign mirror_valid[1] = (casq_commit_hi || commit_arch[1]) &&
                             commit_we_i[1] && (mirror_prd[1] != '0);
    //pragma translate_off
    always_ff @(posedge clk_i) begin
      if (rst_ni) begin
        for (int unsigned h = 0; h < NH; h++)
          for (int unsigned k = 0; k < 16; k++)
            g6lc_casq_odd_amap_eq: assert (arch_odd_prd_q[h][k] === i_rename.u_recover.amap_q[h][2*k+1])
              else $error("g6lc_ooo_dispatch: arch_odd_prd_q diverged from rename amap_q");
      end
    end
    //pragma translate_on
  end else begin : gen_no_casq_odd_amap
    for (genvar c = 0; c < PRF_MIRROR; c++) begin : gen_m
      assign mirror_prd[c]   = commit_prd[c];
      assign mirror_valid[c] = commit_arch[c] && commit_we_i[c] && (commit_prd[c] != '0);
    end
  end

  for (genvar c = 0; c < PRF_MIRROR; c++) begin : gen_dwb_mirror
    assign data_wb_valid[G6LCCfg.NrWbPorts+c] = mirror_valid[c];
    assign data_wb_prd[G6LCCfg.NrWbPorts+c]   = mirror_prd[c];
    assign fdata_wb_valid[G6LCCfg.NrWbPorts+c] = 1'b0;
    assign fdata_wb_prd[G6LCCfg.NrWbPorts+c]   = '0;
  end
  logic [(EARLY_WB_NR > 0 ? EARLY_WB_NR : 1)-1:0]           early_wb_v;
  logic [(EARLY_WB_NR > 0 ? EARLY_WB_NR : 1)-1:0][PRF_W-1:0] early_wb_prd;
  for (genvar e = 0; e < EARLY_WB_NR; e++) begin : gen_dwb_early
    assign data_wb_valid[G6LCCfg.NrWbPorts+PRF_MIRROR+e]  = early_wb_v[e];
    assign data_wb_prd[G6LCCfg.NrWbPorts+PRF_MIRROR+e]    = early_wb_prd[e];
    assign fdata_wb_valid[G6LCCfg.NrWbPorts+PRF_MIRROR+e] = 1'b0;
    assign fdata_wb_prd[G6LCCfg.NrWbPorts+PRF_MIRROR+e]   = '0;
  end

  // Physical destinations of the scoreboard entries killed by the current
  // branch-mispredict recovery event. Use sb_cancel's exact kill window rather
  // than edge-detecting cancelled_mask_i: memory-order/LSU replay also raises
  // cancelled_mask, but those entries re-execute through the SAME physical
  // destination and must not have that destination freed underneath them.
  always_comb begin
    squash_prd_mask = '0;
    squash_fprd_mask = '0;
    for (int unsigned t = 0; t < G6LCCfg.NR_SB_ENTRIES; t++) begin
      if (cancel_kill_mask_i[t]) begin
        if (!tid_is_fpr_q[t] && tid_dst_alloc_q[t] && tid_prd_q[t] != '0)
          squash_prd_mask[int'(tid_prd_q[t])] = 1'b1;
        if (G6LCCfg.FpPresent && tid_is_fpr_q[t] && tid_dst_alloc_q[t])
          squash_fprd_mask[int'(tid_fprd_q[t])] = 1'b1;
      end
    end
  end

  // ----------------------------------------------------------------------
  // Staged rename (hyp8 R1/R2/R3). Inputs identical to the unbanked
  // instantiation; enable_i is still can_go -- the capture edge inside
  // rename is what the unbanked single-cycle enable was.
  // ----------------------------------------------------------------------
  g6lc_rename #(
      .PRF_ENTRIES(PRF_N),
      .PRF_W      (PRF_W),
      .FPRF_ENTRIES(G6LCCfg.FpPresent ? FPRF_N : 0),
      .FPRF_W      (FPRF_W),
      .NR_PORTS   (NP),
      .NR_HARTS   (NH),
      .NR_FREE    (G6LCCfg.NrCommitPorts),
      .NR_WB      (DATA_WB_NR),
      .CKPT_DEPTH (CKPT),
      .HypCfg     (HypCfg)
  ) i_rename (
      .clk_i,
      .rst_ni,
      .flush_i,
      .mispredict_i,
      .flush_unissued_i,
      // Branch-tag plumbing: each dispatched branch recorded the checkpoint
      // level it consumed (rename's ckpt_id_o) keyed by its trans_id. On
      // resolve, the resolving branch's id selects its own level, so an OLDER
      // branch unwinds to its own checkpoint instead of the youngest.
      .mispredict_level_i(tid_ckpt_q[mispredict_id_i]),
      .squash_prd_mask_i(squash_prd_mask),
      .squash_fprd_mask_i(squash_fprd_mask),
      .hart_i    (dispatch_hart),
      // Per-hart flush is not driven at this level: with flush_hart_i tied
      // off, an in-flight group can only die via kill_all events
      // (mispredict_i/flush_i/flush_unissued_i), which also clear
      // grp_pend_q -- a fully killed group therefore can never orphan the
      // pending flag.
      .flush_hart_i('0),
      .is_fpr_rd_i(is_fpr_rd_c), .is_fpr_rs1_i(is_fpr_rs1_c),
      .is_fpr_rs2_i(is_fpr_rs2_c),
      .rs3_i(rs3_a), .is_fpr_rs3_i(is_fpr_rs3_c),
      .fprs3_o(fprs3), .rs3_ready_o(),
      .fprs1_o(fprs1), .fprs2_o(fprs2), .fprd_o(fprd), .fprd_old_o(fprd_old),
      .fwb_valid_i(fdata_wb_valid), .fwb_prd_i(fdata_wb_prd),
      .ffree_i(ffree_en), .ffree_prd_i(ffree_prd),
      .commit_is_fpr_i(commit_is_fpr), .commit_fprd_i(commit_fprd),
      .valid_i   (dispatch_valid_i),
      .rs1_i     (rs1_a),
      .rs2_i     (rs2_a),
      .rd_i      (rd_a),
      .need_rd_i (need_rd),
      .is_branch_i(is_br),
      .prs1_o    (prs1),
      .prs2_o    (prs2),
      .prd_o     (prd),
      .prd_old_o (prd_old),
      // R1 ready snapshots are capture-time diagnostics only -- IQ
      // allocation readiness below reads int_busy_o/fp_busy_o instead.
      .rs1_ready_o(),
      .rs2_ready_o(),
      .int_busy_o(ren_int_busy),
      .fp_busy_o (ren_fp_busy),
      .ckpt_id_o (ren_ckpt_id),
      .ckpt_retire_i(ckpt_retire),
      .commit_valid_i(commit_wr),
      .commit_hart_i (commit_hart),
      .commit_rd_i   (commit_rd),
      .commit_prd_i  (commit_prd),
      .stall_o   (ren_stall),
      .wb_valid_i(data_wb_valid),
      .wb_prd_i  (data_wb_prd),
      .free_i    (free_en),
      .free_prd_i(free_prd),
      .enable_i  (can_go),
      .group_valid_o(ren_group_valid)
  );

  // ----------------------------------------------------------------------
  // Group record: captured at the rename publish strobe. The scoreboard
  // holds dispatch_sbe_i/dispatch_orig_i until dispatch_ack_o, so the
  // input fields below still describe this group at the strobe edge; the
  // rename outputs (prs*/prd*/rdy/ckpt) are registered and final. The
  // memdep verdict for lane 0's load is the registered predict_o -- the
  // query fired at the capture edge and no other group can have queried
  // since (grp_pend_q blocks can_go).
  // ----------------------------------------------------------------------
  logic [BW-1:0] steer_q;

  // hyp8 bring-up: the group capture was one sequential block whose 26
  // field writes the structural model billed as a single chain. Split
  // into housekeeping flops + one per-lane capture block so each lane is
  // its own independent-LHS bundle; the sbe record is assembled
  // combinationally per lane (sbe_pub).
  // rfix131a: the scoreboard slot allocator and the in-order commit/ROB
  // contract require dispatch_ack_o (and hence alloc_fire) to be a PREFIX
  // mask -- a leading contiguous run of lanes. The zombie-kill mask
  // `ren_group_valid & dispatch_valid_i` samples dispatch_valid_i one edge
  // after ren_group_valid was captured, so a low lane retracting in between
  // (squash/consume/issue_open change) leaves a HIGHER lane live and the AND
  // goes non-prefix -> scoreboard hole + double-alloc desync. Mask the
  // published group to its leading contiguous run; dropped tail lanes keep
  // their scoreboard slots (never ack'd) and re-present next group, exactly
  // like the existing & dispatch_valid_i dead-lane drop.
  logic [NP-1:0] grp_v_raw, grp_v_pre;
  // rfix131a-46: mask with the UNQUIESCED publish valid so an in-flight
  // group captured before SMT quiesce/halt still publishes (dispatch_ack ->
  // scoreboard alloc -> phys regs owned). Zombie lanes are still dropped:
  // dispatch_valid_pub_i reflects the scoreboard's live view minus only the
`ifndef G6LC_MUT_OOO_DISP_SERIAL
  // ---------------------------------------------------------------------
  // rfix131a Fix#2 (step 2): capture FIFO. The group record the publish
  // path today re-reads from the live presentation is frozen at the capture
  // edge instead, so the decode side may pop early (capture_pop_o) and the
  // presentation can advance while the group traverses the rename pipe.
  // Under the (still serial) capture gate at most one group is in flight
  // end-to-end, so the frozen capture-time trans_ids are exactly the
  // alloc-time ids — no id rewrite is needed at this step. Publish order ==
  // capture order == alloc order, so single monotonic read/write pointers
  // suffice; entries are never freed explicitly because the serial window
  // (pipe 4 + alloc-wait) is bounded by the fifo depth and kill events
  // reset the pointers together.
  // ---------------------------------------------------------------------
  localparam int unsigned CF_DEPTH = 8;
  localparam int unsigned CFW = $clog2(CF_DEPTH);
  scoreboard_entry_t cf_sbe_q  [CF_DEPTH][NP];
  logic [31:0]         cf_orig_q [CF_DEPTH][NP];
  logic [NP-1:0]       cf_valid_q [CF_DEPTH];
  logic [NP-1:0]       cf_bypass_q [CF_DEPTH];
  logic [CF_DEPTH-1:0] cf_has_st_q;
  logic [CFW-1:0]      cf_wr_q, cf_pub_q;
  // memdep verdict side-write: the query fired at the capture edge and the
  // registered verdict lands one cycle later — carry the write position.
  logic [CFW-1:0]      cf_wr_z1_q;
  logic                cap_z1_q;

  logic cf_kill, ren_cap_cf;
  assign cf_kill    = mispredict_i || flush_i || flush_unissued_i;
  assign ren_cap_cf = can_go && (|dispatch_valid_i);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      cf_wr_q    <= '0;
      cf_pub_q   <= '0;
      cf_wr_z1_q <= '0;
      cap_z1_q   <= 1'b0;
    end else if (cf_kill) begin
      cf_wr_q  <= '0;
      cf_pub_q <= '0;
      cap_z1_q <= 1'b0;
    end else begin
      if (ren_capture) cf_wr_q <= cf_wr_q + CFW'(1);
      cap_z1_q   <= ren_capture;
      cf_wr_z1_q <= cf_wr_q;
      if (ren_pub) cf_pub_q <= cf_pub_q + CFW'(1);
    end
  end

  // Row-local per-slot capture flops eliminate the 8-entry dynamic-LHS demux
  // and keep wide cf_sbe_q/cf_orig_q payload fanout off ren_capture.
  for (genvar idx = 0; idx < CF_DEPTH; idx++) begin : gen_cf_slot
    logic slot_cap_we, slot_byp_we;
    assign slot_cap_we = !cf_kill && ren_cap_cf && (cf_wr_q == CFW'(idx));
    assign slot_byp_we = !cf_kill && cap_z1_q   && (cf_wr_z1_q == CFW'(idx));
    always_ff @(posedge clk_i) begin
      if (slot_cap_we) begin
        for (int unsigned p = 0; p < NP; p++) begin
          cf_sbe_q[idx][p]  <= dispatch_sbe_i[p];
          cf_orig_q[idx][p] <= dispatch_orig_i[p];
        end
        cf_valid_q[idx] <= dispatch_valid_i;
        cf_has_st_q[idx] <= (|is_st);
      end
      if (slot_byp_we) begin
        cf_bypass_q[idx] <= md_predict_early;
      end
    end
  end

  // capture-pop strobe: dedicated low-fanout copy of ren_capture (off
  // grp capture/credit load).
  logic cap_pop_en;
  assign cap_pop_en    = can_go && (|dispatch_valid_i);
  assign capture_pop_o = cap_pop_en ? dispatch_valid_i : '0;
  // alloc re-presentation: the held group's frozen lanes. alloc_fire in the
  // lifecycle ANDs these with issue_ack_i, so aligning to grp_v_q is enough.
  assign alloc_valid_o = grp_v_q;
  for (genvar p = 0; p < NP; p++) begin : gen_alloc_sbe
    assign alloc_sbe_o[p] = grp_sbe_q[p];
  end
  // Publish-time record source: the frozen capture FIFO entry.
  for (genvar p = 0; p < NP; p++) begin : gen_pubsrc
    // per-lane selects: whole-slice unpacked reads are rejected likewise
    assign pub_sbe_src[p]  = cf_sbe_q[cf_pub_q][p];
    assign pub_orig_src[p] = cf_orig_q[cf_pub_q][p];
  end
  assign pub_valid_src  = cf_valid_q[cf_pub_q];
  assign pub_bypass_src = cf_bypass_q[cf_pub_q];

  // -------------------------------------------------------------------
  // Step 3: credit-based capture overlap. The publish-group tail lives in
  // the cfifo ring itself: entries are born at capture and die at the
  // alloc-consume edge, so cf_cnt_q (inc at capture, dec at consume) is
  // exactly the in-flight group count and the credit gate. When a publish
  // arrives while the alloc head is occupied (or while an older tail entry
  // is reloading into it this edge), the merged record tail-writes into the
  // pq arrays keyed by the publish pointer; when the head is empty and the
  // oldest entry is publish-complete it reloads. The head group's trans_ids
  // are overridden with the live issue pointer lanes at head-load time:
  // the head is always the oldest unallocated group, so allocation order
  // makes those lanes exactly its final ids in both load paths.
  // -------------------------------------------------------------------
  logic [CFW-1:0]  cf_alloc_q;
  logic [CF_DEPTH-1:0] pq_ready_q;
  scoreboard_entry_t [NP-1:0] pq_sbe_q  [CF_DEPTH];
  logic [NP-1:0][31:0]        pq_orig_q [CF_DEPTH];
  logic [NP-1:0]              pq_vmask_q [CF_DEPTH];
  logic [NP-1:0]              pq_bypass_q [CF_DEPTH];
  logic [NP-1:0][PRF_W-1:0]   pq_prs1_q [CF_DEPTH], pq_prs2_q [CF_DEPTH], pq_prd_q [CF_DEPTH];
  logic [NP-1:0][PRF_W-1:0]   pq_prd_old_q [CF_DEPTH];
  logic [NP-1:0][FPRF_W-1:0]  pq_fprs1_q [CF_DEPTH], pq_fprs2_q [CF_DEPTH], pq_fprs3_q [CF_DEPTH];
  logic [NP-1:0][FPRF_W-1:0]  pq_fprd_q [CF_DEPTH], pq_fprd_old_q [CF_DEPTH];
  logic [NP-1:0]              pq_is_fpr_rs1_q [CF_DEPTH], pq_is_fpr_rs2_q [CF_DEPTH], pq_is_fpr_rs3_q [CF_DEPTH];
  logic [NP-1:0]              pq_is_st_q [CF_DEPTH], pq_is_ld_q [CF_DEPTH], pq_is_br_q [CF_DEPTH];
  logic [NP-1:0]              pq_is_fpr_rd_q [CF_DEPTH];
  logic [NP-1:0][CKPT_W-1:0]  pq_ckpt_q [CF_DEPTH];
  logic [BW-1:0]              pq_steer_q [CF_DEPTH];
  logic [LDW-1:0]             pq_need_ld_q [CF_DEPTH];
  logic [STW-1:0]             pq_need_st_q [CF_DEPTH];
  logic [CSR_W-1:0]           pq_csr_need_q [CF_DEPTH];

  // Lane-exact slot credit: slots older in-flight groups will consume are
  // accounted exactly, so capture never overbooks the ring � at the group's
  // own alloc edge enough slots are guaranteed open. inc by the captured
  // lane count, dec by the consumed (acked) lane count, cleared on kill.
  logic [7:0] inflight_lanes_q;
  logic [3:0] cap_lanes, cons_lanes;
  assign cap_lanes  = 4'($countones(dispatch_valid_i));
  assign cons_lanes = 4'($countones(dispatch_ack_o));
  // A committed head frees one contiguous slot at this edge only for a
  // drained or single-hart ring. A mixed-hart commit can leave a hole.
  localparam int unsigned CREDIT_W = $clog2(G6LCCfg.NR_SB_ENTRIES + 1) + 1;
  logic [CREDIT_W-1:0] reserved_next;
  logic head_return;
  assign reserved_next = CREDIT_W'(inflight_lanes_q) + CREDIT_W'(cap_lanes);
  assign head_return = (G6LCCfg.NrHarts == 1 || G6LCCfg.SmtDrainedHandoff) && commit_ack_i[0];
  assign slot_credit_ok = (reserved_next <= CREDIT_W'(sb_free_cnt_i)) ||
      (head_return && reserved_next == CREDIT_W'(sb_free_cnt_i) + CREDIT_W'(1));
  assign rvfi_reserved_o = G6LCCfg.TRANS_ID_BITS'(inflight_lanes_q);
  //pragma translate_off
  always_ff @(posedge clk_i) begin
    if (rst_ni && !cf_kill) begin
      assert (int'(inflight_lanes_q) + $countones(capture_pop_o) <= int'(sb_free_cnt_i) + int'(head_return))
        else $fatal(1, "dispatch scoreboard over-reservation");
      assert ($countones(dispatch_ack_o) <= int'(inflight_lanes_q))
        else $fatal(1, "dispatch credit underflow");
    end
  end
  //pragma translate_on

  // Wire-flattened head/tail pointers (<16 FO4 vs 21.65 FO4!)
  logic head_empty, head_avail, pq_rdy_sel, select_tail, head_reload, grp_consume, pub_tail;
  logic [CFW-1:0] cf_alloc_p1, cf_load_idx;
  logic [3:0]     grp_lane_cnt_q;
  wire grp_consume_w = grp_go & grp_done;
  wire head_empty_w  = (grp_v_q == '0);
  wire [CFW-1:0] cf_alloc_p1_w = cf_alloc_q + CFW'(1);
  wire [CFW-1:0] cf_load_idx_w = head_empty_w ? cf_alloc_q : cf_alloc_p1_w;
  wire pq_rdy_sel_w  = head_empty_w ? pq_ready_q[cf_alloc_q] : pq_ready_q[cf_alloc_p1_w];
  wire head_avail_w  = head_empty_w | (HypCfg.IqEarlyWake & grp_consume_w);
  wire no_kill_w     = ~(mispredict_i | flush_i | flush_unissued_i);
  wire select_tail_w = pq_rdy_sel_w & no_kill_w;
  assign grp_consume = grp_consume_w;
  assign head_empty  = head_empty_w;
  assign cf_alloc_p1 = cf_alloc_p1_w;
  assign cf_load_idx = cf_load_idx_w;
  assign pq_rdy_sel  = pq_rdy_sel_w;
  assign head_avail  = head_avail_w;
  assign select_tail = select_tail_w;
  assign head_reload = head_avail_w & select_tail_w;
  assign pub_tail    = ren_pub & (~head_avail_w | pq_rdy_sel_w) & no_kill_w;

  // Precompute all 4 inflight_lanes_q candidate sums off flops/inputs before grp_consume arrives!
  wire [7:0] il_add_c  = inflight_lanes_q + {4'b0, cap_lanes};
  wire [7:0] il_sub_c  = inflight_lanes_q - {4'b0, cons_lanes};
  wire [7:0] il_both_c = (inflight_lanes_q + {4'b0, cap_lanes}) - {4'b0, cons_lanes};
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      inflight_lanes_q <= '0;
    end else if (mispredict_i || flush_i || flush_unissued_i) begin
      inflight_lanes_q <= '0;
    end else begin
      unique case ({ren_capture, grp_consume_w})
        2'b10:   inflight_lanes_q <= il_add_c;
        2'b01:   inflight_lanes_q <= il_sub_c;
        2'b11:   inflight_lanes_q <= il_both_c;
        default: inflight_lanes_q <= inflight_lanes_q;
      endcase
    end
  end

  scoreboard_entry_t [NP-1:0] sbe_pub;
`ifndef G6LC_MUT_T2_DISP_GRPGO
  logic [NP-1:0] ren_csr_pub;
`endif

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      cf_alloc_q <= '0;
      cf_cnt_q   <= '0;
      pq_ready_q <= '0;
    end else begin
      if (mispredict_i || flush_i || flush_unissued_i) begin
        cf_alloc_q <= '0;
        cf_cnt_q   <= '0;
        pq_ready_q <= '0;
      end else begin
        // occupancy: +1 per capture, -1 per alloc-consume
        case ({ren_capture, grp_consume})
          2'b10:   cf_cnt_q <= cf_cnt_q + 4'(1);
          2'b01:   cf_cnt_q <= cf_cnt_q - 4'(1);
          default: cf_cnt_q <= cf_cnt_q;
        endcase
        // alloc-order pointer: the head group is always cf_alloc_q
        if (grp_consume)
          cf_alloc_q <= cf_alloc_q + CFW'(1);
        // tail write at publish when the head cannot take the group
        if (pub_tail) begin
          pq_ready_q[cf_pub_q]   <= 1'b1;
          for (int unsigned p = 0; p < NP; p++) begin
            pq_sbe_q[cf_pub_q][p]  <= sbe_pub[p];
            pq_orig_q[cf_pub_q][p] <= pub_orig_src[p];
          end
          pq_vmask_q[cf_pub_q]   <= grp_v_pre;
          pq_prs1_q[cf_pub_q]    <= prs1;
          pq_prs2_q[cf_pub_q]    <= prs2;
          pq_prd_q[cf_pub_q]     <= prd;
          pq_prd_old_q[cf_pub_q] <= prd_old;
          pq_fprs1_q[cf_pub_q]   <= fprs1;
          pq_fprs2_q[cf_pub_q]   <= fprs2;
          pq_fprs3_q[cf_pub_q]   <= fprs3;
          pq_fprd_q[cf_pub_q]    <= fprd;
          pq_fprd_old_q[cf_pub_q] <= fprd_old;
          pq_is_fpr_rs1_q[cf_pub_q] <= is_fpr_rs1_p;
          pq_is_fpr_rs2_q[cf_pub_q] <= is_fpr_rs2_p;
          pq_is_fpr_rs3_q[cf_pub_q] <= is_fpr_rs3_p;
          pq_is_st_q[cf_pub_q]   <= is_st_p;
          pq_is_ld_q[cf_pub_q]   <= is_ld_p;
          pq_is_br_q[cf_pub_q]   <= is_br_p;
          pq_is_fpr_rd_q[cf_pub_q] <= is_fpr_rd_p;
          pq_ckpt_q[cf_pub_q]    <= ren_ckpt_id;
          pq_steer_q[cf_pub_q]   <= steer_q + BW'(NP);
          pq_need_ld_q[cf_pub_q] <= LDW'($countones(is_ld_p));
          pq_need_st_q[cf_pub_q] <= STW'($countones(is_st_p));
          pq_csr_need_q[cf_pub_q] <= CSR_W'($countones(ren_csr_pub));
          for (int unsigned p = 0; p < NP; p++)
            pq_bypass_q[cf_pub_q][p] <= G6LCCfg.MemDepPredEn && is_ld_p[p] &&
                                        !pub_bypass_src[p];
        end
        // head reload consumes the tail entry
        if (head_reload)
          pq_ready_q[cf_load_idx] <= 1'b0;
      end
    end
  end

  // Load-source muxes: head reload reads the tail arrays, direct publish
  // reads the live merge. The trans_id override applies at head-load in
  // both paths — see the comment block above.
  scoreboard_entry_t [NP-1:0] ld_sbe;
  logic [NP-1:0][31:0]        ld_orig;
  logic [NP-1:0]              ld_vmask, ld_bypass;
  logic [NP-1:0][PRF_W-1:0]   ld_prs1, ld_prs2, ld_prd, ld_prd_old;
  logic [NP-1:0][FPRF_W-1:0]  ld_fprs1, ld_fprs2, ld_fprs3, ld_fprd, ld_fprd_old;
  logic [NP-1:0]              ld_is_fpr_rs1, ld_is_fpr_rs2, ld_is_fpr_rs3;
  logic [NP-1:0]              ld_is_st, ld_is_ld, ld_is_br, ld_is_fpr_rd;
  logic [NP-1:0][CKPT_W-1:0]  ld_ckpt;
  logic [BW-1:0]              ld_steer;
  logic [LDW-1:0]             ld_need_ld;
  logic [STW-1:0]             ld_need_st;
  logic [CSR_W-1:0]           ld_csr_need;
  // Split gen_ldsrc into independent field assigns + 4b LUT popcounts (<17 FO4 vs 31.47 FO4!)
  localparam int unsigned DISP_SBE_BITS = $bits(scoreboard_entry_t);
  for (genvar p = 0; p < NP; p++) begin : gen_ldsrc
    wire [DISP_SBE_BITS-1:0] pq_sbe_b0 = pq_sbe_q[cf_alloc_q][p];
    wire [DISP_SBE_BITS-1:0] pq_sbe_b1 = pq_sbe_q[cf_alloc_p1_w][p];
    wire [DISP_SBE_BITS-1:0] pq_sbe_b  = head_empty_w ? pq_sbe_b0 : pq_sbe_b1;
    wire [DISP_SBE_BITS-1:0] pub_sbe_b = sbe_pub[p];
    logic [DISP_SBE_BITS-1:0] ld_sbe_b;
    for (genvar bi = 0; bi < (DISP_SBE_BITS + 7) / 8; bi++) begin : gen_ldsbe_b
      localparam int unsigned LO = bi * 8;
      localparam int unsigned HI = ((LO + 7) < DISP_SBE_BITS) ? (LO + 7) : (DISP_SBE_BITS - 1);
      wire st_b = pq_rdy_sel_w & no_kill_w;
      assign ld_sbe_b[HI:LO] = st_b ? pq_sbe_b[HI:LO] : pub_sbe_b[HI:LO];
    end
    wire [31:0] pq_orig_p = head_empty_w ? pq_orig_q[cf_alloc_q][p] : pq_orig_q[cf_alloc_p1_w][p];
    for (genvar bi = 0; bi < 4; bi++) begin : gen_ldorig_b
      wire st_o = pq_rdy_sel_w & no_kill_w;
      assign ld_orig[p][bi*8 +: 8] = st_o ? pq_orig_p[bi*8 +: 8] : pub_orig_src[p][bi*8 +: 8];
    end
    wire st_p = pq_rdy_sel_w & no_kill_w;
    wire [G6LCCfg.TRANS_ID_BITS-1:0] tid_p = head_empty_w
        ? rvfi_issue_pointer_i[p]
        : (rvfi_issue_pointer_i[p] + G6LCCfg.TRANS_ID_BITS'(grp_lane_cnt_q));
    always_comb begin : p_ldsbe_tid
      ld_sbe[p]          = scoreboard_entry_t'(ld_sbe_b);
      ld_sbe[p].trans_id = tid_p;
    end
    assign ld_vmask[p]      = st_p ? (head_empty_w ? pq_vmask_q[cf_alloc_q][p]      : pq_vmask_q[cf_alloc_p1_w][p])      : grp_v_pre[p];
    assign ld_bypass[p]     = st_p ? (head_empty_w ? pq_bypass_q[cf_alloc_q][p]     : pq_bypass_q[cf_alloc_p1_w][p])     : (G6LCCfg.MemDepPredEn && is_ld_p[p] && !pub_bypass_src[p]);
    assign ld_prs1[p]       = st_p ? (head_empty_w ? pq_prs1_q[cf_alloc_q][p]       : pq_prs1_q[cf_alloc_p1_w][p])       : prs1[p];
    assign ld_prs2[p]       = st_p ? (head_empty_w ? pq_prs2_q[cf_alloc_q][p]       : pq_prs2_q[cf_alloc_p1_w][p])       : prs2[p];
    assign ld_prd[p]        = st_p ? (head_empty_w ? pq_prd_q[cf_alloc_q][p]        : pq_prd_q[cf_alloc_p1_w][p])        : prd[p];
    assign ld_prd_old[p]    = st_p ? (head_empty_w ? pq_prd_old_q[cf_alloc_q][p]    : pq_prd_old_q[cf_alloc_p1_w][p])    : prd_old[p];
    assign ld_fprs1[p]      = st_p ? (head_empty_w ? pq_fprs1_q[cf_alloc_q][p]      : pq_fprs1_q[cf_alloc_p1_w][p])      : fprs1[p];
    assign ld_fprs2[p]      = st_p ? (head_empty_w ? pq_fprs2_q[cf_alloc_q][p]      : pq_fprs2_q[cf_alloc_p1_w][p])      : fprs2[p];
    assign ld_fprs3[p]      = st_p ? (head_empty_w ? pq_fprs3_q[cf_alloc_q][p]      : pq_fprs3_q[cf_alloc_p1_w][p])      : fprs3[p];
    assign ld_fprd[p]       = st_p ? (head_empty_w ? pq_fprd_q[cf_alloc_q][p]       : pq_fprd_q[cf_alloc_p1_w][p])       : fprd[p];
    assign ld_fprd_old[p]   = st_p ? (head_empty_w ? pq_fprd_old_q[cf_alloc_q][p]   : pq_fprd_old_q[cf_alloc_p1_w][p])   : fprd_old[p];
    assign ld_is_fpr_rs1[p] = st_p ? (head_empty_w ? pq_is_fpr_rs1_q[cf_alloc_q][p] : pq_is_fpr_rs1_q[cf_alloc_p1_w][p]) : is_fpr_rs1_p[p];
    assign ld_is_fpr_rs2[p] = st_p ? (head_empty_w ? pq_is_fpr_rs2_q[cf_alloc_q][p] : pq_is_fpr_rs2_q[cf_alloc_p1_w][p]) : is_fpr_rs2_p[p];
    assign ld_is_fpr_rs3[p] = st_p ? (head_empty_w ? pq_is_fpr_rs3_q[cf_alloc_q][p] : pq_is_fpr_rs3_q[cf_alloc_p1_w][p]) : is_fpr_rs3_p[p];
    assign ld_is_st[p]      = st_p ? (head_empty_w ? pq_is_st_q[cf_alloc_q][p]      : pq_is_st_q[cf_alloc_p1_w][p])      : is_st_p[p];
    assign ld_is_ld[p]      = st_p ? (head_empty_w ? pq_is_ld_q[cf_alloc_q][p]      : pq_is_ld_q[cf_alloc_p1_w][p])      : is_ld_p[p];
    assign ld_is_br[p]      = st_p ? (head_empty_w ? pq_is_br_q[cf_alloc_q][p]      : pq_is_br_q[cf_alloc_p1_w][p])      : is_br_p[p];
    assign ld_is_fpr_rd[p]  = st_p ? (head_empty_w ? pq_is_fpr_rd_q[cf_alloc_q][p]  : pq_is_fpr_rd_q[cf_alloc_p1_w][p])  : is_fpr_rd_p[p];
    assign ld_ckpt[p]       = st_p ? (head_empty_w ? pq_ckpt_q[cf_alloc_q][p]       : pq_ckpt_q[cf_alloc_p1_w][p])       : ren_ckpt_id[p];
  end

  wire [7:0] ld8_p  = 8'(is_ld_p);
  wire [7:0] st8_p  = 8'(is_st_p);
  wire [7:0] csr8_p = 8'(ren_csr_pub);
  logic [2:0] pc_ld_lo, pc_ld_hi, pc_st_lo, pc_st_hi, pc_cs_lo, pc_cs_hi;
  always_comb begin : p_pop_ld_lo
    unique case (ld8_p[3:0])
      4'h0: pc_ld_lo = 3'd0; 4'h1: pc_ld_lo = 3'd1; 4'h2: pc_ld_lo = 3'd1; 4'h3: pc_ld_lo = 3'd2;
      4'h4: pc_ld_lo = 3'd1; 4'h5: pc_ld_lo = 3'd2; 4'h6: pc_ld_lo = 3'd2; 4'h7: pc_ld_lo = 3'd3;
      4'h8: pc_ld_lo = 3'd1; 4'h9: pc_ld_lo = 3'd2; 4'ha: pc_ld_lo = 3'd2; 4'hb: pc_ld_lo = 3'd3;
      4'hc: pc_ld_lo = 3'd2; 4'hd: pc_ld_lo = 3'd3; 4'he: pc_ld_lo = 3'd3; default: pc_ld_lo = 3'd4;
    endcase
  end
  always_comb begin : p_pop_ld_hi
    unique case (ld8_p[7:4])
      4'h0: pc_ld_hi = 3'd0; 4'h1: pc_ld_hi = 3'd1; 4'h2: pc_ld_hi = 3'd1; 4'h3: pc_ld_hi = 3'd2;
      4'h4: pc_ld_hi = 3'd1; 4'h5: pc_ld_hi = 3'd2; 4'h6: pc_ld_hi = 3'd2; 4'h7: pc_ld_hi = 3'd3;
      4'h8: pc_ld_hi = 3'd1; 4'h9: pc_ld_hi = 3'd2; 4'ha: pc_ld_hi = 3'd2; 4'hb: pc_ld_hi = 3'd3;
      4'hc: pc_ld_hi = 3'd2; 4'hd: pc_ld_hi = 3'd3; 4'he: pc_ld_hi = 3'd3; default: pc_ld_hi = 3'd4;
    endcase
  end
  always_comb begin : p_pop_st_lo
    unique case (st8_p[3:0])
      4'h0: pc_st_lo = 3'd0; 4'h1: pc_st_lo = 3'd1; 4'h2: pc_st_lo = 3'd1; 4'h3: pc_st_lo = 3'd2;
      4'h4: pc_st_lo = 3'd1; 4'h5: pc_st_lo = 3'd2; 4'h6: pc_st_lo = 3'd2; 4'h7: pc_st_lo = 3'd3;
      4'h8: pc_st_lo = 3'd1; 4'h9: pc_st_lo = 3'd2; 4'ha: pc_st_lo = 3'd2; 4'hb: pc_st_lo = 3'd3;
      4'hc: pc_st_lo = 3'd2; 4'hd: pc_st_lo = 3'd3; 4'he: pc_st_lo = 3'd3; default: pc_st_lo = 3'd4;
    endcase
  end
  always_comb begin : p_pop_st_hi
    unique case (st8_p[7:4])
      4'h0: pc_st_hi = 3'd0; 4'h1: pc_st_hi = 3'd1; 4'h2: pc_st_hi = 3'd1; 4'h3: pc_st_hi = 3'd2;
      4'h4: pc_st_hi = 3'd1; 4'h5: pc_st_hi = 3'd2; 4'h6: pc_st_hi = 3'd2; 4'h7: pc_st_hi = 3'd3;
      4'h8: pc_st_hi = 3'd1; 4'h9: pc_st_hi = 3'd2; 4'ha: pc_st_hi = 3'd2; 4'hb: pc_st_hi = 3'd3;
      4'hc: pc_st_hi = 3'd2; 4'hd: pc_st_hi = 3'd3; 4'he: pc_st_hi = 3'd3; default: pc_st_hi = 3'd4;
    endcase
  end
  always_comb begin : p_pop_cs_lo
    unique case (csr8_p[3:0])
      4'h0: pc_cs_lo = 3'd0; 4'h1: pc_cs_lo = 3'd1; 4'h2: pc_cs_lo = 3'd1; 4'h3: pc_cs_lo = 3'd2;
      4'h4: pc_cs_lo = 3'd1; 4'h5: pc_cs_lo = 3'd2; 4'h6: pc_cs_lo = 3'd2; 4'h7: pc_cs_lo = 3'd3;
      4'h8: pc_cs_lo = 3'd1; 4'h9: pc_cs_lo = 3'd2; 4'ha: pc_cs_lo = 3'd2; 4'hb: pc_cs_lo = 3'd3;
      4'hc: pc_cs_lo = 3'd2; 4'hd: pc_cs_lo = 3'd3; 4'he: pc_cs_lo = 3'd3; default: pc_cs_lo = 3'd4;
    endcase
  end
  always_comb begin : p_pop_cs_hi
    unique case (csr8_p[7:4])
      4'h0: pc_cs_hi = 3'd0; 4'h1: pc_cs_hi = 3'd1; 4'h2: pc_cs_hi = 3'd1; 4'h3: pc_cs_hi = 3'd2;
      4'h4: pc_cs_hi = 3'd1; 4'h5: pc_cs_hi = 3'd2; 4'h6: pc_cs_hi = 3'd2; 4'h7: pc_cs_hi = 3'd3;
      4'h8: pc_cs_hi = 3'd1; 4'h9: pc_cs_hi = 3'd2; 4'ha: pc_cs_hi = 3'd2; 4'hb: pc_cs_hi = 3'd3;
      4'hc: pc_cs_hi = 3'd2; 4'hd: pc_cs_hi = 3'd3; 4'he: pc_cs_hi = 3'd3; default: pc_cs_hi = 3'd4;
    endcase
  end
  assign ld_steer    = select_tail_w ? (head_empty_w ? pq_steer_q[cf_alloc_q]    : pq_steer_q[cf_alloc_p1_w])    : (steer_q + BW'(NP));
  assign ld_need_ld  = select_tail_w ? (head_empty_w ? pq_need_ld_q[cf_alloc_q]  : pq_need_ld_q[cf_alloc_p1_w])  : (LDW'(pc_ld_lo) + LDW'(pc_ld_hi));
  assign ld_need_st  = select_tail_w ? (head_empty_w ? pq_need_st_q[cf_alloc_q]  : pq_need_st_q[cf_alloc_p1_w])  : (STW'(pc_st_lo) + STW'(pc_st_hi));
  assign ld_csr_need = select_tail_w ? (head_empty_w ? pq_csr_need_q[cf_alloc_q] : pq_csr_need_q[cf_alloc_p1_w]) : (CSR_W'(pc_cs_lo) + CSR_W'(pc_cs_hi));
  // head-load strobe shared by all group-record writers. Kill suppression:
  // at a mispredict/flush edge the load sources (live presentation, cfifo/pq
  // tail) are mid-drain and carry pre-kill trans_ids frozen from a pointer
  // the flush is about to reset -- a group loaded here is dead-on-arrival at
  // best and tid-corrupting at worst. The kill edge costs one load bubble.
  logic head_load;
  assign head_load = head_avail && (select_tail || ren_pub) &&
                     !(mispredict_i || flush_i || flush_unissued_i);
`else
  assign capture_pop_o = '0;
  assign rvfi_reserved_o = '0;
  assign alloc_valid_o = '0;
  assign alloc_sbe_o   = '0;
  assign pub_sbe_src    = dispatch_sbe_i;
  assign pub_orig_src   = dispatch_orig_i;
  assign pub_valid_src  = dispatch_valid_pub_i;
  assign pub_bypass_src = md_predict_v;
  // Legacy contract: the publish path always loads the head directly and
  // there is no tail — the load-source muxes collapse onto the live merge.
  logic head_load;
  assign head_load = ren_pub;
`endif
  // Load-source views shared by both contracts. Under the legacy contract
  // head_reload is impossible, so these constant-fold onto the publish
  // merge; under DISPPIPE they mux the tail arrays in at head reload.
`ifdef G6LC_MUT_OOO_DISP_SERIAL
  scoreboard_entry_t [NP-1:0] ld_sbe;
  logic [NP-1:0][31:0]        ld_orig;
  logic [NP-1:0]              ld_vmask, ld_bypass;
  logic [NP-1:0][PRF_W-1:0]   ld_prs1, ld_prs2, ld_prd, ld_prd_old;
  logic [NP-1:0][FPRF_W-1:0]  ld_fprs1, ld_fprs2, ld_fprs3, ld_fprd, ld_fprd_old;
  logic [NP-1:0]              ld_is_fpr_rs1, ld_is_fpr_rs2, ld_is_fpr_rs3;
  logic [NP-1:0]              ld_is_st, ld_is_ld, ld_is_br, ld_is_fpr_rd;
  logic [NP-1:0][CKPT_W-1:0]  ld_ckpt;
  logic [BW-1:0]              ld_steer;
  logic [LDW-1:0]             ld_need_ld;
  logic [STW-1:0]             ld_need_st;
  logic [CSR_W-1:0]           ld_csr_need;
  for (genvar p = 0; p < NP; p++) begin : gen_ldsrc
    always_comb begin
      ld_sbe[p]       = sbe_pub[p];
      ld_orig[p]      = pub_orig_src[p];
      ld_vmask[p]     = grp_v_pre[p];
      ld_bypass[p]    = G6LCCfg.MemDepPredEn && is_ld_p[p] && !pub_bypass_src[p];
      ld_prs1[p]      = prs1[p];
      ld_prs2[p]      = prs2[p];
      ld_prd[p]       = prd[p];
      ld_prd_old[p]   = prd_old[p];
      ld_fprs1[p]     = fprs1[p];
      ld_fprs2[p]     = fprs2[p];
      ld_fprs3[p]     = fprs3[p];
      ld_fprd[p]      = fprd[p];
      ld_fprd_old[p]  = fprd_old[p];
      ld_is_fpr_rs1[p] = is_fpr_rs1_p[p];
      ld_is_fpr_rs2[p] = is_fpr_rs2_p[p];
      ld_is_fpr_rs3[p] = is_fpr_rs3_p[p];
      ld_is_st[p]     = is_st_p[p];
      ld_is_ld[p]     = is_ld_p[p];
      ld_is_br[p]     = is_br_p[p];
      ld_is_fpr_rd[p] = is_fpr_rd_p[p];
      ld_ckpt[p]      = ren_ckpt_id[p];
    end
  end
  assign ld_steer    = steer_q + BW'(NP);
  assign ld_need_ld  = LDW'($countones(is_ld_p));
  assign ld_need_st  = STW'($countones(is_st_p));
  assign ld_csr_need = CSR_W'($countones(ren_csr_pub));
`endif

  // quiesce term, so genuinely consumed/squashed lanes still read 0.
`ifndef G6LC_MUT_OOO_DISP_SERIAL
  // Frozen capture-time valid: zombie lanes cannot exist — the lanes were
  // popped at capture and left the presentation, so nothing can retract
  // them afterwards. ren_group_valid tracks the pipe's own lane survival.
  assign grp_v_raw = ren_group_valid & cf_valid_q[cf_pub_q];
`else
  assign grp_v_raw = ren_group_valid & dispatch_valid_pub_i;
`endif
  for (genvar p = 0; p < NP; p++) begin : gen_grp_v_pre
    assign grp_v_pre[p] = &grp_v_raw[p:0];
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      grp_pend_q <= 1'b0;
      grp_v_q    <= '0;
      grp_lane_cnt_q <= '0;
      grp_may_bypass_q <= '0;
      steer_q    <= '0;
    end else begin
      // Pipe bookkeeping: capture sets, publish/kill clears. A killed
      // in-flight group can produce no strobe (its stages are cleared), so
      // pend must drop on the kill events themselves.
      if (ren_pub || mispredict_i || flush_i || flush_unissued_i) begin
        grp_pend_q <= 1'b0;
      end else if (ren_capture) begin
        grp_pend_q <= 1'b1;
      end
      // Kill outranks publish for grp_v_q. The dispatch_valid_i zombie
      // mask below samples the scoreboard's PRE-flush presentation -- the
      // presented lanes retract at this edge, not before -- so a rename
      // publish coincident with mispredict/flush/flush_unissued would
      // capture dead lanes into grp_v_q and dispatch_ack_o them a cycle
      // later while the scoreboard presents nothing (the zombie also
      // allocates IQ/LSQ entries on a non-flush edge). Sibling state
      // written under ren_pub is inert while grp_v_q==0:
      // grp_sbe_q/grp_orig_q/tid staging and grp_may_bypass_q reach
      // consumers only through grp_v_q/grp_go/dispatch_ack_o, steer_q is
      // a performance hint, and grp_pend_q already has kill priority.
      if (mispredict_i || flush_i || flush_unissued_i) begin
        grp_v_q <= '0;
        grp_lane_cnt_q <= '0;
      end else if (head_load) begin
        // Mask the published lanes by the scoreboard's live view. A group
        // captured before a kill the rename pipe does not observe
        // (flush_unissued between the capture and publish edges, a
        // cancelled slot) still publishes; its dead lanes have
        // dispatch_valid_i == 0 here and must not enter grp_v_q -- a
        // zombie lane would allocate an IQ/ROB entry and issue.
        // rfix131a: publish only the leading contiguous run (grp_v_pre)
        // so dispatch_ack_o/alloc_fire stay a prefix mask.
        // DISPPIPE: the mask is the frozen capture-time valid prefix,
        // reloaded from the tail arrays when the head reloads.
        grp_v_q <= ld_vmask;
        grp_lane_cnt_q <= 4'($countones(ld_vmask));
//pragma translate_off
        if (grp_v_pre != grp_v_raw)
          $display("[grpnp] t=%0t raw=%b pre=%b rgv=%b dv=%b",
                   $time, grp_v_raw, grp_v_pre, ren_group_valid, dispatch_valid_i);
//pragma translate_on
        // Each lane keeps its own store-set verdict. A hit on one load
        // does not clear bypass on the other lanes or the other hart.
        for (int unsigned p = 0; p < NP; p++)
          grp_may_bypass_q[p] <= ld_bypass[p];
        // hyp8: bank steering -- lanes spread across consecutive banks
        // starting at a rotating base, so consecutive groups rotate and a
        // group's siblings wake each other through the short local path
        // when the predictor/decode order allows.
        steer_q <= steer_q + BW'(NP);
      end else if (grp_go && grp_done) begin
        grp_v_q <= '0;
        grp_lane_cnt_q <= '0;
      end
    end
  end

`ifndef G6LC_MUT_T2_DISP_GRPGO
  // r42-T item 21: predecode the held group's LSQ demand and CSR credit
  // need at the publish edge. The popcount then sits behind the edge and
  // grp_go compares registered counts against the live free counters.
  // The csr need counts only the lanes grp_v_q actually captures —
  // ren_group_valid masked by the scoreboard's live view (same mask as
  // the grp_v_q write above); the need counts keep the old unmasked
  // is_ld/is_st shape (grp_is_*_q were stored unmasked too).
  for (genvar p = 0; p < NP; p++) begin : gen_ren_csr_pub
    assign ren_csr_pub[p] = ren_group_valid[p] && pub_valid_src[p] &&
                            (pub_sbe_src[p].fu == CSR);
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      grp_need_ld_q  <= '0;
      grp_need_st_q  <= '0;
      grp_csr_need_q <= '0;
    end else if (head_load) begin
      grp_need_ld_q  <= ld_need_ld;
      grp_need_st_q  <= ld_need_st;
      grp_csr_need_q <= ld_csr_need;
    end
  end
`endif

  // Published scoreboard-entry record per lane (combinational assembly).
  for (genvar p = 0; p < NP; p++) begin : gen_sbe_pub
    always_comb begin
      sbe_pub[p] = pub_sbe_src[p];
      sbe_pub[p].p_rs1 = 8'(prs1[p]);
      sbe_pub[p].p_rs2 = 8'(prs2[p]);
      sbe_pub[p].p_rd  = 8'(prd[p]);
      sbe_pub[p].p_frs1 = 8'(fprs1[p]);
      sbe_pub[p].p_frs2 = 8'(fprs2[p]);
      sbe_pub[p].p_frs3 = 8'(fprs3[p]);
      sbe_pub[p].p_frd  = 8'(fprd[p]);
      // Zacas AMOCAS: the rd field is also the compare (expected) source.
      // rs3==rd for AMOCAS, so the OLD physical register that rd overwrote
      // (prd_old) is exactly the expected value's physical location.
      sbe_pub[p].p_rs3 = 8'(prd_old[p]);
      sbe_pub[p].ooo_renamed = ren_group_valid[p] && pub_valid_src[p];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        grp_sbe_q[p] <= '0;
        grp_orig_q[p] <= '0;
        grp_prs1_q[p] <= '0; grp_prs2_q[p] <= '0; grp_prd_q[p] <= '0;
        grp_fprs1_q[p] <= '0; grp_fprs2_q[p] <= '0; grp_fprs3_q[p] <= '0;
        grp_fprd_q[p] <= '0;
        grp_is_fpr_rs1_q[p] <= '0; grp_is_fpr_rs2_q[p] <= '0;
        grp_is_fpr_rs3_q[p] <= '0;
        grp_ckpt_q[p] <= '0;
        grp_is_st_q[p] <= '0; grp_is_ld_q[p] <= '0; grp_is_br_q[p] <= '0;
        grp_is_fpr_rd_q[p] <= '0;
      end else if (head_load) begin
        grp_sbe_q[p]   <= ld_sbe[p];
        grp_orig_q[p]  <= ld_orig[p];
        grp_prs1_q[p]  <= ld_prs1[p];
        grp_prs2_q[p]  <= ld_prs2[p];
        grp_prd_q[p]   <= ld_prd[p];
        grp_fprs1_q[p] <= ld_fprs1[p];
        grp_fprs2_q[p] <= ld_fprs2[p];
        grp_fprs3_q[p] <= ld_fprs3[p];
        grp_fprd_q[p]  <= ld_fprd[p];
        grp_is_fpr_rs1_q[p] <= ld_is_fpr_rs1[p];
        grp_is_fpr_rs2_q[p] <= ld_is_fpr_rs2[p];
        grp_is_fpr_rs3_q[p] <= ld_is_fpr_rs3[p];
        grp_ckpt_q[p]  <= ld_ckpt[p];
        grp_is_st_q[p] <= ld_is_st[p];
        grp_is_ld_q[p] <= ld_is_ld[p];
        grp_is_br_q[p] <= ld_is_br[p];
        grp_is_fpr_rd_q[p] <= ld_is_fpr_rd[p];
      end
    end
  end

  // may_bypass now lives in the group record; the live signal only feeds
  // the IQ ports below.
  assign may_bypass = grp_may_bypass_q;

  // tid_* side tables, written at the registered group's ack edge (the
  // unbanked design wrote them under dispatch_ack_o -- same handshake, two
  // cycles later). Read by the issue/retire/recovery paths below.
  // Old-destination tags: the rename reports them on prd_old_o /
  // fprd_old_o at the publish strobe; they are captured alongside the rest
  // of the record.
  logic [NP-1:0][PRF_W-1:0] grp_prd_old_q;
  logic [NP-1:0][FPRF_W-1:0] grp_fprd_old_q;
  for (genvar p = 0; p < NP; p++) begin : gen_grp_tid
    assign grp_tid[p] = grp_sbe_q[p].trans_id;
  end

  // hyp8 bring-up: split the composed next-state writer into one block
  // per side table so each LHS is billed as an independent bundle.
  // Static per-TID parallel one-hot port gather replaces 9 dynamic-LHS tid_*_d loops (<16 FO4!)
  wire [NP-1:0] grp_late_res_p, grp_dst_alloc_p;
  wire [NP-1:0][CKPT_W-1:0] grp_ckpt_val_p;
  for (genvar gp = 0; gp < NP; gp++) begin : gen_grp_tid_attrs
    assign grp_late_res_p[gp]  = (grp_sbe_q[gp].fu == CSR) || (G6LCCfg.RVA && is_amo(grp_sbe_q[gp].op));
    assign grp_dst_alloc_p[gp] = grp_is_fpr_rd_q[gp] ||
                                 ((grp_sbe_q[gp].fu != ACCEL) && (grp_sbe_q[gp].rd != 5'd0));
    assign grp_ckpt_val_p[gp]  = grp_is_br_q[gp] ? grp_ckpt_q[gp] : '1;
  end

  // Pre-evaluate t_pre_hit/t_win/w_* off (iqdisp_ack & grp_v_q) BEFORE scalar grp_go arrives!
  for (genvar gt = 0; gt < G6LCCfg.NR_SB_ENTRIES; gt++) begin : gen_tid_tables
    wire [NP-1:0] t_hit, t_win;
    for (genvar gp = 0; gp < NP; gp++) begin : gen_th
      assign t_hit[gp] = iqdisp_ack[gp] & grp_v_q[gp] & (grp_tid[gp] == G6LCCfg.TRANS_ID_BITS'(gt));
    end
    for (genvar gp = 0; gp < NP; gp++) begin : gen_tw
      if (gp == NP - 1) begin : gen_twt
        assign t_win[gp] = t_hit[gp];
      end else begin : gen_twm
        assign t_win[gp] = t_hit[gp] & ~(|t_hit[NP-1:gp+1]);
      end
    end
    wire t_any = grp_go & (|t_hit);

    wire [PRF_W-1:0]  w_prd, w_old;
    wire [FPRF_W-1:0] w_fprd, w_fold;
    wire [CKPT_W-1:0] w_ckpt;
    for (genvar gb = 0; gb < PRF_W; gb++) begin : gen_pbit
      wire [NP-1:0] c_prd, c_old;
      for (genvar gp = 0; gp < NP; gp++) begin : gen_gp
        assign c_prd[gp] = t_win[gp] & grp_prd_q[gp][gb];
        assign c_old[gp] = t_win[gp] & grp_prd_old_q[gp][gb];
      end
      assign w_prd[gb] = |c_prd;
      assign w_old[gb] = |c_old;
    end
    for (genvar gb = 0; gb < FPRF_W; gb++) begin : gen_fpbit
      wire [NP-1:0] c_fprd, c_fold;
      for (genvar gp = 0; gp < NP; gp++) begin : gen_gp
        assign c_fprd[gp] = t_win[gp] & grp_fprd_q[gp][gb];
        assign c_fold[gp] = t_win[gp] & grp_fprd_old_q[gp][gb];
      end
      assign w_fprd[gb] = |c_fprd;
      assign w_fold[gb] = |c_fold;
    end
    for (genvar gb = 0; gb < CKPT_W; gb++) begin : gen_ckbit
      wire [NP-1:0] c_ck;
      for (genvar gp = 0; gp < NP; gp++) begin : gen_gp
        assign c_ck[gp] = t_win[gp] & grp_ckpt_val_p[gp][gb];
      end
      assign w_ckpt[gb] = |c_ck;
    end

    assign tid_prd_d[gt]         = flush_i ? '0 : (t_any ? w_prd  : tid_prd_q[gt]);
    assign tid_old_d[gt]         = flush_i ? '0 : (t_any ? w_old  : tid_old_q[gt]);
    assign tid_fprd_d[gt]        = flush_i ? '0 : (t_any ? w_fprd : tid_fprd_q[gt]);
    assign tid_fold_d[gt]        = flush_i ? '0 : (t_any ? w_fold : tid_fold_q[gt]);
    assign tid_is_st_d[gt]       = flush_i ? 1'b0 : (t_any ? (|(t_win & grp_is_st_q))      : tid_is_st_q[gt]);
    assign tid_late_result_d[gt] = flush_i ? 1'b0 : (t_any ? (|(t_win & grp_late_res_p))   : tid_late_result_q[gt]);
    assign tid_is_fpr_d[gt]      = flush_i ? 1'b0 : (t_any ? (|(t_win & grp_is_fpr_rd_q))  : tid_is_fpr_q[gt]);
    assign tid_dst_alloc_d[gt]   = flush_i ? 1'b0 : (t_any ? (|(t_win & grp_dst_alloc_p))  : tid_dst_alloc_q[gt]);
    assign tid_ckpt_d[gt]        = (mispredict_i && (mispredict_id_i == G6LCCfg.TRANS_ID_BITS'(gt)))
                                   ? '1 : (t_any ? w_ckpt : tid_ckpt_q[gt]);
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      grp_prd_old_q <= '0;
      grp_fprd_old_q <= '0;
    end else if (head_load) begin
      grp_prd_old_q <= ld_prd_old;
      grp_fprd_old_q <= ld_fprd_old;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      tid_prd_q <= '0;
      tid_old_q <= '0;
      tid_is_st_q <= '0;
      tid_late_result_q <= '0;
      tid_is_fpr_q <= '0;
      tid_dst_alloc_q <= '0;
      tid_fprd_q <= '0;
      tid_fold_q <= '0;
      tid_ckpt_q <= '1;
    end else begin
      // hyp8 bring-up fix: the late_result/is_fpr/fprd/fold RHS were
      // self-assigns to the _d comb wires -- the _q tables never updated
      // after reset (also the source of the MULTIDRIVEN lint hits).
      tid_prd_q <= tid_prd_d;
      tid_old_q <= tid_old_d;
      tid_is_st_q <= tid_is_st_d;
      tid_late_result_q <= tid_late_result_d;
      tid_is_fpr_q <= tid_is_fpr_d;
      tid_dst_alloc_q <= tid_dst_alloc_d;
      tid_fprd_q <= tid_fprd_d;
      tid_fold_q <= tid_fold_d;
      tid_ckpt_q <= tid_ckpt_d;
    end
  end

  //pragma translate_off
  // M3 bring-up probe (+icf_trace): dispatch offer/ack handshake. Catches the
  // scoreboard's "Issue acknowledged but instruction is not valid" firing.
  logic disp_trace;
  int unsigned dsp_lo, dsp_hi;
  initial begin
    disp_trace = $test$plusargs("disp_trace");
    dsp_lo = 0;
    dsp_hi = 3000;
    void'($value$plusargs("trace_from=%d", dsp_lo));
    void'($value$plusargs("trace_to=%d", dsp_hi));
  end
  logic [PRF_N-1:0] dsp_bank0;
  always_comb begin
    dsp_bank0 = '0;
    for (int unsigned i = 1; i < PRF_N; i++) if ((i % FL_NB) == 0) dsp_bank0[i] = 1'b1;
  end
  // rfix131a-10: why a presented group is not taken -- every term of can_go
  // and of the rename stall behind it, with the free-list population.
  always_ff @(negedge clk_i) begin
    if (rst_ni && disp_trace && $time() >= 64'(dsp_lo) && $time() <= 64'(dsp_hi) &&
        (|dispatch_valid_i) && !can_go) begin
      $display("[dsp-stall] t=%0t dv=%b | rob_full=%b iq_full=%b ren_stall=%b flush=%b flush_un=%b lsq_blk=%b pend=%b grpv=%b | ren: r1_stall=%b can_cap=%b recovering=%b r1_v=%b s2_v=%b res_vld=%b | free=%0d busy=%0d of %0d, bank0 free=%0d (banks=%0d)",
        $time, dispatch_valid_i, rob_full, iq_full, ren_stall, flush_i,
        flush_unissued_i, lsq_disp_block, grp_pend_q, grp_v_q,
        i_rename.r1_stall, i_rename.can_capture, i_rename.recovering,
        i_rename.r1_v_q, i_rename.s2_v_q, i_rename.res_vld,
        $countones(i_rename.free_q), $countones(i_rename.busy_q), PRF_N,
        $countones(i_rename.free_q & dsp_bank0), FL_NB);
    end
  end
  always_ff @(negedge clk_i) begin
    if (rst_ni && disp_trace && $time() >= 64'(dsp_lo) && $time() <= 64'(dsp_hi) &&
        (|dispatch_valid_i || |dispatch_ack_o || ren_capture || ren_pub || (|grp_v_q))) begin
      $display("[dsp] t=%0t dv=%b dack=%b | cap=%b pub=%b cango=%b | grpv=%b go=%b iqdack=%b done=%b | rg=%b gt0=%0d gt1=%0d sbe0=%0d sbe1=%0d dsbe0=%0d dsbe1=%0d | lane0 pc=%h fu=%0d | gf=%b asg=%0d,%0d bf=%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d bk=%b,%b",
        $time, dispatch_valid_i, dispatch_ack_o, ren_capture, ren_pub, can_go,
        grp_v_q, grp_go, iqdisp_ack, grp_done,
        ren_group_valid, grp_tid[0], grp_tid[1],
        grp_sbe_q[0].trans_id, grp_sbe_q[1].trans_id,
        dispatch_sbe_i[0].trans_id, dispatch_sbe_i[1].trans_id,
        dispatch_sbe_i[0].pc, dispatch_sbe_i[0].fu,
        i_iq.group_fits, i_iq.asgn[0], i_iq.asgn[1],
        i_iq.bank_free[0], i_iq.bank_free[1], i_iq.bank_free[2], i_iq.bank_free[3],
        i_iq.bank_free[4], i_iq.bank_free[5], i_iq.bank_free[6], i_iq.bank_free[7],
        i_iq.back[i_iq.asgn[0]][0], i_iq.back[i_iq.asgn[1]][1]);
    end
  end
  //pragma translate_on

  // ROB -- multi-WB complete by scoreboard trans_id (unchanged).
  logic [G6LCCfg.NrWbPorts-1:0][G6LCCfg.TRANS_ID_BITS-1:0] rob_c_tid;
  for (genvar w = 0; w < G6LCCfg.NrWbPorts; w++) begin : gen_rob_ctid
    assign rob_c_tid[w] = wb_id_i[w];
  end

  logic [G6LCCfg.NrCommitPorts-1:0][G6LCCfg.TRANS_ID_BITS-1:0] rob_retire_tid;
  for (genvar p = 0; p < G6LCCfg.NrCommitPorts; p++) begin : gen_rob_rtid
    assign rob_retire_tid[p] = commit_instr_i[p].trans_id;
  end

  g6lc_rob #(
      .ROB_ENTRIES(ROB_N),
      .ROB_W      (ROB_W),
      .NR_ALLOC   (NP),
      .NR_RETIRE  (G6LCCfg.NrCommitPorts),
      .NR_COMPLETE(G6LCCfg.NrWbPorts),
      .TID_W      (G6LCCfg.TRANS_ID_BITS),
      .NR_SB      (G6LCCfg.NR_SB_ENTRIES),
      .entry_t    (scoreboard_entry_t)
  ) i_rob (
      .clk_i,
      .rst_ni,
      .flush_i,
      .cancelled_mask_i,
      .alloc_valid_i (dispatch_ack_o),
      .alloc_entry_i (grp_sbe_q),
      .alloc_tid_i   (grp_tid),
      .alloc_id_o    (),
      .full_o        (rob_full),
      .empty_o       (rob_empty),
      .complete_valid_i(wb_valid_i),
      .complete_tid_i  (rob_c_tid),
      .complete_exc_i  (wb_exc_i),
      .retire_valid_o(),
      .retire_entry_o(),
      .retire_id_o   (),
      .retire_ack_i  (commit_ack_i),
      .retire_tid_i  (rob_retire_tid)
  );

  // ----------------------------------------------------------------------
  // Banked IQ. The dispatch record it consumes is the registered group.
  // issue candidates arrive registered; dispatch stages them once more
  // (iss_q) so the PRF's 2-step read aligns with issue_valid_o.
  // ----------------------------------------------------------------------
  logic [NP-1:0][PRF_W-1:0] iqi_prd;
  scoreboard_entry_t [NP-1:0] iqi_sbe;
  logic [NP-1:0][31:0]   iqi_orig;
  logic [NP-1:0]         iqi_spec;
  logic [NP-1:0][1:0]    iqi_spec_ab;
  logic [NP-1:0][1:0][G6LCCfg.TRANS_ID_BITS-1:0] iqi_ptid;
  // IqGrantWake: grant-time early-wake from the IQ arbiter. grant_ewk_v_o[p]
  // pulses in the take_grant cycle (T=0); grant_ewk_prd_o[p] carries the
  // op's destination phys reg. grant_woke_q[p] (below) records whether that
  // grant-cycle wake actually fired so the take/pop early-wake paths do not
  // re-fire for a genuinely pre-woken op.
  logic [NP-1:0]         grant_ewk_v;
  logic [NP-1:0][PRF_W-1:0] grant_ewk_prd;
  logic [NP-1:0][BW-1:0] steer_hint;

  for (genvar p = 0; p < NP; p++) begin : gen_steer_hint
    assign steer_hint[p] = steer_q + BW'(p);
  end
  // r127 B2: the lanes and hints the IQ will see NEXT cycle (the next state
  // of grp_v_q / steer_q written by the group-register process above).
  logic [NP-1:0]         steer_pre_valid;
  logic [NP-1:0][BW-1:0] steer_pre_hint;
  assign steer_pre_valid =
      (mispredict_i || flush_i || flush_unissued_i) ? '0 :
      head_load            ? ld_vmask :
      (grp_go && grp_done) ? '0 : grp_v_q;
  for (genvar p = 0; p < NP; p++) begin : gen_steer_pre_hint
    assign steer_pre_hint[p] =
        (head_load ? steer_q + BW'(NP) : steer_q)
        + BW'(p);
  end

  logic [NP-1:0]                 agu_valid;
  logic [NP-1:0][G6LCCfg.PLEN-1:0] agu_addr;
  logic [NP-1:0]                 agu_is_st;
  logic [NP-1:0][1:0]            agu_size;
  logic [NP-1:0]                 st_data_v;
  logic [NP-1:0][G6LCCfg.XLEN-1:0] st_data;
  logic [NP-1:0][G6LCCfg.TRANS_ID_BITS-1:0] agu_id;
  logic [NP-1:0][G6LCCfg.TRANS_ID_BITS-1:0] st_data_id;
  logic [G6LCCfg.PLEN-1:0] ld_qaddr;
  logic [1:0]              ld_qsize;
  logic [G6LCCfg.NrWbPorts-1:0] complete_is_st;

  // mem_stall survives only as the lsq_stall_o PMU probe (loads are
  // ordered by the IQ's per-entry older-UNRESOLVED-store gate).
  // Predictor hits are per load (may_bypass). A global stall here would
  // freeze every hart's loads when one lane collides.
  assign mem_stall = stl_stall;

  logic                                     iq_replay_v;
  logic [G6LCCfg.TRANS_ID_BITS-1:0]         iq_replay_t;

  g6lc_iq #(
      .G6LCCfg(G6LCCfg),
      .HypCfg (HypCfg),
      .DEPTH  (IQ_N),
      .NR_WB  (DATA_WB_NR),
      // Only the confirmed load publication, not speculative rvalid or ALU grants.
      .LOAD_WAKE_PORT((HypCfg.IqEarlyWake && HypCfg.IqArbStages >= 2 &&
                       HypCfg.IqSpecWakeup == 0 && G6LCCfg.NrLoadPipeRegs == 1)
                      ? G6LCCfg.NrWbPorts + PRF_MIRROR + NP + TAKE_EWB_NR : DATA_WB_NR),
      .PRF_W  (PRF_W),
      .FPRF_W (FPRF_W),
      .scoreboard_entry_t(scoreboard_entry_t)
  ) i_iq (
      .clk_i,
      .rst_ni,
      .flush_i,
      .cancelled_mask_i,
      // hyp8: the registered group's alloc request; the IQ's own
      // disp_ack_o is the dispatch_ack_o of record.
      .disp_valid_i    (grp_v_q & {NP{grp_go}}),
      .disp_sbe_i      (grp_sbe_q),
      .disp_orig_i     (grp_orig_q),
      .disp_prs1_i     (grp_prs1_q),
      .disp_prs2_i     (grp_prs2_q),
      .disp_prd_i      (grp_prd_q),
      .disp_rs1_ready_i(grp_rs1_ready),
      .disp_rs2_ready_i(grp_rs2_ready),
      .disp_may_bypass_i(may_bypass),
      .disp_rs3_ready_i(grp_rs3_ready),
      .disp_fprs1_i(grp_fprs1_q), .disp_fprs2_i(grp_fprs2_q),
      .disp_fprs3_i(grp_fprs3_q),
      .disp_fpr_rs1_i(grp_is_fpr_rs1_q), .disp_fpr_rs2_i(grp_is_fpr_rs2_q),
      .disp_fpr_rs3_i(grp_is_fpr_rs3_q),
      .steer_hint_i    (steer_hint),
      .steer_pre_valid_i(steer_pre_valid),
      .steer_pre_hint_i (steer_pre_hint),
      // hyp8: the IQ re-arm broadcast merges the LSQ violation pulse
      // (group 8/9) with the LSU load-unit replay — a load's dependents
      // lose their spec wakeup so they cannot issue ahead of the
      // refetch. Coincident same-tid pulses collapse; a divergent loser
      // sets its bit in rp_mask_q and presents on a later cycle (a
      // delayed re-arm only drops spec rdy bits — always conservative).
      .replay_valid_i  (iq_replay_v),
      .replay_tid_i    (iq_replay_t),
      .fwb_valid_i     (fdata_wb_valid),
      .fwb_prd_i       (fdata_wb_prd),
      .disp_ack_o      (iqdisp_ack),
      .full_o          (iq_full),
      .empty_o         (iq_empty),
      .wb_valid_i      (data_wb_valid),
      .wb_prd_i        (data_wb_prd),
      .issue_sbe_o     (iqi_sbe),
      .issue_orig_o    (iqi_orig),
      .issue_prd_o     (iqi_prd),
      .issue_valid_o   (iqi_valid),
      .issue_spec_o    (iqi_spec),
      .issue_spec_ab_o (iqi_spec_ab),
      .issue_ptid_o    (iqi_ptid),
      // hyp8 g7: take-gate FU readies (flu_ready carries mult readiness
      // under OoO: ex_stage's flu_ready_o == mult_ready).
      .lsu_ready_i, .fpu_ready_i, .csr_ready_i, .mult_ready_i,
      .issue_ack_i     (iq_issue_ack),
      .mem_stall_i     (1'b0),
      .st_live_mask_i  (st_live_mask),
      .st_unresolved_mask_i(st_unresolved_mask),
      .st_hart_mask_i  (st_hart_mask),
      .commit_ptr_i    (commit_ptr_i),
      .sb_live_i       (sb_live_i),
      .hyp_wb_reserve_stall_o,
      .grant_ewk_v_o   (grant_ewk_v),
      .grant_ewk_prd_o (grant_ewk_prd)
  );

  // ----------------------------------------------------------------------
  // svt-stage: begin ISS
  // hyp8: issue staging. Each presented candidate enters iss_q for exactly
  // one PRF-read cycle (longer if the consumer stalls issue_ack_i). The
  // take signal doubles as the IQ's ack -- the arbiter drops the candidate
  // once dispatch has staged it. A candidate cancelled while staged is
  // dropped here too (the arbiter can no longer see it).
  // ----------------------------------------------------------------------
  logic [NP-1:0]           iss_v_q;
  scoreboard_entry_t [NP-1:0] iss_sbe_q;
  logic [NP-1:0][31:0]     iss_orig_q;
  logic [NP-1:0][PRF_W-1:0] iss_prd_q;
  logic [NP-1:0]           iss_fpsel_q;
  // r44: the FP-use class predicates (rs1/rs2/imm use the FP operand
  // file) captured at the same iqi_take edge as iss_sbe_q/iss_fpsel_q —
  // state-derived, no new latency, holds exactly when those hold.
  logic [NP-1:0]           iss_fpa_q, iss_fpb_q, iss_fpc_q, iss_amocas_q;
  logic [NP-1:0]           iss_spec_q;
  logic [NP-1:0][1:0]      iss_spec_ab_q;
  logic [NP-1:0][1:0][G6LCCfg.TRANS_ID_BITS-1:0] iss_ptid_q;

  // FP read-port mux, evaluated on the presented candidate (kept from the
  // unbanked form; the arbiter's reservation additionally guarantees at
  // most one FP candidate per cycle).
  logic [NP-1:0] fp_port_sel, fp_blocked;
  // hyp8: the single FP read-port grant is the lowest-index FP candidate
  // (prefix-OR priority), not a serial taken-chain. fp_blocked marks the
  // other FP candidates exactly as the original did.
  // Wire-flattened fp_need / fp_blocked / fp_pending_hold (<17.5 FO4 on iqi_take!)
  wire [NP-1:0] fp_need_w, fp_port_sel_w, fp_blocked_w;
  logic [NP-1:0] iqi_fpa_raw, iqi_fpb_raw, iqi_fpc_raw, iqi_cas_raw;
  for (genvar p = 0; p < NP; p++) begin : gen_fp_sel
    logic f1_p, f2_p, f3_p, fany_p, cas_p;
    always_comb begin : p_f1
      unique case (iqi_sbe[p].op) inside
        [FMUL : FNMADD], FCVT_F2I, FCVT_F2F, FSGNJ, FMV_F2X, FCMP, FCLASS,
        FROUND, FROUNDNX, FCVTMOD, [VFMIN : VFCPKCD_D], ACCEL_OP_FS1: f1_p = 1'b1;
        default: f1_p = 1'b0;
      endcase
    end
    always_comb begin : p_f2
      unique case (iqi_sbe[p].op) inside
        [FSD : FSB], [FADD : FMIN_MAX], [FMADD : FNMADD], FCVT_F2F,
        [FSGNJ : FMV_F2X], FCMP, [VFMIN : VFCPKCD_D]: f2_p = 1'b1;
        default: f2_p = 1'b0;
      endcase
    end
    always_comb begin : p_f3
      unique case (iqi_sbe[p].op) inside
        [FADD : FSUB], [FMADD : FNMADD], [VFCPKAB_S : VFCPKCD_D]: f3_p = 1'b1;
        default: f3_p = 1'b0;
      endcase
    end
    always_comb begin : p_fany
      unique case (iqi_sbe[p].op) inside
        [FSD : FSB], [FADD : FNMADD], FCVT_F2I, FCVT_F2F, FSGNJ, FMV_F2X, FCMP, FCLASS,
        FROUND, FROUNDNX, FCVTMOD, [VFMIN : VFCPKCD_D], ACCEL_OP_FS1: fany_p = 1'b1;
        default: fany_p = 1'b0;
      endcase
    end
    always_comb begin : p_cas
      unique case (iqi_sbe[p].op) inside
        AMO_CASW, AMO_CASD, AMO_CASQ: cas_p = 1'b1;
        default: cas_p = 1'b0;
      endcase
    end
    assign iqi_fpa_raw[p] = f1_p;
    assign iqi_fpb_raw[p] = f2_p;
    assign iqi_fpc_raw[p] = f3_p;
    assign iqi_cas_raw[p] = cas_p;
    assign fp_need_w[p]   = G6LCCfg.FpPresent && iqi_valid[p] && iqi_sbe[p].ooo_renamed && fany_p;
    if (p == 0) begin : gen_first
      assign fp_port_sel_w[0] = fp_need_w[0];
      assign fp_blocked_w[0]  = 1'b0;
    end else begin : gen_rest
      assign fp_port_sel_w[p] = fp_need_w[p] & ~(|fp_need_w[p-1:0]);
      assign fp_blocked_w[p]  = fp_need_w[p] &  (|fp_need_w[p-1:0]);
    end
  end
  assign fp_port_sel = fp_port_sel_w;
  assign fp_blocked  = fp_blocked_w;

  logic [NP-1:0] iss_pop;
  logic [NP-1:0] iss_early_woke_q;
  logic [NP-1:0] iqi_early_wake;
  logic [NP-1:0] grant_ewk_safe;
  logic [NP-1:0] grant_woke_q;
  wire  [NP-1:0] iss_pop_w = iss_v_q & issue_ack_i;
  assign iss_pop = iss_pop_w;
  wire fp_pending_hold_w = |(iss_v_q & iss_fpsel_q & ~iss_pop_w);
  logic fp_pending_hold;
  assign fp_pending_hold = fp_pending_hold_w;
  wire [NP-1:0] iqi_take_w;
  for (genvar p = 0; p < NP; p++) begin : gen_take
    if (HypCfg.IqEarlyWake) begin : gen_ewb_pop
      assign early_wb_v[p] = iss_pop_w[p] && !iss_early_woke_q[p] &&
                             !flush_i && !flush_unissued_i &&
                             !cancelled_mask_i[iss_sbe_q[p].trans_id] &&
                             !iss_sbe_q[p].ex.valid &&
                             iss_sbe_q[p].ooo_renamed &&
                             !tid_is_fpr_q[iss_sbe_q[p].trans_id] &&
                             (iss_prd_q[p] != '0) &&
                             ((iss_sbe_q[p].fu == ALU) ||
                              (iss_sbe_q[p].fu == CTRL_FLOW) ||
                              (G6LCCfg.ZKN && (HypCfg.AesStages == 1) &&
                               (iss_sbe_q[p].fu == AES)));
      assign early_wb_prd[p] = iss_prd_q[p];
    end
    logic ewk_static_ok;
    assign ewk_static_ok = HypCfg.IqEarlyWake && (HypCfg.IqArbStages >= 2) &&
                           G6LCCfg.MultiAluWbEn && (p < 3) &&
                           !iqi_sbe[p].ex.valid && iqi_sbe[p].ooo_renamed &&
                           !tid_is_fpr_q[iqi_sbe[p].trans_id] &&
                           (iqi_prd[p] != '0) &&
                           (iqi_sbe[p].fu == ALU) &&
                           (ooo_lat_class(iqi_sbe[p].fu, iqi_sbe[p].op) ==
                            g6lc_hyp_pkg::LAT_ALU_LOW);
    assign iqi_take_w[p] = iqi_valid[p] && !fp_blocked_w[p] &&
                           !flush_i && !flush_unissued_i &&
                           !cancelled_mask_i[iqi_sbe[p].trans_id] &&
                           (!iss_v_q[p] || iss_pop_w[p]) &&
                           !(fp_need_w[p] && fp_pending_hold_w);
    assign iqi_take[p]   = iqi_take_w[p];
    assign grant_ewk_safe[p] = (p < TAKE_EWB_NR) && grant_ewk_v[p] &&
                               (!iss_v_q[p] || iss_pop_w[p]) &&
                               !iqi_valid[p] && !flush_i && !flush_unissued_i;
    assign iqi_early_wake[p] = iqi_take_w[p] && ewk_static_ok && !grant_woke_q[p];
  end
  if (HypCfg.IqEarlyWake) begin : gen_ewb_extra
    for (genvar t = 0; t < TAKE_EWB_NR; t++) begin : gen_ewb_take
      // IqGrantWake: the grant-cycle safe wake ORs with the take-time wake;
      // the two are mutually exclusive per port per cycle (grant_ewk_safe
      // requires !iqi_valid, iqi_early_wake requires iqi_take), so the prd
      // mux is unambiguous.
      assign early_wb_v[NP + t]   = iqi_early_wake[t] || grant_ewk_safe[t];
      assign early_wb_prd[NP + t] = grant_ewk_safe[t] ? grant_ewk_prd[t]
                                                      : iqi_prd[t];
    end
    assign early_wb_v[NP + TAKE_EWB_NR] =
        load_early_valid_i && !flush_i && !flush_unissued_i &&
        !cancelled_mask_i[load_early_tid_i] &&
        !tid_is_fpr_q[load_early_tid_i] &&
        !tid_late_result_q[load_early_tid_i] &&
        tid_dst_alloc_q[load_early_tid_i] &&
        (tid_prd_q[load_early_tid_i] != '0);
    assign early_wb_prd[NP + TAKE_EWB_NR] = tid_prd_q[load_early_tid_i];
    // IqGrantWake: second early-load slot, fired by load_unit on the dcache
    // data_rvalid pulse — one cycle before load_early_valid_i. Same tid
    // eligibility guards; its own slot index so a same-cycle ld_valid for a
    // different load can never collide with it. LOAD_EWB_NR reserves the
    // slot only when IqGrantWake is set.
    if (HypCfg.IqGrantWake) begin : gen_rve_wb
      assign early_wb_v[NP + TAKE_EWB_NR + 1] =
          load_rvalid_early_valid_i && !flush_i && !flush_unissued_i &&
          !cancelled_mask_i[load_rvalid_early_tid_i] &&
          !tid_is_fpr_q[load_rvalid_early_tid_i] &&
          !tid_late_result_q[load_rvalid_early_tid_i] &&
          tid_dst_alloc_q[load_rvalid_early_tid_i] &&
          (tid_prd_q[load_rvalid_early_tid_i] != '0);
      assign early_wb_prd[NP + TAKE_EWB_NR + 1] = tid_prd_q[load_rvalid_early_tid_i];
    end
  end else begin : gen_no_ewb
    assign early_wb_v   = '0;
    assign early_wb_prd = '0;
  end
  assign iq_issue_ack = iqi_take;

  // The externally visible issue record is the staged one.
  assign issue_valid_o = iss_v_q & {NP{!flush_i && !flush_unissued_i}};
  assign issue_sbe_o   = iss_sbe_q;
  assign issue_orig_o  = iss_orig_q;
  assign issue_spec_ab_o = iss_spec_ab_q;
  assign issue_ptid_o    = iss_ptid_q;

  // Split per-lane issue capture into independent always_ff owners (eliminates 14-LHS bundle!)
  for (genvar p = 0; p < NP; p++) begin : gen_iss_cap
    wire iss_clr_p = flush_i || (iss_v_q[p] && cancelled_mask_i[iss_sbe_q[p].trans_id]);
    wire iss_we_p  = !iss_clr_p && iqi_take_w[p];
    wire fpa_d = G6LCCfg.FpPresent && fp_port_sel_w[p] && iqi_sbe[p].ooo_renamed && iqi_fpa_raw[p];
    wire fpb_d = G6LCCfg.FpPresent && fp_port_sel_w[p] && iqi_sbe[p].ooo_renamed && iqi_fpb_raw[p];
    wire fpc_d = G6LCCfg.FpPresent && fp_port_sel_w[p] && iqi_sbe[p].ooo_renamed && iqi_fpc_raw[p];
    wire cas_d = iqi_sbe[p].ooo_renamed && iqi_cas_raw[p];

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_gw_ff
      if (!rst_ni)                          grant_woke_q[p] <= 1'b0;
      else if (flush_i || flush_unissued_i) grant_woke_q[p] <= 1'b0;
      else if (grant_ewk_safe[p])           grant_woke_q[p] <= 1'b1;
      else if (iqi_take_w[p])               grant_woke_q[p] <= 1'b0;
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_issv_ff
      if (!rst_ni) begin
        iss_v_q[p]          <= 1'b0;
        iss_early_woke_q[p] <= 1'b0;
      end else if (iss_clr_p) begin
        iss_v_q[p]          <= 1'b0;
        iss_early_woke_q[p] <= 1'b0;
      end else if (iqi_take_w[p]) begin
        iss_v_q[p]          <= 1'b1;
        iss_early_woke_q[p] <= iqi_early_wake[p] || grant_woke_q[p];
      end else if (iss_pop_w[p]) begin
        iss_v_q[p]          <= 1'b0;
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_isspay_ff
      if (!rst_ni) begin
        iss_sbe_q[p]     <= '0;
        iss_orig_q[p]    <= '0;
        iss_prd_q[p]     <= '0;
        iss_fpsel_q[p]   <= '0;
        iss_spec_q[p]    <= '0;
        iss_spec_ab_q[p] <= '0;
        iss_ptid_q[p]    <= '0;
      end else if (iss_we_p) begin
        iss_sbe_q[p]     <= iqi_sbe[p];
        iss_orig_q[p]    <= iqi_orig[p];
        iss_prd_q[p]     <= iqi_prd[p];
        iss_fpsel_q[p]   <= fp_port_sel_w[p];
        iss_spec_q[p]    <= iqi_spec[p];
        iss_spec_ab_q[p] <= iqi_spec_ab[p];
        iss_ptid_q[p]    <= iqi_ptid[p];
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_issfpa_ff
      if (!rst_ni)        iss_fpa_q[p] <= 1'b0;
      else if (iss_we_p)  iss_fpa_q[p] <= fpa_d;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_issfpb_ff
      if (!rst_ni)        iss_fpb_q[p] <= 1'b0;
      else if (iss_we_p)  iss_fpb_q[p] <= fpb_d;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_issfpc_ff
      if (!rst_ni)        iss_fpc_q[p] <= 1'b0;
      else if (iss_we_p)  iss_fpc_q[p] <= fpc_d;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_isscas_ff
      if (!rst_ni)        iss_amocas_q[p] <= 1'b0;
      else if (iss_we_p)  iss_amocas_q[p] <= cas_d;
    end
  end

  // ----------------------------------------------------------------------
  // PRF dual-read per issue port + multi-write WB with write-through.
  // hyp8: the read address launches at the take cycle; data arrives in the
  // staged cycle (2-step read inside g6lc_prf).
  // ----------------------------------------------------------------------
  // Zacas: a third read slot per issue port carries the GPR operand_c
  // (AMOCAS rd/expected source) at index NP*2+p; rs1/rs2 keep p*2+{0,1}.
  localparam int unsigned PRF_NR = NP * 3;
  logic [PRF_NR-1:0][PRF_W-1:0] prf_raddr;
  logic [PRF_NR-1:0]           prf_ren;
  logic [PRF_NR-1:0][G6LCCfg.XLEN-1:0] prf_rdata;
  localparam int unsigned PRF_WR = G6LCCfg.NrWbPorts + PRF_MIRROR;
  logic [PRF_WR-1:0][PRF_W-1:0] prf_waddr;
  logic [PRF_WR-1:0][G6LCCfg.XLEN-1:0] prf_wdata;
  logic [PRF_WR-1:0] prf_we;

  // FP physical file. THREE read ports total (rs1/rs2/rs3), muxed to the
  // issue port holding the FP op -- deliberately mirroring the in-order FP
  // regfile, so only one FP instruction reads per cycle.
  localparam int unsigned FPRF_WR = G6LCCfg.NrWbPorts;
  logic [2:0][FPRF_W-1:0] fprf_raddr;
  logic [2:0][G6LCCfg.FLen-1:0] fprf_rdata;
  logic [FPRF_WR-1:0][FPRF_W-1:0] fprf_waddr;
  logic [FPRF_WR-1:0][G6LCCfg.FLen-1:0] fprf_wdata;
  logic [FPRF_WR-1:0] fprf_we;

  // hyp8: per-port independent assigns. The read enables follow the take
  // so a stalled lane's staged record keeps the operand addresses it was
  // granted (the integer PRF holds its last read while !iqi_take).
  for (genvar p = 0; p < NP; p++) begin : gen_prf_ra
    assign prf_raddr[p*2+0] = iqi_take[p] && iqi_sbe[p].ooo_renamed
                              ? PRF_W'(iqi_sbe[p].p_rs1) : '0;
    assign prf_raddr[p*2+1] = iqi_take[p] && iqi_sbe[p].ooo_renamed
                              ? PRF_W'(iqi_sbe[p].p_rs2) : '0;
    assign prf_ren[p*2+0]   = iqi_take[p];
    assign prf_ren[p*2+1]   = iqi_take[p];
    // Zacas AMOCAS operand_c (GPR third source = expected value). Only
    // AMOCAS-family ops read it; p_rs3 carries prd_old (old phys of rd).
    assign prf_raddr[NP*2+p] = iqi_take[p] && iqi_sbe[p].ooo_renamed &&
                              is_amo_cas(iqi_sbe[p].op)
                              ? PRF_W'(iqi_sbe[p].p_rs3) : '0;
    assign prf_ren[NP*2+p]   = iqi_take[p] && iqi_sbe[p].ooo_renamed &&
                              is_amo_cas(iqi_sbe[p].op);
  end
  for (genvar w = 0; w < G6LCCfg.NrWbPorts; w++) begin : gen_prf_wa
    assign prf_waddr[w] = wb_prd[w];
    assign prf_wdata[w] = wb_data_i[w];
    assign prf_we[w]    = wb_value_valid[w] && (wb_prd[w] != '0);
  end
  // Mirror exactly what the architectural register file receives, keyed
  // by the committing instruction's OWN physical register.
  for (genvar c = 0; c < PRF_MIRROR; c++) begin : gen_prf_mirror
    assign prf_waddr[G6LCCfg.NrWbPorts+c] = mirror_prd[c];
    assign prf_wdata[G6LCCfg.NrWbPorts+c] = commit_wdata_i[c];
    assign prf_we[G6LCCfg.NrWbPorts+c]    = mirror_valid[c];
  end

  // hyp8: fp_port_sel is one-hot-ish (at most one granted lane), so the
  // read-address select is a masked OR per read port rather than a serial
  // last-writer loop.
  logic [NP-1:0] fp_take;
  logic [2:0][NP-1:0][FPRF_W-1:0] fprf_term;
  for (genvar p = 0; p < NP; p++) begin : gen_fprf_ra
    assign fp_take[p] = iqi_take[p] && fp_port_sel[p];
    assign fprf_term[0][p] = {FPRF_W{fp_take[p]}} &
                             FPRF_W'(iqi_sbe[p].p_frs1);
    assign fprf_term[1][p] = {FPRF_W{fp_take[p]}} &
                             FPRF_W'(iqi_sbe[p].p_frs2);
    assign fprf_term[2][p] = {FPRF_W{fp_take[p]}} &
                             FPRF_W'(iqi_sbe[p].p_frs3);
  end
  for (genvar k = 0; k < 3; k++) begin : gen_fprf_or
    localparam int unsigned RLV = (NP > 1) ? $clog2(NP) : 1;
    logic [RLV:0][NP-1:0][FPRF_W-1:0] r;
    for (genvar p = 0; p < NP; p++) assign r[0][p] = fprf_term[k][p];
    for (genvar l = 0; l < RLV; l++) begin : gen_lvl
      for (genvar i = 0; i < NP; i++) begin : gen_or
        if (i < ((NP + (1 << l) - 1) >> (l + 1))) begin : gen_cmp
          if ((2 * i + 1) < ((NP + (1 << l) - 1) >> l)) begin : gen_pair
            assign r[l+1][i] = r[l][2*i] | r[l][2*i+1];
          end else begin : gen_odd
            assign r[l+1][i] = r[l][2*i];
          end
        end else begin : gen_pad
          assign r[l+1][i] = '0;
        end
      end
    end
    assign fprf_raddr[k] = r[RLV][0];
  end
  for (genvar w = 0; w < G6LCCfg.NrWbPorts; w++) begin : gen_fprf_wa
    assign fprf_waddr[w] = fwb_prd[w];
    assign fprf_wdata[w] = wb_data_i[w][G6LCCfg.FLen-1:0];
    assign fprf_we[w]    = fwb_value_valid[w];
  end

  g6lc_prf #(
      .DATA_WIDTH (G6LCCfg.FLen),
      .PRF_ENTRIES(FPRF_N),
      .NR_READ    (3),
      .NR_WRITE   (FPRF_WR),
      .PRF_W      (FPRF_W),
      .ZERO_REG_ZERO(1'b0)
  ) i_fprf (
      .clk_i,
      .rst_ni,
      .raddr_i(fprf_raddr),
      .read_enable_i({3{|fp_take}}),
      .rdata_o(fprf_rdata),
      .waddr_i(fprf_waddr),
      .wdata_i(fprf_wdata),
      .we_i   (fprf_we)
  );

  g6lc_prf #(
      .DATA_WIDTH (G6LCCfg.XLEN),
      .PRF_ENTRIES(PRF_N),
      .NR_READ    (PRF_NR),
      .NR_WRITE   (PRF_WR),
      .PRF_W      (PRF_W),
      // LIVE_WB_BYP follows IqEarlyWake (the take/pop wakes), NOT
      // IqGrantWake. The T=1 take-time wake retains a full cycle of
      // IRO-stall immunity, so its consumers legitimately need the live
      // (registered WB-flop) write inputs bypassed to see in-flight
      // results. The T=0 grant wake had zero slack and is now disabled;
      // tying the bypass to IqGrantWake left the safe wakes without the
      // bypass they rely on once grant-wake is off.
      .LIVE_WB_BYP(HypCfg.IqEarlyWake)
  ) i_prf (
      .clk_i,
      .rst_ni,
      .raddr_i(prf_raddr),
      .read_enable_i(prf_ren),
      .rdata_o(prf_rdata),
      .waddr_i(prf_waddr),
      .wdata_i(prf_wdata),
      .we_i   (prf_we)
  );

  // ----------------------------------------------------------------------
  // PRF-RAW safety monitor (simulation only). dbg_prf_written_q[x]==1 means
  // integer physical register x currently holds a committed value: it is
  // set '1 at reset, cleared when a dispatch allocates x as a destination
  // (grp_prd_q), and set again when a prf_we port writes x. At IRO, a
  // non-spec-armed integer source (p_rs1/p_rs2, spec_ab==0) that is still
  // unwritten -- and not being written this very cycle (the LIVE_WB_BYP
  // path would forward fresh data) -- is consuming stale PRF contents.
  // That is the exact signature of the IqGrantWake zero-slack RAW hazard:
  // a consumer woken at T=0 reaches IRO at T=5 while its producer's prf_we
  // has slipped to T=6, so the read returns pre-write garbage.
  // Phys reg 0 is hart0's x0 (reserved, never a real source: rename maps
  // rs==x0 and unused sources to p_rs==0), so it is never tracked.
  // ----------------------------------------------------------------------
  //pragma translate_off
  logic [PRF_N-1:0]      dbg_prf_written_q;
  logic [PRF_N-1:0]      dbg_prf_wr_now;
  logic [NP-1:0][1:0]    dbg_prf_hit;   // per port {rs2_hit, rs1_hit}
  int unsigned           dbg_prf_hit_n;
  int unsigned           dbg_prf_raw_hits;
  int unsigned           dbg_prf_cyc;

  // Combinational detection. dbg_prf_wr_now marks phys regs receiving a
  // prf_we write this cycle (LIVE_WB_BYP would forward that data, so a
  // same-cycle read is not a violation). dbg_prf_hit[p][0]/[1] flag an
  // IRO-time rs1/rs2 read of a phys reg that is still unwritten.
  always_comb begin
    dbg_prf_wr_now = '0;
    for (int unsigned w = 0; w < PRF_WR; w++) begin
      if (prf_we[w] && (prf_waddr[w] != '0))
        dbg_prf_wr_now[int'(prf_waddr[w])] = 1'b1;
    end
    dbg_prf_hit   = '0;
    dbg_prf_hit_n = 0;
    if (rst_ni && !flush_i && !flush_unissued_i) begin
      for (int unsigned p = 0; p < NP; p++) begin
        if (issue_valid_o[p] && issue_ack_i[p] &&
            iss_sbe_q[p].ooo_renamed && !iss_sbe_q[p].ex.valid) begin
          // spec_ab[0]==rs1_spec pairs with p_rs1; spec_ab[1]==rs2_spec
          // pairs with p_rs2 (g6lc_iq_bank spec_ab={rs2_spec,rs1_spec}).
          // iss_fpa_q/iss_fpb_q mark FP operand-A/B reads: g6lc_rename_read
          // still fills lane prs1/prs2 from the integer rename map for FP
          // ops, so an FP source's p_rs* is not a real integer PRF read and
          // must be excluded or the monitor false-positives on every FP op.
          if ((iss_sbe_q[p].p_rs1 != 8'd0) && !iss_spec_ab_q[p][0] &&
              !iss_fpa_q[p] &&
              !dbg_prf_written_q[int'(iss_sbe_q[p].p_rs1)] &&
              !dbg_prf_wr_now[int'(iss_sbe_q[p].p_rs1)]) begin
            dbg_prf_hit[p][0] = 1'b1;
            dbg_prf_hit_n    = dbg_prf_hit_n + 1;
          end
          if ((iss_sbe_q[p].p_rs2 != 8'd0) && !iss_spec_ab_q[p][1] &&
              !iss_fpb_q[p] &&
              !dbg_prf_written_q[int'(iss_sbe_q[p].p_rs2)] &&
              !dbg_prf_wr_now[int'(iss_sbe_q[p].p_rs2)]) begin
            dbg_prf_hit[p][1] = 1'b1;
            dbg_prf_hit_n    = dbg_prf_hit_n + 1;
          end
        end
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      dbg_prf_written_q <= '1;
      dbg_prf_raw_hits  <= '0;
      dbg_prf_cyc       <= '0;
    end else begin
      dbg_prf_cyc <= dbg_prf_cyc + 1;
      // A dispatch that allocates an integer destination marks that phys
      // reg unwritten until its producer's writeback lands.
      for (int unsigned p = 0; p < NP; p++) begin
        if (dispatch_ack_o[p] && !grp_is_fpr_rd_q[p] &&
            (grp_prd_q[p] != '0) && grp_sbe_q[p].ooo_renamed &&
            !grp_sbe_q[p].ex.valid && (grp_sbe_q[p].rd != '0))
          dbg_prf_written_q[int'(grp_prd_q[p])] <= 1'b0;
      end
      // A prf_we write commits fresh data into the phys reg.
      for (int unsigned w = 0; w < PRF_WR; w++) begin
        if (prf_we[w] && (prf_waddr[w] != '0))
          dbg_prf_written_q[int'(prf_waddr[w])] <= 1'b1;
      end
      dbg_prf_raw_hits <= dbg_prf_raw_hits + dbg_prf_hit_n;
      // Rate-limited detail: first ~64 violations get a full $display line.
      // $display (not $error/$fatal) so the monitor is strictly observational
      // and can never abort the witness it is watching.
      if (dbg_prf_raw_hits < 64) begin
        for (int unsigned p = 0; p < NP; p++) begin
          if (dbg_prf_hit[p][0])
            $display("[PRF_RAW] cyc=%0d port=%0d pc=0x%0h tid=%0d op=%0d fu=%0d src=rs1 prs=%0d",
                     dbg_prf_cyc, p, iss_sbe_q[p].pc,
                     iss_sbe_q[p].trans_id, iss_sbe_q[p].op, iss_sbe_q[p].fu,
                     iss_sbe_q[p].p_rs1);
          if (dbg_prf_hit[p][1])
            $display("[PRF_RAW] cyc=%0d port=%0d pc=0x%0h tid=%0d op=%0d fu=%0d src=rs2 prs=%0d",
                     dbg_prf_cyc, p, iss_sbe_q[p].pc,
                     iss_sbe_q[p].trans_id, iss_sbe_q[p].op, iss_sbe_q[p].fu,
                     iss_sbe_q[p].p_rs2);
        end
      end
    end
  end
  //pragma translate_on

  // ----------------------------------------------------------------------
  // Operand assemble from the staged record plus writeback bypass.
  // (Separate from the forward path to keep the ld_qaddr -> LSQ CAM ->
  // stl_fwd loop broken exactly as the unbanked design did.)
  // ----------------------------------------------------------------------
  logic [NP-1:0][G6LCCfg.XLEN-1:0] op_a_agu, op_b_pre;
  // hyp8: per-port compare vectors + masked OR-select for the writeback
  // bypass (physical dst tags are unique across WB ports in a cycle, so
  // at most one lane hits -- the mask-OR is identical to the emit's
  // last-writer-wins loop). The FP override selects the FP file value
  // with its own hit vector, as the emit's ordered overwrite did.
  for (genvar p = 0; p < NP; p++) begin : gen_op_asm
    localparam int unsigned WLV =
        (G6LCCfg.NrWbPorts > 1) ? $clog2(G6LCCfg.NrWbPorts) : 1;
    logic [G6LCCfg.NrWbPorts-1:0] hit_a, hit_b, fh_a, fh_b;
    logic [G6LCCfg.NrWbPorts-1:0][G6LCCfg.XLEN-1:0] ta, tb, tfa, tfb;
    logic [WLV:0][G6LCCfg.NrWbPorts-1:0][G6LCCfg.XLEN-1:0] oa, ob, ofa, ofb;
    for (genvar w = 0; w < G6LCCfg.NrWbPorts; w++) begin : gen_hit
      assign hit_a[w] = wb_value_valid[w] && iss_sbe_q[p].ooo_renamed &&
                        (wb_prd[w] == PRF_W'(iss_sbe_q[p].p_rs1)) &&
                        (wb_prd[w] != '0);
      assign hit_b[w] = wb_value_valid[w] && iss_sbe_q[p].ooo_renamed &&
                        (wb_prd[w] == PRF_W'(iss_sbe_q[p].p_rs2)) &&
                        (wb_prd[w] != '0);
      assign fh_a[w]  = fwb_value_valid[w] &&
                        (fwb_prd[w] == FPRF_W'(iss_sbe_q[p].p_frs1));
      assign fh_b[w]  = fwb_value_valid[w] &&
                        (fwb_prd[w] == FPRF_W'(iss_sbe_q[p].p_frs2));
    end
    // A140/A146: flat per-bit OR-reduction across NrWbPorts with per-byte
    // hit replication (eliminates 2D array oa[l+1][i] tree + XLEN broadcast).
    logic [G6LCCfg.XLEN-1:0] wb_a_or, wb_b_or, wb_fa_or, wb_fb_or;
    for (genvar b = 0; b < G6LCCfg.XLEN; b++) begin : gen_wb_or_bit
      logic [G6LCCfg.NrWbPorts-1:0] ba, bb, bfa, bfb;
      for (genvar w = 0; w < G6LCCfg.NrWbPorts; w++) begin : gen_wb_col
        assign ba[w]  = hit_a[w] & wb_data_i[w][b];
        assign bb[w]  = hit_b[w] & wb_data_i[w][b];
        assign bfa[w] = fh_a[w]  & wb_data_i[w][b];
        assign bfb[w] = fh_b[w]  & wb_data_i[w][b];
      end
      assign wb_a_or[b]  = |ba;
      assign wb_b_or[b]  = |bb;
      assign wb_fa_or[b] = |bfa;
      assign wb_fb_or[b] = |bfb;
    end
    assign oa[WLV][0]  = wb_a_or;
    assign ob[WLV][0]  = wb_b_or;
    assign ofa[WLV][0] = wb_fa_or;
    assign ofb[WLV][0] = wb_fb_or;
    logic fp_a, fp_b;
    assign fp_a = iss_fpa_q[p];
    assign fp_b = iss_fpb_q[p];
    // r46: flat AND-OR select (was a nested 2:1 chain). The four quadrant
    // predicates {fp,fp-file,int,int-file} partition the space exactly.
    logic sel_fpb_a, sel_fpf_a, sel_ib_a, sel_if_a;
    logic sel_fpb_b, sel_fpf_b, sel_ib_b, sel_if_b;
    // ofa/oa are zero whenever their hit vectors are zero (masked
    // writeback data), so the bypass terms gate on fp_ alone.
    assign sel_fpb_a = fp_a;
    assign sel_fpf_a = fp_a && !(|fh_a);
    assign sel_ib_a  = !fp_a;
    assign sel_if_a  = !fp_a && !(|hit_a);
    assign sel_fpb_b = fp_b;
    assign sel_fpf_b = fp_b && !(|fh_b);
    assign sel_ib_b  = !fp_b;
    assign sel_if_b  = !fp_b && !(|hit_b);
    // r127: the same four-way AND-OR with one copy of the quadrant selects
    // per byte lane, so the hit reductions do not drive an XLEN-wide select
    // (g6lc_opasm_eq_a/b below still compare against the nested-mux form).
    logic [G6LCCfg.XLEN-1:0] fpf_a_w, fpf_b_w;
    assign fpf_a_w = G6LCCfg.XLEN'(fprf_rdata[0]);
    assign fpf_b_w = G6LCCfg.XLEN'(fprf_rdata[1]);
    for (genvar ol = 0; ol < G6LCCfg.XLEN / 8; ol++) begin : gen_op_lane
      logic la_fp, la_fpf, la_if, lb_fp, lb_fpf, lb_if;
      assign la_fp  = iss_fpa_q[p];
      assign lb_fp  = iss_fpb_q[p];
      assign la_fpf = la_fp && !(|fh_a);
      assign la_if  = !la_fp && !(|hit_a);
      assign lb_fpf = lb_fp && !(|fh_b);
      assign lb_if  = !lb_fp && !(|hit_b);
      assign op_a_agu[p][8*ol +: 8] = (ofa[WLV][0][8*ol +: 8] & {8{la_fp}})
                                    | (fpf_a_w[8*ol +: 8] & {8{la_fpf}})
                                    | (oa[WLV][0][8*ol +: 8] & {8{!la_fp}})
                                    | (prf_rdata[p*2+0][8*ol +: 8] & {8{la_if}});
      assign op_b_pre[p][8*ol +: 8] = (ofb[WLV][0][8*ol +: 8] & {8{lb_fp}})
                                    | (fpf_b_w[8*ol +: 8] & {8{lb_fpf}})
                                    | (ob[WLV][0][8*ol +: 8] & {8{!lb_fp}})
                                    | (prf_rdata[p*2+1][8*ol +: 8] & {8{lb_if}});
    end
    //pragma translate_off
    // Reference for the flat select: the pre-r46 nested mux form,
    // compared every cycle, plus an exact-onehot check on the quadrant.
    logic [G6LCCfg.XLEN-1:0] ref_op_a, ref_op_b;
    assign ref_op_a = fp_a ? ((|fh_a) ? ofa[WLV][0]
                                      : G6LCCfg.XLEN'(fprf_rdata[0]))
                           : ((|hit_a) ? oa[WLV][0] : prf_rdata[p*2+0]);
    assign ref_op_b = fp_b ? ((|fh_b) ? ofb[WLV][0]
                                      : G6LCCfg.XLEN'(fprf_rdata[1]))
                           : ((|hit_b) ? ob[WLV][0] : prf_rdata[p*2+1]);
    always_ff @(posedge clk_i) begin
      if (rst_ni) begin
        g6lc_opasm_eq_a: assert (op_a_agu[p] === ref_op_a)
          else $error("g6lc_ooo_dispatch: op_a_agu flat/AND-OR diverged");
        g6lc_opasm_eq_b: assert (op_b_pre[p] === ref_op_b)
          else $error("g6lc_ooo_dispatch: op_b_pre flat/AND-OR diverged");
        g6lc_opasm_oh_a: assert (
            $onehot({fp_a && (|fh_a), fp_a && !(|fh_a),
                     !fp_a && (|hit_a), !fp_a && !(|hit_a)}))
          else $error("g6lc_ooo_dispatch: op_a select quadrant not onehot");
        g6lc_opasm_oh_b: assert (
            $onehot({fp_b && (|fh_b), fp_b && !(|fh_b),
                     !fp_b && (|hit_b), !fp_b && !(|hit_b)}))
          else $error("g6lc_ooo_dispatch: op_b select quadrant not onehot");
      end
    end
    //pragma translate_on
  end

  // hyp8: per-port independent assigns; flat per-bit OR-reduction across
  // NrWbPorts for both FP and Zacas AMOCAS op_c bypasses (matches gen_op_asm).
  for (genvar p = 0; p < NP; p++) begin : gen_issue_op
    logic [G6LCCfg.NrWbPorts-1:0] fh_c, hit_cg;
    logic [G6LCCfg.FLen-1:0] wb_fc_or, prf_c_w, ocg_w;
    logic [G6LCCfg.XLEN-1:0] wb_gc_or;
    for (genvar w = 0; w < G6LCCfg.NrWbPorts; w++) begin : gen_hit_c
      assign fh_c[w] = G6LCCfg.FpPresent && fwb_value_valid[w] &&
                       iss_fpsel_q[p] &&
                       (fwb_prd[w] == FPRF_W'(iss_sbe_q[p].p_frs3));
      assign hit_cg[w] = wb_value_valid[w] && iss_amocas_q[p] &&
                         (wb_prd[w] == PRF_W'(iss_sbe_q[p].p_rs3)) &&
                         (wb_prd[w] != '0);
    end
    for (genvar b = 0; b < G6LCCfg.FLen; b++) begin : gen_wb_fc_bit
      logic [G6LCCfg.NrWbPorts-1:0] bfc;
      for (genvar w = 0; w < G6LCCfg.NrWbPorts; w++) begin : gen_wb_fc_col
        assign bfc[w] = fh_c[w] & wb_data_i[w][b];
      end
      assign wb_fc_or[b] = |bfc;
    end
    for (genvar b = 0; b < G6LCCfg.XLEN; b++) begin : gen_wb_gc_bit
      logic [G6LCCfg.NrWbPorts-1:0] bgc;
      for (genvar w = 0; w < G6LCCfg.NrWbPorts; w++) begin : gen_wb_gc_col
        assign bgc[w] = hit_cg[w] & wb_data_i[w][b];
      end
      assign wb_gc_or[b] = |bgc;
    end
    assign prf_c_w = G6LCCfg.FLen'(prf_rdata[NP*2+p]);
    assign ocg_w   = G6LCCfg.FLen'(wb_gc_or);
    assign issue_op_a_o[p] = op_a_agu[p];
    assign issue_op_b_o[p] = op_b_pre[p];
    assign issue_op_a_valid_o[p] = issue_valid_o[p] && iss_sbe_q[p].ooo_renamed;
    assign issue_op_b_valid_o[p] = issue_valid_o[p] && iss_sbe_q[p].ooo_renamed;
    for (genvar ol = 0; ol < G6LCCfg.FLen / 8; ol++) begin : gen_opc_lane
      logic lc_amo, lc_gf, lc_ff;
      assign lc_amo = iss_amocas_q[p];
      assign lc_gf  = lc_amo && !(|hit_cg);
      assign lc_ff  = !lc_amo && !(|fh_c);
      // Both gathers are zero on a miss. hit_cg already includes AMOCAS;
      // only the FP gather still needs to exclude that mode.
      assign issue_op_c_o[p][8*ol +: 8] =
           ocg_w[8*ol +: 8] |
          (prf_c_w[8*ol +: 8]       & {8{lc_gf}}) |
          (wb_fc_or[8*ol +: 8]      & {8{!lc_amo}}) |
          (fprf_rdata[2][8*ol +: 8] & {8{lc_ff}});
    end
    assign issue_op_c_valid_o[p] = issue_valid_o[p] &&
                                   (iss_fpc_q[p] || iss_amocas_q[p]);
  end

  // Live AGU at issue: vaddr = imm + rs1 (matches load_store_unit AGU)
  // hyp8: per-lane independent assigns (no serial loop billing).
  for (genvar p = 0; p < NP; p++) begin : gen_agu
    logic [G6LCCfg.XLEN-1:0] vaddr_p;
    assign vaddr_p = $unsigned($signed(iss_sbe_q[p].result) +
                               $signed(issue_op_a_o[p]));
    assign agu_valid[p] =
        issue_valid_o[p] && issue_ack_i[p] && iss_sbe_q[p].ooo_renamed &&
        (iss_sbe_q[p].fu == LOAD || iss_sbe_q[p].fu == STORE);
    assign agu_addr[p]  = agu_valid[p] ?
        G6LCCfg.PLEN'(vaddr_p[G6LCCfg.PLEN-1:0]) : '0;
    assign agu_is_st[p] = agu_valid[p] && (iss_sbe_q[p].fu == STORE);
    assign agu_size[p]  = agu_valid[p] ?
        g6lc_core_pkg::extract_transfer_size(iss_sbe_q[p].op) : '0;
    assign agu_id[p]    = agu_valid[p] ? iss_sbe_q[p].trans_id : '0;
    assign st_data_v[p]  = agu_valid[p] && (iss_sbe_q[p].fu == STORE);
    assign st_data[p]    = st_data_v[p] ? issue_op_b_o[p] : '0;
    assign st_data_id[p] = st_data_v[p] ? iss_sbe_q[p].trans_id : '0;
  end

  // Load query address for CAM (port 0). Real transfer size so the LSQ can
  // do byte-overlap hazard checks instead of whole-word group matches.
  logic ld_qsel;
  logic [G6LCCfg.XLEN-1:0] ld_qvaddr;
  assign ld_qsel  = issue_valid_o[0] && iss_sbe_q[0].fu == LOAD &&
                    iss_sbe_q[0].ooo_renamed;
  assign ld_qvaddr = $unsigned($signed(iss_sbe_q[0].result) +
                               $signed(op_a_agu[0]));
  assign ld_qaddr = ld_qsel ?
      G6LCCfg.PLEN'(ld_qvaddr[G6LCCfg.PLEN-1:0]) : '0;
  assign ld_qsize = ld_qsel ?
      g6lc_core_pkg::extract_transfer_size(iss_sbe_q[0].op) : '0;

  for (genvar w = 0; w < G6LCCfg.NrWbPorts; w++) begin : gen_cis
    assign complete_is_st[w] = tid_is_st_q[wb_id_i[w]];
  end

  // Store commit across every commit port.
  logic [G6LCCfg.NrCommitPorts-1:0] commit_st, commit_ld;
  logic [G6LCCfg.NrCommitPorts-1:0][G6LCCfg.TRANS_ID_BITS-1:0] commit_st_id;
  for (genvar c = 0; c < G6LCCfg.NrCommitPorts; c++) begin : gen_commit_st
    assign commit_st[c]    = commit_arch[c] && (commit_instr_i[c].fu == STORE);
    assign commit_ld[c]    = commit_ack_i[c] && (commit_instr_i[c].fu == LOAD);
    assign commit_st_id[c] = commit_instr_i[c].trans_id;
  end

  // LSQ allocation from the registered group at the ack edge.
  logic [NP-1:0] ld_alloc, st_alloc;
  logic [NP-1:0][G6LCCfg.TRANS_ID_BITS-1:0] alloc_ids;
  logic [NP-1:0][G6LCCfg.VLEN-1:0] alloc_pcs;
  logic [NP-1:0][HID_W-1:0] grp_hart;
  for (genvar p = 0; p < NP; p++) begin : gen_alloc
    assign ld_alloc[p]  = dispatch_ack_o[p] && grp_is_ld_q[p];
    assign st_alloc[p]  = dispatch_ack_o[p] && grp_is_st_q[p];
    assign alloc_ids[p] = grp_tid[p];
    assign alloc_pcs[p] = grp_sbe_q[p].pc;
    assign grp_hart[p]  = NH > 1 ? HID_W'(grp_sbe_q[p].hart_id) : '0;
  end

  logic                        lsq_replay_v;
  logic [G6LCCfg.TRANS_ID_BITS-1:0] lsq_replay_t;

  // ----------------------------------------------------------------------
  // hyp8 g10: IQ re-arm fan-in. The LSQ violation pulse and the LSU
  // load-unit replay both drive the bank's replay broadcast. Priority:
  // a queued loser (rp_mask_q) > LSQ pulse > LSU pulse; coincident
  // same-tid pulses collapse into one broadcast, a divergent loser sets
  // its bit and presents on a later cycle. One bit per trans_id means
  // the pending set can never overflow, and a delayed re-arm only drops
  // spec rdy bits — always conservative. flush_i clears the set (the
  // entries it would re-arm are dead).
  // ----------------------------------------------------------------------
  logic [G6LCCfg.NR_SB_ENTRIES-1:0]          rp_mask_q, rp_mask_d;
  logic [G6LCCfg.TRANS_ID_BITS-1:0]          rp_pend_tid;

  // hyp8: generic lowest-set select over NR_SB_ENTRIES (one pending bit
  // per trans_id). Prefix-OR below-mask isolates the lowest set bit; each
  // index bit is an OR over the one-hot's positions — no fixed-width
  // reduction tree.
  localparam int unsigned RP_N = G6LCCfg.NR_SB_ENTRIES;
  function automatic logic [RP_N-1:0] rp_below(input logic [RP_N-1:0] x);
    logic [RP_N-1:0] below;
    below = x << 1;
    for (int unsigned l = 1; l < RP_N; l = l << 1)
      below = below | (below << l);
    return below;
  endfunction
  logic [RP_N-1:0] rp_oh;
  assign rp_oh = rp_mask_q & ~rp_below(rp_mask_q);
  for (genvar b = 0; b < G6LCCfg.TRANS_ID_BITS; b++) begin : gen_rp_index
    logic [RP_N-1:0] terms;
    for (genvar t = 0; t < RP_N; t++) begin : gen_term
      assign terms[t] = rp_oh[t] && (((t >> b) & 1) != 0);
    end
    assign rp_pend_tid[b] = |terms;
  end

  assign iq_replay_v = (|rp_mask_q) | lsq_replay_v | lsu_replay_i;
  always_comb begin
    unique case ({|rp_mask_q, lsq_replay_v})
      2'b10, 2'b11: iq_replay_t = rp_pend_tid;
      2'b01:        iq_replay_t = lsq_replay_t;
      default:      iq_replay_t = lsu_replay_tid_i;
    endcase
  end

  always_comb begin
    rp_mask_d = rp_mask_q;
    if (|rp_mask_q) rp_mask_d[rp_pend_tid] = 1'b0;
    if (lsq_replay_v && (lsq_replay_t != iq_replay_t))
      rp_mask_d[lsq_replay_t] = 1'b1;
    if (lsu_replay_i && (lsu_replay_tid_i != iq_replay_t))
      rp_mask_d[lsu_replay_tid_i] = 1'b1;
    if (flush_i) rp_mask_d = '0;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) rp_mask_q <= '0;
    else         rp_mask_q <= rp_mask_d;
  end

  // svt-stage: end ISS
  g6lc_lsq #(
      .G6LCCfg   (G6LCCfg),
      .HypCfg    (HypCfg),
      .LD_ENTRIES(LD_N),
      .ST_ENTRIES(ST_N),
      .NR_ALLOC  (NP),
      .NR_UPDATE (NP)
  ) i_lsq (
      .clk_i,
      .rst_ni,
      .phys_valid_i, .phys_addr_i, .phys_id_i, .phys_hart_i, .phys_size_i,
      .mod_valid_i, .mod_addr_i, .phys_pending_o, .phys_replay_o,
      .commit_ld_i(commit_ld),
      .flush_i,
      .cancelled_mask_i,
      .sb_live_i   (sb_live_i),
      .ld_alloc_i (ld_alloc),
      .st_alloc_i (st_alloc),
      .alloc_id_i (alloc_ids),
      .alloc_hart_i(grp_hart),
      .alloc_pc_i (alloc_pcs),
      .ld_full_o  (ld_full),
      .st_full_o  (st_full),
      .ld_free_o  (ld_free),
      .st_free_o  (st_free),
      .addr_valid_i(agu_valid),
      .addr_id_i   (agu_id),
      .addr_i      (agu_addr),
      .addr_is_st_i(agu_is_st),
      .addr_size_i (agu_size),
      .st_data_valid_i(st_data_v),
      .st_data_id_i   (st_data_id),
      .st_data_i      (st_data),
      .complete_valid_i(wb_valid_i),
      .complete_id_i   (wb_id_i),
      .complete_is_st_i(complete_is_st),
      .commit_st_i(commit_st),
      .commit_id_i(commit_st_id),
      .commit_ptr_i(commit_ptr_i),
      .ld_query_i (issue_valid_o[0] && iss_sbe_q[0].fu == LOAD),
      .ld_query_addr_i(ld_qaddr),
      .ld_query_size_i(ld_qsize),
      .ld_query_id_i  (iss_sbe_q[0].trans_id),
      // T6b: the issuing load's hart -- the query orders only against the
      // load's own hart's stores.
      .ld_query_hart_i(HID_W'(iss_sbe_q[0].hart_id)),
      .st_live_mask_o (st_live_mask),
      .st_unresolved_mask_o(st_unresolved_mask),
      .st_hart_mask_o (st_hart_mask),
      .store_pending_o(store_pend),
      .stl_forward_o(stl_fwd),
      .stl_data_o   (),
      .stl_stall_o  (stl_stall),
      .lsq_busy_o   (lsq_busy),
      .mem_violation_o    (mem_violation_o),
      .mem_violation_id_o (mem_violation_id_o),
      .mem_violation_pc_o (mem_violation_pc),
      .ld_checked_o  (ld_checked_o),
      .head_ld_unchecked_o(head_ld_unchecked),
      .replay_valid_o(lsq_replay_v),
      .replay_tid_o  (lsq_replay_t)
  );

  // Multi-port store train + observed-dependence train; clear on full
  // flush or mispredict.
  logic [NP-1:0] memdep_st_v;
  logic [NP-1:0][G6LCCfg.VLEN-1:0] memdep_st_pc;
  for (genvar p = 0; p < NP; p++) begin : gen_memdep_st
    assign memdep_st_v[p]  = dispatch_ack_o[p] && grp_is_st_q[p];
    assign memdep_st_pc[p] = grp_sbe_q[p].pc;
  end

  // i_lsq.store_pending_o (store_pend) only reflects stores already allocated
  // to the LSQ. Under DISPPIPE a store captured into the cfifo is invisible to
  // store_pending_i for the capture->alloc window, so a dependent load queried
  // there would bypass. cf_has_st_q latches per-slot store presence at capture
  // and cf_slot_live marks the in-flight ring residency (cf_alloc_q..+cf_cnt_q);
  // both are registered state, off the can_go/grp_go/dispatch_ack_o cones.
  logic cf_st_pend;
`ifndef G6LC_MUT_OOO_DISP_SERIAL
  logic [CF_DEPTH-1:0] cf_slot_live;
  for (genvar idx = 0; idx < CF_DEPTH; idx++) begin : gen_cf_live
    assign cf_slot_live[idx] = ({1'b0, (CFW'(idx) - cf_alloc_q)} < cf_cnt_q);
  end
  assign cf_st_pend = |(cf_has_st_q & cf_slot_live);
`else
  assign cf_st_pend = 1'b0;
`endif

  logic memdep_store_pend;
  assign memdep_store_pend = store_pend || (|is_st) ||
                             (|(grp_v_q & grp_is_st_q)) || cf_st_pend;

  logic [NP-1:0] md_query;
  logic [NP-1:0][G6LCCfg.VLEN-1:0] md_pc;
  for (genvar p = 0; p < NP; p++) begin : gen_md_q
    assign md_query[p] = can_go && dispatch_valid_i[p] && is_ld[p];
    assign md_pc[p]    = dispatch_sbe_i[p].pc;
  end

  g6lc_memdep #(
      .G6LCCfg (G6LCCfg),
      .NR_SETS (64),
      .NR_TRAIN(NP),
      .NR_QUERY(NP)
  ) i_memdep (
      .clk_i,
      .rst_ni,
      .flush_i (flush_i | mispredict_i),
      .enable_i(G6LCCfg.MemDepPredEn),
      .st_valid_i(memdep_st_v),
      .st_pc_i   (memdep_st_pc),
      // One query per issue lane at the rename capture edge. The verdict
      // is registered and sampled into that lane's may_bypass at publish.
      .ld_query_i(md_query),
      .ld_pc_i   (md_pc),
      .train_valid_i(mem_violation_o),
      .train_pc_i  (mem_violation_pc),
      .store_pending_i(memdep_store_pend),
      .stall_o   (md_stall_v),
      .predict_o (md_predict_v),
      .predict_early_o (md_predict_early)
  );

  assign lsq_stall_o = mem_stall || lsq_disp_block ||
                       ((|grp_v_q) && !grp_go);

  // Keep observability nets live.
  logic _unused;
  assign _unused = |iqi_spec | |iss_spec_q | |iss_prd_q | ld_full | st_full |
                   |grant_ewk_v | |grant_ewk_prd | |grant_ewk_safe | |iqi_early_wake;

  // svt-stage: class ISS decision
  // hyp8: no absorb claim -- the staged presentation is not hidden by
  // real-WB scheduling (IqSpecWakeup==0 in the executable profile).

//pragma translate_off
  // +disp_trace: dispatch/IQ lifecycle probe (diagnostic only).
  localparam int unsigned IQE =
      (NB <= 1) ? IQ_N : ((HypCfg.IqBankEntries < 1) ? 1 : HypCfg.IqBankEntries);
  bit disp_life_trace;
  int unsigned disp_cyc = 0;
  int unsigned disp_lo, disp_hi;
  logic [NB-1:0][IQE-1:0]                          dinfo_v;
  logic [NB-1:0][IQE-1:0][G6LCCfg.TRANS_ID_BITS-1:0] dinfo_tid;
  logic [NB-1:0][IQE-1:0][2:0]                     dinfo_rdy;
  logic [NB-1:0][IQE-1:0]                          dacked;
  initial begin
    disp_life_trace = $test$plusargs("disp_trace");
    disp_lo = 0;
    disp_hi = 3000;
    void'($value$plusargs("trace_from=%d", disp_lo));
    void'($value$plusargs("trace_to=%d", disp_hi));
  end

  always @(posedge clk_i) begin
    if (!rst_ni) begin
      disp_cyc = 0;
      dinfo_v = '0;
      dacked = '0;
    end else if (disp_life_trace) begin
      disp_cyc++;
      if (disp_cyc >= disp_lo && disp_cyc <= disp_hi) begin
        for (int unsigned p = 0; p < NP; p++) begin
          // IQ allocation: the all-or-nothing group ack places the lane
          // on the steered bank's returned slot.
          if (dispatch_ack_o[p]) begin
            $display("[disp] alloc c=%0d p=%0d tid=%0d bank=%0d ent=%0d fu=%0d rd=%0d prs1=%0d prs2=%0d prd=%0d rs1_rdy=%b rs2_rdy=%b rs3_rdy=%b busy_prs1=%b busy_prs2=%b",
                     disp_cyc, p, grp_tid[p], i_iq.asgn[p],
                     i_iq.wr_entry[p], grp_sbe_q[p].fu,
                     grp_sbe_q[p].rd, grp_prs1_q[p], grp_prs2_q[p],
                     grp_prd_q[p], grp_rs1_ready[p], grp_rs2_ready[p],
                     grp_rs3_ready[p],
                     ren_int_busy[grp_prs1_q[p]],
                     ren_int_busy[grp_prs2_q[p]]);
            // Rename marks the new prd busy at the same publish edge.
            $display("[disp] busyset c=%0d prd=%0d tid=%0d",
                     disp_cyc, grp_prd_q[p], grp_tid[p]);
          end
        end
        // Integer busy clears: wb completions plus commit-publish writes.
        for (int unsigned w = 0; w < G6LCCfg.NrWbPorts; w++)
          if (data_wb_valid[w])
            $display("[disp] wbclr c=%0d port=%0d tid=%0d prd=%0d cmt=0",
                     disp_cyc, w, wb_id_i[w], data_wb_prd[w]);
        for (int unsigned c = 0; c < PRF_MIRROR; c++)
          if (data_wb_valid[G6LCCfg.NrWbPorts + c])
            $display("[disp] wbclr c=%0d port=%0d tid=%0d prd=%0d cmt=1",
                     disp_cyc, G6LCCfg.NrWbPorts + c,
                     commit_instr_i[c].trans_id,
                     data_wb_prd[G6LCCfg.NrWbPorts + c]);
        for (int unsigned p = 0; p < NP; p++) begin
          // Arb select this cycle (grant at the take/accept decision).
          if (i_iq.i_arb.win_v[p] && i_iq.i_arb.take_ok[p])
            $display("[disp] grant c=%0d port=%0d tid=%0d bank=%0d ent=%0d",
                     disp_cyc, p, i_iq.i_arb.win[p].tid,
                     i_iq.i_arb.win[p].bank, i_iq.i_arb.win[p].entry);
          if (i_iq.i_arb.win_v[p] && i_iq.i_arb.take_ok[p] &&
              cancelled_mask_i[i_iq.i_arb.win[p].tid])
            $display("[disp] kill c=%0d port=%0d tid=%0d why=arb_sel_cancel",
                     disp_cyc, p, i_iq.i_arb.win[p].tid);
          if (i_iq.i_arb.win_q[p].v &&
              cancelled_mask_i[i_iq.i_arb.win_q[p].tid])
            $display("[disp] kill c=%0d port=%0d tid=%0d why=arb_winq_cancel",
                     disp_cyc, p, i_iq.i_arb.win_q[p].tid);
          if (i_iq.i_arb.pres_q[p].v &&
              cancelled_mask_i[i_iq.i_arb.pres_q[p].tid])
            $display("[disp] kill c=%0d port=%0d tid=%0d why=arb_pres_cancel",
                     disp_cyc, p, i_iq.i_arb.pres_q[p].tid);
          // Take into dispatch staging and pop to the IRO.
          if (iqi_take[p])
            $display("[disp] take c=%0d port=%0d tid=%0d",
                     disp_cyc, p, iqi_sbe[p].trans_id);
          if (iss_pop[p])
            $display("[disp] pop c=%0d port=%0d tid=%0d",
                     disp_cyc, p, iss_sbe_q[p].trans_id);
          if (issue_valid_o[p] || issue_ack_i[p])
            $display("[disp] iro c=%0d port=%0d tid=%0d v=%b ack=%b",
                     disp_cyc, p, iss_sbe_q[p].trans_id,
                     issue_valid_o[p], issue_ack_i[p]);
          // Kill-class events on the staged / presented records.
          if (iss_v_q[p] && flush_i)
            $display("[disp] kill c=%0d port=%0d tid=%0d why=flush",
                     disp_cyc, p, iss_sbe_q[p].trans_id);
          if (iss_v_q[p] && cancelled_mask_i[iss_sbe_q[p].trans_id])
            $display("[disp] kill c=%0d port=%0d tid=%0d why=staged_cancel",
                     disp_cyc, p, iss_sbe_q[p].trans_id);
          if (iqi_valid[p] && cancelled_mask_i[iqi_sbe[p].trans_id])
            $display("[disp] kill c=%0d port=%0d tid=%0d why=cand_cancel",
                     disp_cyc, p, iqi_sbe[p].trans_id);
          if (iqi_valid[p] && (flush_i || flush_unissued_i))
            $display("[disp] kill c=%0d port=%0d tid=%0d why=flushblk",
                     disp_cyc, p, iqi_sbe[p].trans_id);
          if (iqi_valid[p] && fp_blocked[p])
            $display("[disp] kill c=%0d port=%0d tid=%0d why=fpblk",
                     disp_cyc, p, iqi_sbe[p].trans_id);
        end
        // Per-entry state: rdy-bit changes and entries that vanish
        // without a bank ack (cancel/flush/take-side free or defect).
        for (int unsigned b = 0; b < NB; b++) begin
          for (int unsigned e = 0; e < IQE; e++) begin
            if (dinfo_v[b][e] &&
                dinfo_rdy[b][e] != i_iq.info_rdy[b][e] &&
                i_iq.info_v[b][e])
              $display("[disp] rdy c=%0d bank=%0d ent=%0d tid=%0d rdy=%b",
                       disp_cyc, b, e, i_iq.info_tid[b][e],
                       i_iq.info_rdy[b][e]);
            if (dinfo_v[b][e] && !i_iq.info_v[b][e] && !dacked[b][e])
              $display("[disp] kill c=%0d bank=%0d ent=%0d tid=%0d why=vanish canc=%b flush=%b",
                       disp_cyc, b, e, dinfo_tid[b][e],
                       cancelled_mask_i[dinfo_tid[b][e]],
                       flush_i || flush_unissued_i);
          end
        end
      end
      dinfo_v   = i_iq.info_v;
      dinfo_tid = i_iq.info_tid;
      dinfo_rdy = i_iq.info_rdy;
      for (int unsigned b = 0; b < NB; b++)
        for (int unsigned e = 0; e < IQE; e++) begin
          dacked[b][e] = 1'b0;
          for (int unsigned p = 0; p < NP; p++)
            if (i_iq.aack[b][p] && IQE'(i_iq.aack_idx[b][p]) == IQE'(e))
              dacked[b][e] = 1'b1;
        end
    end
  end

  // r44 state-derived-cache invariant: the captured FP-use predicates
  // must equal the expressions they cache, evaluated over the held
  // iss_fpsel_q/iss_sbe_q record — checked every cycle (rst_ni), not
  // only while the lane is valid, since the registers hold across
  // flush/cancel/pop exactly like the record they shadow.
  int unsigned fp_pred_checked_n = 0;
  int unsigned fp_pred_active_fp_n = 0;
  int unsigned fp_pred_active_int_n = 0;
  for (genvar p = 0; p < NP; p++) begin : gen_fp_pred_eq
    logic ref_fpa, ref_fpb, ref_fpc;
    assign ref_fpa = G6LCCfg.FpPresent && iss_fpsel_q[p] &&
                     iss_sbe_q[p].ooo_renamed && is_rs1_fpr(iss_sbe_q[p].op);
    assign ref_fpb = G6LCCfg.FpPresent && iss_fpsel_q[p] &&
                     iss_sbe_q[p].ooo_renamed && is_rs2_fpr(iss_sbe_q[p].op);
    assign ref_fpc = G6LCCfg.FpPresent && iss_fpsel_q[p] &&
                     iss_sbe_q[p].ooo_renamed && is_imm_fpr(iss_sbe_q[p].op);
    always_ff @(posedge clk_i) begin
      if (rst_ni) begin
        if (p == 0) fp_pred_checked_n <= fp_pred_checked_n + 1;
        if (p == 0 && iss_v_q[p] &&
            (iss_fpa_q[p] || iss_fpb_q[p] || iss_fpc_q[p]))
          fp_pred_active_fp_n <= fp_pred_active_fp_n + 1;
        if (p == 0 && iss_v_q[p] && !iss_fpsel_q[p])
          fp_pred_active_int_n <= fp_pred_active_int_n + 1;
        g6lc_fp_pred_eq : assert (
            iss_fpa_q[p] === ref_fpa &&
            iss_fpb_q[p] === ref_fpb &&
            iss_fpc_q[p] === ref_fpc)
          else $error("g6lc_ooo_dispatch: FP predicate cache diverged lane %0d (%b%b%b != %b%b%b)",
                      p, iss_fpa_q[p], iss_fpb_q[p], iss_fpc_q[p],
                      ref_fpa, ref_fpb, ref_fpc);
      end
    end
  end
  final begin
    if ($test$plusargs("equiv_report"))
      $display("[equiv] g6lc_ooo_dispatch fp_pred: checked=%0d lane0_active_fp=%0d lane0_active_int=%0d",
               fp_pred_checked_n, fp_pred_active_fp_n, fp_pred_active_int_n);
  end
//pragma translate_on

//pragma translate_off
  // PHANTOM PROBE (`+phantom_probe`): a published group lane (grp_v_q) whose
  // captured payload grp_sbe_q is still the reset scoreboard_entry_t
  // (fu==NONE / pc==0). This is the valid/payload desync that hands the IQ a
  // fu=NONE zombie. Also dumps the live dispatch_sbe_i/dispatch_valid_i that
  // the scoreboard is presenting this cycle for comparison.
  logic ph_dsp_en;
  int unsigned ph_dsp_hits;
  initial begin
    ph_dsp_en = $test$plusargs("phantom_probe");
    ph_dsp_hits = 0;
  end
  always @(posedge clk_i) begin
    if (rst_ni && ph_dsp_en && (ph_dsp_hits < 48)) begin
      for (int unsigned p = 0; p < NP; p++) begin
        if (grp_v_q[p] &&
            ((grp_sbe_q[p].fu == g6lc_core_pkg::NONE) || (grp_sbe_q[p].pc == '0))) begin
          ph_dsp_hits = ph_dsp_hits + 1;
          $display("[PHANTOM-GRP] t=%0t p=%0d grp_v=%b grp_sbe.pc=%h fu=%0d op=%0d tid=%0d | dsp_sbe.pc=%h fu=%0d dsp_val=%b dsp_pub=%b go=%b",
                   $time, p, grp_v_q[p], grp_sbe_q[p].pc, grp_sbe_q[p].fu,
                   grp_sbe_q[p].op, grp_sbe_q[p].trans_id,
                   dispatch_sbe_i[p].pc, dispatch_sbe_i[p].fu,
                   dispatch_valid_i[p], dispatch_valid_pub_i[p], grp_go);
        end
      end
    end
  end
//pragma translate_on

//pragma translate_off
  // SUPPLY PROBE (+stall_census): dispatch-input attribution -- decides whether
  // the streaming throughput cap is supply-side (frontend/decode starvation)
  // or downstream (acceptance backpressure). Partition of all cycles:
  //   sup_capture: can_go && valid -- a group capture fires
  //   sup_starve:  can_go && !valid -- dispatch COULD capture but no input
  //   sup_backp:   !can_go && valid -- input present but dispatch blocked
  // Full attribution: when input is valid but can_go is false, count WHICH
  // gate blocks (overlapping counters -- several may be false at once):
  //   bp_grp: handshake busy (grp_pend/grp_v)   bp_iq: iq_full
  //   bp_rob: rob_full                          bp_ren: ren_stall
  // cap2 counts full-width captures (every presented lane); cap1 narrower.
  logic sup_en;
  int unsigned sup_capture, sup_starve, sup_backp, sup_cyc;
  int unsigned bp_grp, bp_iq, bp_rob, bp_ren, cap2, cap1;
  int unsigned bp_pend, bp_grpv, bp_cfifo, bp_slots, bp_lsq;
  initial sup_en = $test$plusargs("stall_census");
  always @(posedge clk_i) begin
    if (rst_ni && sup_en) begin
      sup_cyc = sup_cyc + 1;
      if (can_go && (|dispatch_valid_i)) begin
        sup_capture = sup_capture + 1;
        if (&dispatch_valid_i) cap2 = cap2 + 1; else cap1 = cap1 + 1;
      end else if (can_go && !(|dispatch_valid_i)) begin
        sup_starve = sup_starve + 1;
      end else if (|dispatch_valid_i) begin
        sup_backp = sup_backp + 1;
        if (grp_pend_q || (|grp_v_q)) bp_grp = bp_grp + 1;
        if (grp_pend_q) bp_pend = bp_pend + 1;
        if (|grp_v_q)   bp_grpv = bp_grpv + 1;
        if (iq_full)  bp_iq  = bp_iq  + 1;
        if (rob_full) bp_rob = bp_rob + 1;
        if (ren_stall) bp_ren = bp_ren + 1;
        if (lsq_disp_block || lsq_grp_block) bp_lsq = bp_lsq + 1;
`ifndef G6LC_MUT_OOO_DISP_SERIAL
        if (cf_cnt_q >= 4'(CF_CAP)) bp_cfifo = bp_cfifo + 1;
        if (!slot_credit_ok)       bp_slots = bp_slots + 1;
`endif
      end
      if ((sup_cyc % 500000) == 499999)
        $display("[disp-supply] cyc=%0d capture=%0d starve=%0d backp=%0d grp=%0d pend=%0d grpv=%0d iq=%0d rob=%0d ren=%0d cap2=%0d cap1=%0d cfifo=%0d slots=%0d lsq=%0d at=%m",
                 sup_cyc + 1, sup_capture, sup_starve, sup_backp,
                 bp_grp, bp_pend, bp_grpv, bp_iq, bp_rob, bp_ren, cap2, cap1, bp_cfifo, bp_slots, bp_lsq);
    end
  end
  final begin
    if (sup_en)
      $display("[disp-supply] FINAL cyc=%0d capture=%0d starve=%0d backp=%0d grp=%0d pend=%0d grpv=%0d iq=%0d rob=%0d ren=%0d cap2=%0d cap1=%0d cfifo=%0d slots=%0d lsq=%0d at=%m",
               sup_cyc, sup_capture, sup_starve, sup_backp,
               bp_grp, bp_pend, bp_grpv, bp_iq, bp_rob, bp_ren, cap2, cap1, bp_cfifo, bp_slots, bp_lsq);
  end
//pragma translate_on

endmodule

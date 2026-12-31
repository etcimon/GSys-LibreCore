// hyp8 provenance: ADAPTED (sv-timing emit base; in-ALU forward select)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Copyright 2018 ETH Zurich and University of Bologna.
// Copyright and related rights are licensed under the Solderpad Hardware
// License, Version 0.51 (the "License"); you may not use this file except in
// compliance with the License.  You may obtain a copy of the License at
// http://solderpad.org/licenses/SHL-0.51. Unless required by applicable law
// or agreed to in writing, software, hardware and materials distributed under
// this License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.
//
// Author: Florian Zaruba, ETH Zurich
// Modified by: Etienne Cimon
// Date: 08.04.2017
// Description: Issues instruction from the scoreboard and fetches the operands
//              This also includes all the forwarding logic


module issue_read_operands
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    // hyp8: staged-ALU / IQ spec-wakeup configuration.
    parameter g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = g6lc_hyp_pkg::HypDefault,
    parameter type branchpredict_sbe_t = logic,
    parameter type fu_data_t = logic,
    parameter type scoreboard_entry_t = logic,
    parameter type forwarding_t = logic,
    parameter type writeback_t = logic,
    parameter type rs3_len_t = logic,
    parameter type x_issue_req_t = logic,
    parameter type x_issue_resp_t = logic,
    parameter type x_register_t = logic,
    parameter type x_commit_t = logic
) (
    // Subsystem Clock - SUBSYSTEM
    input logic clk_i,
    // Asynchronous reset active low - SUBSYSTEM
    input logic rst_ni,
    // Prevent from issuing - CONTROLLER
    input logic flush_i,
    // Stall inserted by Acc dispatcher - ACC_DISPATCHER
    input logic stall_i,
    // Entry about the instruction to issue - SCOREBOARD
    input scoreboard_entry_t [G6LCCfg.NrIssuePorts-1:0] issue_instr_i,
    input scoreboard_entry_t [G6LCCfg.NrIssuePorts-1:0] issue_instr_i_prev,
    // Instruction to issue - SCOREBOARD
    input logic [G6LCCfg.NrIssuePorts-1:0][31:0] orig_instr_i,
    // Is there an instruction to issue - SCOREBOARD
    input logic [G6LCCfg.NrIssuePorts-1:0] issue_instr_valid_i,
    // Issue stage acknowledge - SCOREBOARD
    output logic [G6LCCfg.NrIssuePorts-1:0] issue_ack_o,
    // hyp8 g7: per-operand spec-arm bits + ALU-class producer tids from the
    // OoO issue queue (zero on in-order paths). spec_ab[i][0]=rs1, [1]=rs2.
    input  logic [G6LCCfg.NrIssuePorts-1:0][1:0] issue_spec_ab_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0][1:0][G6LCCfg.TRANS_ID_BITS-1:0] issue_ptid_i,
    // hyp8 g7: the shared ALU0 pipe-stage tids (A1 slot and the registered
    // A2/WB-record slot) -- the producer identities the forward select
    // compares against.
    input  logic [G6LCCfg.TRANS_ID_BITS-1:0] alu_fwd_tid_i,
    input  logic [G6LCCfg.TRANS_ID_BITS-1:0] alu_fwd_qtid_i,
    // hyp8 r5: tid of the op in the registered A3 result slot
    // (LAT_ALU_FULL producers under AluStages==3).
    input  logic [G6LCCfg.TRANS_ID_BITS-1:0] alu_fwd_rtid_i,
    input  logic [G6LCCfg.TRANS_ID_BITS-1:0] alu_fwd_htid_i,
    // hyp8 CrossAluFwd: per-ALU-lane registered-result valid + the tid of the
    // result_o slot each lane presents (ex_stage). A spec-armed operand whose
    // producer-tid matches lane k's presented tid forwards result_o[k].
    input  logic [G6LCCfg.NrALUs-1:0]                            alu_x_v_i,
    input  logic [G6LCCfg.NrALUs-1:0][G6LCCfg.TRANS_ID_BITS-1:0] alu_x_ftid_i,
    // hyp8 g7: per-operand in-ALU forward select for ALU0, in the fu_data_o
    // domain: bit 0 picks the live A2-comb result (producer in the A1
    // registers), bit 1 the registered A2 result (producer in the A2
    // record), bit 2 the registered A3 result (producer in the A3
    // record). All zero for every non-spec-armed operand.
    output logic [G6LCCfg.NrIssuePorts-1:0][3:0] alu_fwd_a_o,
    output logic [G6LCCfg.NrIssuePorts-1:0][3:0] alu_fwd_b_o,
    // hyp8 CrossAluFwd: per-issue-port [producer_lane] cross-ALU forward
    // selects -- operand_{a,b} of port p sources result_o[k] when bit k set.
    output logic [G6LCCfg.NrIssuePorts-1:0][G6LCCfg.NrALUs-1:0] alu_xfwd_a_o,
    output logic [G6LCCfg.NrIssuePorts-1:0][G6LCCfg.NrALUs-1:0] alu_xfwd_b_o,
    // Forwarding - SCOREBOARD
    input forwarding_t fwd_i,
    // U5 OoO PRF operands (valid when OoOEn && issue_instr.ooo_renamed)
    input logic [G6LCCfg.NrIssuePorts-1:0][G6LCCfg.XLEN-1:0] ooo_op_a_i,
    input logic [G6LCCfg.NrIssuePorts-1:0][G6LCCfg.XLEN-1:0] ooo_op_b_i,
    input logic [G6LCCfg.NrIssuePorts-1:0]                   ooo_op_a_valid_i,
    input logic [G6LCCfg.NrIssuePorts-1:0]                   ooo_op_b_valid_i,
    // FP third operand from the OoO FP PRF (rs3). FLen wide, not XLEN: the FP
    // class has its own width, which can exceed XLEN on RV32+D.
    input logic [G6LCCfg.NrIssuePorts-1:0][G6LCCfg.FLen-1:0] ooo_op_c_i,
    input logic [G6LCCfg.NrIssuePorts-1:0]                   ooo_op_c_valid_i,
    // FU data useful to execute instruction - EX_STAGE
    output fu_data_t [G6LCCfg.NrIssuePorts-1:0] fu_data_o,
    // ALU to ALU bypass control - EX_STAGE
    output alu_bypass_t alu_bypass_o,
    // Unregistered version of fu_data_o.operanda - EX_STAGE
    output logic [G6LCCfg.NrIssuePorts-1:0][G6LCCfg.VLEN-1:0] rs1_forwarding_o,
    // Unregistered version of fu_data_o.operandb - EX_STAGE
    output logic [G6LCCfg.NrIssuePorts-1:0][G6LCCfg.VLEN-1:0] rs2_forwarding_o,
    // Program Counter - EX_STAGE
    output logic [G6LCCfg.VLEN-1:0] pc_o,
    // FSE S5: SMT hart of the CTRL_FLOW instruction forwarded to EX
    output logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] branch_hart_o,
    // Is zcmt - EX_STAGE
    output logic is_zcmt_o,
    // Is compressed instruction - EX_STAGE
    output logic is_compressed_instr_o,
    // Fixed Latency Unit is ready - EX_STAGE
    input logic flu_ready_i,
    // CSR buffer admission credit - EX_STAGE (OoO only)
    input logic csr_ready_i,
    // ALU output is valid - EX_STAGE
    output logic [G6LCCfg.NrIssuePorts-1:0] alu_valid_o,
    // AES output is valid - EX_STAGE
    output logic [G6LCCfg.NrIssuePorts-1:0] aes_valid_o,
    // Branch unit is valid - EX_STAGE
    output logic [G6LCCfg.NrIssuePorts-1:0] branch_valid_o,
    // Transformed trap instruction - EX_STAGE
    output logic [G6LCCfg.NrIssuePorts-1:0][31:0] tinst_o,
    // Information of branch prediction - EX_STAGE
    output branchpredict_sbe_t branch_predict_o,
    // Load store unit FU is ready - EX_STAGE
    input logic lsu_ready_i,
    // Posts already in the LSU queue. The two AGU-shadow grants are
    // counted here; a new grant is refused at 8.
    input logic [3:0] lsu_count_i,
    // Load store unit FU is valid - EX_STAGE
    output logic [G6LCCfg.NrIssuePorts-1:0] lsu_valid_o,
    // Store AGU grant (SplitLsuAgu): plain non-AMO stores issue on a second
    // LSU port so one load and one store can issue the same cycle - EX_STAGE
    output logic [G6LCCfg.NrIssuePorts-1:0] st_agu_valid_o,
    // Mult FU is valid - EX_STAGE
    output logic [G6LCCfg.NrIssuePorts-1:0] mult_valid_o,
    // FPU FU is ready - EX_STAGE
    input logic fpu_ready_i,
    // FPU FU will perform a writeback in the next cycle - EX_STAGE
    input logic fpu_early_valid_i,
    // FPU FU is valid - EX_STAGE
    output logic [G6LCCfg.NrIssuePorts-1:0] fpu_valid_o,
    // FPU fmt field - EX_STAGE
    output logic [1:0] fpu_fmt_o,
    // FPU rm field - EX_STAGE
    output logic [2:0] fpu_rm_o,
    // FP-2: SMT hart of the FPU op accepted this cycle - EX_STAGE; under
    // mixed residency the issuing op's hart owns frm/fprec.
    output logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] fpu_hart_o,
    // ALU2 FU is valid - EX_STAGE
    output logic [G6LCCfg.NrIssuePorts-1:0] alu2_valid_o,
    // CSR is valid - EX_STAGE
    output logic [G6LCCfg.NrIssuePorts-1:0] csr_valid_o,
    // CVXIF FU is valid - EX_STAGE
    output logic [G6LCCfg.NrIssuePorts-1:0] cvxif_valid_o,
    // CVXIF is FU ready - EX_STAGE
    input logic cvxif_ready_i,
    // CVXIF offloader instruction value - EX_STAGE
    output logic [31:0] cvxif_off_instr_o,
    // G6LC Hart ID - SUBSYSTEM
    input logic [G6LCCfg.XLEN-1:0] hart_id_i,
    // CVXIF Issue interface
    input logic x_issue_ready_i,
    input x_issue_resp_t x_issue_resp_i,
    output logic x_issue_valid_o,
    output x_issue_req_t x_issue_req_o,
    // CVXIF Register interface
    input logic x_register_ready_i,
    output logic x_register_valid_o,
    output x_register_t x_register_o,
    // CVXIF Commit interface
    output logic x_commit_valid_o,
    output x_commit_t x_commit_o,
    // Writeback Handling of CVXIF
    output logic x_transaction_accepted_o,
    output logic x_transaction_rejected_o,
    output logic x_issue_writeback_o,
    output logic [G6LCCfg.TRANS_ID_BITS-1:0] x_id_o,
    // Destination register in the register file - COMMIT_STAGE
    input logic [G6LCCfg.NrCommitPorts-1:0][4:0] waddr_i,
    // Value to write to register file - COMMIT_STAGE
    input logic [G6LCCfg.NrCommitPorts-1:0][G6LCCfg.XLEN-1:0] wdata_i,
    // GPR write enable - COMMIT_STAGE
    input logic [G6LCCfg.NrCommitPorts-1:0] we_gpr_i,
    // SMT hart tag for RF write banking - COMMIT_STAGE
    input logic [G6LCCfg.NrCommitPorts-1:0][$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] whart_i,
    // FPR write enable - COMMIT_STAGE
    input logic [G6LCCfg.NrCommitPorts-1:0] we_fpr_i,
    // Issue stall - PERF_COUNTERS
    output logic stall_issue_o,
    // hyp8 WbReserve: an offered FLU lane was declined by the
    // IRO-acceptance reservation (PMU seam).
    output logic hyp_wb_reserve_stall_o,
    // Information dedicated to RVFI - RVFI
    output logic [G6LCCfg.NrIssuePorts-1:0][G6LCCfg.XLEN-1:0] rvfi_rs1_o,
    // Information dedicated to RVFI - RVFI
    output logic [G6LCCfg.NrIssuePorts-1:0][G6LCCfg.XLEN-1:0] rvfi_rs2_o,
    // RVFI: identity of the instruction whose operands are on rvfi_rs*_o this
    // cycle. Under OoO the entry issued here is NOT the one being dispatched
    // into the scoreboard, so the tracer cannot key these by dispatch port.
    output logic [G6LCCfg.NrIssuePorts-1:0] rvfi_operand_valid_o,
    output logic [G6LCCfg.NrIssuePorts-1:0][G6LCCfg.TRANS_ID_BITS-1:0] rvfi_operand_tid_o,
    // Original instruction bits for AES
    output logic [5:0] orig_instr_aes_bits,
    // G1gq: extra RF peek of commit JALR rs1
    input logic [4:0] g1gq_raddr_i,
    input logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] g1gq_rhart_i,
    output logic [G6LCCfg.XLEN-1:0] g1gq_rdata_o
);

  // A139 design proposal; vocabulary: architecture/RTL-PIPELINE-PLANS.md.
  // svt-plan: begin issue_read_operands status=proposal target=10-adjusted-FO4
  // svt-plan: cone source hazards/forwarding and FU availability determine
  // issue_ack_o; FU valid outputs already come from *_valid_q registers.
  // svt-plan: boundary operand selection -> reserved execution packet;
  // extend the existing issue register rather than adding duplicate capture.
  // svt-plan: carry instruction/TID generation, hart, FU/op, all operands,
  // PC/length, exception and RVFI operand association as one held packet.
  // svt-plan: capacity ack only against a real packet/FU reservation;
  // yesterday's ready bit is not a credit unless capacity was reserved then.
  // svt-plan: bypass form balanced priority over eligible producers and
  // preserve CSR, FP, CASQ and same-cycle forwarding restrictions.
  // svt-plan: effect separates source resolution from downstream ready
  // propagation; bounded credit logic can shorten the acknowledgement path.
  // svt-plan: cost held packets and resource accounting; extra stages change
  // dependence distance and redirect latency unless absorbed by existing capture.
  // svt-plan: limit FU completion-port scheduling must be solved with
  // ex_stage; a stale-ready approximation can lose acknowledged instructions.
  // svt-plan: end
  // Re-pipelining contract (sv-timing A128; 65.9 adjusted FO4 on the
  // Nangate45 board): operand read and FU issue: the issue handshake with the scoreboard is same-cycle.
  // svt-pipe: require-contract
  // svt-pipe: protocol iro valid=issue_instr_valid_i
  // svt-pipe: no-cut on=fpu_hart_n
  // svt-pipe: cycle iro q=fpu_hart_n d=fpu_valid_o hold=issue_instr_valid_i steps=1

  localparam OPERANDS_PER_INSTR = G6LCCfg.NrRgprPorts / G6LCCfg.NrIssuePorts;
  // CASQ pair-high index: only reachable when OPERANDS_PER_INSTR == 3 (the
  // procedural guards on casq_active ensure that), but slang checks indices
  // statically, so clamp the index to stay in bounds on narrower regfiles.
  localparam int unsigned CASQ_HI_IDX = OPERANDS_PER_INSTR > 2 ? 2 : 0;

  typedef struct packed {
    logic none, load, store, alu, alu2, ctrl_flow, mult, csr, fpu, fpu_vec, cvxif, accel, aes;
  } fus_busy_t;

  // hyp8 g7: spec-arm/producer-tid shadow of the issue packet (same
  // register as the FU valids below).
  logic [G6LCCfg.NrIssuePorts-1:0][1:0] spec_ab_q;
  logic [G6LCCfg.NrIssuePorts-1:0][1:0][G6LCCfg.TRANS_ID_BITS-1:0] ptid_q;

  logic [G6LCCfg.NrIssuePorts-1:0] stall_raw, stall_rs1, stall_rs2, stall_rs3;
  logic [G6LCCfg.NrIssuePorts-1:0] fu_busy;  // functional unit is busy
  fus_busy_t [G6LCCfg.NrIssuePorts-1:0] fus_busy;  // which functional units are considered busy
  // hyp8 WbReserve: the scoreboard's raw result BEFORE the
  // casq/CVXIF/lr_sc/prefix post-processing. The FLU reservation offers
  // on this vector and admits feed back into the final ack; only the
  // final accepted lanes consume a reservation.
  logic [G6LCCfg.NrIssuePorts-1:0] issue_ack_pre;
  logic [G6LCCfg.NrIssuePorts-1:0] res_offer, res_accept, res_admit;
  g6lc_core_pkg::fu_t  [G6LCCfg.NrIssuePorts-1:0] res_fu;
  g6lc_core_pkg::fu_op [G6LCCfg.NrIssuePorts-1:0] res_op;
  logic [G6LCCfg.NrIssuePorts-1:0][G6LCCfg.TRANS_ID_BITS-1:0] res_tid;
  // operands coming from regfile
  logic [G6LCCfg.NrIssuePorts-1:0][G6LCCfg.XLEN-1:0] operand_a_regfile, operand_b_regfile;
  // third operand from fp regfile or gp regfile if NR_RGPR_PORTS == 3
  rs3_len_t [G6LCCfg.NrIssuePorts-1:0] operand_c_regfile, operand_c_gpr;
  rs3_len_t operand_c_fpr;
  // output flipflop (ID <-> EX)
  fu_data_t [G6LCCfg.NrIssuePorts-1:0] fu_data_n, fu_data_q;
  logic               [        G6LCCfg.VLEN-1:0]                   pc_n;
  logic               [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] branch_hart_n;
  logic                                                            is_compressed_instr_n;
  logic                                                            is_zcmt_n;
  branchpredict_sbe_t                                              branch_predict_n;
  logic               [G6LCCfg.NrIssuePorts-1:0][G6LCCfg.XLEN-1:0] imm_forward_rs3;

  logic [G6LCCfg.NrIssuePorts-1:0] alu_valid_n, alu_valid_q;
  logic [G6LCCfg.NrIssuePorts-1:0] aes_valid_n, aes_valid_q;
  logic [G6LCCfg.NrIssuePorts-1:0] mult_valid_n, mult_valid_q;
  logic [G6LCCfg.NrIssuePorts-1:0] fpu_valid_n, fpu_valid_q;
  logic [1:0] fpu_fmt_n, fpu_fmt_q;
  logic [2:0] fpu_rm_n, fpu_rm_q;
  logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] fpu_hart_n, fpu_hart_q;
  logic [G6LCCfg.NrIssuePorts-1:0] alu2_valid_n, alu2_valid_q;
  logic [G6LCCfg.NrIssuePorts-1:0] lsu_valid_n, lsu_valid_q;
  logic [G6LCCfg.NrIssuePorts-1:0] st_agu_valid_n, st_agu_valid_q;
  logic lsu_pipe_q, st_agu_pipe_q;
  // SplitLsuAgu load/store AGU issue class, decoded once off issue_instr_i:
  // the load AGU takes LOAD plus AMO stores (they read memory); the store
  // AGU takes plain non-AMO stores. The two classes partition LOAD|STORE.
  logic [G6LCCfg.NrIssuePorts-1:0] lsu_ld_cls, lsu_st_cls;
  logic [3:0] lsu_inflight;
  logic lsu_full;
  assign lsu_inflight = lsu_count_i + {3'b0, |lsu_valid_q} +
      {3'b0, (HypCfg.SplitLsuAgu ? |st_agu_valid_q : 1'b0)} +
      {3'b0, (HypCfg.LsuAguStages == 2) ? lsu_pipe_q : 1'b0} +
      {3'b0, (HypCfg.SplitLsuAgu && (HypCfg.LsuAguStages == 2)) ? st_agu_pipe_q : 1'b0};
  // With SplitLsuAgu one cycle can push a load AND a store into the depth-8
  // lsu_bypass, so the credit threshold drops to 7 to keep two bypass slots
  // free for the paired push (zero overflow).
  assign lsu_full = !lsu_ready_i ||
      (lsu_inflight >= (HypCfg.SplitLsuAgu ? 4'd7 : 4'd8));
  logic [G6LCCfg.NrIssuePorts-1:0] csr_valid_n, csr_valid_q;
  logic [G6LCCfg.NrIssuePorts-1:0] branch_valid_n, branch_valid_q;
  logic [G6LCCfg.NrIssuePorts-1:0] cvxif_valid_n, cvxif_valid_q;
  logic [31:0] cvxif_off_instr_n, cvxif_off_instr_q;
  logic                                                            cvxif_instruction_valid;

  //RAW detection
  logic [ G6LCCfg.NrIssuePorts-1:0][    G6LCCfg.TRANS_ID_BITS-1:0] idx_hzd_rs1;
  logic [ G6LCCfg.NrIssuePorts-1:0]                                rs1_raw_check;
  logic [ G6LCCfg.NrIssuePorts-1:0]                                rs1_has_raw;
  logic [ G6LCCfg.NrIssuePorts-1:0]                                rs1_fpr;

  logic [ G6LCCfg.NrIssuePorts-1:0][    G6LCCfg.TRANS_ID_BITS-1:0] idx_hzd_rs2;
  logic [ G6LCCfg.NrIssuePorts-1:0]                                rs2_raw_check;
  logic [ G6LCCfg.NrIssuePorts-1:0]                                rs2_has_raw;
  logic [ G6LCCfg.NrIssuePorts-1:0]                                rs2_fpr;

  logic [ G6LCCfg.NrIssuePorts-1:0][    G6LCCfg.TRANS_ID_BITS-1:0] idx_hzd_rs3;
  logic [ G6LCCfg.NrIssuePorts-1:0]                                rs3_raw_check;
  logic [ G6LCCfg.NrIssuePorts-1:0]                                rs3_has_raw;
  logic [ G6LCCfg.NrIssuePorts-1:0]                                rs3_fpr;
  logic [ G6LCCfg.NrIssuePorts-1:0]                                rs3_gpr_cvxif;


  logic [G6LCCfg.NR_SB_ENTRIES-1:0][g6lc_core_pkg::REG_ADDR_SIZE-1:0] rd_list;
  logic [G6LCCfg.NR_SB_ENTRIES-1:0]                                rd_fpr;

  logic [G6LCCfg.NrIssuePorts-1:0]                                rs1_is_not_csr;
  logic [G6LCCfg.NrIssuePorts-1:0]                                rs2_is_not_csr;

  logic [ G6LCCfg.NrIssuePorts-1:0][             G6LCCfg.XLEN-1:0] rs3;

  logic [ G6LCCfg.NrIssuePorts-1:0]                                rs1_valid;
  logic [ G6LCCfg.NrIssuePorts-1:0]                                rs2_valid;
  logic [ G6LCCfg.NrIssuePorts-1:0]                                rs3_valid;

  logic [ G6LCCfg.NrIssuePorts-1:0][             G6LCCfg.XLEN-1:0] rs1_res;
  logic [ G6LCCfg.NrIssuePorts-1:0][             G6LCCfg.XLEN-1:0] rs2_res;
  logic [ G6LCCfg.NrIssuePorts-1:0][             G6LCCfg.XLEN-1:0] rs3_res;

  logic [G6LCCfg.NrIssuePorts-1:0][31:0] tinst_n, tinst_q;  // transformed instruction

  // forwarding signals
  logic [G6LCCfg.NrIssuePorts-1:0] forward_rs1, forward_rs2, forward_rs3;

  // original instruction
  riscv::instruction_t [G6LCCfg.NrIssuePorts-1:0] orig_instr;
  for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++) begin
    

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=issue_read_operands  region=2795  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: aes_valid_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to aes_valid_q
// order expect: alu2_valid_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to alu2_valid_q
// order expect: alu_valid_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to alu_valid_q
// order expect: branch_valid_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to branch_valid_q
// order expect: csr_valid_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to csr_valid_q
// order expect: fpu_fmt_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to fpu_fmt_q
// order expect: fpu_hart_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to fpu_hart_q
// order expect: fpu_rm_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to fpu_rm_q
// order expect: fpu_valid_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to fpu_valid_q
// order expect: lsu_valid_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to lsu_valid_q
// order expect: mult_valid_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to mult_valid_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     aes_valid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     alu2_valid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     alu_valid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     branch_valid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     csr_valid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     fpu_fmt_q <= …; // sv-timing: cycle 1/1 on clk_i
//     fpu_hart_q <= …; // sv-timing: cycle 1/1 on clk_i
//     fpu_rm_q <= …; // sv-timing: cycle 1/1 on clk_i
//     fpu_valid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     lsu_valid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     mult_valid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node10282 c=3.50 slack=0.00 */
//     /* node10283 c=3.50 slack=0.00 */
//     /* node10284 c=3.50 slack=0.00 */
//     /* node10285 c=3.50 slack=0.00 */
//     /* node10286 c=3.50 slack=0.00 */
//     /* node10287 c=3.50 slack=0.00 */
//     /* node10288 c=3.50 slack=0.00 */
//     /* node10289 c=3.50 slack=0.00 */
//     /* node10290 c=3.50 slack=0.00 */
//     /* node10291 c=3.50 slack=0.00 */
//     /* node10292 c=3.50 slack=0.00 */
//     /* node10293 c=3.50 slack=0.00 */
//     /* node10294 c=3.50 slack=0.00 */
//     /* node10295 c=3.50 slack=0.00 */
//     /* node10296 c=3.50 slack=0.00 */
//     /* node10297 c=3.50 slack=0.00 */
//     /* node10298 c=3.50 slack=0.00 */
//     /* node10299 c=3.50 slack=0.00 */
//     /* node10300 c=3.50 slack=0.00 */
//     /* node10301 c=3.50 slack=0.00 */
//     /* node10302 c=3.50 slack=0.00 */
//     /* node10303 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=issue_read_operands  region=2798  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: lr_sc_pair_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to lr_sc_pair_q
// order expect: lr_sc_tid_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to lr_sc_tid_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     lr_sc_pair_q <= …; // sv-timing: cycle 1/1 on clk_i
//     lr_sc_tid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node10320 c=3.50 slack=0.00 */
//     /* node10321 c=3.50 slack=0.00 */
//     /* node10322 c=3.50 slack=0.00 */
//     /* node10323 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=issue_read_operands  region=2806  makespan=10.500 FO4  cycle_count=2  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: casq_exp_hi_q  ready_cycle=2  ready_fo4=10.500  OpenSTA: report_timing -from clk_i -to casq_exp_hi_q
// order expect: casq_exp_lo_q  ready_cycle=2  ready_fo4=10.500  OpenSTA: report_timing -from clk_i -to casq_exp_lo_q
// order expect: casq_new_hi_q  ready_cycle=2  ready_fo4=10.500  OpenSTA: report_timing -from clk_i -to casq_new_hi_q
// order expect: casq_new_lo_q  ready_cycle=2  ready_fo4=10.500  OpenSTA: report_timing -from clk_i -to casq_new_lo_q
// order expect: casq_phase_q  ready_cycle=2  ready_fo4=9.500  OpenSTA: report_timing -from clk_i -to casq_phase_q
// order expect: casq_ready_q  ready_cycle=2  ready_fo4=10.500  OpenSTA: report_timing -from clk_i -to casq_ready_q
// --- factor stage 1/2  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 1: no capture on this edge (slack) */
//     /* node10341 c=3.50 slack=7.00 */
//     /* node10342 c=3.50 slack=7.00 */
//     /* node10343 c=3.50 slack=7.00 */
//     /* node10344 c=3.50 slack=7.00 */
//     /* node10345 c=3.50 slack=7.00 */
//     /* node10346 c=3.50 slack=7.00 */
//     /* node10347 c=4.50 slack=6.00 */
//     /* node10348 c=4.50 slack=6.00 */
//   end
// end
// --- factor stage 2/2  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     casq_exp_hi_q <= …; // sv-timing: cycle 2/2 on clk_i
//     casq_exp_lo_q <= …; // sv-timing: cycle 2/2 on clk_i
//     casq_new_hi_q <= …; // sv-timing: cycle 2/2 on clk_i
//     casq_new_lo_q <= …; // sv-timing: cycle 2/2 on clk_i
//     casq_phase_q <= …; // sv-timing: cycle 2/2 on clk_i
//     casq_ready_q <= …; // sv-timing: cycle 2/2 on clk_i
//     /* node10349 c=9.50 slack=1.00 */
//     /* node10350 c=9.50 slack=1.00 */
//     /* node10351 c=9.50 slack=1.00 */
//     /* node10352 c=10.50 slack=0.00 */
//     /* node10353 c=10.50 slack=0.00 */
//     /* node10354 c=10.50 slack=0.00 */
//     /* node10355 c=10.50 slack=0.00 */
//     /* node10356 c=10.50 slack=0.00 */
//     /* node10357 c=10.50 slack=0.00 */
//     /* node10358 c=9.50 slack=1.00 */
//     /* node10359 c=9.50 slack=1.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=issue_read_operands  region=2820  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: alu_bypass_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to alu_bypass_q
// order expect: branch_hart_o  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to branch_hart_o
// order expect: branch_predict_o  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to branch_predict_o
// order expect: fu_data_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to fu_data_q
// order expect: is_compressed_instr_o  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to is_compressed_instr_o
// order expect: is_zcmt_o  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to is_zcmt_o
// order expect: orig_instr_aes_bits  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to orig_instr_aes_bits
// order expect: pc_o  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to pc_o
// order expect: tinst_q  ready_cycle=1  ready_fo4=0.000  OpenSTA: report_timing -from clk_i -to tinst_q
// order expect: x_transaction_rejected_o  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to x_transaction_rejected_o
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     alu_bypass_q <= …; // sv-timing: cycle 1/1 on clk_i
//     branch_hart_o <= …; // sv-timing: cycle 1/1 on clk_i
//     branch_predict_o <= …; // sv-timing: cycle 1/1 on clk_i
//     fu_data_q <= …; // sv-timing: cycle 1/1 on clk_i
//     is_compressed_instr_o <= …; // sv-timing: cycle 1/1 on clk_i
//     is_zcmt_o <= …; // sv-timing: cycle 1/1 on clk_i
//     orig_instr_aes_bits <= …; // sv-timing: cycle 1/1 on clk_i
//     pc_o <= …; // sv-timing: cycle 1/1 on clk_i
//     tinst_q <= …; // sv-timing: cycle 1/1 on clk_i
//     x_transaction_rejected_o <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node10394 c=3.50 slack=0.00 */
//     /* node10395 c=0.00 slack=3.50 */
//     /* node10396 c=3.50 slack=0.00 */
//     /* node10397 c=3.50 slack=0.00 */
//     /* node10398 c=3.50 slack=0.00 */
//     /* node10399 c=3.50 slack=0.00 */
//     /* node10400 c=3.50 slack=0.00 */
//     /* node10401 c=3.50 slack=0.00 */
//     /* node10402 c=3.50 slack=0.00 */
//     /* node10403 c=3.50 slack=0.00 */
//     /* node10404 c=3.50 slack=0.00 */
//     /* node10405 c=3.50 slack=0.00 */
//     /* node10406 c=0.00 slack=3.50 */
//     /* node10407 c=3.50 slack=0.00 */
//     /* node10408 c=3.50 slack=0.00 */
//     /* node10409 c=3.50 slack=0.00 */
//     /* node10410 c=3.50 slack=0.00 */
//     /* node10411 c=3.50 slack=0.00 */
//     /* node10412 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
assign orig_instr[i] = riscv::instruction_t'(orig_instr_i[i]);
  end

  // ALU-ALU bypass signals
  alu_bypass_t alu_bypass, alu_bypass_n, alu_bypass_q;
  logic is_alu_bypass;
  logic [G6LCCfg.NrIssuePorts-1:0] use_alu2;

  // CVXIF Signals
  logic cvxif_req_allowed;
  logic x_transaction_rejected, x_transaction_rejected_n;
  logic [OPERANDS_PER_INSTR-1:0] rs_valid;
  logic [OPERANDS_PER_INSTR-1:0][G6LCCfg.XLEN-1:0] rs;

  cvxif_issue_register_commit_if_driver #(
      .G6LCCfg       (G6LCCfg),
      .x_issue_req_t (x_issue_req_t),
      .x_issue_resp_t(x_issue_resp_t),
      .x_register_t  (x_register_t),
      .x_commit_t    (x_commit_t)
  ) i_cvxif_issue_register_commit_if_driver (
      .clk_i           (clk_i),
      .rst_ni          (rst_ni),
      .flush_i         (flush_i),
      .hart_id_i       (hart_id_i),
      .issue_ready_i   (x_issue_ready_i),
      .issue_resp_i    (x_issue_resp_i),
      .issue_valid_o   (x_issue_valid_o),
      .issue_req_o     (x_issue_req_o),
      .register_ready_i(x_register_ready_i),
      .register_valid_o(x_register_valid_o),
      .register_o      (x_register_o),
      .commit_valid_o  (x_commit_valid_o),
      .commit_o        (x_commit_o),
      .valid_i         (cvxif_instruction_valid),
      .x_off_instr_i   (orig_instr_i[0]),
      .x_trans_id_i    (issue_instr_i[0].trans_id),
      .register_i      (rs),
      .rs_valid_i      (rs_valid)
  );
  if (OPERANDS_PER_INSTR == 3) begin
    assign rs_valid = {~stall_rs3[0], ~stall_rs2[0], ~stall_rs1[0]};
    assign rs = {fu_data_n[0].imm, fu_data_n[0].operand_b, fu_data_n[0].operand_a};
  end else begin
    assign rs_valid = {~stall_rs2[0], ~stall_rs1[0]};
    assign rs = {fu_data_n[0].operand_b, fu_data_n[0].operand_a};
  end

  // TODO check only for 1st instruction ??
  // Allow a cvxif transaction if we WaW condition are ok.
  // Port 0 only, and check_cfg forbids CvxifEn with NrIssuePorts>1: a CVXIF op
  // arriving on any other port would never be offered to the coprocessor.
  assign cvxif_req_allowed = (issue_instr_i[0].fu == CVXIF);
  assign cvxif_instruction_valid = !issue_instr_i[0].ex.valid && issue_instr_valid_i[0] && cvxif_req_allowed;
  assign x_transaction_accepted_o = x_issue_valid_o && x_issue_ready_i && x_issue_resp_i.accept;
  assign x_transaction_rejected = x_issue_valid_o && x_issue_ready_i && ~x_issue_resp_i.accept;
  assign x_issue_writeback_o = x_issue_resp_i.writeback;
  assign x_id_o = x_issue_req_o.id;

  // ID <-> EX registers

  for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++) begin
    assign rs1_forwarding_o[i] = fu_data_n[i].operand_a[G6LCCfg.VLEN-1:0];  //forwarding or unregistered rs1 value
    assign rs2_forwarding_o[i] = fu_data_n[i].operand_b[G6LCCfg.VLEN-1:0];  //forwarding or unregistered rs2 value
    assign rvfi_rs1_o[i] = fu_data_n[i].operand_a;
    assign rvfi_rs2_o[i] = fu_data_n[i].operand_b;
    assign rvfi_operand_valid_o[i] = issue_ack_o[i];
    assign rvfi_operand_tid_o[i] = issue_instr_i[i].trans_id;
  end

  assign alu_bypass_o = alu_bypass_q;
  assign fu_data_o = fu_data_q;
  assign alu_valid_o = alu_valid_q;
  assign aes_valid_o = aes_valid_q;
  assign branch_valid_o = branch_valid_q;
  assign lsu_valid_o = lsu_valid_q;
  assign st_agu_valid_o = st_agu_valid_q;
  assign csr_valid_o = csr_valid_q;
  assign mult_valid_o = mult_valid_q;
  assign fpu_valid_o = fpu_valid_q;
  assign fpu_fmt_o = fpu_fmt_q;
  assign fpu_rm_o = fpu_rm_q;
  assign fpu_hart_o = fpu_hart_q;
  assign alu2_valid_o = alu2_valid_q;
  assign cvxif_valid_o = G6LCCfg.CvxifEn ? cvxif_valid_q : '0;
  assign cvxif_off_instr_o = G6LCCfg.CvxifEn ? cvxif_off_instr_q : '0;

  // pragma translate_off
  // Port-0 steering contract (config_pkg check_cfg relies on it): a CVXIF-class
  // instruction is never issued from a port other than 0, whatever the issue width.
  // Its illegal-instruction trap therefore always reaches the coprocessor handshake.
  if (G6LCCfg.CvxifEn && G6LCCfg.NrIssuePorts > 1) begin : gen_cvxif_port0_contract
    always_ff @(posedge clk_i) if (rst_ni) begin
      for (int unsigned p = 1; p < G6LCCfg.NrIssuePorts; p++) begin
        assert (!cvxif_valid_o[p])
          else $error("issue_read_operands: CVXIF instruction issued from port %0d (port-0 steering broken)", p);
        assert (!(issue_instr_valid_i[p] && issue_ack_o[p] && issue_instr_i[p].fu == CVXIF))
          else $error("issue_read_operands: CVXIF instruction acknowledged on port %0d", p);
      end
    end
  end
  if (G6LCCfg.EnableAccelerator && G6LCCfg.NrIssuePorts > 1) begin : gen_accel_port0_contract
    always_ff @(posedge clk_i) if (rst_ni) begin
      for (int unsigned p = 1; p < G6LCCfg.NrIssuePorts; p++) begin
        assert (!(issue_instr_valid_i[p] && issue_ack_o[p] && issue_instr_i[p].fu == ACCEL))
          else $error("issue_read_operands: ACCEL instruction acknowledged on port %0d (port-0 steering broken)", p);
      end
    end
  end
  // pragma translate_on
  assign stall_issue_o = stall_raw[0];
  assign tinst_o = G6LCCfg.RVH ? tinst_q : '0;

  // ALU bypass signals (port0→port1 only; requires at least dual-issue).
  // Both lanes must hold a valid instruction: a same-cycle forward is only
  // defined while the port-0 producer actually issues this cycle (under OoO
  // a drained lane keeps its last record, whose stale fu/rd would alias).
  if (G6LCCfg.ALUBypass && G6LCCfg.NrIssuePorts > 1) begin
    assign is_alu_bypass =
      issue_instr_valid_i[0] && issue_instr_valid_i[1] &&
      (issue_instr_i[0].fu == ALU && issue_instr_i[1].fu == ALU) &&
      !((issue_instr_i[0].op inside {CPOP, CPOPW}) || (issue_instr_i[1].op inside {CPOP, CPOPW}));
  end else begin
    assign is_alu_bypass = 1'b0;
  end

  // hyp8: port 0 stays on ALU0. A non-zero port's LAT_ALU_LOW is ALU2.
  // That pipe has no staggered A3 taps, so ALU-full stays on ALU0. The
  // IQ reserved FPU_WB (not FLU_WB) for the ALU2 winner; this bit is what
  // makes alu2_valid_n fire and keeps the op off the shared one-cycle pick.
  // The !WbReserve arm is the legacy fus_busy steer.
  if (G6LCCfg.SuperscalarEn && G6LCCfg.NrALUs >= 2 && G6LCCfg.NrIssuePorts > 1 &&
      !HypCfg.WbReserve) begin
    // Prefer secondary ALU unless bypass / FPU on port 1 forces primary.
    for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++) begin
      assign use_alu2[i] = is_alu_bypass ||
                               (issue_instr_valid_i[1] &&
                                (issue_instr_i[1].fu inside {FPU, FPU_VEC}))
                               ? fus_busy[i].alu : !fus_busy[i].alu2;
    end
  end else if (G6LCCfg.SuperscalarEn && G6LCCfg.NrALUs >= 2 &&
               G6LCCfg.NrIssuePorts > 1) begin
    for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++) begin : gen_alu2_wb
      if (i == 0 && !G6LCCfg.MultiAluWbEn) begin : gen_p0
        assign use_alu2[i] = 1'b0;
      end else begin : gen_pn
        logic op_alu_low;
        always_comb begin : p_alu_low
          unique case (issue_instr_i[i].op)
            ADD, SUB, ADDW, SUBW, XORL, ORL, ANDL, ANDN, ORN, XNOR,
            SH1ADD, SH2ADD, SH3ADD, SH1ADDUW, SH2ADDUW, SH3ADDUW, ADDUW: op_alu_low = 1'b1;
            default: op_alu_low = 1'b0;
          endcase
        end
        assign use_alu2[i] = issue_instr_valid_i[i] &&
                             (issue_instr_i[i].fu == ALU) && op_alu_low;
      end
    end
  end else begin
    assign use_alu2 = '0;
  end

  // ---------------
  // Issue Stage
  // ---------------

  // T50: FLU writeback-port reservation for the multiplier's product. A MULT
  // acknowledged at decision cycle t drives mult_valid_q (the multiplier's
  // input) at t+1 and its product reaches the shared FLU port MultStages
  // cycles later, at t+1+MultStages. A one-cycle FLU op (ALU / branch / CSR /
  // AES) acknowledged at t' writes back at t'+1, and ex_stage's result mux
  // prefers it — so an acknowledgement at t' = t + MultStages silently drops
  // the product (the scoreboard entry stays `issued`, the core hangs). The
  // upstream rule (`|mult_valid_q`, i.e. t' = t+1) is exact only for the
  // one-register multiplier; carry the issue pulse MultStages-1 more cycles
  // and block the one-cycle classes in the colliding cycle only. Divisions
  // ride the same pulse (harmless: their completion is guarded by
  // mult_ready_i going low for the whole division).
  // hyp8: under HypCfg.WbReserve the g6lc_flu_reserve table already
  // reserves the multiplier's publication slot (offset 1 + ooo_flu_cycles
  // per class), so the legacy one-register rule stays; the lag shift
  // register repairs only the !WbReserve structural-hazard arm.
  localparam int unsigned MulWbLag =
      (g6lc_hyp_pkg::hyp_mult_stages(HypCfg, G6LCCfg.MultStages) > 1)
          ? g6lc_hyp_pkg::hyp_mult_stages(HypCfg, G6LCCfg.MultStages) - 1 : 0;
  logic mult_wb_block;
  if (!HypCfg.WbReserve && MulWbLag > 0) begin : gen_mul_wb_block_lag
    logic [MulWbLag-1:0] mult_issued_sr_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        mult_issued_sr_q <= '0;
      end else begin
        mult_issued_sr_q[0] <= |mult_valid_q;
        for (int unsigned s = 1; s < MulWbLag; s++) begin
          mult_issued_sr_q[s] <= mult_issued_sr_q[s-1];
        end
      end
    end
    assign mult_wb_block = mult_issued_sr_q[MulWbLag-1];
  end else begin : gen_mul_wb_block_direct
    assign mult_wb_block = HypCfg.WbReserve ? 1'b0 : (|mult_valid_q);
  end

  always_comb begin : structural_hazards
    fus_busy = '0;
    // CVXIF is always ready to try a new transaction on 1st issue port
    // If a transaction is already pending then we stall until the transaction is done.(issue_ack_o[0] = 0)
    // Since we can not have two CVXIF instruction on 1st issue port, CVXIF is always ready for the pending instruction.
    if (!flu_ready_i) begin
      fus_busy[0].alu = 1'b1;
      fus_busy[0].aes = 1'b1;
      fus_busy[0].ctrl_flow = 1'b1;
      fus_busy[0].csr = 1'b1;
      fus_busy[0].mult = 1'b1;
    end

    // OoO: the CSR buffer holds two outstanding entries, so csr_ready is a
    // table credit and no longer rides flu_ready_i (which would block ALU/CF).
    if (G6LCCfg.OoOEn && !csr_ready_i) fus_busy[0].csr = 1'b1;

    // after a multiplication was issued we can only issue another multiplication
    // otherwise we will get contentions on the fixed latency bus
    // T50: the contention cycle follows the multiplier's depth (mult_wb_block
    // below) — `|mult_valid_q` is the MultStages == 1 case only.
    if (mult_wb_block) begin
      fus_busy[0].alu = 1'b1;
      fus_busy[0].aes = 1'b1;
      fus_busy[0].ctrl_flow = 1'b1;
      fus_busy[0].csr = 1'b1;
    end

    if (G6LCCfg.FpPresent && !fpu_ready_i) begin
      fus_busy[0].fpu = 1'b1;
      fus_busy[0].fpu_vec = 1'b1;
    end

    // Occupancy is outside this process. Inside, it is one bit, same
    // shape as the old ready/strobe test. Depth is 4: count is posts
    // already queued, lsu_valid_q and lsu_pipe_q are the two grants
    // still in the AGU shadow. A new grant waits only when those sum
    // to 4, or when lsu_ready_i says the queue is full.
    if (lsu_full) begin
      fus_busy[0].load  = 1'b1;
      fus_busy[0].store = 1'b1;
    end

    if (G6LCCfg.SuperscalarEn) begin
      if (fpu_early_valid_i) begin
        fus_busy[0].alu2 = 1'b1;
      end

      // Propagate structural hazards port-by-port (in-order multi-issue).
      //
      // Soft-ladder / monorepo-soak integration (R3a cont.6/14/15/18, hang-6/7):
      // Under SuperscalarEn, CTRL_FLOW / ALU / MULT / FPU / LOAD / STORE still
      // block a younger op that would share their pipe. The one LSU packet
      // (shared TLB and depth-2 bypass) is the exception: an older ALU,
      // branch, multiply, or non-memory FP op does not hold it, so one
      // younger load or store keeps port 0's real credit. A second memory
      // op stays blocked. CSR/CVXIF remain port-0 only. A second core is
      // another core instance, not a second packet on this LSU. See
      // architecture/multi-threading/soft-ladder/monorepo-soak-integration.md.
      // r42-T item 17 countercase: two "per-port independent hold"
      // rewrites (pair-wise fu decode, then shared lane_lock/lane_none
      // prefix-OR) both measured 46.4 FO4 vs 28.0 for this prefix copy
      // on analyze-ghz-r4 — the fus_busy[p-1] copy is wires in the
      // mut form, so breaking the chain buys nothing while the '1
      // override adds a select the case didn't need. Reverted (T1).
      for (int unsigned p = 1; p < G6LCCfg.NrIssuePorts; p++) begin
        fus_busy[p] = fus_busy[p-1];

        // CSR / CVXIF / ACCEL (Ara) only on port 0
        fus_busy[p].csr   = 1'b1;
        fus_busy[p].cvxif = 1'b1;
        fus_busy[p].accel = 1'b1;

        // The in-order dual-issue throttle keys on the OLDER lane's
        // presented record and must only apply while that lane holds a
        // valid instruction this cycle. Under OoO the lanes drain
        // independently: issue_instr_i[p-1] keeps its last presented record
        // after the lane empties, and a stale fu would hold fus_busy[p] =
        // '1 forever -- first port-1 presentation deadlocked commit
        // (h33: stale port-0 STORE blocked tid 20's ALU c.nop).
        if (issue_instr_valid_i[p-1]) begin
          unique case (issue_instr_i[p-1].fu)
            NONE: fus_busy[p].none = 1'b1;
            CTRL_FLOW: begin
              // Full post-CF serialize under SS. This loop is already
              // inside if (SuperscalarEn), so the else never runs. A wide
              // '1 there was the 14.5 arm (the op compare sat on the
              // guard). The 1-bit else keeps the case exclusive.
              if (G6LCCfg.SuperscalarEn) fus_busy[p] = '1;
              else fus_busy[p].none = 1'b1;
            end
            ALU: begin
              // One ALU issue/cycle under SS until dual-WB clean.
              // A younger load/store does not read this '1; see lsu_hold.
              if (G6LCCfg.SuperscalarEn) fus_busy[p] = '1;
              else fus_busy[p].none = 1'b1;
            end
            CSR: fus_busy[p] = '1;
            MULT: begin
              fus_busy[p].mult = 1'b1;
              if (G6LCCfg.SuperscalarEn) fus_busy[p] = '1;
            end
            FPU, FPU_VEC: begin
              fus_busy[p].fpu = 1'b1;
              fus_busy[p].fpu_vec = 1'b1;
              if (issue_instr_i[p].op inside {[FLD : FSB]}) begin
                fus_busy[p].load  = 1'b1;
                fus_busy[p].store = 1'b1;
              end
              if (G6LCCfg.SuperscalarEn) fus_busy[p] = '1;
            end
            LOAD, STORE: begin
              // Includes AMO (STORE FU). Full LSU serialize under SS.
              fus_busy[p].load  = 1'b1;
              fus_busy[p].store = 1'b1;
              if (issue_instr_i[p-1].op inside {[FLD : FSB]}) begin
                fus_busy[p].fpu = 1'b1;
                fus_busy[p].fpu_vec = 1'b1;
              end
              if (G6LCCfg.SuperscalarEn) begin
                fus_busy[p] = '1;
              end
            end
            CVXIF: ;
            ACCEL: ;
            default: ;
          endcase
        end
      end
    end
  end

  // select the right busy signal
  // this obviously depends on the functional unit we need
  // Holds are outside the fus_busy case. The '1 there marks every
  // younger unit busy. These bits keep only the pipe the older op
  // actually uses, plus port 0's real credit (flu_ready, mul in
  // flight, LSU occupancy, fpu_ready). One LSU translation per cycle.
  // ALU0 / branch / CSR / AES share the one-cycle pipe. ALU2 does not.
  // A multiply and an FP arithmetic op have their own pipes.
  for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++) begin : gen_fu_busy
    logic lsu_hold, ld_hold, st_hold, alu_pipe_hold, mul_hold, fp_hold;
    if (i == 0) begin : gen_lsu0
      assign lsu_hold      = fus_busy[0].load;
      assign ld_hold       = fus_busy[0].load;
      assign st_hold       = fus_busy[0].load;
      assign alu_pipe_hold = fus_busy[0].alu;
      assign mul_hold      = fus_busy[0].mult;
      assign fp_hold       = fus_busy[0].fpu;
    end else begin : gen_lsu_n
      logic older_fp_mem, older_one_cycle;
      assign older_fp_mem = (issue_instr_i[i-1].fu == FPU ||
                             issue_instr_i[i-1].fu == FPU_VEC) &&
                            (issue_instr_i[i-1].op inside {[FLD : FSB]});
      assign older_one_cycle = issue_instr_valid_i[i-1] &&
          (((issue_instr_i[i-1].fu == ALU) && !(G6LCCfg.SuperscalarEn && use_alu2[i-1])) ||
           (issue_instr_i[i-1].fu == CTRL_FLOW) ||
           (issue_instr_i[i-1].fu == CSR) ||
           (issue_instr_i[i-1].fu == AES));
      assign lsu_hold = fus_busy[0].load ||
          (issue_instr_valid_i[i-1] &&
           ((issue_instr_i[i-1].fu == LOAD) ||
            (issue_instr_i[i-1].fu == STORE) ||
            older_fp_mem));
      // SplitLsuAgu: adjacent load and plain store use disjoint AGUs, so only
      // an older op of the SAME AGU class (or FP mem) blocks port i.
      assign ld_hold = HypCfg.SplitLsuAgu
          ? (fus_busy[0].load ||
             (issue_instr_valid_i[i-1] && (lsu_ld_cls[i-1] || older_fp_mem)))
          : lsu_hold;
      assign st_hold = HypCfg.SplitLsuAgu
          ? (fus_busy[0].load ||
             (issue_instr_valid_i[i-1] && (lsu_st_cls[i-1] || older_fp_mem)))
          : lsu_hold;
      assign alu_pipe_hold = fus_busy[0].alu || fus_busy[0].ctrl_flow ||
                             older_one_cycle;
      assign mul_hold = fus_busy[0].mult ||
          (issue_instr_valid_i[i-1] && (issue_instr_i[i-1].fu == MULT));
      assign fp_hold = fus_busy[0].fpu ||
          (issue_instr_valid_i[i-1] &&
           ((issue_instr_i[i-1].fu == FPU) ||
            (issue_instr_i[i-1].fu == FPU_VEC)));
    end
    always_comb begin
      unique case (issue_instr_i[i].fu)
        NONE: fu_busy[i] = fus_busy[i].none;
        ALU: begin
          // ALU2 was admitted by the IQ window. A younger ALU-full
          // uses ALU0 only when that pipe is actually taken.
          if (G6LCCfg.SuperscalarEn && use_alu2[i]) fu_busy[i] = 1'b0;
          else fu_busy[i] = alu_pipe_hold;
        end
        CTRL_FLOW: fu_busy[i] = (i == 0) ? fus_busy[i].ctrl_flow
                                         : alu_pipe_hold;
        CSR: fu_busy[i] = fus_busy[i].csr;
        MULT: fu_busy[i] = mul_hold;
        LOAD:  fu_busy[i] = ld_hold;
        STORE: fu_busy[i] = (HypCfg.SplitLsuAgu && lsu_st_cls[i]) ? st_hold : ld_hold;
        CVXIF: fu_busy[i] = fus_busy[i].cvxif;
        ACCEL: fu_busy[i] = fus_busy[i].accel;
        AES: fu_busy[i] = (i == 0) ? fus_busy[i].aes : alu_pipe_hold;
        default:
        if (G6LCCfg.FpPresent) begin
          unique case (issue_instr_i[i].fu)
            FPU: fu_busy[i] = (i == 0) ? fus_busy[i].fpu : fp_hold;
            FPU_VEC: fu_busy[i] = (i == 0) ? fus_busy[i].fpu_vec : fp_hold;
            default: fu_busy[i] = 1'b0;
          endcase
        end else begin
          fu_busy[i] = 1'b0;
        end
      endcase
    end
  end

  // Shared inline exclusive unique-case FP/AMO op-class decodes per issue port (2.5 FO4 vs 10+ FO4 FunctionTiming!)
  logic [G6LCCfg.NrIssuePorts-1:0] op_is_amo_p, op_is_rd_fpr_p;
  for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++) begin : gen_rs_fpr
    logic r1_fp, r2_fp, r3_fp, rd_fp, amo_p;
    always_comb begin : p_r1_fp
      unique case (issue_instr_i[i].op) inside
        [FMUL : FNMADD], FCVT_F2I, FCVT_F2F, FSGNJ, FMV_F2X, FCMP, FCLASS,
        FROUND, FROUNDNX, FCVTMOD, [VFMIN : VFCPKCD_D], ACCEL_OP_FS1: r1_fp = G6LCCfg.FpPresent;
        default: r1_fp = 1'b0;
      endcase
    end
    always_comb begin : p_r2_fp
      unique case (issue_instr_i[i].op) inside
        [FSD : FSB], [FADD : FMIN_MAX], [FMADD : FNMADD], FCVT_F2F,
        [FSGNJ : FMV_F2X], FCMP, [VFMIN : VFCPKCD_D]: r2_fp = G6LCCfg.FpPresent;
        default: r2_fp = 1'b0;
      endcase
    end
    always_comb begin : p_r3_fp
      unique case (issue_instr_i[i].op) inside
        [FADD : FSUB], [FMADD : FNMADD], [VFCPKAB_S : VFCPKCD_D]: r3_fp = G6LCCfg.FpPresent;
        default: r3_fp = 1'b0;
      endcase
    end
    always_comb begin : p_rd_fp
      unique case (issue_instr_i[i].op) inside
        [FLD : FLB], [FADD : FNMADD], FCVT_I2F, FCVT_F2F, FSGNJ, FMV_X2F,
        FLI, FROUND, FROUNDNX, [VFMIN : VFSGNJX], [VFCPKAB_S : VFCPKCD_D], ACCEL_OP_FD: rd_fp = G6LCCfg.FpPresent;
        default: rd_fp = 1'b0;
      endcase
    end
    always_comb begin : p_amo_p
      unique case (issue_instr_i[i].op) inside
        [AMO_LRW : AMO_CASQ]: amo_p = G6LCCfg.RVA;
        default:              amo_p = 1'b0;
      endcase
    end
    assign rs1_fpr[i]      = r1_fp;
    assign rs2_fpr[i]      = r2_fp;
    assign rs3_fpr[i]      = r3_fp;
    assign op_is_rd_fpr_p[i] = rd_fp;
    assign op_is_amo_p[i]  = amo_p;
    // A119: generate-specialize third GPR source (CVXIF / Zacas AMOCAS) and
    // inline the 3-way opcode equality so disabled CVXIF folds away cleanly.
    if (OPERANDS_PER_INSTR == 3) begin : gen_rs3_gpr
      logic rs3_cvx_i, rs3_cas_i;
      if (G6LCCfg.CvxifEn) begin : gen_cvx_on
        assign rs3_cvx_i = (issue_instr_i[i].op == OFFLOAD);
      end else begin : gen_cvx_off
        assign rs3_cvx_i = 1'b0;
      end
      if (G6LCCfg.RVZacas) begin : gen_cas_on
        assign rs3_cas_i = (issue_instr_i[i].op == AMO_CASW) ||
                           (issue_instr_i[i].op == AMO_CASD) ||
                           (issue_instr_i[i].op == AMO_CASQ);
      end else begin : gen_cas_off
        assign rs3_cas_i = 1'b0;
      end
      assign rs3_gpr_cvxif[i] = rs3_cvx_i | rs3_cas_i;
    end else begin : gen_rs3_gpr_off
      assign rs3_gpr_cvxif[i] = 1'b0;
    end
  end

  // ----------------------------------
  // Renaming
  // ----------------------------------
  logic [G6LCCfg.NR_SB_ENTRIES-1:0][$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] rd_hart;
  logic [G6LCCfg.NR_SB_ENTRIES-1:0] sbe_vnoamo_vec, sbe_nocsr_vec, sbe_noamo_vec;
  for (genvar i = 0; i < G6LCCfg.NR_SB_ENTRIES; i++) begin
    logic sbe_rd_fp, sbe_amo;
    always_comb begin : p_sbe_rdfp
      unique case (fwd_i.sbe[i].op) inside
        [FLD : FLB], [FADD : FNMADD], FCVT_I2F, FCVT_F2F, FSGNJ, FMV_X2F,
        FLI, FROUND, FROUNDNX, [VFMIN : VFSGNJX], [VFCPKAB_S : VFCPKCD_D], ACCEL_OP_FD: sbe_rd_fp = G6LCCfg.FpPresent;
        default: sbe_rd_fp = 1'b0;
      endcase
    end
    always_comb begin : p_sbe_amo
      unique case (fwd_i.sbe[i].op) inside
        [AMO_LRW : AMO_CASQ]: sbe_amo = G6LCCfg.RVA;
        default:              sbe_amo = 1'b0;
      endcase
    end
    assign rd_list[i]        = fwd_i.sbe[i].rd;
    assign rd_fpr[i]         = sbe_rd_fp;
    assign rd_hart[i]        = fwd_i.sbe[i].hart_id;
    assign sbe_noamo_vec[i]  = ~sbe_amo;
    assign sbe_vnoamo_vec[i] = fwd_i.sbe[i].valid && !fwd_i.sbe[i].ex.valid && !sbe_amo;
    assign sbe_nocsr_vec[i]  = (fwd_i.sbe[i].fu != g6lc_core_pkg::CSR);
  end

  for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++) begin : gen_raw_checks
    raw_checker #(
        .G6LCCfg(G6LCCfg)
    ) i_rs1_last_raw (
        .clk_i(clk_i),
        .rst_ni(rst_ni),
        .rs_i(issue_instr_i[i].rs1),
        .rs_fpr_i(rs1_fpr[i]),
        .rd_i(rd_list),
        .rd_fpr_i(rd_fpr),
        .still_issued_i(fwd_i.still_issued),
        .issue_pointer_i(fwd_i.issue_pointer),
        .rs_hart_i(issue_instr_i[i].hart_id),
        .rd_hart_i(rd_hart),
        .idx_o(idx_hzd_rs1[i]),
        .valid_o(rs1_raw_check[i])
    );
    assign rs1_has_raw[i] = rs1_raw_check[i] && !issue_instr_i[i].use_zimm;

    raw_checker #(
        .G6LCCfg(G6LCCfg)
    ) i_rs2_last_raw (
        .clk_i(clk_i),
        .rst_ni(rst_ni),
        .rs_i(issue_instr_i[i].rs2),
        .rs_fpr_i(rs2_fpr[i]),
        .rd_i(rd_list),
        .rd_fpr_i(rd_fpr),
        .still_issued_i(fwd_i.still_issued),
        .issue_pointer_i(fwd_i.issue_pointer),
        .rs_hart_i(issue_instr_i[i].hart_id),
        .rd_hart_i(rd_hart),
        .idx_o(idx_hzd_rs2[i]),
        .valid_o(rs2_raw_check[i])
    );
    assign rs2_has_raw[i] = rs2_raw_check[i];

    raw_checker #(
        .G6LCCfg(G6LCCfg)
    ) i_rs3_last_raw (
        .clk_i(clk_i),
        .rst_ni(rst_ni),
        .rs_i(issue_instr_i[i].result[g6lc_core_pkg::REG_ADDR_SIZE-1:0]),
        .rs_fpr_i(rs3_fpr[i]),
        .rd_i(rd_list),
        .rd_fpr_i(rd_fpr),
        .still_issued_i(fwd_i.still_issued),
        .issue_pointer_i(fwd_i.issue_pointer),
        .rs_hart_i(issue_instr_i[i].hart_id),
        .rd_hart_i(rd_hart),
        .idx_o(idx_hzd_rs3[i]),
        .valid_o(rs3_raw_check[i])
    );
    assign rs3_has_raw[i] = rs3_raw_check[i] && (rs3_fpr[i] || rs3_gpr_cvxif[i]);
  end

  // ----------------------------------
  // Read Operands (a.k.a forwarding)
  // ----------------------------------
  // A20/A118/A146: direct per-issue-port writeback tag compare and data gather
  // in parallel with sbe[idx_hzd_*] lookup. Replaces the 64-slot gen_fwd_slot
  // writeback broadcast (which drove 64+ loads per wb bit and chained a 64:1
  // mux behind the 4-way wb gather) while preserving highest-port-wins wb
  // priority and bit-exact fallback (`wb_g | ({XLEN{~(|wb_h)}} & sbe_d)`).
  for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++) begin : gen_port_fwd_v
    logic [G6LCCfg.NrWbPorts-1:0] wb_h1, wb_h2, wb_h3;
    logic [G6LCCfg.NrWbPorts-1:0] wb_w1, wb_w2, wb_w3;
    logic [G6LCCfg.NrWbPorts-1:0][G6LCCfg.XLEN-1:0] wb_t1, wb_t2, wb_t3;
    logic [G6LCCfg.XLEN-1:0] wb_g1, wb_g2, wb_g3;
    logic [G6LCCfg.XLEN-1:0] sbe_d1, sbe_d2, sbe_d3;
    logic sbe_v1, sbe_v2, sbe_v3;
    logic no_amo1, no_amo2, no_amo3;
    for (genvar w = 0; w < G6LCCfg.NrWbPorts; w++) begin : gen_pwb
      assign wb_h1[w] = fwd_i.wb[w].valid && !fwd_i.wb[w].ex_valid &&
                        (fwd_i.wb[w].trans_id == idx_hzd_rs1[i]);
      assign wb_h2[w] = fwd_i.wb[w].valid && !fwd_i.wb[w].ex_valid &&
                        (fwd_i.wb[w].trans_id == idx_hzd_rs2[i]);
      assign wb_h3[w] = fwd_i.wb[w].valid && !fwd_i.wb[w].ex_valid &&
                        (fwd_i.wb[w].trans_id == idx_hzd_rs3[i]);
      if (w == G6LCCfg.NrWbPorts - 1) begin : gen_wtop
        assign wb_w1[w] = wb_h1[w];
        assign wb_w2[w] = wb_h2[w];
        assign wb_w3[w] = wb_h3[w];
      end else begin : gen_wlo
        assign wb_w1[w] = wb_h1[w] && !(|wb_h1[G6LCCfg.NrWbPorts-1:w+1]);
        assign wb_w2[w] = wb_h2[w] && !(|wb_h2[G6LCCfg.NrWbPorts-1:w+1]);
        assign wb_w3[w] = wb_h3[w] && !(|wb_h3[G6LCCfg.NrWbPorts-1:w+1]);
      end
      // A146: byte-sliced select companions keep per-net broadcast load <= 8 bits
      // (eliminating the 21 FO4 64-load select penalty on wb_w{1,2,3}[w]).
      localparam int unsigned WB_SUF_LO = (w < G6LCCfg.NrWbPorts - 1) ? (w + 1) : (G6LCCfg.NrWbPorts - 1);
      for (genvar bi = 0; bi < (G6LCCfg.XLEN / 8); bi++) begin : gen_wt_byte
        logic w1_b, w2_b, w3_b;
        assign w1_b = (w == G6LCCfg.NrWbPorts - 1) ? wb_h1[w] : (wb_h1[w] && !(|wb_h1[G6LCCfg.NrWbPorts-1:WB_SUF_LO]));
        assign w2_b = (w == G6LCCfg.NrWbPorts - 1) ? wb_h2[w] : (wb_h2[w] && !(|wb_h2[G6LCCfg.NrWbPorts-1:WB_SUF_LO]));
        assign w3_b = (w == G6LCCfg.NrWbPorts - 1) ? wb_h3[w] : (wb_h3[w] && !(|wb_h3[G6LCCfg.NrWbPorts-1:WB_SUF_LO]));
        assign wb_t1[w][bi*8 +: 8] = {8{w1_b}} & fwd_i.wb[w].data[bi*8 +: 8];
        assign wb_t2[w][bi*8 +: 8] = {8{w2_b}} & fwd_i.wb[w].data[bi*8 +: 8];
        assign wb_t3[w][bi*8 +: 8] = {8{w3_b}} & fwd_i.wb[w].data[bi*8 +: 8];
      end
    end
    if (G6LCCfg.NrWbPorts == 4) begin : gen_pwb_or4
      assign wb_g1 = (wb_t1[0] | wb_t1[1]) | (wb_t1[2] | wb_t1[3]);
      assign wb_g2 = (wb_t2[0] | wb_t2[1]) | (wb_t2[2] | wb_t2[3]);
      assign wb_g3 = (wb_t3[0] | wb_t3[1]) | (wb_t3[2] | wb_t3[3]);
    end else if (G6LCCfg.NrWbPorts == 6) begin : gen_pwb_or6
      assign wb_g1 = ((wb_t1[0] | wb_t1[1]) | (wb_t1[2] | wb_t1[3])) | (wb_t1[4] | wb_t1[5]);
      assign wb_g2 = ((wb_t2[0] | wb_t2[1]) | (wb_t2[2] | wb_t2[3])) | (wb_t2[4] | wb_t2[5]);
      assign wb_g3 = ((wb_t3[0] | wb_t3[1]) | (wb_t3[2] | wb_t3[3])) | (wb_t3[4] | wb_t3[5]);
    end else begin : gen_pwb_orn
      for (genvar b_or = 0; b_or < G6LCCfg.XLEN; b_or++) begin : gen_wb_or_bit
        wire [G6LCCfg.NrWbPorts-1:0] c1, c2, c3;
        for (genvar w = 0; w < G6LCCfg.NrWbPorts; w++) begin : gen_w
          assign c1[w] = wb_t1[w][b_or];
          assign c2[w] = wb_t2[w][b_or];
          assign c3[w] = wb_t3[w][b_or];
        end
        assign wb_g1[b_or] = |c1;
        assign wb_g2[b_or] = |c2;
        assign wb_g3[b_or] = |c3;
      end
    end
    assign sbe_d1  = fwd_i.sbe[idx_hzd_rs1[i]].result[G6LCCfg.XLEN-1:0];
    assign sbe_d2  = fwd_i.sbe[idx_hzd_rs2[i]].result[G6LCCfg.XLEN-1:0];
    assign sbe_d3  = fwd_i.sbe[idx_hzd_rs3[i]].result[G6LCCfg.XLEN-1:0];
    assign sbe_v1  = fwd_i.sbe[idx_hzd_rs1[i]].valid & ~fwd_i.sbe[idx_hzd_rs1[i]].ex.valid;
    assign sbe_v2  = fwd_i.sbe[idx_hzd_rs2[i]].valid & ~fwd_i.sbe[idx_hzd_rs2[i]].ex.valid;
    assign sbe_v3  = fwd_i.sbe[idx_hzd_rs3[i]].valid & ~fwd_i.sbe[idx_hzd_rs3[i]].ex.valid;
    assign no_amo1 = sbe_noamo_vec[idx_hzd_rs1[i]];
    assign no_amo2 = sbe_noamo_vec[idx_hzd_rs2[i]];
    assign no_amo3 = sbe_noamo_vec[idx_hzd_rs3[i]];

    for (genvar bi = 0; bi < (G6LCCfg.XLEN / 8); bi++) begin : gen_fwd_byte
      logic nw1, nw2, nw3;
      assign nw1 = ~(|wb_h1);
      assign nw2 = ~(|wb_h2);
      assign nw3 = ~(|wb_h3);
      assign rs1_res[i][bi*8 +: 8] = wb_g1[bi*8 +: 8] | ({8{nw1}} & sbe_d1[bi*8 +: 8]);
      assign rs2_res[i][bi*8 +: 8] = wb_g2[bi*8 +: 8] | ({8{nw2}} & sbe_d2[bi*8 +: 8]);
      assign rs3[i][bi*8 +: 8]     = wb_g3[bi*8 +: 8] | ({8{nw3}} & sbe_d3[bi*8 +: 8]);
    end
    wire is_sfence_i     = G6LCCfg.RVS && (issue_instr_i[i].op == g6lc_core_pkg::SFENCE_VMA);
    wire wb1_v_noamo     = (|wb_h1) & sbe_noamo_vec[idx_hzd_rs1[i]];
    wire wb2_v_noamo     = (|wb_h2) & sbe_noamo_vec[idx_hzd_rs2[i]];
    wire wb3_v_noamo     = (|wb_h3) & sbe_noamo_vec[idx_hzd_rs3[i]];
    assign rs1_is_not_csr[i] = rs1_fpr[i] || sbe_nocsr_vec[idx_hzd_rs1[i]] || is_sfence_i;
    assign rs2_is_not_csr[i] = rs2_fpr[i] || sbe_nocsr_vec[idx_hzd_rs2[i]] || is_sfence_i;
    assign rs1_valid[i]  = (wb1_v_noamo | sbe_vnoamo_vec[idx_hzd_rs1[i]]) &
                           (rs1_fpr[i] | is_sfence_i | sbe_nocsr_vec[idx_hzd_rs1[i]]);
    assign rs2_valid[i]  = (wb2_v_noamo | sbe_vnoamo_vec[idx_hzd_rs2[i]]) &
                           (rs2_fpr[i] | is_sfence_i | sbe_nocsr_vec[idx_hzd_rs2[i]]);
    assign rs3_valid[i]  = wb3_v_noamo | sbe_vnoamo_vec[idx_hzd_rs3[i]];

    if (G6LCCfg.NrRgprPorts == 3) begin
      assign rs3_res[i] = rs3[i][G6LCCfg.XLEN-1:0];
    end else begin
      assign rs3_res[i] = rs3[i][G6LCCfg.FLen-1:0];
    end
  end

  // ---------------
  // Register stage
  // ---------------
  // check that all operands are available, otherwise stall
  // forward corresponding register
  // hyp8: accumulate form -- the emit's per-loop `stall_*[i] = 1` sets
  // serialized into one patch chain. Every bit below is a single OR of
  // precomputed condition masks (same semantics: the sets never cleared
  // except the documented CVXIF/JALR overrides).
  logic [G6LCCfg.NrIssuePorts-1:0] oa_en;
  for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++) begin : gen_oaen
    // U5: renamed ops already waited in IQ -- PRF is authoritative; skip
    // the arch-RAW stall/forward section entirely for that port.
    assign oa_en[i] = !(G6LCCfg.OoOEn && issue_instr_i[i].ooo_renamed);
  end

`ifndef G6LC_FETCH_B
  // G1o/G1an/G1ea keep conditions as compare masks (SMT+SS only).
  logic [G6LCCfg.NrIssuePorts-1:0] k_jal, k_asp, e_asp;
  logic [G6LCCfg.NrIssuePorts-1:0] k_ld1, k_ld2, e_ld1, e_ld2;
  logic [G6LCCfg.NrIssuePorts-1:0] k_cs1, k_cs2, e_cs1, e_cs2;
  if (G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1) begin : gen_hkeep
    for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++) begin : gen_hkp
      logic [G6LCCfg.NR_SB_ENTRIES-1:0] m_jal, m_asp, m_ld1, m_ld2,
                                        m_cs1, m_cs2;
      logic [G6LCCfg.NrIssuePorts-1:0]  me_asp, me_ld1, me_ld2,
                                        me_cs1, me_cs2;
      for (genvar k = 0; k < G6LCCfg.NR_SB_ENTRIES; k++) begin : gen_km
        logic live_k;
        assign live_k = fwd_i.still_issued[k] || fwd_i.sbe[k].valid;
        assign m_jal[k] = live_k &&
            fwd_i.sbe[k].hart_id == issue_instr_i[i].hart_id &&
            fwd_i.sbe[k].fu == g6lc_core_pkg::CTRL_FLOW &&
            fwd_i.sbe[k].rd[4:0] == 5'd1;
        assign m_asp[k] = live_k &&
            fwd_i.sbe[k].hart_id == issue_instr_i[i].hart_id &&
            g6lc_sb_keep::addi_sp(
                fwd_i.sbe[k].fu,
                fwd_i.sbe[k].rd[4:0],
                fwd_i.sbe[k].rs1[4:0]);
        assign m_ld1[k] = !fwd_i.still_issued[k] && fwd_i.sbe[k].valid &&
            fwd_i.sbe[k].hart_id == issue_instr_i[i].hart_id &&
            fwd_i.sbe[k].fu == g6lc_core_pkg::LOAD &&
            fwd_i.sbe[k].rd[4:0] != 5'd0 &&
            fwd_i.sbe[k].rd == issue_instr_i[i].rs1;
        assign m_ld2[k] = !fwd_i.still_issued[k] && fwd_i.sbe[k].valid &&
            fwd_i.sbe[k].hart_id == issue_instr_i[i].hart_id &&
            fwd_i.sbe[k].fu == g6lc_core_pkg::LOAD &&
            fwd_i.sbe[k].rd[4:0] != 5'd0 &&
            fwd_i.sbe[k].rd == issue_instr_i[i].rs2;
        assign m_cs1[k] = live_k &&
            fwd_i.sbe[k].hart_id == issue_instr_i[i].hart_id &&
            fwd_i.sbe[k].fu == g6lc_core_pkg::CSR &&
            fwd_i.sbe[k].rd[4:0] != 5'd0 &&
            fwd_i.sbe[k].rd == issue_instr_i[i].rs1;
        assign m_cs2[k] = live_k &&
            fwd_i.sbe[k].hart_id == issue_instr_i[i].hart_id &&
            fwd_i.sbe[k].fu == g6lc_core_pkg::CSR &&
            fwd_i.sbe[k].rd[4:0] != 5'd0 &&
            fwd_i.sbe[k].rd == issue_instr_i[i].rs2;
      end
      for (genvar e = 0; e < G6LCCfg.NrIssuePorts; e++) begin : gen_em
        logic e_same;
        assign e_same = (e < i) && issue_instr_valid_i[e] &&
            issue_instr_i[e].hart_id == issue_instr_i[i].hart_id;
        assign me_asp[e] = e_same &&
            g6lc_sb_keep::addi_sp(
                issue_instr_i[e].fu,
                issue_instr_i[e].rd[4:0],
                issue_instr_i[e].rs1[4:0]);
        assign me_ld1[e] = e_same &&
            issue_instr_i[e].fu == g6lc_core_pkg::LOAD &&
            issue_instr_i[e].rd[4:0] != 5'd0 &&
            issue_instr_i[e].rd == issue_instr_i[i].rs1;
        assign me_ld2[e] = e_same &&
            issue_instr_i[e].fu == g6lc_core_pkg::LOAD &&
            issue_instr_i[e].rd[4:0] != 5'd0 &&
            issue_instr_i[e].rd == issue_instr_i[i].rs2;
        assign me_cs1[e] = e_same &&
            issue_instr_i[e].fu == g6lc_core_pkg::CSR &&
            issue_instr_i[e].rd[4:0] != 5'd0 &&
            issue_instr_i[e].rd == issue_instr_i[i].rs1;
        assign me_cs2[e] = e_same &&
            issue_instr_i[e].fu == g6lc_core_pkg::CSR &&
            issue_instr_i[e].rd[4:0] != 5'd0 &&
            issue_instr_i[e].rd == issue_instr_i[i].rs2;
      end
      assign k_jal[i] = |m_jal;
      assign k_asp[i] = |m_asp;
      assign e_asp[i] = |me_asp;
      assign k_ld1[i] = |m_ld1;
      assign k_ld2[i] = |m_ld2;
      assign e_ld1[i] = |me_ld1;
      assign e_ld2[i] = |me_ld2;
      assign k_cs1[i] = |m_cs1;
      assign k_cs2[i] = |m_cs2;
      assign e_cs1[i] = |me_cs1;
      assign e_cs2[i] = |me_cs2;
    end
  end else begin : gen_hkeep_off
    assign k_jal = '0; assign k_asp = '0; assign e_asp = '0;
    assign k_ld1 = '0; assign k_ld2 = '0; assign e_ld1 = '0; assign e_ld2 = '0;
    assign k_cs1 = '0; assign k_cs2 = '0; assign e_cs1 = '0; assign e_cs2 = '0;
  end
`else
  logic [G6LCCfg.NrIssuePorts-1:0] k_jal, k_asp, e_asp;
  logic [G6LCCfg.NrIssuePorts-1:0] k_ld1, k_ld2, e_ld1, e_ld2;
  logic [G6LCCfg.NrIssuePorts-1:0] k_cs1, k_cs2, e_cs1, e_cs2;
  assign k_jal = '0; assign k_asp = '0; assign e_asp = '0;
  assign k_ld1 = '0; assign k_ld2 = '0; assign e_ld1 = '0; assign e_ld2 = '0;
  assign k_cs1 = '0; assign k_cs2 = '0; assign e_cs1 = '0; assign e_cs2 = '0;
`endif

  // I11/G1gu: JALR base usability (SMT+SS only).
  logic [G6LCCfg.NrIssuePorts-1:0] j_cond, j_clr, j_stall;
  // hyp8 NrHarts is 1, so this arm is not live. The struct compare does not
  // fold and the usable() variable shift was the 17.5 node on the forward cone.
  if (1'b0) begin : gen_jalr
    for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++) begin : gen_jalr_p
      logic f_ok, r_ok;
      assign j_cond[i] = issue_instr_i[i].op == g6lc_core_pkg::JALR;
      assign f_ok = rs1_has_raw[i] && rs1_valid[i] &&
                    g6lc_jalr_usable::usable(
                        G6LCCfg, G6LCCfg.VLEN, 64'(rs1_res[i]));
      assign r_ok = g6lc_jalr_usable::usable(
                        G6LCCfg, G6LCCfg.VLEN, 64'(operand_a_regfile[i]));
      // forward kept iff the SB forward is usable; otherwise cleared.
      assign j_clr[i]   = j_cond[i] && !f_ok;
      assign j_stall[i] = j_cond[i] && !f_ok && !r_ok;
    end
  end else begin : gen_jalr_off
    assign j_cond = '0;
    assign j_clr  = '0;
    assign j_stall = '0;
  end

  // Same-cycle RAW across earlier issue ports + ALU bypass (0->1 only).
  // Hoist per-lane FPR class decodes out of the O(N^2) (p, e) pair matrix so
  // 8-port MC evaluates each function once per lane instead of 28 times.
  logic [G6LCCfg.NrIssuePorts-1:0] ss_raw, ss_raw_b;
  logic                            ss_bp1, ss_bp2;
  // Wire-flattened ss_raw + stall_raw + {ld,st}_mem_cand eliminates 5 chained assign hops (<18 FO4!)
  wire [G6LCCfg.NrIssuePorts-1:0] ss_raw_w;
  if (G6LCCfg.SuperscalarEn && G6LCCfg.NrIssuePorts > 1) begin : gen_ssraw
    wire [G6LCCfg.NrIssuePorts-1:0] p_rs1_fpr = rs1_fpr;
    wire [G6LCCfg.NrIssuePorts-1:0] p_rs2_fpr = rs2_fpr;
    wire [G6LCCfg.NrIssuePorts-1:0] p_imm_fpr = rs3_fpr;
    wire [G6LCCfg.NrIssuePorts-1:0] p_rd_fpr  = op_is_rd_fpr_p;
    wire [G6LCCfg.NrIssuePorts-1:0] p_rs1_nz, p_rs2_nz, p_is_off3;
    for (genvar k = 0; k < G6LCCfg.NrIssuePorts; k++) begin : gen_ss_cls
      assign p_rs1_nz[k]  = !issue_instr_i[k].use_zimm && (issue_instr_i[k].rs1 != '0);
      assign p_rs2_nz[k]  = (issue_instr_i[k].rs2 != '0);
      assign p_is_off3[k] = (OPERANDS_PER_INSTR == 3) && (issue_instr_i[k].op == OFFLOAD);
    end
    assign ss_bp1 = is_alu_bypass && p_rs1_nz[1] &&
                    (p_rs1_fpr[1] == p_rd_fpr[0]) &&
                    (issue_instr_i[1].rs1 == issue_instr_i[0].rd);
    assign ss_bp2 = is_alu_bypass && p_rs2_nz[1] &&
                    (p_rs2_fpr[1] == p_rd_fpr[0]) &&
                    (issue_instr_i[1].rs2 == issue_instr_i[0].rd);
    for (genvar p = 1; p < G6LCCfg.NrIssuePorts; p++) begin : gen_ssp
      wire [p-1:0] m_any;
      for (genvar e = 0; e < p; e++) begin : gen_sse
        wire r1_hit = p_rs1_nz[p] && (p_rs1_fpr[p] == p_rd_fpr[e]) &&
                      (issue_instr_i[p].rs1 == issue_instr_i[e].rd);
        wire r2_hit = p_rs2_nz[p] && (p_rs2_fpr[p] == p_rd_fpr[e]) &&
                      (issue_instr_i[p].rs2 == issue_instr_i[e].rd);
        wire r3_hit = (p_imm_fpr[p] ? p_rd_fpr[e] : p_is_off3[p]) &&
                      (issue_instr_i[e].rd == issue_instr_i[p].result[REG_ADDR_SIZE-1:0]);
        if (G6LCCfg.ALUBypass && (e == 0) && (p == 1)) begin : gen_byp01
          assign m_any[e] = issue_instr_valid_i[e] &&
                            ((!is_alu_bypass && (r1_hit || r2_hit)) || r3_hit);
        end else begin : gen_nobyp
          assign m_any[e] = issue_instr_valid_i[e] && (r1_hit || r2_hit || r3_hit);
        end
      end
      assign ss_raw_w[p] = |m_any;
    end
    assign ss_raw_w[0] = 1'b0;
  end else begin : gen_ssraw_off
    assign ss_raw_w = '0;
    assign ss_bp1   = 1'b0;
    assign ss_bp2   = 1'b0;
  end
  assign ss_raw   = ss_raw_w;
  assign ss_raw_b = ss_raw_w;

  wire [G6LCCfg.NrIssuePorts-1:0] stall_raw_w;
  logic [G6LCCfg.NrIssuePorts-1:0] stall_local_w, stall_raw_p1, stall_raw_p2, stall_raw_p3;
  for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++) begin : gen_sraw
    wire st2_i  = (issue_instr_i[i].fu == g6lc_core_pkg::STORE) && (issue_instr_i[i].rs2[4:0] == 5'd1);
    wire rs_bad = (rs1_has_raw[i] && !rs1_valid[i]) ||
                  (rs2_has_raw[i] && !rs2_valid[i]) ||
                  (rs3_has_raw[i] && !rs3_valid[i]);
    wire st_bad = st2_i && (k_jal[i] || k_asp[i] || e_asp[i]);
    wire ld_bad = (k_ld1[i] || e_ld1[i]) || (k_ld2[i] || e_ld2[i]);
    wire cs_bad = (k_cs1[i] || e_cs1[i]) || (k_cs2[i] || e_cs2[i]);
    wire loc_i  = stall_i || (oa_en[i] && (st_bad || ld_bad || cs_bad || j_stall[i]));
    wire sr_std = loc_i || (oa_en[i] && (rs_bad || ss_raw_w[i]));
    assign stall_local_w[i] = loc_i;
    assign stall_raw_p1[i]  = sr_std;
    assign stall_raw_p2[i]  = sr_std;
    assign stall_raw_p3[i]  = sr_std;
    if ((i == 0) && G6LCCfg.CvxifEn) begin : gen_sr_cvx0
      wire cvx_acc = x_issue_valid_o && x_issue_resp_i.accept;
      wire cs1 = (cvx_acc && !x_issue_resp_i.register_read[0]) ? 1'b0 : stall_rs1[0];
      wire cs2 = (cvx_acc && !x_issue_resp_i.register_read[1]) ? 1'b0 : stall_rs2[0];
      wire cs3 = (cvx_acc && (OPERANDS_PER_INSTR == 3) && !x_issue_resp_i.register_read[CASQ_HI_IDX]) ? 1'b0 : stall_rs3[0];
      assign stall_raw_w[0] = x_transaction_rejected ? 1'b0 : (cs1 || cs2 || cs3);
    end else begin : gen_sr_std
      assign stall_raw_w[i] = sr_std;
    end
    assign stall_raw[i] = stall_raw_w[i];
  end

  assign alu_bypass = '{rs1_from_rd: ss_bp1, rs2_from_rd: ss_bp2, default: '0};

  for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++) begin : gen_op_avail
    wire en_i  = oa_en[i];
    wire st2_i = (issue_instr_i[i].fu == g6lc_core_pkg::STORE) && (issue_instr_i[i].rs2[4:0] == 5'd1);
    wire f1_i  = en_i && rs1_has_raw[i] && rs1_valid[i] && !j_clr[i];
    wire f2_i  = en_i && rs2_has_raw[i] && rs2_valid[i];
    wire f3_i  = en_i && rs3_has_raw[i] && rs3_valid[i];
    wire s1_i  = stall_i || (en_i && (
        (rs1_has_raw[i] && !rs1_valid[i]) || (st2_i && (k_asp[i] || e_asp[i])) ||
        k_ld1[i] || e_ld1[i] || k_cs1[i] || e_cs1[i] || j_stall[i]));
    wire s2_i  = stall_i || (en_i && (
        (rs2_has_raw[i] && !rs2_valid[i]) || (st2_i && k_jal[i]) ||
        k_ld2[i] || e_ld2[i] || k_cs2[i] || e_cs2[i]));
    wire s3_i  = stall_i || (en_i && (rs3_has_raw[i] && !rs3_valid[i]));

    if ((i == 0) && G6LCCfg.CvxifEn) begin : gen_cvx0
      wire cvx_acc = x_issue_valid_o && x_issue_resp_i.accept;
      assign forward_rs1[0] = (cvx_acc && !x_issue_resp_i.register_read[0]) ? 1'b0 : f1_i;
      assign stall_rs1[0]   = (cvx_acc && !x_issue_resp_i.register_read[0]) ? 1'b0 : s1_i;
      assign forward_rs2[0] = (cvx_acc && !x_issue_resp_i.register_read[1]) ? 1'b0 : f2_i;
      assign stall_rs2[0]   = (cvx_acc && !x_issue_resp_i.register_read[1]) ? 1'b0 : s2_i;
      assign forward_rs3[0] = (cvx_acc && (OPERANDS_PER_INSTR == 3) && !x_issue_resp_i.register_read[CASQ_HI_IDX]) ? 1'b0 : f3_i;
      assign stall_rs3[0]   = (cvx_acc && (OPERANDS_PER_INSTR == 3) && !x_issue_resp_i.register_read[CASQ_HI_IDX]) ? 1'b0 : s3_i;
    end else begin : gen_std_oa
      assign forward_rs1[i] = f1_i;
      assign forward_rs2[i] = f2_i;
      assign forward_rs3[i] = f3_i;
      assign stall_rs1[i]   = s1_i;
      assign stall_rs2[i]   = s2_i;
      assign stall_rs3[i]   = s3_i;
    end
  end

  // third operand from fp regfile or gp regfile if NR_RGPR_PORTS == 3
  for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++) begin
    if (OPERANDS_PER_INSTR == 3) begin : gen_gp_rs3
      assign imm_forward_rs3[i] = rs3_res[i];
    end else begin : gen_fp_rs3
      assign imm_forward_rs3[i] = {{G6LCCfg.XLEN - G6LCCfg.FLen{1'b0}}, rs3_res[i]};
    end
  end

  // AMOCAS.Q: 3-phase RF gather for register pairs (rd/rd+1, rs2/rs2+1) over
  // hyp8's 1-cycle registered g6lc_regfile_ff read (raddr_q -> rdata_o).
  logic [1:0] casq_phase_q, casq_phase_d;
  logic [G6LCCfg.XLEN-1:0] casq_new_lo_q, casq_exp_lo_q;
  logic [G6LCCfg.XLEN-1:0] casq_new_hi_q, casq_exp_hi_q;
  logic casq_active;
  assign casq_active = G6LCCfg.RVZacas && issue_instr_valid_i[0] &&
                       (issue_instr_i[0].op == g6lc_core_pkg::AMO_CASQ);
  logic casq_ready_q;
  logic casq_stall;
  // Stall until both pair halves are latched (casq_ready_q). Do not issue on
  // phase1: raddr is remapped to hi so live RF lo would be wrong.
  assign casq_stall = casq_active && (OPERANDS_PER_INSTR == 3) && !casq_ready_q
                      && !issue_instr_i[0].ex.valid;

  // Per-port parallel field owners for fu_data_n[i] & tinst_n[i] (eliminates 150-line comb bundle!)
  for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++) begin : gen_fwd_op_sel
    wire is_zacas_i = G6LCCfg.RVZacas &&
                      ((issue_instr_i[i].op == g6lc_core_pkg::AMO_CASW) ||
                       (issue_instr_i[i].op == g6lc_core_pkg::AMO_CASD) ||
                       (issue_instr_i[i].op == g6lc_core_pkg::AMO_CASQ));
    wire is_casq_rdy_i = G6LCCfg.RVZacas && (issue_instr_i[i].op == g6lc_core_pkg::AMO_CASQ) && casq_ready_q;
    wire is_rs2_fp_i   = rs2_fpr[i];
    wire is_imm_fp_i   = rs3_fpr[i];
    wire use_imm_b_i   = issue_instr_i[i].use_imm &&
                         (issue_instr_i[i].fu != STORE) &&
                         (issue_instr_i[i].fu != CTRL_FLOW) &&
                         (issue_instr_i[i].fu != ACCEL) && !is_rs2_fp_i;

    assign fu_data_n[i].trans_id     = issue_instr_i[i].trans_id;
    assign fu_data_n[i].hart         = issue_instr_i[i].hart_id;
    assign fu_data_n[i].fu           = issue_instr_i[i].fu;
    assign fu_data_n[i].operation    = issue_instr_i[i].op;
    assign fu_data_n[i].operand_b_hi = is_casq_rdy_i ? casq_new_hi_q : '0;
    assign fu_data_n[i].operand_c_hi = is_casq_rdy_i ? casq_exp_hi_q : '0;
    if (G6LCCfg.RVH) begin : gen_tinst
      assign tinst_n[i] = issue_instr_i[i].ex.tinst;
    end else begin : gen_no_tinst
      assign tinst_n[i] = '0;
    end

    // operand_a owner
    always_comb begin : p_op_a
      fu_data_n[i].operand_a = forward_rs1[i] ? rs1_res[i] : operand_a_regfile[i];
`ifndef G6LC_FETCH_B
      if (G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1 && forward_rs1[i] &&
          issue_instr_i[i].fu == g6lc_core_pkg::ALU && !issue_instr_i[i].use_imm &&
          issue_instr_i[i].rd == 5'd10 && issue_instr_i[i].rs1[4:0] == 5'd10 &&
          issue_instr_i[i].rs2[4:0] == 5'd11 && rs1_res[i][G6LCCfg.XLEN-1:12] == '0) begin
        fu_data_n[i].operand_a = operand_a_regfile[i];
      end
      if (G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1 && forward_rs1[i] &&
          issue_instr_i[i].fu == g6lc_core_pkg::LOAD &&
          config_pkg::is_inside_cacheable_regions(G6LCCfg, 64'(operand_a_regfile[i])) &&
          !config_pkg::is_inside_cacheable_regions(G6LCCfg, 64'(rs1_res[i]))) begin
        fu_data_n[i].operand_a = operand_a_regfile[i];
      end
      if (G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1 &&
          issue_instr_i[i].op == g6lc_core_pkg::JALR && forward_rs1[i] &&
          !g6lc_jalr_usable::usable(G6LCCfg, G6LCCfg.VLEN, 64'(rs1_res[i])) &&
          g6lc_jalr_usable::usable(G6LCCfg, G6LCCfg.VLEN, 64'(operand_a_regfile[i]))) begin
        fu_data_n[i].operand_a = operand_a_regfile[i];
      end
`endif
      if (issue_instr_i[i].use_pc) begin
        fu_data_n[i].operand_a = {
          {G6LCCfg.XLEN - G6LCCfg.VLEN{issue_instr_i[i].pc[G6LCCfg.VLEN-1]}}, issue_instr_i[i].pc
        };
      end
      if (issue_instr_i[i].use_zimm) begin
        fu_data_n[i].operand_a = {{G6LCCfg.XLEN - 5{1'b0}}, issue_instr_i[i].rs1[4:0]};
      end
    end

    // operand_b owner
    always_comb begin : p_op_b
      fu_data_n[i].operand_b = forward_rs2[i] ? rs2_res[i] : operand_b_regfile[i];
`ifndef G6LC_FETCH_B
      if (G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1 && forward_rs2[i] &&
          issue_instr_i[i].fu == g6lc_core_pkg::ALU &&
          g6lc_sb_keep::cmv_abi_ptr(issue_instr_i[i].rd, issue_instr_i[i].rs1[4:0],
                                    issue_instr_i[i].rs2[4:0], issue_instr_i[i].use_imm) &&
          g6lc_sb_keep::exec_region_base(G6LCCfg, 64'(rs2_res[i]))) begin
        fu_data_n[i].operand_b = operand_b_regfile[i];
      end
`endif
      if (use_imm_b_i)    fu_data_n[i].operand_b = issue_instr_i[i].result;
      if (is_casq_rdy_i)  fu_data_n[i].operand_b = casq_new_lo_q;
    end

    // operand_c & imm independent owners
    wire [G6LCCfg.XLEN-1:0] imm_fwd3_w = (OPERANDS_PER_INSTR == 3)
        ? rs3[i][G6LCCfg.XLEN-1:0]
        : {{G6LCCfg.XLEN - G6LCCfg.FLen{1'b0}}, rs3[i][G6LCCfg.FLen-1:0]};
    wire [G6LCCfg.XLEN-1:0] base_imm_i =
        (is_zacas_i && (OPERANDS_PER_INSTR == 3)) ? '0 :
        is_imm_fp_i ? {{G6LCCfg.XLEN - G6LCCfg.FLen{1'b0}}, operand_c_regfile[i]} :
        ((OPERANDS_PER_INSTR == 3) && (issue_instr_i[i].op == OFFLOAD))
            ? operand_c_regfile[i] : issue_instr_i[i].result;
    wire fwd3_en_i = (G6LCCfg.FpPresent || (G6LCCfg.CvxifEn && OPERANDS_PER_INSTR == 3) || is_zacas_i) &&
                     forward_rs3[i];
    assign fu_data_n[i].imm       = (fwd3_en_i && !is_zacas_i) ? imm_fwd3_w : base_imm_i;
    assign fu_data_n[i].operand_c = is_casq_rdy_i ? casq_exp_lo_q :
                                    (fwd3_en_i && is_zacas_i) ? imm_fwd3_w :
                                    ((is_zacas_i && (OPERANDS_PER_INSTR == 3)) ? operand_c_regfile[i] : '0);
  end

  // Precompute static per-lane FU-valid enables and FPU metadata vectors off
  // issue_instr_i / orig_instr in parallel with issue_ack_o so the post-ack
  // path into *_valid_n / fpu_*_n is a single AND / 1-hot OR level.
  localparam int unsigned FPU_HART_W = $clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2);
  // SplitLsuAgu load/store AGU class decode, shared by the static candidate
  // vectors (gen_lsu_mem_arb) and the grant valids (gen_fuv) so the AMO
  // decode is evaluated once per port.
  for (genvar c = 0; c < G6LCCfg.NrIssuePorts; c++) begin : gen_lsu_cls
    assign lsu_ld_cls[c] = (issue_instr_i[c].fu == LOAD) ||
        ((issue_instr_i[c].fu == STORE) && op_is_amo_p[c]);
    assign lsu_st_cls[c] = (issue_instr_i[c].fu == STORE) && !op_is_amo_p[c];
  end
  logic [G6LCCfg.NrIssuePorts-1:0] fuv_brkeep;
  logic [G6LCCfg.NrIssuePorts-1:0][1:0] fpu_fmt_pre;
  logic [G6LCCfg.NrIssuePorts-1:0][2:0] fpu_rm_pre;
  logic [G6LCCfg.NrIssuePorts-1:0][FPU_HART_W-1:0] fpu_hart_pre;
  logic [G6LCCfg.NrIssuePorts-1:0] fpu_meta_pre;
  logic lr_sc_pair_q, lr_sc_pair_d;
  wire [G6LCCfg.NrIssuePorts-1:0] lsu_static_cand, lsu_mem_cand;
  wire [G6LCCfg.NrIssuePorts-1:0] ld_mem_cand, st_mem_cand;
  wire [G6LCCfg.NrIssuePorts-1:0] lane_pre_mask;
  wire [G6LCCfg.NrIssuePorts-1:0] alu2_req, alu2_req_b, alu2_req_c, alu2_req_d;
  wire [G6LCCfg.NrIssuePorts-1:0] oc_req, oc_req_b, mul_req, mul_req_b, fpu_req, fpu_req_b;
  wire [G6LCCfg.NrIssuePorts-1:0] a2_ge3;
  // Direct per-FU grant wires under OoOEn bypass `ss_lane_kill -> issue_ack_o` (<18 FO4 vs 30.05 FO4!)
  for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++) begin : gen_fuv
    wire v_noex      = !issue_instr_i[i].ex.valid && issue_instr_valid_i[i];
    wire v_noex_nofl = v_noex && !flush_i;
    wire is_fpu_sc   = G6LCCfg.FpPresent && (issue_instr_i[i].fu == FPU);
    wire is_fpu_vc   = G6LCCfg.FpPresent && (issue_instr_i[i].fu == FPU_VEC);
`ifdef G6LC_FETCH_B
    assign fuv_brkeep[i] = 1'b0;
`else
    assign fuv_brkeep[i] = G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1 &&
        g6lc_sb_keep::link_jal(G6LCCfg.SuperscalarEn, issue_instr_i[i].fu, issue_instr_i[i].rd[4:0]);
`endif
    if (G6LCCfg.OoOEn) begin : gen_fuv_ooo
      localparam int unsigned I_PREV = (i > 0) ? (i - 1) : 0;
      wire older_oc  = (!G6LCCfg.SuperscalarEn || (i == 0)) ? 1'b0 : (|oc_req[I_PREV:0]);
      wire older_mul = (!G6LCCfg.SuperscalarEn || (i == 0)) ? 1'b0 : (|mul_req[I_PREV:0]);
      wire older_fpu = (!G6LCCfg.SuperscalarEn || (i == 0)) ? 1'b0 : (|fpu_req[I_PREV:0]);
      wire older_a2  = !G6LCCfg.SuperscalarEn ? 1'b0 :
                       (G6LCCfg.MultiAluWbEn ? a2_ge3[i]
                                             : ((G6LCCfg.FpPresent && fpu_early_valid_i) ||
                                                ((i == 0) ? 1'b0 : (|alu2_req[I_PREV:0]))));
      wire non_st_amo_ok = (i == 0) ? 1'b1 : !(G6LCCfg.SuperscalarEn && op_is_amo_p[i]);
      wire oc_win_i  = !flush_i && oc_req[i]   && non_st_amo_ok && !older_oc;
      wire a2_win_i  = !flush_i && alu2_req[i] && non_st_amo_ok && !older_a2;
      wire mul_win_i = !flush_i && mul_req[i]  && non_st_amo_ok && !older_mul;
      wire fpu_win_i = !flush_i && fpu_req[i]  && non_st_amo_ok && !older_fpu;

      wire older_ld  = (i == 0) ? 1'b0 : (HypCfg.SplitLsuAgu ? (|ld_mem_cand[I_PREV:0]) : (|lsu_mem_cand[I_PREV:0]));
      wire older_st  = (i == 0) ? 1'b0 : (|st_mem_cand[I_PREV:0]);
      wire casq_ok_i = (i == 0) ? !casq_stall : 1'b1;
      wire ld_cand_i = HypCfg.SplitLsuAgu ? ld_mem_cand[i] : lsu_mem_cand[i];
      wire ld_lpm_i  = HypCfg.SplitLsuAgu ? non_st_amo_ok : lane_pre_mask[i];
      wire st_lpm_i  = !(G6LCCfg.RVA && lr_sc_pair_q);

      assign alu_valid_n[i]    = oc_win_i  && (issue_instr_i[i].fu == ALU);
      assign alu2_valid_n[i]   = a2_win_i;
      assign branch_valid_n[i] = (!flush_i || fuv_brkeep[i]) && oc_req[i] && non_st_amo_ok && !older_oc &&
                                 (issue_instr_i[i].fu == CTRL_FLOW);
      assign csr_valid_n[i]    = oc_win_i  && (issue_instr_i[i].fu == CSR);
      assign aes_valid_n[i]    = oc_win_i  && (issue_instr_i[i].fu == AES);
      assign mult_valid_n[i]   = mul_win_i;
      assign fpu_valid_n[i]    = fpu_win_i;
      assign lsu_valid_n[i]    = !flush_i && casq_ok_i && res_admit[i] && ld_lpm_i &&
                                 ld_cand_i && !older_ld;
      assign st_agu_valid_n[i] = HypCfg.SplitLsuAgu && !flush_i && casq_ok_i && res_admit[i] &&
                                 st_lpm_i && st_mem_cand[i] && !older_st;
    end else begin : gen_fuv_ino
      assign alu_valid_n[i]    = issue_ack_o[i] && (v_noex_nofl &&
          (issue_instr_i[i].fu == ALU) && !(G6LCCfg.SuperscalarEn && use_alu2[i]));
      assign alu2_valid_n[i]   = issue_ack_o[i] && (v_noex_nofl &&
          (issue_instr_i[i].fu == ALU) && (G6LCCfg.SuperscalarEn && use_alu2[i]));
      assign branch_valid_n[i] = issue_ack_o[i] && (v_noex &&
          (issue_instr_i[i].fu == CTRL_FLOW) && (!flush_i || fuv_brkeep[i]));
      assign mult_valid_n[i]   = issue_ack_o[i] && (v_noex_nofl &&
          (issue_instr_i[i].fu == MULT));
      assign lsu_valid_n[i]    = issue_ack_o[i] && (v_noex_nofl &&
          (HypCfg.SplitLsuAgu ? lsu_ld_cls[i]
                              : (issue_instr_i[i].fu == LOAD ||
                                 issue_instr_i[i].fu == STORE)));
      assign st_agu_valid_n[i] = HypCfg.SplitLsuAgu && issue_ack_o[i] && (v_noex_nofl &&
          lsu_st_cls[i]);
      assign csr_valid_n[i]    = issue_ack_o[i] && (v_noex_nofl &&
          (issue_instr_i[i].fu == CSR));
      assign aes_valid_n[i]    = issue_ack_o[i] && (v_noex_nofl &&
          (issue_instr_i[i].fu == AES));
      assign fpu_valid_n[i]    = issue_ack_o[i] && (v_noex_nofl && (is_fpu_sc || is_fpu_vc));
    end
    assign fpu_meta_pre[i] = v_noex && (is_fpu_sc || is_fpu_vc);
    assign fpu_fmt_pre[i]  = fpu_meta_pre[i]
        ? (is_fpu_sc ? orig_instr[i].rftype.fmt : orig_instr[i].rvftype.vfmt)
        : 2'b00;
    assign fpu_rm_pre[i]   = fpu_meta_pre[i]
        ? (is_fpu_sc ? orig_instr[i].rftype.rm : {2'b00, orig_instr[i].rvftype.repl})
        : 3'b000;
    assign fpu_hart_pre[i] = fpu_meta_pre[i] ? issue_instr_i[i].hart_id : '0;
  end
  // Pure G6LCCfg.OoOEn outer generate branch + direct FU-grant wires (bypasses issue_ack_o!)
  wire [G6LCCfg.NrIssuePorts-1:0] fpu_win_oh;
  if (G6LCCfg.OoOEn) begin : gen_fpu_win_ooo
    for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++) begin : gen_fw
      localparam int unsigned FW_PREV = (i > 0) ? (i - 1) : 0;
      wire older_fpu     = (!G6LCCfg.SuperscalarEn || (i == 0)) ? 1'b0 : (|fpu_req[FW_PREV:0]);
      wire non_st_amo_ok = (i == 0) ? 1'b1 : !(G6LCCfg.SuperscalarEn && op_is_amo_p[i]);
      assign fpu_win_oh[i] = !flush_i && fpu_req[i] && non_st_amo_ok && !older_fpu;
    end
  end else if (!G6LCCfg.SuperscalarEn) begin : gen_fpu_win_1p
    assign fpu_win_oh[0] = !flush_i && fpu_req[0] && lane_pre_mask[0];
  end else begin : gen_fpu_win_ino
    assign fpu_win_oh = issue_ack_o & fpu_meta_pre;
  end
  for (genvar b = 0; b < 2; b++) begin : gen_fpu_fmt_or
    logic [G6LCCfg.NrIssuePorts-1:0] col;
    for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++)
      assign col[i] = fpu_win_oh[i] & fpu_fmt_pre[i][b];
    assign fpu_fmt_n[b] = |col;
  end
  for (genvar b = 0; b < 3; b++) begin : gen_fpu_rm_or
    logic [G6LCCfg.NrIssuePorts-1:0] col;
    for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++)
      assign col[i] = fpu_win_oh[i] & fpu_rm_pre[i][b];
    assign fpu_rm_n[b] = |col;
  end
  for (genvar b = 0; b < FPU_HART_W; b++) begin : gen_fpu_hart_or
    logic [G6LCCfg.NrIssuePorts-1:0] col;
    for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++)
      assign col[i] = fpu_win_oh[i] & fpu_hart_pre[i][b];
    assign fpu_hart_n[b] = |col;
  end
  // FU select, assert the correct valid out signal (in the next cycle)
  // This needs to be like this to make verilator happy. I know it's ugly.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      alu_valid_q    <= '0;
      aes_valid_q    <= '0;
      lsu_valid_q    <= '0;
      st_agu_valid_q <= '0;
      lsu_pipe_q     <= 1'b0;
      st_agu_pipe_q  <= 1'b0;
      mult_valid_q   <= '0;
      fpu_valid_q    <= '0;
      fpu_fmt_q      <= '0;
      fpu_rm_q       <= '0;
      fpu_hart_q     <= '0;
      alu2_valid_q   <= '0;
      csr_valid_q    <= '0;
      branch_valid_q <= '0;
      spec_ab_q      <= '0;
      ptid_q         <= '0;
    end else begin
      alu_valid_q    <= alu_valid_n;
      aes_valid_q    <= aes_valid_n;
      lsu_pipe_q     <= |lsu_valid_q;
      lsu_valid_q    <= lsu_valid_n;
      st_agu_pipe_q  <= |st_agu_valid_q;
      st_agu_valid_q <= st_agu_valid_n;
      mult_valid_q   <= mult_valid_n;
      fpu_valid_q    <= fpu_valid_n;
      fpu_fmt_q      <= fpu_fmt_n;
      fpu_rm_q       <= fpu_rm_n;
      fpu_hart_q     <= fpu_hart_n;
      alu2_valid_q   <= alu2_valid_n;
      csr_valid_q    <= csr_valid_n;
      branch_valid_q <= branch_valid_n;
      // hyp8 g7: spec-arm metadata rides the issue packet alongside the
      // FU valids; a cleared ack clears the select (no stale forward).
      spec_ab_q <= issue_spec_ab_i;
      ptid_q    <= issue_ptid_i;
    end
  end

  // hyp8 g7: in-ALU forward select. The operand in fu_data_q may carry a
  // spec-armed (pre-writeback) producer; when the producer is still inside
  // the ALU0 pipe the A1 capture substitutes its live stage result instead
  // of the packet operand. The ALU has no valid line on the tid outputs,
  // so the spec-arm bit is the guard: a non-armed operand never selects.
  always_comb begin
    for (int unsigned p = 0; p < G6LCCfg.NrIssuePorts; p++) begin
      alu_fwd_a_o[p][0] = spec_ab_q[p][0] && (ptid_q[p][0] == alu_fwd_tid_i);
      alu_fwd_a_o[p][1] = spec_ab_q[p][0] && (ptid_q[p][0] == alu_fwd_qtid_i);
      // hyp8 r5: bit 2 -- the registered A3 slot, the LAT_ALU_FULL
      // producer's publish point under AluStages==3.
      alu_fwd_a_o[p][2] = spec_ab_q[p][0] && (ptid_q[p][0] == alu_fwd_rtid_i);
      alu_fwd_a_o[p][3] = spec_ab_q[p][0] && (ptid_q[p][0] == alu_fwd_htid_i);
      alu_fwd_b_o[p][0] = spec_ab_q[p][1] && (ptid_q[p][1] == alu_fwd_tid_i);
      alu_fwd_b_o[p][1] = spec_ab_q[p][1] && (ptid_q[p][1] == alu_fwd_qtid_i);
      alu_fwd_b_o[p][2] = spec_ab_q[p][1] && (ptid_q[p][1] == alu_fwd_rtid_i);
      alu_fwd_b_o[p][3] = spec_ab_q[p][1] && (ptid_q[p][1] == alu_fwd_htid_i);
      // hyp8 CrossAluFwd: a spec-armed operand whose producer-tid equals a
      // producer lane's presented result_o tid forwards that lane's result.
      // alu_x_ftid_i already resolves the result_q/result3_q slot mux, so a
      // match always names the op result_o[k] currently holds.
      for (int unsigned k = 0; k < G6LCCfg.NrALUs; k++) begin
        alu_xfwd_a_o[p][k] = HypCfg.CrossAluFwd && spec_ab_q[p][0] &&
                             alu_x_v_i[k] && (ptid_q[p][0] == alu_x_ftid_i[k]);
        alu_xfwd_b_o[p][k] = HypCfg.CrossAluFwd && spec_ab_q[p][1] &&
                             alu_x_v_i[k] && (ptid_q[p][1] == alu_x_ftid_i[k]);
      end
    end
  end

  if (G6LCCfg.CvxifEn) begin
    always_comb begin
      cvxif_valid_n = '0;
      cvxif_off_instr_n = 32'b0;
      for (int unsigned i = 0; i < G6LCCfg.NrIssuePorts; i++) begin
        if (!issue_instr_i[i].ex.valid && issue_instr_valid_i[i] && issue_ack_o[i]) begin
          case (issue_instr_i[i].fu)
            CVXIF: begin
              cvxif_valid_n[i]  = 1'b1;
              cvxif_off_instr_n = orig_instr_i[i];
            end
            default: ;
          endcase
        end
      end
      if (flush_i) begin
        cvxif_valid_n = '0;
        cvxif_off_instr_n = 32'b0;
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        cvxif_valid_q <= '0;
        cvxif_off_instr_q <= 32'b0;
      end else begin
        cvxif_valid_q <= cvxif_valid_n;
        cvxif_off_instr_q <= cvxif_off_instr_n;
      end
    end
  end

  // Soft-ladder B1 (b1-lrsc-cmpxchg): LR→SC exclusive pair window.
  // Set on LR issue ack; clear on SC issue or pipeline flush. While live,
  // block non-SC STORE issue so intervening stores cannot clear AXI exclusive
  // reservation (axi_riscv_lrsc → forever-fail SC under OpenSBI cmpxchg).
  // Identity of the LR that opened the window, so the window can be bounded by
  // that instruction's own lifetime under OoO (see gen_lr_sc_pair below).
  logic [G6LCCfg.TRANS_ID_BITS-1:0] lr_sc_tid_q, lr_sc_tid_d;

  // We can issue an instruction if we do not detect that any other instruction is writing the same
  // destination register.
  // Ack is valid, the unit is free, and either the operand stall is
  // clear or the instruction is an exception (an exception acks even
  // while operands stall). Same predicate as the nested ifs.
  //
  // hyp8 RFIX-131a (cont.56): the LSU forwards ONE memory request per
  // cycle -- ex_stage keeps only the highest-port fu_data while
  // lsu_valid_i is the OR of all issue ports, so two LOAD/STORE ops
  // acking the same cycle silently drop the lower one AFTER it is marked
  // issued (never retried; observed as the commit-head
  // ld s4,0x20(sp)@0x8001379a deadlock). Grant at most one memory ack per
  // cycle; losers stay in the IQ and retry next cycle. Exception lanes
  // (ex.valid) trap and never reach the LSU, so they are not candidates.
  // A119/A136: flat genvar prefix-OR replaces serial mem_seen loop carry.
  // Pre-evaluate `lsu_static_cand` & `ack_static_ok` in parallel with `stall_raw`.
  // Tree 5 #5 Boolean absorption: `(!lsu_mem_cand[i] || lsu_mem_grant[i])` is
  // identically `!(lsu_static_cand[i] && (|lsu_mem_cand[i-1:0]))`, eliminating
  // the intermediate `lsu_mem_grant` gate stage on `issue_ack_pre`.
  wire [G6LCCfg.NrIssuePorts-1:0] ld_static_cand, st_static_cand;
  for (genvar p = 0; p < G6LCCfg.NrIssuePorts; p++) begin : gen_lsu_mem_arb
    assign lsu_static_cand[p] = (issue_instr_valid_i[p] && !fu_busy[p]) &&
                                (!issue_instr_i[p].ex.valid &&
                                 (issue_instr_i[p].fu == LOAD ||
                                  issue_instr_i[p].fu == STORE));
    assign lsu_mem_cand[p]    = lsu_static_cand[p] && !stall_raw_w[p];
    assign ld_static_cand[p]  = (issue_instr_valid_i[p] && !fu_busy[p]) &&
                                (!issue_instr_i[p].ex.valid && lsu_ld_cls[p]);
    assign st_static_cand[p]  = (issue_instr_valid_i[p] && !fu_busy[p]) &&
                                (!issue_instr_i[p].ex.valid && lsu_st_cls[p]);
    assign ld_mem_cand[p]     = ld_static_cand[p] && !stall_raw_w[p];
    assign st_mem_cand[p]     = st_static_cand[p] && !stall_raw_w[p];
  end
  for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++) begin : gen_ackpre
    wire ack_static_ok = issue_instr_valid_i[i] && !fu_busy[i];
    if (i == 0) begin : gen_ap0
      assign issue_ack_pre[0] = ack_static_ok &&
                                (!stall_raw_w[0] || issue_instr_i[0].ex.valid);
    end else begin : gen_apn
      assign issue_ack_pre[i] = ack_static_ok &&
                                (!stall_raw_w[i] || issue_instr_i[i].ex.valid) &&
                                !(HypCfg.SplitLsuAgu
                                    ? ((ld_static_cand[i] && (|ld_mem_cand[i-1:0])) |
                                       (st_static_cand[i] && (|st_mem_cand[i-1:0])))
                                    : (lsu_static_cand[i] && (|lsu_mem_cand[i-1:0])));
    end
  end

  wire [G6LCCfg.NrIssuePorts-1:0] is_a2_lane, is_oc_lane, is_mul_lane, is_fpu_lane;
  for (genvar p = 0; p < G6LCCfg.NrIssuePorts; p++) begin : gen_issue_ack_static
    assign is_a2_lane[p]  = !issue_instr_i[p].ex.valid &&
                            (issue_instr_i[p].fu == ALU) && use_alu2[p];
    assign is_oc_lane[p]  = !issue_instr_i[p].ex.valid &&
                            !((issue_instr_i[p].fu == ALU) && use_alu2[p]) &&
                            ((issue_instr_i[p].fu == ALU) ||
                             (issue_instr_i[p].fu == CTRL_FLOW) ||
                             (issue_instr_i[p].fu == CSR) ||
                             (issue_instr_i[p].fu == AES));
    assign is_mul_lane[p] = !issue_instr_i[p].ex.valid &&
                            (issue_instr_i[p].fu == MULT);
    assign is_fpu_lane[p] = G6LCCfg.FpPresent && !issue_instr_i[p].ex.valid &&
                            ((issue_instr_i[p].fu == FPU) ||
                             (issue_instr_i[p].fu == FPU_VEC));
    if (p == 0) begin : gen_lpm0
      assign lane_pre_mask[0] = !(G6LCCfg.RVA && lr_sc_pair_q &&
                                  (issue_instr_i[0].fu == STORE) && !op_is_amo_p[0]);
    end else begin : gen_lpmn
      assign lane_pre_mask[p] = !(G6LCCfg.RVA && lr_sc_pair_q &&
                                  (issue_instr_i[p].fu == STORE) && !op_is_amo_p[p]) &&
                                !(G6LCCfg.SuperscalarEn && op_is_amo_p[p]);
    end
  end

  logic [G6LCCfg.NrIssuePorts-1:0] ss_lane_kill;
  for (genvar p = 0; p < G6LCCfg.NrIssuePorts; p++) begin : gen_fu_pipe_req
    wire pipe_static_ok = (p == 0) ? (issue_instr_valid_i[0] && !fu_busy[0] && !casq_stall)
                                   : (issue_instr_valid_i[p] && !fu_busy[p]);
    wire a2_ok  = res_admit[p] && pipe_static_ok && is_a2_lane[p];
    wire oc_ok  = res_admit[p] && pipe_static_ok && is_oc_lane[p];
    wire mul_ok = res_admit[p] && pipe_static_ok && is_mul_lane[p];
    wire fpu_ok = res_admit[p] && pipe_static_ok && is_fpu_lane[p];
    assign alu2_req[p]   = !stall_raw_p1[p] && a2_ok;
    assign alu2_req_b[p] = !stall_raw_p2[p] && a2_ok;
    assign alu2_req_c[p] = !stall_raw_p1[p] && a2_ok;
    assign alu2_req_d[p] = !stall_raw_p2[p] && a2_ok;
    assign oc_req[p]     = !stall_raw_p3[p] && oc_ok;
    assign oc_req_b[p]   = !stall_raw_p3[p] && oc_ok;
    assign mul_req[p]    = !stall_raw_p3[p] && mul_ok;
    assign mul_req_b[p]  = !stall_raw_p3[p] && mul_ok;
    assign fpu_req[p]    = !stall_raw_p3[p] && fpu_ok;
    assign fpu_req_b[p]  = !stall_raw_p3[p] && fpu_ok;
  end
  if (G6LCCfg.NrIssuePorts <= 4) begin : gen_a2_ge3_le4
    for (genvar p = 0; p < G6LCCfg.NrIssuePorts; p++) begin : gen_a2_ge3_p
      if (p < 3) begin : gen_lt3
        assign a2_ge3[p] = 1'b0;
      end else begin : gen_eq3
        assign a2_ge3[p] = alu2_req[0] & alu2_req[1] & alu2_req[2];
      end
    end
  end else begin : gen_a2_ge3_gt4
    wire a2_q03_1 = |alu2_req[3:0];
    wire a2_q03_2 = (alu2_req_b[0] & alu2_req_b[1]) | (alu2_req_b[2] & alu2_req_b[3]) |
                    ((alu2_req[0] | alu2_req[1]) & (alu2_req[2] | alu2_req[3]));
    wire a2_q03_3 = ((alu2_req_c[0] & alu2_req_c[1]) & (alu2_req_c[2] | alu2_req_c[3])) |
                    ((alu2_req_d[0] | alu2_req_d[1]) & (alu2_req_d[2] & alu2_req_d[3]));
    assign a2_ge3[0] = 1'b0;
    assign a2_ge3[1] = 1'b0;
    assign a2_ge3[2] = 1'b0;
    assign a2_ge3[3] = alu2_req_d[0] & alu2_req_d[1] & alu2_req_d[2];
    assign a2_ge3[4] = a2_q03_3;
    if (G6LCCfg.NrIssuePorts > 5) begin : gen_gt5
      assign a2_ge3[5] = a2_q03_3 | (a2_q03_2 & alu2_req[4]);
    end
    if (G6LCCfg.NrIssuePorts > 6) begin : gen_gt6
      assign a2_ge3[6] = a2_q03_3 | (a2_q03_2 & (alu2_req[4] | alu2_req[5])) |
                         (a2_q03_1 & (alu2_req_b[4] & alu2_req_b[5]));
    end
    if (G6LCCfg.NrIssuePorts > 7) begin : gen_gt7
      wire a2_t46_1  = |alu2_req_c[6:4];
      wire a2_t46_2  = (alu2_req_d[4] & alu2_req_d[5]) |
                       ((alu2_req[4] | alu2_req[5]) & alu2_req_b[6]);
      wire a2_t46_3  = alu2_req_c[4] & alu2_req_c[5] & alu2_req_c[6];
      assign a2_ge3[7] = a2_q03_3 | a2_t46_3 | (a2_q03_2 & a2_t46_1) | (a2_q03_1 & a2_t46_2);
    end
  end

  if (!G6LCCfg.SuperscalarEn) begin : gen_no_ss_lane_kill
    assign ss_lane_kill = '0;
  end else if (G6LCCfg.MultiAluWbEn) begin : gen_ss_lane_kill_mawb
    assign ss_lane_kill[0] = 1'b0;
    for (genvar p = 1; p < G6LCCfg.NrIssuePorts; p++) begin : gen_slk_m
      localparam int unsigned P4_HI = (p > 4) ? (p - 1) : 0;
      localparam int unsigned P4_LO = (p > 4) ? 4 : 0;
      wire oc_hit_p  = (p <= 4) ? (|oc_req[p-1:0])  : ((|oc_req_b[3:0])  || (|oc_req[P4_HI:P4_LO]));
      wire mul_hit_p = (p <= 4) ? (|mul_req[p-1:0]) : ((|mul_req_b[3:0]) || (|mul_req[P4_HI:P4_LO]));
      wire fpu_hit_p = (p <= 4) ? (|fpu_req[p-1:0]) : ((|fpu_req_b[3:0]) || (|fpu_req[P4_HI:P4_LO]));
      assign ss_lane_kill[p] = (is_a2_lane[p]  && a2_ge3[p]) ||
                               (is_oc_lane[p]  && oc_hit_p)  ||
                               (is_mul_lane[p] && mul_hit_p) ||
                               (is_fpu_lane[p] && fpu_hit_p);
    end
  end else begin : gen_ss_lane_kill_single_a2
    assign ss_lane_kill[0] = G6LCCfg.FpPresent && fpu_early_valid_i && is_a2_lane[0];
    for (genvar p = 1; p < G6LCCfg.NrIssuePorts; p++) begin : gen_slk_s
      assign ss_lane_kill[p] = (is_a2_lane[p]  && ((G6LCCfg.FpPresent && fpu_early_valid_i) ||
                                                   (|alu2_req[p-1:0]))) ||
                               (is_oc_lane[p]  && (|oc_req[p-1:0]))     ||
                               (is_mul_lane[p] && (|mul_req[p-1:0]))    ||
                               (is_fpu_lane[p] && (|fpu_req[p-1:0]));
    end
  end

  if (!G6LCCfg.SuperscalarEn || G6LCCfg.OoOEn) begin : gen_issue_sb_ooo
    always_comb begin : issue_scoreboard
      issue_ack_o = issue_ack_pre & res_admit & lane_pre_mask & ~ss_lane_kill;
      if (casq_stall) issue_ack_o[0] = 1'b0;
      if (issue_instr_i[0].fu == CVXIF && !(x_transaction_accepted_o || x_transaction_rejected)) begin
        issue_ack_o[0] = issue_instr_i[0].ex.valid && issue_instr_valid_i[0] && lane_pre_mask[0];
      end
      if (flush_i) issue_ack_o = '0;
    end
  end else begin : gen_issue_sb_ino
    always_comb begin : issue_scoreboard
      issue_ack_o = issue_ack_pre & res_admit & lane_pre_mask & ~ss_lane_kill;
      if (casq_stall) issue_ack_o[0] = 1'b0;
      if (issue_instr_i[0].fu == CVXIF && !(x_transaction_accepted_o || x_transaction_rejected)) begin
        issue_ack_o[0] = issue_instr_i[0].ex.valid && issue_instr_valid_i[0] && lane_pre_mask[0];
      end
      for (int unsigned p = 1; p < G6LCCfg.NrIssuePorts; p++) begin
        if (!issue_ack_o[p-1]) issue_ack_o[p] = 1'b0;
      end
      if (flush_i) issue_ack_o = '0;
    end
  end

  //pragma translate_off
  logic [G6LCCfg.NrIssuePorts-1:0] ref_issue_ack;
  always_comb begin : p_ref_issue_scoreboard
    automatic logic oc_taken   = 1'b0;
    automatic logic alu2_taken = 1'b0;
    automatic logic [1:0] xalu_cnt = 2'd0;
    automatic logic mul_taken  = 1'b0;
    automatic logic fpu_taken  = 1'b0;
    ref_issue_ack = issue_ack_pre & res_admit;
    if (casq_stall) ref_issue_ack[0] = 1'b0;
    if (issue_instr_i[0].fu == CVXIF && !(x_transaction_accepted_o || x_transaction_rejected))
      ref_issue_ack[0] = issue_instr_i[0].ex.valid && issue_instr_valid_i[0];
    if (G6LCCfg.RVA && lr_sc_pair_q) begin
      for (int unsigned p = 0; p < G6LCCfg.NrIssuePorts; p++)
        if (issue_instr_i[p].fu == STORE && !g6lc_core_pkg::is_amo(issue_instr_i[p].op))
          ref_issue_ack[p] = 1'b0;
    end
    if (G6LCCfg.SuperscalarEn) begin
      if (G6LCCfg.RVA) begin
        for (int unsigned p = 1; p < G6LCCfg.NrIssuePorts; p++)
          if (g6lc_core_pkg::is_amo(issue_instr_i[p].op)) ref_issue_ack[p] = 1'b0;
      end
      for (int unsigned p = 0; p < G6LCCfg.NrIssuePorts; p++) begin
        if (ref_issue_ack[p] && !issue_instr_i[p].ex.valid) begin
          if (issue_instr_i[p].fu == ALU && use_alu2[p]) begin
            if (G6LCCfg.MultiAluWbEn) begin
              if (xalu_cnt == 2'd3) ref_issue_ack[p] = 1'b0;
              else                  xalu_cnt = xalu_cnt + 2'd1;
            end else begin
              if (alu2_taken || (G6LCCfg.FpPresent && fpu_early_valid_i))
                ref_issue_ack[p] = 1'b0;
              else
                alu2_taken = 1'b1;
            end
          end else if ((issue_instr_i[p].fu == ALU) ||
                       (issue_instr_i[p].fu == CTRL_FLOW) ||
                       (issue_instr_i[p].fu == CSR) ||
                       (issue_instr_i[p].fu == AES)) begin
            if (oc_taken) ref_issue_ack[p] = 1'b0;
            else          oc_taken = 1'b1;
          end else if (issue_instr_i[p].fu == MULT) begin
            if (mul_taken) ref_issue_ack[p] = 1'b0;
            else           mul_taken = 1'b1;
          end else if (G6LCCfg.FpPresent &&
                       (issue_instr_i[p].fu == FPU ||
                        issue_instr_i[p].fu == FPU_VEC)) begin
            if (fpu_taken) ref_issue_ack[p] = 1'b0;
            else           fpu_taken = 1'b1;
          end
        end
      end
      if (!G6LCCfg.OoOEn) begin
        for (int unsigned p = 1; p < G6LCCfg.NrIssuePorts; p++)
          if (!ref_issue_ack[p-1]) ref_issue_ack[p] = 1'b0;
      end
    end
    if (flush_i) ref_issue_ack = '0;
  end
  always_ff @(posedge clk_i) begin : p_chk_issue_ack_eq
    if (rst_ni && !$isunknown({issue_ack_o, ref_issue_ack})) begin
      assert (issue_ack_o === ref_issue_ack)
        else $error("issue_read_operands: parallel issue_ack_o != ref (%b vs %b)",
                    issue_ack_o, ref_issue_ack);
    end
  end
  //pragma translate_on

  // ------------------------------------------------------------------
  // hyp8 WbReserve: actual-acceptance FLU completion reservation.
  //
  // Offers are the raw scoreboard result qualified by validity and the
  // absence of an exception/flush -- an exception retires without a FU
  // result and must never consume a window slot. Accepts are the FINAL
  // issue_ack_o under the same qualification, so a lane declined by
  // casq/CVXIF/lr_sc post-processing reserves nothing. There is no
  // combinational accept->admit edge inside the reserve.
  // ------------------------------------------------------------------
  logic [G6LCCfg.NrWbPorts-1:0]                        res_wb_valid;
  logic [G6LCCfg.NrWbPorts-1:0][G6LCCfg.TRANS_ID_BITS-1:0] res_wb_tid;
  for (genvar w = 0; w < G6LCCfg.NrWbPorts; w++) begin : gen_res_wb
    assign res_wb_valid[w] = fwd_i.wb[w].valid && !fwd_i.wb[w].ex_valid;
    assign res_wb_tid[w]   = fwd_i.wb[w].trans_id;
  end

  for (genvar p = 0; p < G6LCCfg.NrIssuePorts; p++) begin : gen_res_pack
    assign res_fu[p]  = issue_instr_i[p].fu;
    assign res_op[p]  = issue_instr_i[p].op;
    assign res_tid[p] = issue_instr_i[p].trans_id;
    assign res_offer[p]  = issue_ack_pre[p] && issue_instr_valid_i[p] &&
                           !issue_instr_i[p].ex.valid && !flush_i;
    assign res_accept[p] = issue_ack_o[p] && issue_instr_valid_i[p] &&
                           !issue_instr_i[p].ex.valid && !flush_i;
  end

  g6lc_flu_reserve #(
      .G6LCCfg (G6LCCfg),
      .HypCfg  (HypCfg)
  ) i_flu_reserve (
      .clk_i,
      .rst_ni,
      .offer_i    (res_offer),
      .accept_i   (res_accept),
      .fu_i       (res_fu),
      .op_i       (res_op),
      .tid_i      (res_tid),
      .sb_live_i  (fwd_i.still_issued),
      .wb_valid_i (res_wb_valid),
      .wb_tid_i   (res_wb_tid),
      .admit_o    (res_admit),
      .stall_o    (hyp_wb_reserve_stall_o)
  );

  always_comb begin : gen_lr_sc_pair
    lr_sc_pair_d = lr_sc_pair_q;
    lr_sc_tid_d  = lr_sc_tid_q;
    if (G6LCCfg.RVA) begin
      // Under SuperscalarEn AMOs ack exclusively on port 0 (ss_amo_hold above);
      // when !SuperscalarEn NrIssuePorts == 1, so port 0 is the sole LR/SC lane.
      if (issue_instr_valid_i[0] && issue_ack_o[0] && !issue_instr_i[0].ex.valid) begin
        if (g6lc_core_pkg::is_amo_lr(issue_instr_i[0].op)) begin
          lr_sc_pair_d = 1'b1;
          lr_sc_tid_d  = issue_instr_i[0].trans_id;
        end
        if (g6lc_core_pkg::is_amo_sc(issue_instr_i[0].op)) lr_sc_pair_d = 1'b0;
      end
      // The window must not outlive the LR that opened it.
      //
      // It is closed by an SC issue or a flush. Under in-order issue one of
      // those always arrives while the LR is still live, so the window is
      // inherently bounded. Out of order it is not: a program whose LR is not
      // followed by an SC -- which is entirely legal -- leaves the window open,
      // and every later non-SC store is then refused an issue acknowledge
      // forever. The store is allocated, becomes the commit head and never
      // issues, so nothing retires behind it. still_issued is cleared when the
      // LR retires or is cancelled, which is precisely when the reservation it
      // was protecting can no longer be completed by a younger SC.
      // Applied in-order too: `lr; sd; sc` is legal, and with in-order issue
      // the plain store would otherwise wait forever for the SC behind it
      // (verif/tests/custom/hyp8_lrsc_store.S). Closing at LR retirement
      // still holds back stores while the LR is in flight.
      if (lr_sc_pair_q && !fwd_i.still_issued[lr_sc_tid_q])
        lr_sc_pair_d = 1'b0;
    end
    if (flush_i) lr_sc_pair_d = 1'b0;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      lr_sc_pair_q <= 1'b0;
      lr_sc_tid_q  <= '0;
    end else begin
      lr_sc_pair_q <= lr_sc_pair_d;
      lr_sc_tid_q  <= lr_sc_tid_d;
    end
  end

  // ----------------------
  // Integer Register File
  // ----------------------
  // G1gq: one extra combo read of commit JALR rs1 (SMT+SS).
  localparam int unsigned G1GQ_RF_PORTS =
      (G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1) ?
          (G6LCCfg.NrRgprPorts + 1) : G6LCCfg.NrRgprPorts;
  // Index of the optional extra g1gq read slot; clamped into range so the
  // disabled-profile elaboration has no out-of-range access (the write is
  // gated by G1GQ_RF_PORTS > NrRgprPorts below).
  localparam int unsigned G1GQ_EXTRA_IDX =
      (G1GQ_RF_PORTS > G6LCCfg.NrRgprPorts) ? G6LCCfg.NrRgprPorts : 0;
  logic [  G6LCCfg.NrRgprPorts-1:0][G6LCCfg.XLEN-1:0] rdata;
  logic [  G6LCCfg.NrRgprPorts-1:0][             4:0] raddr_pack;
  logic [  G6LCCfg.NrRgprPorts-1:0][             4:0] raddr_pack_base;
  logic [G1GQ_RF_PORTS-1:0][G6LCCfg.XLEN-1:0]         g1gq_rdata;
  logic [G1GQ_RF_PORTS-1:0][4:0]                      g1gq_raddr;

  // pack signals
  logic [G6LCCfg.NrCommitPorts-1:0][             4:0] waddr_pack;
  logic [G6LCCfg.NrCommitPorts-1:0][G6LCCfg.XLEN-1:0] wdata_pack;
  logic [G6LCCfg.NrCommitPorts-1:0]                   we_pack;

  //adjust address to read from register file (when synchronous RAM is used reads take one cycle, so we advance the address)
  for (genvar i = 0; i <= G6LCCfg.NrIssuePorts - 1; i++) begin
    assign raddr_pack_base[i*OPERANDS_PER_INSTR+0] = G6LCCfg.FpgaEn && G6LCCfg.FpgaAlteraEn ? issue_instr_i_prev[i].rs1[4:0] : issue_instr_i[i].rs1[4:0];
    assign raddr_pack_base[i*OPERANDS_PER_INSTR+1] = G6LCCfg.FpgaEn && G6LCCfg.FpgaAlteraEn ? issue_instr_i_prev[i].rs2[4:0] : issue_instr_i[i].rs2[4:0];
    if (OPERANDS_PER_INSTR == 3) begin
      assign raddr_pack_base[i*OPERANDS_PER_INSTR+2] = G6LCCfg.FpgaEn && G6LCCfg.FpgaAlteraEn ? issue_instr_i_prev[i].result[4:0] : issue_instr_i[i].result[4:0];
      // CASQ phase1: read rs2+1 and rd+1 on ports 1 and 2 (port0 unused/addr already latched)
      // Applied after generate via always_comb override below.
    end
  end

  for (genvar i = 0; i < G6LCCfg.NrCommitPorts; i++) begin : gen_write_back_port
    assign waddr_pack[i] = waddr_i[i];
    assign wdata_pack[i] = wdata_i[i];
    assign we_pack[i]    = we_gpr_i[i];
  end
  // Force pair addresses during CASQ RF gather (issue port 0 only).
  // hyp8 g6lc_regfile_ff registers raddr_i -> raddr_q (+1 cycle read latency):
  //   phase 0: drive lo addresses (rs2, rd) -> latched into raddr_q
  //   phase 1: rdata holds lo halves; drive hi addresses (rs2|1, rd|1) -> latched into raddr_q
  //   phase 2: rdata holds hi halves; set casq_ready_q <= 1
  always_comb begin
    casq_phase_d = casq_phase_q;
    raddr_pack = raddr_pack_base;
    if (casq_active && OPERANDS_PER_INSTR == 3) begin
      if (casq_ready_q) begin
        casq_phase_d = 2'd0;
      end else if (casq_phase_q == 2'd0) begin
        casq_phase_d = 2'd1;
      end else if (casq_phase_q == 2'd1) begin
        // phase1: rdata has lo; present hi addresses (base x0 -> pair hi reads zero per Zacas spec)
        raddr_pack[1] = (issue_instr_i[0].rs2[4:0] == 5'd0) ? 5'd0 : (issue_instr_i[0].rs2[4:0] | 5'b00001);
        raddr_pack[CASQ_HI_IDX] = (issue_instr_i[0].result[4:0] == 5'd0) ? 5'd0 : (issue_instr_i[0].result[4:0] | 5'b00001);
        casq_phase_d = 2'd2;
      end else begin
        raddr_pack[1] = (issue_instr_i[0].rs2[4:0] == 5'd0) ? 5'd0 : (issue_instr_i[0].rs2[4:0] | 5'b00001);
        raddr_pack[CASQ_HI_IDX] = (issue_instr_i[0].result[4:0] == 5'd0) ? 5'd0 : (issue_instr_i[0].result[4:0] | 5'b00001);
        casq_phase_d = 2'd0;
      end
    end else begin
      casq_phase_d = 2'd0;
    end
    g1gq_raddr = '0;
    for (int unsigned p = 0; p < G6LCCfg.NrRgprPorts; p++)
      g1gq_raddr[p] = raddr_pack[p];
    if (G1GQ_RF_PORTS > G6LCCfg.NrRgprPorts)
      g1gq_raddr[G1GQ_EXTRA_IDX] = g1gq_raddr_i;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      casq_phase_q  <= 2'd0;
      casq_ready_q  <= 1'b0;
      casq_new_lo_q <= '0;
      casq_exp_lo_q <= '0;
      casq_new_hi_q <= '0;
      casq_exp_hi_q <= '0;
    end else if (flush_i) begin
      casq_phase_q <= 2'd0;
      casq_ready_q <= 1'b0;
    end else if (casq_active && OPERANDS_PER_INSTR == 3) begin
      if (casq_ready_q) begin
        // Hold gathered pair until issue_ack drops the instr
        casq_phase_q <= 2'd0;
        casq_ready_q <= !issue_ack_o[0];
      end else begin
        casq_phase_q <= casq_phase_d;
        if (casq_phase_q == 2'd1) begin
          casq_new_lo_q <= rdata[1];
          casq_exp_lo_q <= rdata[CASQ_HI_IDX];
          casq_ready_q  <= 1'b0;
        end else if (casq_phase_q == 2'd2) begin
          casq_new_hi_q <= rdata[1];
          casq_exp_hi_q <= rdata[CASQ_HI_IDX];
          casq_ready_q  <= 1'b1;
        end else begin
          casq_ready_q  <= 1'b0;
        end
      end
    end else begin
      casq_phase_q <= 2'd0;
      casq_ready_q <= 1'b0;
    end
  end

  if (G6LCCfg.FpgaEn) begin : gen_fpga_regfile
    g6lc_regfile_fpga #(
        .G6LCCfg      (G6LCCfg),
        .DATA_WIDTH   (G6LCCfg.XLEN),
        .NR_READ_PORTS(G1GQ_RF_PORTS),
        .ZERO_REG_ZERO(1)
    ) i_g6lc_regfile_fpga (
        .clk_i,
        .rst_ni,
        .test_en_i(1'b0),
        .raddr_i  (g1gq_raddr),
        .rdata_o  (g1gq_rdata),
        .waddr_i  (waddr_pack),
        .wdata_i  (wdata_pack),
        .we_i     (we_pack)
    );
  end else begin : gen_asic_regfile
    // U6.1: banked RF when NrHarts>1 (per-hart isolation / no cross-hart port
    // contention). NrHarts==1 collapses to a single g6lc_regfile (identity).
    localparam int unsigned SMT_HID_W =
        (G6LCCfg.NrHarts <= 1) ? 1 : $clog2(G6LCCfg.NrHarts);
    localparam int unsigned G1GQ_EXTRA_IDX =
        (G1GQ_RF_PORTS > G6LCCfg.NrRgprPorts) ? G6LCCfg.NrRgprPorts : 0;
    logic [G1GQ_RF_PORTS-1:0][SMT_HID_W-1:0] rhart_pack;
    logic [G6LCCfg.NrCommitPorts-1:0][SMT_HID_W-1:0] whart_pack;
    // Tag reads from issuing instr hart_id; writes from commit instr hart_id.
    // (Previously whart was stuck at 0 — peer commits corrupted primary RF.)
    always_comb begin
      rhart_pack = '0;
      whart_pack = '0;
      if (G6LCCfg.NrHarts > 1) begin
        for (int unsigned p = 0; p < G6LCCfg.NrIssuePorts; p++) begin
          for (int unsigned k = 0; k < OPERANDS_PER_INSTR; k++) begin
            rhart_pack[p*OPERANDS_PER_INSTR+k] = issue_instr_i[p].hart_id;
          end
        end
        if (G1GQ_RF_PORTS > G6LCCfg.NrRgprPorts)
          rhart_pack[G1GQ_EXTRA_IDX] = g1gq_rhart_i;
        for (int unsigned c = 0; c < G6LCCfg.NrCommitPorts; c++) begin
          whart_pack[c] = whart_i[c];
        end
      end
    end
    g6lc_smt_regfile #(
        .G6LCCfg      (G6LCCfg),
        .DATA_WIDTH   (G6LCCfg.XLEN),
        .NR_READ_PORTS(G1GQ_RF_PORTS),
        .NR_HARTS     (G6LCCfg.NrHarts),
        .ZERO_REG_ZERO(1)
    ) i_g6lc_regfile (
        .clk_i,
        .rst_ni,
        .test_en_i(1'b0),
        .raddr_i  (g1gq_raddr),
        .rhart_i  (rhart_pack),
        .rdata_o  (g1gq_rdata),
        .waddr_i  (waddr_pack),
        .wdata_i  (wdata_pack),
        .we_i     (we_pack),
        .whart_i  (whart_pack)
    );
  end

  assign rdata = g1gq_rdata[G6LCCfg.NrRgprPorts-1:0];
  if (G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1) begin : gen_g1gq_rdata
    assign g1gq_rdata_o = g1gq_rdata[G6LCCfg.NrRgprPorts];
  end else begin : gen_g1gq_rdata_si
    assign g1gq_rdata_o = '0;
  end
  // -----------------------------
  // Floating-Point Register File
  // -----------------------------
  logic [2:0][G6LCCfg.FLen-1:0] fprdata;

  // pack signals
  logic [2:0][4:0] fp_raddr_pack;
  logic [G6LCCfg.NrCommitPorts-1:0][G6LCCfg.XLEN-1:0] fp_wdata_pack;

  always_comb begin : assign_fp_raddr_pack
    fp_raddr_pack = {
      issue_instr_i[0].result[4:0], issue_instr_i[0].rs2[4:0], issue_instr_i[0].rs1[4:0]
    };

    if (G6LCCfg.SuperscalarEn) begin
      // Port 0 keeps the shared FP read address only while it presents a
      // valid FP-class instruction this cycle; a drained lane's stale fu/op
      // must not steal port 1's FPR read.
      if (!(issue_instr_valid_i[0] &&
            (issue_instr_i[0].fu inside {FPU, FPU_VEC} || issue_instr_i[0].op inside {[FLD:FSB]}))) begin
        fp_raddr_pack = {
          issue_instr_i[1].result[4:0], issue_instr_i[1].rs2[4:0], issue_instr_i[1].rs1[4:0]
        };
      end
    end
  end

  generate
    if (G6LCCfg.FpPresent) begin : float_regfile_gen
      for (genvar i = 0; i < G6LCCfg.NrCommitPorts; i++) begin : gen_fp_wdata_pack
        assign fp_wdata_pack[i] = {wdata_i[i][G6LCCfg.FLen-1:0]};
      end
      if (G6LCCfg.FpgaEn) begin : gen_fpga_fp_regfile
        g6lc_regfile_fpga #(
            .G6LCCfg      (G6LCCfg),
            .DATA_WIDTH   (G6LCCfg.FLen),
            .NR_READ_PORTS(3),
            .ZERO_REG_ZERO(0)
        ) i_g6lc_fp_regfile_fpga (
            .clk_i,
            .rst_ni,
            .test_en_i(1'b0),
            .raddr_i  (fp_raddr_pack),
            .rdata_o  (fprdata),
            .waddr_i  (waddr_pack),
            .wdata_i  (fp_wdata_pack),
            .we_i     (we_fpr_i)
        );
      end else begin : gen_asic_fp_regfile
        g6lc_regfile #(
            .G6LCCfg      (G6LCCfg),
            .DATA_WIDTH   (G6LCCfg.FLen),
            .NR_READ_PORTS(3),
            .ZERO_REG_ZERO(0)
        ) i_g6lc_fp_regfile (
            .clk_i,
            .rst_ni,
            .test_en_i(1'b0),
            .raddr_i  (fp_raddr_pack),
            .rdata_o  (fprdata),
            .waddr_i  (waddr_pack),
            .wdata_i  (fp_wdata_pack),
            .we_i     (we_fpr_i)
        );
      end
    end else begin : no_fpr_gen
      assign fprdata = '{default: '0};
    end
  endgenerate

  if (OPERANDS_PER_INSTR == 3) begin : gen_operand_c
    assign operand_c_fpr = {{G6LCCfg.XLEN - G6LCCfg.FLen{1'b0}}, fprdata[2]};
  end else begin
    assign operand_c_fpr = fprdata[2];
  end

  for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++) begin
    if (OPERANDS_PER_INSTR == 3) begin : gen_operand_c
      assign operand_c_gpr[i] = rdata[i*OPERANDS_PER_INSTR+2];
    end

    // U5 production: prefer PRF operand when renamed (bypassed WB already applied)
    // The FP exclusion that used to sit here was wrong once the OoO FP
    // register class existed: it sent every FP source to the ARCHITECTURAL
    // f-register file, which by construction holds no in-flight renamed value,
    // so a dependent fadd.d read a stale operand. Dispatch now supplies FP
    // sources from the FP physical file on the same ports, and holds back a
    // second FP consumer in the group rather than issuing it unreadable
    // operands, so the renamed value is preferred for BOTH classes.
    // Renamed PRF, then FPR, then GPR. Priority stays in a 2-bit code so each
    // half is one unique mux (hyp8 XLEN and FLen are 64, so the FPR arm is
    // the register itself, not a variable-width zero extend).
    logic [1:0] a_src, b_src, c_src;
    always_comb begin
      if (G6LCCfg.OoOEn && ooo_op_a_valid_i[i] && issue_instr_i[i].ooo_renamed)
        a_src = 2'd0;
      else if (G6LCCfg.FpPresent && is_rs1_fpr(issue_instr_i[i].op))
        a_src = 2'd1;
      else a_src = 2'd2;
    end
    always_comb begin
      if (G6LCCfg.OoOEn && ooo_op_b_valid_i[i] && issue_instr_i[i].ooo_renamed)
        b_src = 2'd0;
      else if (G6LCCfg.FpPresent && is_rs2_fpr(issue_instr_i[i].op))
        b_src = 2'd1;
      else b_src = 2'd2;
    end
    always_comb begin
      // operand_c renamed source: FP third operand (is_imm_fpr) OR the Zacas
      // AMOCAS GPR compare operand (is_amo_cas, rd doubles as rs3). Dispatch
      // now drives issue_op_c_o for both, so the renamed value is preferred.
      if (G6LCCfg.OoOEn && ooo_op_c_valid_i[i] && issue_instr_i[i].ooo_renamed &&
          ((G6LCCfg.FpPresent && is_imm_fpr(issue_instr_i[i].op)) ||
           (G6LCCfg.RVZacas && g6lc_core_pkg::is_amo_cas(issue_instr_i[i].op))))
        c_src = 2'd0;
      else if ((OPERANDS_PER_INSTR == 3) &&
               !(G6LCCfg.FpPresent && is_imm_fpr(issue_instr_i[i].op)))
        c_src = 2'd2;
      else c_src = 2'd1;
    end
    always_comb begin
      unique case (a_src)
        2'd0:    operand_a_regfile[i] = ooo_op_a_i[i];
        2'd1:    operand_a_regfile[i] = {{G6LCCfg.XLEN - G6LCCfg.FLen{1'b0}}, fprdata[0]};
        default: operand_a_regfile[i] = rdata[i*OPERANDS_PER_INSTR+0];
      endcase
    end
    always_comb begin
      unique case (b_src)
        2'd0:    operand_b_regfile[i] = ooo_op_b_i[i];
        2'd1:    operand_b_regfile[i] = {{G6LCCfg.XLEN - G6LCCfg.FLen{1'b0}}, fprdata[1]};
        default: operand_b_regfile[i] = rdata[i*OPERANDS_PER_INSTR+1];
      endcase
    end
    always_comb begin
      unique case (c_src)
        2'd0:    operand_c_regfile[i] = ooo_op_c_i[i];
        2'd2:    operand_c_regfile[i] = operand_c_gpr[i];
        default: operand_c_regfile[i] = operand_c_fpr;
      endcase
    end
  end

  // ----------------------
  // Registers (ID <-> EX)
  // ----------------------

  always_comb begin
    // I14: EX identity is the CF issue port this cycle (same pick as
    // branch_valid_n / ex_stage branch_data). No G1p hold of the last CF.
    // SI (one port) const-folds to port 0. No CF → zeros; branch_unit is
    // silent when |branch_valid is 0.
    pc_n                  = '0;
    is_compressed_instr_n = 1'b0;
    is_zcmt_n             = 1'b0;
    branch_predict_n      = {cf_t'(0), {G6LCCfg.VLEN{1'b0}}};
    branch_hart_n         = '0;
    if (G6LCCfg.SuperscalarEn) begin
      for (int unsigned p = 1; p < G6LCCfg.NrIssuePorts; p++) begin
        if (branch_valid_n[p]) begin
          pc_n                  = issue_instr_i[p].pc;
          is_compressed_instr_n = issue_instr_i[p].is_compressed;
          is_zcmt_n             = issue_instr_i[p].is_zcmt;
          branch_predict_n      = issue_instr_i[p].bp;
          branch_hart_n         = issue_instr_i[p].hart_id;
        end
      end
    end
    if (branch_valid_n[0]) begin
      pc_n                  = issue_instr_i[0].pc;
      is_compressed_instr_n = issue_instr_i[0].is_compressed;
      is_zcmt_n             = issue_instr_i[0].is_zcmt;
      branch_predict_n      = issue_instr_i[0].bp;
      branch_hart_n         = issue_instr_i[0].hart_id;
    end
    x_transaction_rejected_n = 1'b0;
    if (issue_instr_i[0].fu == CVXIF) begin
      x_transaction_rejected_n = x_transaction_rejected;
    end
  end

  assign alu_bypass_n = &issue_ack_o ? alu_bypass : '0;

  // Hoist ZKN AES instruction-bit select out of always_ff and partition
  // independent register families so blocking temporaries never serialize
  // unrelated sequential captures.
  if (G6LCCfg.ZKN) begin : gen_zkn_aes_bits
    logic [5:0] aes_bits_n;
    if (G6LCCfg.SuperscalarEn && (G6LCCfg.NrIssuePorts > 1)) begin : gen_ss_aes
      // Under SuperscalarEn `oc_req` mutual exclusion guarantees $onehot0(aes_valid_n),
      // so port p>=1 wins iff aes_valid_n[p], and port 0 is the fallback (`~|aes_valid_n[N-1:1]`).
      logic [G6LCCfg.NrIssuePorts-1:0] aes_win;
      assign aes_win[0] = ~(|aes_valid_n[G6LCCfg.NrIssuePorts-1:1]);
      for (genvar p = 1; p < G6LCCfg.NrIssuePorts; p++) begin : gen_aw
        assign aes_win[p] = aes_valid_n[p];
      end
      for (genvar b = 0; b < 6; b++) begin : gen_aes_bit_or
        logic [G6LCCfg.NrIssuePorts-1:0] col;
        for (genvar p = 0; p < G6LCCfg.NrIssuePorts; p++) begin : gen_aes_col
          wire [5:0] raw_aes_p = {orig_instr_i[p][31:30], orig_instr_i[p][23:20]};
          assign col[p] = aes_win[p] & raw_aes_p[b];
        end
        assign aes_bits_n[b] = |col;
      end
    end else begin : gen_sc_aes
      assign aes_bits_n = {orig_instr_i[0][31:30], orig_instr_i[0][23:20]};
    end
    always_ff @(posedge clk_i) begin
      orig_instr_aes_bits <= aes_bits_n;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      fu_data_q    <= '0;
      alu_bypass_q <= '0;
    end else begin
      fu_data_q    <= fu_data_n;
      alu_bypass_q <= alu_bypass_n;
    end
  end

  if (G6LCCfg.RVH) begin : gen_rvh_tinst_reg
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) tinst_q <= '0;
      else         tinst_q <= tinst_n;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      pc_o                     <= '0;
      branch_hart_o            <= '0;
      is_zcmt_o                <= '0;
      is_compressed_instr_o    <= 1'b0;
      branch_predict_o         <= {cf_t'(0), {G6LCCfg.VLEN{1'b0}}};
      x_transaction_rejected_o <= 1'b0;
    end else begin
      pc_o                     <= pc_n;
      branch_hart_o            <= branch_hart_n;
      is_compressed_instr_o    <= is_compressed_instr_n;
      branch_predict_o         <= branch_predict_n;
      is_zcmt_o                <= (G6LCCfg.RVZCMT) ? is_zcmt_n : 1'b0;
      x_transaction_rejected_o <= x_transaction_rejected_n;
    end
  end

  //pragma translate_off
  bit smt_issue_trace;
  int unsigned smt_issue_idle = 0;
  // r100: +trace_from/+trace_to window (default unbounded), same cycle base
  // as sb_lifecycle's smt_flow_cycle (both count edges after reset).
  int unsigned smt_issue_cycle = 0;
  int unsigned smt_issue_lo = 0, smt_issue_hi = 32'hffffffff;
  bit smt_issue_win;
  initial begin
    smt_issue_trace = $test$plusargs("smt_flow_trace");
    void'($value$plusargs("trace_from=%d", smt_issue_lo));
    void'($value$plusargs("trace_to=%d", smt_issue_hi));
  end
  always @(posedge clk_i) begin
    if (!rst_ni) begin
      smt_issue_idle = 0;
      smt_issue_cycle = 0;
    end else if (smt_issue_trace) begin
      smt_issue_cycle++;
      smt_issue_win = (smt_issue_cycle >= smt_issue_lo) && (smt_issue_cycle <= smt_issue_hi);
      for (int p = 0; p < G6LCCfg.NrIssuePorts; p++)
        if (smt_issue_win && issue_instr_valid_i[p] && issue_ack_o[p] && !flush_i)
          $display("[smt-flow] operands time=%0t port=%0d id=%0d hart=%0d pc=%h fu=%0d a=%h b=%h imm=%h forward=%b%b",
                   $time, p, issue_instr_i[p].trans_id, issue_instr_i[p].hart_id,
                   issue_instr_i[p].pc, issue_instr_i[p].fu, fu_data_n[p].operand_a,
                   fu_data_n[p].operand_b, fu_data_n[p].imm, forward_rs1[p], forward_rs2[p]);
        // RFIX-131a-16: AMOCAS operand_c (rd=expected) path. Shows whether the
        // rs3/rd-source forwarded (forward_rs3) or fell back to the raw arch
        // regfile read, and what each candidate source returned.
        for (int p = 0; p < G6LCCfg.NrIssuePorts; p++)
          if (smt_issue_win && issue_instr_valid_i[p] && issue_ack_o[p] && !flush_i &&
              G6LCCfg.RVZacas && g6lc_core_pkg::is_amo_cas(issue_instr_i[p].op))
            $display("[smt-flow] amocas time=%0t port=%0d id=%0d pc=%h op=%0d rd=%0d rs1=%0d rs2=%0d res=%h oc=%h ocreg=%h ocgpr=%h rdta=%h fwd3=%b hasraw=%b rdy=%b idx=%0d rs3res=%h fwd3v=%h",
                     $time, p, issue_instr_i[p].trans_id, issue_instr_i[p].pc,
                     issue_instr_i[p].op, issue_instr_i[p].rd, issue_instr_i[p].rs1,
                     issue_instr_i[p].rs2, issue_instr_i[p].result, fu_data_n[p].operand_c,
                     operand_c_regfile[p], operand_c_gpr[p], rdata[p*OPERANDS_PER_INSTR+2],
                     forward_rs3[p], rs3_has_raw[p], rs3_valid[p], idx_hzd_rs3[p],
                     rs3_res[p], imm_forward_rs3[p]);
      // RFIX-131a-26: catch PC-source instructions (auipc/jal) whenever they are
      // presented as valid, independent of the issue-ack/flush handshake, so a
      // stall or flush cannot hide a bad operand_a. Prints the select-field
      // state that decides operand_a.
      for (int p = 0; p < G6LCCfg.NrIssuePorts; p++)
        if (smt_issue_win && issue_instr_valid_i[p] && issue_instr_i[p].use_pc)
          $display("[smt-flow] usepc time=%0t port=%0d id=%0d hart=%0d pc=%h fu=%0d op=%0d use_pc=%b use_zimm=%b use_imm=%b rs1=%0d oa=%h areg=%h imm=%h ack=%b fl=%b",
                   $time, p, issue_instr_i[p].trans_id, issue_instr_i[p].hart_id,
                   issue_instr_i[p].pc, issue_instr_i[p].fu, issue_instr_i[p].op,
                   issue_instr_i[p].use_pc, issue_instr_i[p].use_zimm, issue_instr_i[p].use_imm,
                   issue_instr_i[p].rs1, fu_data_n[p].operand_a, operand_a_regfile[p],
                   fu_data_n[p].imm, issue_ack_o[p], flush_i);
      smt_issue_idle = (issue_instr_valid_i[0] && !issue_ack_o[0]) ? smt_issue_idle + 1 : 0;
      if (smt_issue_win && smt_issue_idle != 0 && smt_issue_idle <= 4096 && smt_issue_idle % 1024 == 0) begin
        $display("[smt-flow] issue_stall time=%0t idle=%0d stall_i=%b valid=%b ack=%b busy=%b raw=%b rs1=%b rs2=%b rs3=%b flu_ready=%b lsu_ready=%b mult=%b casq=%b lrsc=%b live=%b",
                 $time, smt_issue_idle, stall_i, issue_instr_valid_i, issue_ack_o,
                 fu_busy, stall_raw, stall_rs1, stall_rs2, stall_rs3, flu_ready_i,
                 lsu_ready_i, mult_valid_q, casq_stall, lr_sc_pair_q, fwd_i.still_issued);
        for (int p = 0; p < G6LCCfg.NrIssuePorts; p++)
          $display("[smt-flow] operand port=%0d hart=%0d pc=%h fu=%0d op=%0d forward=%b%b raw_check=%b%b",
                   p, issue_instr_i[p].hart_id, issue_instr_i[p].pc, issue_instr_i[p].fu,
                   issue_instr_i[p].op, forward_rs1[p], forward_rs2[p], rs1_raw_check[p], rs2_raw_check[p]);
      end
    end
  end
  initial begin
    assert (OPERANDS_PER_INSTR == 2 || (OPERANDS_PER_INSTR == 3 && (G6LCCfg.CvxifEn || G6LCCfg.RVZacas)))
    else
      $fatal(
          1,
          "RF ports/instr must be 2, or 3 when CVXIF or Zacas (AMOCAS expected source)."
      );
  end

  for (genvar i = 0; i < G6LCCfg.NrIssuePorts; i++) begin
    assert property (@(posedge clk_i) (branch_valid_q[i]) |-> (!$isunknown(
        fu_data_q[i].operand_a
    ) && !$isunknown(
        fu_data_q[i].operand_b
    )))
    else $warning("Got unknown value in one of the operands");
  end

  //pragma translate_on


endmodule



// hyp8 provenance: ADAPTED (sv-timing emit at the 8-FO4 budget)
// SPDX-FileCopyrightText: machine-generated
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
// Date: 22.05.2017
// Modified by: Etienne Cimon
// Description: Store Unit, takes care of all store requests and atomic memory operations (AMOs)


module store_unit
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    // hyp8: store-buffer staging knobs (StoreFwdCycles)
    parameter g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = g6lc_hyp_pkg::Hyp8,
    parameter type dcache_req_i_t = logic,
    parameter type dcache_req_o_t = logic,
    parameter type exception_t = logic,
    parameter type lsu_ctrl_t = logic,
    parameter type cbo_t = logic
) (
    // Subsystem Clock - SUBSYSTEM
    input logic clk_i,
    // Asynchronous reset active low - SUBSYSTEM
    input logic rst_ni,
    output logic phys_valid_o,
    output logic [G6LCCfg.PLEN-1:0] phys_addr_o,
    output logic [G6LCCfg.TRANS_ID_BITS-1:0] phys_id_o,
    output logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] phys_hart_o,
    output logic [1:0] phys_size_o,
    // Flush - CONTROLLER
    input logic flush_i,
    // FSE S4: younger-only cancel mask for STQ
    input logic [G6LCCfg.NR_SB_ENTRIES-1:0] cancelled_mask_i,
    // Scoreboard issued mask (store-buffer reservation liveness assertion)
    input logic [G6LCCfg.NR_SB_ENTRIES-1:0] sb_live_i,
    // TO_BE_COMPLETED - TO_BE_COMPLETED
    input logic stall_st_pending_i,
    // TO_BE_COMPLETED - TO_BE_COMPLETED
    output logic no_st_pending_o,
    // Store buffer is empty - TO_BE_COMPLETED
    output logic store_buffer_empty_o,
    // Store instruction is valid - ISSUE_STAGE
    input logic valid_i,
    // Data input - ISSUE_STAGE
    input lsu_ctrl_t lsu_ctrl_i,
    // TO_BE_COMPLETED - TO_BE_COMPLETED
    output logic pop_st_o,
    // Instruction commit - TO_BE_COMPLETED
    input logic commit_i,
    // TO_BE_COMPLETED - TO_BE_COMPLETED
    output logic commit_ready_o,
    // hyp8 DualStoreCommit: second simultaneous store commit — forwarded to
    // the store buffer only. No port defaults (Verilator UNSUPPORTED).
    input logic commit2_i,
    output logic commit_ready2_o,
    // TO_BE_COMPLETED - TO_BE_COMPLETED
    input logic amo_valid_commit_i,
    // Data Endian mode - CSR_REGFILE
    input logic mbe_i,
    // Store result is valid - ISSUE_STAGE
    output logic valid_o,
    // Transaction ID - ISSUE_STAGE
    output logic [G6LCCfg.TRANS_ID_BITS-1:0] trans_id_o,
    // Store result - ISSUE_STAGE
    output logic [G6LCCfg.XLEN-1:0] result_o,
    // Store exception output - TO_BE_COMPLETED
    output exception_t ex_o,
    // Address translation request - TO_BE_COMPLETED
    output logic translation_req_o,
    // Virtual address - TO_BE_COMPLETED
    output logic [G6LCCfg.VLEN-1:0] vaddr_o,
    // RVFI information - RVFI
    output logic [G6LCCfg.PLEN-1:0] rvfi_mem_paddr_o,
    // r76 F14: per-instruction paddr records for RVFI's mem_paddr —
    // the STQ accept strobe (store) and the amo_buffer post (AMO),
    // each with the instruction's own tid + translated paddr.
    output logic                           rvfi_st_push_valid_o,
    output logic [G6LCCfg.TRANS_ID_BITS-1:0] rvfi_st_push_tid_o,
    output logic [G6LCCfg.PLEN-1:0]        rvfi_st_push_paddr_o,
    output logic                           rvfi_amo_push_valid_o,
    output logic [G6LCCfg.TRANS_ID_BITS-1:0] rvfi_amo_push_tid_o,
    output logic [G6LCCfg.PLEN-1:0]        rvfi_amo_push_paddr_o,
    // Transformed trap instruction out - TO_BE_COMPLETED
    output logic [31:0] tinst_o,
    // TO_BE_COMPLETED - TO_BE_COMPLETED
    output logic hs_ld_st_inst_o,
    // TO_BE_COMPLETED - TO_BE_COMPLETED
    output logic hlvx_inst_o,
    // Physical address - TO_BE_COMPLETED
    input logic [G6LCCfg.PLEN-1:0] paddr_i,
    // Exception raised before store - TO_BE_COMPLETED
    input exception_t ex_i,
    // Data TLB hit - lsu
    input logic dtlb_hit_i,
    // Address to be checked - load_unit
    input logic [11:0] page_offset_i,
    input logic [G6LCCfg.PLEN-1:0] load_paddr_i,
    input logic                    load_paddr_valid_i,
    // OoO program-order keys: querying load identity and the oldest live
    // instruction (age anchor). Both are inert when OoOEn is 0.
    input logic [G6LCCfg.TRANS_ID_BITS-1:0] load_trans_id_i,
    input logic [G6LCCfg.TRANS_ID_BITS-1:0] commit_tran_id_i,
    // hyp8 any-port store commit: tid of the store commit_lsu_o retires — it
    // may sit on a commit port other than 0. commit_store_tid_valid_i==0
    // falls back to commit_tran_id_i (the port-0 head) so standalone TBs keep
    // legacy behaviour. Only store_buffer.commit_trans_id_i consumes it;
    // commit_tran_id_i stays the port-0 head for swt_replay / age anchors.
    // No port default (Verilator UNSUPPORTED on input defaults): standalone
    // TBs leave it unconnected -> reads 0 -> valid_i==0 -> tran_id fallback.
    input logic [G6LCCfg.TRANS_ID_BITS-1:0] commit_store_tid_i,
    input logic commit_store_tid_valid_i,
    // hyp8 DualStoreCommit: trans_id of the second committing store —
    // forwarded to the store buffer's ordered second pop.
    input logic [G6LCCfg.TRANS_ID_BITS-1:0] commit_store2_tid_i,
    // T6b-4b: reclaim pointer (oldest live slot) — the store buffer's age
    // anchor. commit_tran_id_i stays the committing (port-0) tid.
    input logic [G6LCCfg.TRANS_ID_BITS-1:0] oldest_live_tid_i,
    // N1d: the commit head is an unpublished load — speculative-store
    // stalls are futile while it pends (see store_buffer).
    input logic head_phys_pending_i,
    // T6b: querying load's hart — speculative forwarding is same-hart only
    // under OoO multi-hart. Constant-0 otherwise.
    input logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] load_hart_i,
    // R3a cont.13: D$ wbuffer empty for STQ page-offset sticky release
    input logic dcache_wbuffer_empty_i,
    // Address check result - load_unit
    output logic page_offset_matches_o,
    // T33: the match is speculative-only (load_unit replays instead of holding)
    output logic page_offset_spec_only_o,
    // R3a: STQ store→load data forward - load_unit
    output logic                        st_fwd_valid_o,
    output logic [G6LCCfg.XLEN-1:0]     st_fwd_data_o,
    output logic [(G6LCCfg.XLEN/8)-1:0] st_fwd_be_o,
    // hyp8: staged forward request/response — load_unit asks (F1), the
    // store buffer answers StoreFwdCycles cycles later (F3).
    input struct packed {
      logic                                        valid;
      logic [G6LCCfg.PLEN-1:0]                     pa;
      logic [1:0]                                  size;
      logic [G6LCCfg.TRANS_ID_BITS-1:0]            tid;
      logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] hart;
      logic [(G6LCCfg.NrLoadBufEntries > 1 ? $clog2(G6LCCfg.NrLoadBufEntries) : 1)-1:0] tag;
    } fwd_req_i,
    output struct packed {
      logic                                        valid;
      logic [G6LCCfg.XLEN-1:0]                     data;
      logic [(G6LCCfg.XLEN/8)-1:0]                 be;
      logic                                        forward_possible;
      logic [(G6LCCfg.NrLoadBufEntries > 1 ? $clog2(G6LCCfg.NrLoadBufEntries) : 1)-1:0] tag;
    } fwd_rsp_o,
    // AMO request - CACHES
    output amo_req_t amo_req_o,
    // AMO response - CACHES
    input amo_resp_t amo_resp_i,
    // Data cache request - CACHES
    input dcache_req_o_t req_port_i,
    // Data cache response - CACHES
    output dcache_req_i_t req_port_o,
    // Speculative store DTLB-miss / STQ-wait replay hand-back (matches load_unit r124)
    output logic                             st_replay_o,
    output logic [G6LCCfg.TRANS_ID_BITS-1:0] st_replay_id_o,
    // Storamic W2/W4 resync: evict every speculative store
    input logic storamic_resync_i
);

  // A139 design proposal; vocabulary: architecture/RTL-PIPELINE-PLANS.md.
  // svt-plan: begin store_unit status=proposal target=10-adjusted-FO4
  // svt-plan: cone translation/hazard and store-buffer/AMO availability
  // drive the state transition; st_ready combines both destinations.
  // svt-plan: boundary translate/format -> reserved store-or-AMO packet;
  // use downstream reservation credits rather than delayed combinational ready.
  // svt-plan: carry TID+generation, hart, PA/VA context, data/be/size,
  // CBO/AMO opcode, exception and RVFI address through the held packet.
  // svt-plan: capacity pop_st_o only when this unit retains the request;
  // each downstream valid fires once, even while another destination is stalled.
  // svt-plan: visibility preserve staged-store load hazards and physical
  // publication; kill/cancel applies while held, AMO commit gating remains separate.
  // svt-plan: effect removes queue next-state computation from the local
  // ready/state path; translation preparation and dispatch can overlap.
  // svt-plan: cost one reserved packet and credit logic; added latency and
  // lower throughput if shared st_ready is not redesigned consistently.
  // svt-plan: limit changing store_buffer ready alone does not solve AMO
  // acceptance or translation ownership; integrate with store_buffer/load_unit.
  // svt-plan: end
  // Re-pipelining contract (sv-timing A128; 58.0 adjusted FO4 on the
  // Nangate45 board): store unit FSM: the store buffer handshake is same-cycle.
  // svt-pipe: require-contract
  // svt-pipe: protocol su valid=valid_i
  // svt-pipe: no-cut on=trans_id_o
  // svt-pipe: cycle su q=trans_id_o d=result_o hold=valid_i steps=1

  // align data to address e.g.: shift data to be naturally 64
  // e115-L3: fused endian byte-reverse + address align. The previous cone
  // was two serial XLEN-wide selects — the op-class endian permute (mbe)
  // feeding the data_align rotate — measured 58.0 FO4 into st_data_q.
  // Both stages are pure byte permutations, so they are composed on the
  // INDEX side instead: output byte j reads data[idx(j)] with
  // idx(j) = endian_perm(base(j)) and base(j) = j for AMO passthrough,
  // else (j - vaddr_off) mod nbytes. Permutation math runs on 4-bit
  // indices; data crosses a single byte mux per slice. Verified
  // value-identical to endian_data+data_align for every op/offset/data/
  // mbe/AMO combination (wb classes mirror the former case arms exactly,
  // including D-variant AMOs and SD falling through to XLEN).
  function automatic logic [7:0] store_byte_at(
      input logic [63:0] d, input logic [2:0] k);
    case (k)
      3'd0: return d[7:0];
      3'd1: return d[15:8];
      3'd2: return d[23:16];
      3'd3: return d[31:24];
      3'd4: return d[39:32];
      3'd5: return d[47:40];
      3'd6: return d[55:48];
      default: return d[63:56];
    endcase
  endfunction

  function automatic logic [2:0] store_idx(
      input int unsigned j,
      input logic [2:0] off_m,
      input logic [3:0] wb,
      input logic is_amo);
    logic [3:0] base, idx;
    base = is_amo ? j[3:0] : ((j[3:0] - off_m) & (G6LCCfg.XLEN/8 - 1));
    idx = (base < wb) ? (wb - 4'd1 - base) : base;
    return idx[2:0];
  endfunction

  function automatic logic [G6LCCfg.XLEN-1:0] store_data_fused(
      input logic [G6LCCfg.XLEN-1:0] data,
      input fu_op op,
      input logic [2:0] off,
      input logic mbe,
      input logic is_amo);
    logic [63:0] d64;
    logic [3:0] wb;
    logic [2:0] off_m;
    if (!mbe) begin
      wb = 4'd1;
    end else begin
      case (op)
        SB, HSV_B, FSB: wb = 4'd1;
        SH, HSV_H, FSH: wb = 4'd2;
        SW, HSV_W, FSW, AMO_LRW, AMO_SCW, AMO_SWAPW, AMO_ADDW, AMO_ANDW,
        AMO_ORW, AMO_XORW, AMO_MAXW, AMO_MINW, AMO_MAXWU, AMO_MINWU,
        AMO_CASW, AMO_CASQ: wb = 4'd4;
        default:         wb = G6LCCfg.XLEN/8;
      endcase
    end
    // align offset within the XLEN working width: addr[2] participates
    // only for XLEN64, as in the former data_align addr_tmp mask
    off_m = G6LCCfg.IS_XLEN64 ? off : {1'b0, off[1:0]};
    d64 = {{64-G6LCCfg.XLEN{1'b0}}, data};
    if (G6LCCfg.IS_XLEN64) begin
      return {store_byte_at(d64, store_idx(7, off_m, wb, is_amo)),
              store_byte_at(d64, store_idx(6, off_m, wb, is_amo)),
              store_byte_at(d64, store_idx(5, off_m, wb, is_amo)),
              store_byte_at(d64, store_idx(4, off_m, wb, is_amo)),
              store_byte_at(d64, store_idx(3, off_m, wb, is_amo)),
              store_byte_at(d64, store_idx(2, off_m, wb, is_amo)),
              store_byte_at(d64, store_idx(1, off_m, wb, is_amo)),
              store_byte_at(d64, store_idx(0, off_m, wb, is_amo))};
    end else begin
      return {store_byte_at(d64, store_idx(3, off_m, wb, is_amo)),
              store_byte_at(d64, store_idx(2, off_m, wb, is_amo)),
              store_byte_at(d64, store_idx(1, off_m, wb, is_amo)),
              store_byte_at(d64, store_idx(0, off_m, wb, is_amo))};
    end
  endfunction

  // it doesn't matter what we are writing back as stores don't return anything
  

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=store_unit  region=3415  makespan=9.500 FO4  cycle_count=2  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: amo_op_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to amo_op_q
// order expect: amo_tid_q  ready_cycle=1  ready_fo4=4.850  OpenSTA: report_timing -from clk_i -to amo_tid_q
// order expect: cbo_op_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to cbo_op_q
// order expect: st_be_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to st_be_q
// order expect: st_data_cmp_hi_q  ready_cycle=2  ready_fo4=9.500  OpenSTA: report_timing -from clk_i -to st_data_cmp_hi_q
// order expect: st_data_cmp_q  ready_cycle=2  ready_fo4=9.500  OpenSTA: report_timing -from clk_i -to st_data_cmp_q
// order expect: st_data_hi_q  ready_cycle=2  ready_fo4=9.500  OpenSTA: report_timing -from clk_i -to st_data_hi_q
// order expect: st_data_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to st_data_q
// order expect: st_data_size_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to st_data_size_q
// order expect: st_hart_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to st_hart_q
// order expect: st_is_quad_q  ready_cycle=2  ready_fo4=9.500  OpenSTA: report_timing -from clk_i -to st_is_quad_q
// order expect: state_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to state_q
// order expect: trans_id_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to trans_id_q
// --- factor stage 1/2  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     amo_op_q <= …; // sv-timing: cycle 1/2 on clk_i
//     amo_tid_q <= …; // sv-timing: cycle 1/2 on clk_i
//     cbo_op_q <= …; // sv-timing: cycle 1/2 on clk_i
//     st_be_q <= …; // sv-timing: cycle 1/2 on clk_i
//     st_data_q <= …; // sv-timing: cycle 1/2 on clk_i
//     st_data_size_q <= …; // sv-timing: cycle 1/2 on clk_i
//     st_hart_q <= …; // sv-timing: cycle 1/2 on clk_i
//     state_q <= …; // sv-timing: cycle 1/2 on clk_i
//     trans_id_q <= …; // sv-timing: cycle 1/2 on clk_i
//     /* node12674 c=3.50 slack=6.00 */
//     /* node12675 c=3.50 slack=6.00 */
//     /* node12676 c=3.50 slack=6.00 */
//     /* node12677 c=3.50 slack=6.00 */
//     /* node12678 c=3.50 slack=6.00 */
//     /* node12679 c=3.50 slack=6.00 */
//     /* node12680 c=3.50 slack=6.00 */
//     /* node12681 c=3.50 slack=6.00 */
//     /* node12682 c=3.50 slack=6.00 */
//     /* node12683 c=3.50 slack=6.00 */
//     /* node12684 c=3.50 slack=6.00 */
//     /* node12685 c=3.50 slack=6.00 */
//     /* node12686 c=3.50 slack=6.00 */
//     /* node12687 c=3.50 slack=6.00 */
//     /* node12688 c=3.50 slack=6.00 */
//     /* node12689 c=3.50 slack=6.00 */
//     /* node12694 c=3.50 slack=6.00 */
//     /* node12695 c=3.50 slack=6.00 */
//     /* node12696 c=3.50 slack=6.00 */
//     /* node12697 c=3.50 slack=6.00 */
//     /* node12698 c=3.50 slack=6.00 */
//     /* node12699 c=4.85 slack=4.65 */
//   end
// end
// --- factor stage 2/2  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     st_data_cmp_hi_q <= …; // sv-timing: cycle 2/2 on clk_i
//     st_data_cmp_q <= …; // sv-timing: cycle 2/2 on clk_i
//     st_data_hi_q <= …; // sv-timing: cycle 2/2 on clk_i
//     st_is_quad_q <= …; // sv-timing: cycle 2/2 on clk_i
//     /* node12690 c=9.50 slack=0.00 */
//     /* node12691 c=9.50 slack=0.00 */
//     /* node12692 c=9.50 slack=0.00 */
//     /* node12693 c=9.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
assign result_o = lsu_ctrl_i.data;

  enum logic [1:0] {
    IDLE,
    VALID_STORE,
    WAIT_TRANSLATION,
    WAIT_STORE_READY
  }
      state_d, state_q;

  // store buffer control signals
  logic st_ready;
  logic st_valid;
  logic st_valid_without_flush;
  logic instr_is_amo;
  assign instr_is_amo = is_amo(lsu_ctrl_i.operation);
  // keep the data and the byte enable for the second cycle (after address translation)
  logic [G6LCCfg.XLEN-1:0] st_data_n, st_data_q;
  logic [2:0] st_data_prot_q;
  logic [G6LCCfg.XLEN-1:0] st_data_cmp_q;  // Zacas expected (latched with st_data)
  logic [G6LCCfg.XLEN-1:0] st_data_hi_q, st_data_cmp_hi_q;  // AMOCAS.Q high
  logic                   st_is_quad_q;
  logic [(G6LCCfg.XLEN/8)-1:0] st_be_n, st_be_q;
  logic [1:0] st_data_size_n, st_data_size_q;
  amo_t amo_op_d, amo_op_q;
  cbo_t cbo_op_d, cbo_op_q;

  logic [G6LCCfg.TRANS_ID_BITS-1:0] trans_id_n, trans_id_q;
  // T6b: hart of the in-flight store, registered alongside its tid.
  logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] st_hart_n, st_hart_q;

  // U7ᶜ cbo.zero full cache-block marker (Zicboz): the store buffer gets ONE
  // speculative entry carrying the block-aligned base address and cbo_op =
  // CBO_ZERO; the commit-queue drain in store_buffer expands it into
  // block_bytes/stride ordinary full-width stores after the instruction
  // commits. One instruction -> one entry -> one commit keeps the store
  // buffer's commit accounting intact and keeps trans_id_q owned by this
  // instruction for the whole operation (the earlier multi-beat expansion
  // outlived pop_st_o, let lsu_ctrl_i drift to the next store, and both
  // orphaned queue entries and reported completion under a stolen tid).
  // T44: the block is the architected CBO block (config_pkg::CBO_BLOCK_BYTES,
  // the .dts cboz-block-size), not the D$ line — DCACHE_LINE_WIDTH is in
  // bits, and `DCACHE_LINE_WIDTH / 8` aligned and zeroed 16 bytes.
`ifdef G6LC_MUT_CBOZ_LINE_BYTES
  // Review-only mutation: the pre-fix D$-line-derived block (16 B on a
  // 128-bit line), so cbo.zero leaves bytes 16..63 of the block untouched.
  localparam int unsigned CBOZ_LINE_B =
      (G6LCCfg.DCACHE_LINE_WIDTH >= 64) ? (G6LCCfg.DCACHE_LINE_WIDTH / 8) : 64;
`else
  localparam int unsigned CBOZ_LINE_B = config_pkg::CBO_BLOCK_BYTES;
`endif

  logic [G6LCCfg.PLEN-1:0] paddr_to_sb;
  // r42-T R6 classify: the 42.3-FO4 reg->out arm reaching here is
  // paddr_i (g6lc_mmu_paddr from the DTLB) -> this align select ->
  // store_buffer. LsuAguStages==2 already registers the AGU result; the
  // launch is the DTLB PPN mux inside the MMU, so a second register here
  // would add a cycle without removing the DTLB leg — classified, not
  // re-registered (see implementation-log r42-T R6).
  // Physical address presented to the store buffer (line-aligned for cbo.zero)
  assign paddr_to_sb = (G6LCCfg.RVZiCboz && cbo_op_q == g6lc_core_pkg::CBO_ZERO)
                           ? (paddr_i & ~(G6LCCfg.PLEN'(CBOZ_LINE_B) - G6LCCfg.PLEN'(1)))
                           : paddr_i;

  // output assignments
  assign vaddr_o         = lsu_ctrl_i.vaddr;  // virtual address
  assign hs_ld_st_inst_o = G6LCCfg.RVH ? lsu_ctrl_i.hs_ld_st_inst : 1'b0;
  assign hlvx_inst_o     = G6LCCfg.RVH ? lsu_ctrl_i.hlvx_inst : 1'b0;
  assign tinst_o         = G6LCCfg.RVH ? lsu_ctrl_i.tinst : '0;  // transformed instruction
  assign trans_id_o      = trans_id_q;  // transaction id from previous cycle

  // T35: the request at the bypass head has been cancelled (younger-cancel).
  // The scoreboard mask names a tid only until the cancelled entry is
  // commit-dropped, so the bypass carries a sticky mark for stores (the same
  // field the load path uses); a store held in WAIT_TRANSLATION (PTW) or
  // WAIT_STORE_READY past that window must be dropped here, not pushed later
  // into the speculative queue under a tid whose slot is free or re-allocated
  // (server1 Linux: hart-1 store tid 19, cancelled at 76,935,790, PTW done at
  // 76,935,833, pushed after the SMT switch — the ooo_spec_entry_live stop).
  // The load unit's equivalent is the sticky ldbuf_flushed bit.
  logic st_cancelled;
`ifdef G6LC_MUT_STQ_NO_STICKY_CANCEL
  // Review mutation (T35): the pre-fix shape — the mask is consulted at push
  // time only; tb_g6lc_stq_cancel_ptw must fail STQ_CANCELLED_NOT_PUSHED.
  assign st_cancelled = 1'b0;
`else
  assign st_cancelled = G6LCCfg.OoOEn && valid_i &&
                        (lsu_ctrl_i.is_speculative_load_miss || cancelled_mask_i[lsu_ctrl_i.trans_id] ||
                         !sb_live_i[lsu_ctrl_i.trans_id]);
`endif

  // r62: the request at the bypass head is an AMO whose OWN entry already
  // sits in the depth-1 amo_buffer (the instruction was presented to the
  // store unit twice -- a replay re-issue after the first copy had been
  // posted). Holding it in WAIT_STORE_READY behind itself is a self-
  // deadlock: the resident entry fires only on amo_valid_commit, which
  // needs the head's result, which needs this very request (r34q probe:
  // push at 21,945,777 with amo_valid_commit_i=0, then amo_valid=1 and
  // trans_id 7 at the head forever; Linux stalls at its first spinlock).
  // The duplicate is consumed and re-published (valid_o for the SB entry)
  // without a second push.
  logic amo_dup;
  logic amo_dup_q;
  assign amo_dup = G6LCCfg.RVA && valid_i && instr_is_amo && !amo_buffer_ready &&
                   (amo_tid_q == lsu_ctrl_i.trans_id);

  // Speculative store hand-back (mirrors load_unit WSL_REPLAY_AFTER): under
  // lsu_no_walk, a non-commit-head store that misses in the DTLB (or stalls in
  // WAIT_STORE_READY) cannot launch a PTW walk until it reaches commit_tran_id_i,
  // yet holding the LSU bypass head blocks younger/older loads in iss_q and
  // prevents the older commit-head op from ever issuing. After SWT_REPLAY_AFTER
  // cycles, pop and replay the speculative store for clean commit-time refetch.
  localparam int unsigned SWT_REPLAY_AFTER = 32;
  logic [5:0] swt_cnt_q;
  logic       st_spec_wait, swt_replay_fire;
  assign st_spec_wait = G6LCCfg.OoOEn && G6LCCfg.SpeculativeSb && valid_i &&
                        ((state_q == WAIT_TRANSLATION) || (state_q == WAIT_STORE_READY)) &&
                        (lsu_ctrl_i.trans_id != commit_tran_id_i);
  assign swt_replay_fire = st_spec_wait && !amo_dup && (swt_cnt_q >= 6'(SWT_REPLAY_AFTER));
  assign st_replay_id_o  = lsu_ctrl_i.trans_id;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      swt_cnt_q <= '0;
    end else if (!st_spec_wait || flush_i || st_cancelled) begin
      swt_cnt_q <= '0;
    end else if (swt_cnt_q != 6'h3F) begin
      swt_cnt_q <= swt_cnt_q + 6'd1;
    end
  end
  //pragma translate_off
  longint unsigned amo_dup_n = 0;
  always_ff @(posedge clk_i) begin
    if (rst_ni && (state_q == IDLE) && !st_cancelled && amo_dup) begin
      amo_dup_n <= amo_dup_n + 1;
      if ($test$plusargs("stq_trace"))
        $display("[su] amo duplicate re-presented tid=%0d vaddr=%h (n=%0d)",
                 lsu_ctrl_i.trans_id, lsu_ctrl_i.vaddr, amo_dup_n + 1);
    end
  end
  final begin
    if ($test$plusargs("equiv_report"))
      $display("[equiv] store_unit amo_dup: consumed=%0d", amo_dup_n);
  end
  //pragma translate_on

  always_comb begin : store_control
    translation_req_o      = 1'b0;
    valid_o                = 1'b0;
    st_valid               = 1'b0;
    st_valid_without_flush = 1'b0;
    pop_st_o               = 1'b0;
    st_replay_o            = 1'b0;
    ex_o                   = ex_i;
    trans_id_n             = lsu_ctrl_i.trans_id;
    st_hart_n              = lsu_ctrl_i.hart;
    state_d                = state_q;

    case (state_q)
      // we got a valid store
      IDLE: begin
        if (st_cancelled) begin
          // T35: a cancelled store at the head is consumed without a
          // translation, a push or a writeback (its slot may already be gone)
          pop_st_o = 1'b1;
        end else if (valid_i) begin
          state_d = VALID_STORE;
          translation_req_o = 1'b1;
          pop_st_o = 1'b1;
          // check if translation was valid and we have space in the store buffer
          // otherwise simply stall
          if (G6LCCfg.MmuPresent && !dtlb_hit_i) begin
            state_d  = WAIT_TRANSLATION;
            pop_st_o = 1'b0;
          end

          if (!st_ready && !amo_dup) begin
            state_d  = WAIT_STORE_READY;
            pop_st_o = 1'b0;
          end
        end
      end

      VALID_STORE: begin
        valid_o = 1'b1;
        // post this store to the store buffer if we are not flushing
        // (r62: a duplicate AMO re-publishes only -- its entry is resident)
        if (!flush_i && !amo_dup_q) st_valid = 1'b1;

        st_valid_without_flush = 1'b1;

        // we have another request and its not an AMO (the AMO buffer only has depth 1)
        if (st_cancelled) begin
          // T35: the next request is a cancelled store — consume it, back to idle
          pop_st_o = 1'b1;
          state_d  = IDLE;
        end else if ((valid_i && G6LCCfg.RVA && !instr_is_amo) || (valid_i && !G6LCCfg.RVA)) begin

          translation_req_o = 1'b1;
          state_d = VALID_STORE;
          pop_st_o = 1'b1;

          if (G6LCCfg.MmuPresent && !dtlb_hit_i) begin
            state_d  = WAIT_TRANSLATION;
            pop_st_o = 1'b0;
          end

          if (!st_ready) begin
            state_d  = WAIT_STORE_READY;
            pop_st_o = 1'b0;
          end
          // if we do not have another request go back to idle
        end else begin
          state_d = IDLE;
        end
      end

      // the store queue is currently full
      WAIT_STORE_READY: begin
        // keep the translation request high
        translation_req_o = 1'b1;

        if (st_cancelled) begin
          // T35: the waiting store was cancelled meanwhile — drop it as a flush would
          translation_req_o = 1'b0;
          pop_st_o          = 1'b1;
          state_d           = IDLE;
        end else if ((st_ready || amo_dup) && dtlb_hit_i) begin
          // r62: amo_dup -- the buffer is "ready" for this request because
          // the resident entry IS this request; IDLE consumes it next.
          state_d = IDLE;
        end else if (swt_replay_fire) begin
          translation_req_o = 1'b0;
          pop_st_o          = 1'b1;
          st_replay_o       = 1'b1;
          state_d           = IDLE;
        end
      end

      default: begin
        // we didn't receive a valid translation, wait for one
        // but we know that the store queue is not full as we could only have landed here if
        // it wasn't full
        if (state_q == WAIT_TRANSLATION && G6LCCfg.MmuPresent) begin
          translation_req_o = 1'b1;

          if (st_cancelled) begin
            // T35: cancelled while waiting for the PTW — drop it as a flush would
            translation_req_o = 1'b0;
            pop_st_o          = 1'b1;
            state_d           = IDLE;
          end else if (dtlb_hit_i) begin
            state_d = IDLE;
          end else if (swt_replay_fire) begin
            translation_req_o = 1'b0;
            pop_st_o          = 1'b1;
            st_replay_o       = 1'b1;
            state_d           = IDLE;
          end
        end
      end
    endcase

    // -----------------
    // Access Exception
    // -----------------
    // we got an address translation exception (access rights, misaligned or page fault)
    if (ex_i.valid && (state_q != IDLE)) begin
      // the only difference is that we do not want to store this request
      // T40: the request is still at the bypass head only while we wait for
      // its translation or for the store buffer. In VALID_STORE it was popped
      // by the accept the cycle before, and the unconditional pop here removed
      // the NEXT request (lost: never executed) or, with the bypass empty,
      // underflowed its counter (0 -> 3: lsu_ready low for good). In-order
      // cores heal that through the flush every exception raises at commit;
      // under the OoO younger-cancel a wrong-path store's exception raises no
      // flush (user COW store fault behind a mispredict: the /init hang at
      // 494 M cycles).
`ifdef G6LC_MUT_SU_EX_POP_ALWAYS
      pop_st_o = 1'b1;   // review mutation: the pre-fix shape
`else
      pop_st_o = (state_q == WAIT_TRANSLATION) || (state_q == WAIT_STORE_READY);
`endif
      st_replay_o = 1'b0;
      st_valid = 1'b0;
      // A translation exception is not a store completion and must not seed
      // RVFI's non-mutating paddr-capture seam either.
      st_valid_without_flush = 1'b0;
      state_d  = IDLE;
      valid_o  = 1'b1;
    end

    if (flush_i) begin
      st_replay_o = 1'b0;
      state_d     = IDLE;
    end
  end

  // -------------
  // Byte-Swapper + Re-aligner (fused — see store_data_fused)
  // -------------
  // r127: store_data_fused, one cone per output byte. The op decode only
  // chooses the endian-reversal width class (1, 2, 4 or XLEN/8 bytes); for
  // each class the source byte of output byte j is a constant for an AMO
  // (no alignment) and a constant per address offset otherwise, so each
  // lane is a one-hot offset AND-OR over wired source bytes followed by a
  // one-hot class select. The op decode, the offset decode and the data
  // run in parallel instead of in series through one function. The
  // function is kept as the every-cycle reference; all (op, offset, mbe,
  // amo) values are swept in verif/tb/core/tb_g6lc_hyp8_stdata_eq.sv.
  localparam int unsigned ST_NB   = G6LCCfg.XLEN / 8;
  localparam int unsigned ST_OFFW = $clog2(ST_NB);
  function automatic int unsigned st_perm_idx(input int unsigned j, input int unsigned o,
                                              input int unsigned wb, input bit amo);
    int unsigned base;
    base = amo ? j : ((j + ST_NB - o) % ST_NB);
    return (base < wb) ? (wb - 1 - base) : base;
  endfunction
  logic [3:0]              st_wb_oh;       // reversal width class: {XLEN/8, 4, 2, 1}
  logic [63:0]             st_d64;
  logic [G6LCCfg.XLEN-1:0] st_data_lane;
  // zero-extended to 64 bits (a size cast: no zero-width replication at XLEN=64)
  assign st_d64 = 64'(lsu_ctrl_i.data);
  always_comb begin : p_st_wb_class
    st_wb_oh = 4'b0001;
    if (mbe_i) begin
      case (lsu_ctrl_i.operation)
        SB, HSV_B, FSB: st_wb_oh = 4'b0001;
        SH, HSV_H, FSH: st_wb_oh = 4'b0010;
        SW, HSV_W, FSW, AMO_LRW, AMO_SCW, AMO_SWAPW, AMO_ADDW, AMO_ANDW,
        AMO_ORW, AMO_XORW, AMO_MAXW, AMO_MINW, AMO_MAXWU, AMO_MINWU,
        AMO_CASW, AMO_CASQ: st_wb_oh = 4'b0100;
        default:         st_wb_oh = 4'b1000;
      endcase
    end
  end
  for (genvar j = 0; j < ST_NB; j++) begin : gen_st_byte
    logic [ST_NB-1:0] off_oh;
    logic [3:0]       cls;
    logic             amo_l, cbo_l;
    logic [3:0][7:0]  cand;
    for (genvar o = 0; o < ST_NB; o++) begin : gen_off
      assign off_oh[o] = (lsu_ctrl_i.vaddr[ST_OFFW-1:0] == ST_OFFW'(o));
    end
    assign cls   = st_wb_oh;
    assign amo_l = G6LCCfg.RVA && instr_is_amo;
    assign cbo_l = G6LCCfg.RVZiCboz && (lsu_ctrl_i.operation == g6lc_core_pkg::CBO_ZERO);
    for (genvar c = 0; c < 4; c++) begin : gen_cls
      localparam int unsigned WB = (c == 0) ? 1 : (c == 1) ? 2 : (c == 2) ? 4 : ST_NB;
      localparam int unsigned AIDX = st_perm_idx(j, 0, WB, 1'b1);
      logic [ST_NB-1:0][7:0] term;
      logic [7:0]            ali;
      for (genvar o = 0; o < ST_NB; o++) begin : gen_o
        localparam int unsigned IDX = st_perm_idx(j, o, WB, 1'b0);
        assign term[o] = {8{off_oh[o]}} & st_d64[8*IDX +: 8];
      end
      always_comb begin : p_ali
        ali = '0;
        for (int unsigned o = 0; o < ST_NB; o++) ali |= term[o];
      end
      assign cand[c] = amo_l ? st_d64[8*AIDX +: 8] : ali;
    end
    assign st_data_lane[8*j +: 8] = {8{!cbo_l}} &
        (({8{cls[0]}} & cand[0]) | ({8{cls[1]}} & cand[1]) |
         ({8{cls[2]}} & cand[2]) | ({8{cls[3]}} & cand[3]));
  end
  //pragma translate_off
  logic [G6LCCfg.XLEN-1:0] rf_st_data;
  assign rf_st_data =
      (G6LCCfg.RVZiCboz && lsu_ctrl_i.operation == g6lc_core_pkg::CBO_ZERO) ? '0 :
      store_data_fused(lsu_ctrl_i.data, lsu_ctrl_i.operation, lsu_ctrl_i.vaddr[2:0], mbe_i,
                       G6LCCfg.RVA && instr_is_amo);
  always_ff @(posedge clk_i) begin
    if (rst_ni && !$isunknown({lsu_ctrl_i.data, lsu_ctrl_i.operation, lsu_ctrl_i.vaddr[2:0], mbe_i})) begin
      g6lc_r127_st_data_eq: assert (st_data_lane === rf_st_data)
        else $error("store_unit: equiv store data lanes");
    end
  end
  //pragma translate_on
  // We need to reverse the byte order of what we intend to Store in Data Memory if we are in Big Endian Mode (mbe defines endianness and comes from CSRregfile).
  // re-align the write data to comply with the address offset
  always_comb begin
    st_be_n = lsu_ctrl_i.be;
    // don't shift the data if we are going to perform an AMO as we still need to operate on this data
    // r127: the fused permutation is formed per output byte lane below
    // (st_data_lane, Zicboz zeroing included); see gen_st_byte.
    st_data_n = st_data_lane;
    // Zicboz: force zero data + full BE (drain-time expansion covers the line)
    if (G6LCCfg.RVZiCboz && lsu_ctrl_i.operation == g6lc_core_pkg::CBO_ZERO) begin
      st_be_n   = '1;
    end
    st_data_size_n = extract_transfer_size(lsu_ctrl_i.operation);
    // save AMO op for next cycle
    if (G6LCCfg.RVA) begin
      case (lsu_ctrl_i.operation)
        AMO_LRW, AMO_LRD:     amo_op_d = AMO_LR;
        AMO_SCW, AMO_SCD:     amo_op_d = AMO_SC;
        AMO_SWAPW, AMO_SWAPD: amo_op_d = AMO_SWAP;
        AMO_ADDW, AMO_ADDD:   amo_op_d = AMO_ADD;
        AMO_ANDW, AMO_ANDD:   amo_op_d = AMO_AND;
        AMO_ORW, AMO_ORD:     amo_op_d = AMO_OR;
        AMO_XORW, AMO_XORD:   amo_op_d = AMO_XOR;
        AMO_MAXW, AMO_MAXD:   amo_op_d = AMO_MAX;
        AMO_MAXWU, AMO_MAXDU: amo_op_d = AMO_MAXU;
        AMO_MINW, AMO_MIND:   amo_op_d = AMO_MIN;
        AMO_MINWU, AMO_MINDU: amo_op_d = AMO_MINU;
        AMO_CASW, AMO_CASD:   amo_op_d = G6LCCfg.RVZacas ? AMO_CAS1 : AMO_NONE;
        AMO_CASQ:             amo_op_d = G6LCCfg.RVZacas ? AMO_CAS1 : AMO_NONE;  // is_quad on req
        default:              amo_op_d = AMO_NONE;
      endcase
    end else begin
      amo_op_d = AMO_NONE;
    end

    if (G6LCCfg.RVZiCbom || G6LCCfg.RVZiCboz) begin
      case (lsu_ctrl_i.operation)
        g6lc_core_pkg::CBO_INVAL: cbo_op_d = G6LCCfg.RVZiCbom ? g6lc_core_pkg::CBO_INVAL : g6lc_core_pkg::CBO_NONE;
        g6lc_core_pkg::CBO_CLEAN: cbo_op_d = G6LCCfg.RVZiCbom ? g6lc_core_pkg::CBO_CLEAN : g6lc_core_pkg::CBO_NONE;
        g6lc_core_pkg::CBO_FLUSH: cbo_op_d = G6LCCfg.RVZiCbom ? g6lc_core_pkg::CBO_FLUSH : g6lc_core_pkg::CBO_NONE;
        // Zicboz: mark as CBO_ZERO; commit drain expands to the full line
        g6lc_core_pkg::CBO_ZERO:  cbo_op_d = G6LCCfg.RVZiCboz ? g6lc_core_pkg::CBO_ZERO : g6lc_core_pkg::CBO_NONE;
        default:               cbo_op_d = g6lc_core_pkg::CBO_NONE;
      endcase
    end else begin
      cbo_op_d = g6lc_core_pkg::CBO_NONE;
    end
  end

  logic store_buffer_valid, amo_buffer_valid;
  logic store_buffer_ready, amo_buffer_ready;
  // Soft-ladder B1: TID of AMO currently held in amo_buffer (for cancel kill).
  logic [G6LCCfg.TRANS_ID_BITS-1:0] amo_tid_q;
  logic                             amo_cancel;

  // multiplex between store unit and amo buffer
  assign store_buffer_valid = st_valid & (!G6LCCfg.RVA || (amo_op_q == AMO_NONE));
  // Do not post an already-cancelled AMO (hang-7 younger-cancel race).
  assign amo_buffer_valid = st_valid & (G6LCCfg.RVA && (amo_op_q != AMO_NONE)) &
                            !cancelled_mask_i[trans_id_q];

  assign phys_valid_o = (G6LCCfg.CohPolicy == config_pkg::COH_OOO) &&
                        store_buffer_valid && !flush_i && !cancelled_mask_i[trans_id_q];
  assign phys_addr_o = G6LCCfg.CohPolicy == config_pkg::COH_OOO ? paddr_to_sb : '0;
  assign phys_id_o = G6LCCfg.CohPolicy == config_pkg::COH_OOO ? trans_id_q : '0;
  assign phys_hart_o = G6LCCfg.CohPolicy == config_pkg::COH_OOO ? st_hart_q : '0;
  assign phys_size_o = G6LCCfg.CohPolicy == config_pkg::COH_OOO ? st_data_size_q : '0;

  // r61: readiness is per destination. The reference ANDed both buffers,
  // which was harmless in-order (an AMO could only be accepted after every
  // older store had been posted). Under OoO issue a YOUNGER AMO can reach
  // the amo_buffer first; gating an older plain store on amo_buffer_ready
  // then deadlocks: the store never posts, so it never commits, so the AMO
  // behind it never reaches the commit head, so the buffer never pops
  // (r31 Linux stall: SU WAIT_STORE_READY, STQ empty, amo_rdy=0, head store
  // tid 0 behind amo tid in the buffer). A plain store needs only the
  // store buffer; an AMO needs only the amo_buffer -- commit order and the
  // AMO's no_st_pending gate keep the memory order unchanged.
  // r62c: an AMO may post only when it is the committing (port-0) head —
  // the depth-1 buffer must never be taken by a younger AMO ahead of the
  // head's own request (r37p: post-flush slot 5 posted while slot 3 was
  // the head; slot 3 then waited on the buffer forever). AMOs are a
  // head-only issue class, so this gate is normally already true; it is
  // the structural guarantee when issue order and LSU arrival order
  // disagree (flush recovery).
  // r67 countercase: gating the AMO post on `trans_id == commit_tran_id_i`
  // deadlocked hyp8_amo_store_order at its first AMO (the AMO never left
  // the IQ -- legality, not the SU, held it; see implementation-log r67).
  // The gate is withdrawn; the age invariant must be enforced at issue.
  assign st_ready = (G6LCCfg.RVA && instr_is_amo) ? amo_buffer_ready
                                                  : store_buffer_ready;
  // Kill buffered AMO when its SB entry is younger-cancelled and not yet at commit.
  // ready_o is fifo empty: !ready ⇒ occupancy=1.
  // r61: the cancel mask names a tid only for the T35 lifetime; an AMO
  // posted after its owner's cancel pulse has already passed would sit
  // in the buffer forever (its slot is freed, nothing commits it) and
  // block every later AMO. Sweep on owner liveness as csr_buffer does.
  assign amo_cancel = G6LCCfg.RVA && !amo_buffer_ready &&
                      (cancelled_mask_i[amo_tid_q] || !sb_live_i[amo_tid_q]);

  // ---------------
  // Store Queue
  // ---------------
  store_buffer #(
      .G6LCCfg       (G6LCCfg),
      .HypCfg        (HypCfg),
      .dcache_req_i_t(dcache_req_i_t),
      .dcache_req_o_t(dcache_req_o_t),
      .cbo_t         (cbo_t)
  ) store_buffer_i (
      .clk_i,
      .rst_ni,
      .flush_i,
      .cancelled_mask_i,
      .sb_live_i,
      .stall_st_pending_i,
      .no_st_pending_o,
      .store_buffer_empty_o,
      .page_offset_i,
      .load_paddr_i,
      .load_paddr_valid_i,
      .load_trans_id_i,
      .commit_trans_id_i(commit_store_tid_valid_i ? commit_store_tid_i
                                                  : commit_tran_id_i),
      .oldest_live_tid_i,
      .head_phys_pending_i,
      .load_hart_i,
      .st_hart_i            (st_hart_q),
      .dcache_wbuffer_empty_i,
      .page_offset_matches_o,
      .page_offset_spec_only_o,
      .st_fwd_valid_o,
      .st_fwd_data_o,
      .st_fwd_be_o,
      .fwd_req_i,
      .fwd_rsp_o,
      .commit_i,
      .commit_ready_o,
      .commit2_i,
      .commit2_trans_id_i(commit_store2_tid_i),
      .commit_ready2_o,
      .ready_o              (store_buffer_ready),
      .valid_i              (store_buffer_valid),
      // the flush signal can be critical and we need this valid
      // signal to check whether the page_offset matches or not,
      // functionally it doesn't make a difference whether we use
      // the correct valid signal or not as we are flushing
      // the whole pipeline anyway
      .valid_without_flush_i(st_valid_without_flush),
      .paddr_i              (paddr_to_sb),
      .trans_id_i           (trans_id_q),
      .rvfi_mem_paddr_o     (rvfi_mem_paddr_o),
      .rvfi_st_push_valid_o (rvfi_st_push_valid_o),
      .rvfi_st_push_tid_o   (rvfi_st_push_tid_o),
      .rvfi_st_push_paddr_o (rvfi_st_push_paddr_o),
      .data_i               (st_data_q),
      .cbo_op_i             (cbo_op_q),
      .be_i                 (st_be_q),
      .data_size_i          (st_data_size_q),
      .data_prot_i          (st_data_prot_q),
      .storamic_resync_i    (storamic_resync_i),
      .req_port_i           (req_port_i),
      .req_port_o           (req_port_o)
  );

  // r76 F14: the amo_buffer post — the buffer's own accept strobe
  // (valid_i) with the staged tid and the paddr field it records.
  // (amo_buffer itself has no trans_id port; the tid lives here.)
  assign rvfi_amo_push_valid_o = amo_buffer_valid;
  assign rvfi_amo_push_tid_o   = trans_id_q;
  assign rvfi_amo_push_paddr_o = paddr_i;

  if (G6LCCfg.RVA) begin
    amo_buffer #(
        .G6LCCfg(G6LCCfg)
    ) i_amo_buffer (
        .clk_i,
        .rst_ni,
        .flush_i,
        .cancel_i          (amo_cancel),
        .valid_i           (amo_buffer_valid),
        .ready_o           (amo_buffer_ready),
        .paddr_i           (paddr_i),
        .amo_op_i          (amo_op_q),
        .data_i            (st_data_q),
        .data_cmp_i        (st_data_cmp_q),
        .data_hi_i         (st_data_hi_q),
        .data_cmp_hi_i     (st_data_cmp_hi_q),
        .is_quad_i         (st_is_quad_q),
        .data_size_i       (st_data_size_q),
        .amo_req_o         (amo_req_o),
        .amo_resp_i        (amo_resp_i),
        .amo_valid_commit_i(amo_valid_commit_i),
        .no_st_pending_i   (no_st_pending_o)
    );
  end else begin
    assign amo_buffer_ready = '1;
    assign amo_req_o        = '0;
  end

  // ---------------
  // Registers
  // ---------------
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (~rst_ni) begin
      state_q        <= IDLE;
      st_be_q        <= '0;
      st_data_q      <= '0;
      st_data_cmp_q  <= '0;
      st_data_hi_q  <= '0;
      st_data_cmp_hi_q <= '0;
      st_is_quad_q  <= 1'b0;
      st_data_size_q <= '0;
      st_data_prot_q <= '0;
      trans_id_q     <= '0;
      st_hart_q      <= '0;
      amo_op_q       <= AMO_NONE;
      cbo_op_q       <= g6lc_core_pkg::CBO_NONE;
      amo_tid_q      <= '0;
      amo_dup_q      <= 1'b0;
    end else begin
      state_q        <= state_d;
      // r62: the accepted request (IDLE -> VALID_STORE) is a duplicate of
      // the resident amo_buffer entry; VALID_STORE re-publishes without a
      // second push.
      amo_dup_q      <= (state_q == IDLE) && !st_cancelled && amo_dup;
      st_be_q        <= st_be_n;
      st_data_q      <= st_data_n;
      // Capture expected when accepting a new store/AMO (same cycle as st_data_n)
      if (valid_i && (state_q == IDLE || st_valid)) begin
        st_data_cmp_q <= G6LCCfg.RVZacas ? lsu_ctrl_i.data_cmp : '0;
        st_data_hi_q <= G6LCCfg.RVZacas ? lsu_ctrl_i.data_hi : '0;
        st_data_cmp_hi_q <= G6LCCfg.RVZacas ? lsu_ctrl_i.data_cmp_hi : '0;
        st_is_quad_q <= G6LCCfg.RVZacas && (lsu_ctrl_i.operation == g6lc_core_pkg::AMO_CASQ);
        st_data_prot_q <= G6LCCfg.StoramicCheckpointEn ? lsu_ctrl_i.data_prot : 3'b000;
      end
      trans_id_q     <= trans_id_n;
      st_hart_q      <= st_hart_n;
      st_data_size_q <= st_data_size_n;
      amo_op_q       <= amo_op_d;
      cbo_op_q       <= cbo_op_d;
      // Remember TID of AMO living in the depth-1 buffer (for cancel kill).
      if (G6LCCfg.RVA && amo_buffer_valid) begin
        amo_tid_q <= trans_id_q;
      end
    end
  end

//pragma translate_off
  // +rvfi_f14_trace companion to g6lc_rvfi: report every non-idle store-unit
  // transition/completion in the same cycle window. This distinguishes a
  // completion suppressed by flush, translation exception or cancellation
  // from a completion that never reached VALID_STORE.
  bit su_f14_tr;
  int unsigned su_f14_lo = 0, su_f14_hi = 3000;
  longint unsigned su_f14_cyc = 0;
  initial begin
    su_f14_tr = $test$plusargs("rvfi_f14_trace");
    void'($value$plusargs("trace_from=%d", su_f14_lo));
    void'($value$plusargs("trace_to=%d", su_f14_hi));
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) su_f14_cyc <= 0;
    else         su_f14_cyc <= su_f14_cyc + 1;
  end
  always_ff @(posedge clk_i) begin
    if (su_f14_tr && (su_f14_cyc >= su_f14_lo) && (su_f14_cyc <= su_f14_hi) &&
        ((state_q != IDLE) || valid_i || flush_i || ex_i.valid)) begin
      $display("[f14su] c=%0d state=%0d next=%0d tidq=%0d intid=%0d vi=%0d flush=%0d ex=%0d dt Hit=%0d ready=%0d stv=%0d svwf=%0d cancel=%0d live=%0d vaddr=%h paddr=%h",
               su_f14_cyc, state_q, state_d, trans_id_q, lsu_ctrl_i.trans_id,
               valid_i, flush_i, ex_i.valid, dtlb_hit_i, st_ready, st_valid,
               st_valid_without_flush, cancelled_mask_i[trans_id_q], sb_live_i[trans_id_q],
               lsu_ctrl_i.vaddr, paddr_i);
    end
  end
//pragma translate_on

endmodule

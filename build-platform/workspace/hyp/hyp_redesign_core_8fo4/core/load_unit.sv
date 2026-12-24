// hyp8 provenance: REWRITTEN (sv-timing emit at the 8-FO4 budget)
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
// Author: Florian Zaruba    <zarubaf@iis.ee.ethz.ch>, ETH Zurich
//         Michael Schaffner <schaffner@iis.ee.ethz.ch>, ETH Zurich
// Date: 15.08.2018
// Modified by: Etienne Cimon
// Description: Load Unit, takes care of all load requests
//
// Contributor: Cesar Fuguet <cesar.fuguettortolero@cea.fr>, CEA List
// Date: August 29, 2023
// Modification: add support for multiple outstanding load operations
//               to the data cache

module load_unit
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    // hyp8: forward-pipeline depth + hazard-verdict gating live in HypCfg.
    parameter g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = g6lc_hyp_pkg::Hyp8,
    parameter type dcache_req_i_t = logic,
    parameter type dcache_req_o_t = logic,
    parameter type exception_t = logic,
    parameter type lsu_ctrl_t = logic
) (
    // Subsystem Clock - SUBSYSTEM
    input logic clk_i,
    // Asynchronous reset active low - SUBSYSTEM
    input logic rst_ni,
    // Flush signal - CONTROLLER (full flush marks all slots flushed)
    input logic flush_i,
    // FSE S4: younger-only cancel — mark matching TID slots flushed
    input logic [G6LCCfg.NR_SB_ENTRIES-1:0] cancelled_mask_i,
    // OoO: per-slot issued mask — a tid whose bit cleared means the SB slot
    // was commit-dropped and reused; LSU entries still carrying it are
    // zombies (the bypass flags them is_speculative_load_miss).
    input logic [G6LCCfg.NR_SB_ENTRIES-1:0] sb_live_i,
    // Load request is valid - LSU_BYPASS
    input logic valid_i,
    // Load request input - LSU_BYPASS
    input lsu_ctrl_t lsu_ctrl_i,
    // Pop the load request from the LSU bypass FIFO - LSU_BYPASS
    output logic pop_ld_o,
    // Load unit result is valid - ISSUE_STAGE
    output logic valid_o,
    // Load transaction ID - ISSUE_STAGE
    output logic [G6LCCfg.TRANS_ID_BITS-1:0] trans_id_o,
    // Load result - ISSUE_STAGE
    output logic [G6LCCfg.XLEN-1:0] result_o,
    // Load exception - ISSUE_STAGE
    output exception_t ex_o,
    // Data Endian mode - CSR_REGFILE
    input logic mbe_i,
    // Request address translation - MMU
    output logic translation_req_o,
    // Virtual address - MMU
    output logic [G6LCCfg.VLEN-1:0] vaddr_o,
    // Transformed trap instruction out - MMU
    output logic [31:0] tinst_o,
    // Instruction is a hyp load store instruction - MMU
    output logic hs_ld_st_inst_o,
    // Hyp load store with execute permissions - MMU
    output logic hlvx_inst_o,
    // Physical address - MMU
    input logic [G6LCCfg.PLEN-1:0] paddr_i,
    // Excepted which appears before load - MMU
    input exception_t ex_i,
    // ex_i came from the shared PTW-error broadcast rather than this load's
    // own registered translation result - MMU
    input logic ex_ptw_i,
    // Data TLB hit - MMU
    input logic dtlb_hit_i,
    // Physical page number from the DTLB - MMU
    input logic [G6LCCfg.PPNW-1:0] dtlb_ppn_i,
    // Page offset for address checking - STORE_UNIT
    output logic [11:0] page_offset_o,
    // R3a: full load paddr when DTLB hit - STORE_UNIT / STQ match
    output logic [G6LCCfg.PLEN-1:0] load_paddr_o,
    output logic                    load_paddr_valid_o,
    // OoO: program-order identity of the querying load. A store may only be
    // observed by a load that follows it in program order; under OoO issue the
    // store buffer can hold younger stores, so an address match is not enough.
    output logic [G6LCCfg.TRANS_ID_BITS-1:0] load_trans_id_o,
    // T6b: hart of the querying load — the store buffer's speculative
    // forwarding is same-hart only under OoO multi-hart. Constant-0 else.
    output logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] load_hart_o,
    // Indicates if the page offset matches a store unit entry - STORE_UNIT
    input logic page_offset_matches_i,
    // T33: that match is against the speculative STQ only - STORE_UNIT
    input logic page_offset_spec_only_i,
    // T33: give the parked load back to the scoreboard (cancel + commit-time
    // refetch, the LSQ mem_violation path) so an older load can use the unit
    output logic lu_replay_o,
    output logic [G6LCCfg.TRANS_ID_BITS-1:0] lu_replay_id_o,
    // Store buffer is empty - STORE_UNIT
    input logic store_buffer_empty_i,
    // Committed store queue is empty (only speculative, hence younger, stores
    // may remain) - STORE_UNIT. Under OoO the non-idempotent gate waits on this
    // rather than on the whole buffer: a younger store that issued early sits in
    // the speculative queue until *its* commit, which cannot precede the older
    // load's, so waiting for it would deadlock.
    input logic no_st_pending_i,
    // R3a: STQ store→load data forward - STORE_UNIT
    input logic                        st_fwd_valid_i,
    input logic [G6LCCfg.XLEN-1:0]     st_fwd_data_i,
    input logic [(G6LCCfg.XLEN/8)-1:0] st_fwd_be_i,
    // Transaction ID of the committing instruction - COMMIT_STAGE
    input logic [G6LCCfg.TRANS_ID_BITS-1:0] commit_tran_id_i,
    // Data cache request out - CACHES
    input dcache_req_o_t req_port_i,
    // Data cache request in - CACHES
    output dcache_req_i_t req_port_o,
    // Presence of non-idempotent operations in the D$ write buffer - CACHES
    input logic dcache_wbuffer_not_ni_i,
    // R3a cont.10: D$ write buffer empty (all committed stores visible in D$)
    input logic dcache_wbuffer_empty_i,
    output logic phys_valid_o,
    output logic [G6LCCfg.PLEN-1:0] phys_addr_o,
    output logic [G6LCCfg.TRANS_ID_BITS-1:0] phys_id_o,
    output logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] phys_hart_o,
    output logic [1:0] phys_size_o,
    // hyp8 L5: LSQ per-scoreboard-entry checked bits — a load publishes
    // its data result only once its hazard verdict is final (L1).
    input logic [G6LCCfg.NR_SB_ENTRIES-1:0] ld_checked_i,
    // hyp8: staged store-buffer forward request (L2). Fired when the
    // load's request is granted and its physical address is known; the
    // buffer answers StoreFwdCycles later with the F3 response below.
    // `tag` is the load-buffer slot the response must re-pair with, so
    // responses rejoin their requester regardless of D$ rid ordering.
    output struct packed {
      logic                                        valid;
      logic [G6LCCfg.PLEN-1:0]                     pa;
      logic [1:0]                                  size;
      logic [G6LCCfg.TRANS_ID_BITS-1:0]            tid;
      logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] hart;
      logic [(G6LCCfg.NrLoadBufEntries > 1 ? $clog2(G6LCCfg.NrLoadBufEntries) : 1)-1:0] tag;
    } fwd_req_o,
    input struct packed {
      logic                                        valid;
      logic [G6LCCfg.XLEN-1:0]                     data;
      logic [(G6LCCfg.XLEN/8)-1:0]                 be;
      logic                                        forward_possible;
      logic [(G6LCCfg.NrLoadBufEntries > 1 ? $clog2(G6LCCfg.NrLoadBufEntries) : 1)-1:0] tag;
    } fwd_rsp_i,
    // hyp8: IQ re-arm replay — same event as lu_replay_o (T33), exported
    // separately so the scoreboard/commit path and the IQ can consume
    // the pulse without sharing the legacy name.
    output logic                             replay_o,
    output logic [G6LCCfg.TRANS_ID_BITS-1:0] replay_tid_o,
    // IqGrantWake: one-cycle-earlier load wake. Fires on the dcache
    // data_rvalid pulse (before rpend_q captures and pub_ok can first
    // publish) when the responding slot is certain to publish a clean
    // data result next cycle — valid, not killed/flushed, no pending or
    // same-cycle exception, forward resolved, LSQ verdict final
    // (ld_checked_i), SB slot live, not cancelled. The dispatch-side
    // early-WB consumer reaches IRO ~5 cycles later, by which time the
    // publish -> NrLoadPipeRegs -> WB -> g6lc_prf write has landed.
    output logic                             load_rvalid_early_v_o,
    output logic [G6LCCfg.TRANS_ID_BITS-1:0] load_rvalid_early_tid_o
);
  // A139 design proposal; vocabulary: architecture/RTL-PIPELINE-PLANS.md.
  // svt-plan: begin load_unit status=proposal target=10-adjusted-FO4
  // svt-plan: cone translation/hazard/request control is separate from
  // return-data shift/sign selection; choose boundaries for both transactions.
  // svt-plan: boundary request/translation ownership -> permission+hazard
  // verdict -> cache acceptance; optional response snapshot -> align/extend.
  // svt-plan: carry TID+generation, hart, VA/PA, size/op, endian mode,
  // exception context, load-buffer ID and forwarding source with the token.
  // svt-plan: capacity reserve load-buffer/response slots at acceptance;
  // tag_valid/kill_req must refer to the same earlier cache request.
  // svt-plan: visibility NI/MMIO requests wait for commit/permissions;
  // recheck pending older stores before publication, including STQ bypasses.
  // svt-plan: effect separates tag/permission/hazard control from request
  // dispatch and isolates returned-word selection from shift/sign logic.
  // svt-plan: cost extra load latency and held requests/results; neither
  // dtlb_hit nor st_fwd_data can be delayed without its ownership and verdict.
  // svt-plan: limit early index request is already overlapped with translation;
  // added stages must retain that split and COH_OOO physical validation.
  // svt-plan: end
  // Re-pipelining contract (sv-timing A128; 59.3 adjusted FO4 on the
  // Nangate45 board): load unit FSM: the TLB / D$ handshakes are same-cycle.
  // svt-pipe: require-contract
  // svt-pipe: protocol lu valid=valid_i
  // svt-pipe: no-cut on=state_q
  // svt-pipe: cycle lu q=state_q d=state_d hold=valid_i steps=1

  // hyp8: one-hot FSM state (L1 request issue cycle unchanged). Each state is a
  // single bit of state_q; transitions write a one-hot literal LU_S_* into
  // state_d. The original encoded case is kept verbatim under translate_off as
  // load_control_ref with an encoding-equality assertion.
  localparam int LU_B_IDLE                = 0,
                 LU_B_WAIT_GNT            = 1,
                 LU_B_SEND_TAG            = 2,
                 LU_B_WAIT_PAGE_OFFSET    = 3,
                 LU_B_ABORT_TRANSACTION   = 4,
                 LU_B_ABORT_TRANSACTION_NI= 5,
                 LU_B_WAIT_TRANSLATION    = 6,
                 LU_B_WAIT_FLUSH          = 7,
                 LU_B_WAIT_WB_EMPTY       = 8,
                 LU_B_WAIT_SPEC_LOAD      = 9;
  localparam logic [9:0] LU_S_IDLE                     = 10'b1 << LU_B_IDLE;
  localparam logic [9:0] LU_S_WAIT_GNT                 = 10'b1 << LU_B_WAIT_GNT;
  localparam logic [9:0] LU_S_SEND_TAG                 = 10'b1 << LU_B_SEND_TAG;
  localparam logic [9:0] LU_S_WAIT_PAGE_OFFSET         = 10'b1 << LU_B_WAIT_PAGE_OFFSET;
  localparam logic [9:0] LU_S_ABORT_TRANSACTION        = 10'b1 << LU_B_ABORT_TRANSACTION;
  localparam logic [9:0] LU_S_ABORT_TRANSACTION_NI     = 10'b1 << LU_B_ABORT_TRANSACTION_NI;
  localparam logic [9:0] LU_S_WAIT_TRANSLATION         = 10'b1 << LU_B_WAIT_TRANSLATION;
  localparam logic [9:0] LU_S_WAIT_FLUSH               = 10'b1 << LU_B_WAIT_FLUSH;
  localparam logic [9:0] LU_S_WAIT_WB_EMPTY            = 10'b1 << LU_B_WAIT_WB_EMPTY;
  localparam logic [9:0] LU_S_WAIT_SPEC_LOAD           = 10'b1 << LU_B_WAIT_SPEC_LOAD;

  logic [9:0] state_d, state_q;

  // in order to decouple the response interface from the request interface,
  // we need a a buffer which can hold all inflight memory load requests
  typedef struct packed {
    logic [G6LCCfg.TRANS_ID_BITS-1:0]    trans_id;        // scoreboard identifier
    logic [G6LCCfg.XLEN_ALIGN_BYTES-1:0] address_offset;  // least significant bits of the address
    fu_op                                operation;       // type of load
  } ldbuf_t;


  // to support a throughput of one load per cycle, if the number of entries
  // of the load buffer is 1, implement a fall-through mode. This however
  // adds a combinational path between the request and response interfaces
  // towards the cache.
  localparam logic LDBUF_FALLTHROUGH = (G6LCCfg.NrLoadBufEntries == 1);
  localparam int unsigned REQ_ID_BITS = G6LCCfg.NrLoadBufEntries > 1 ? $clog2(
      G6LCCfg.NrLoadBufEntries
  ) : 1;

  typedef logic [REQ_ID_BITS-1:0] ldbuf_id_t;

  logic [G6LCCfg.NrLoadBufEntries-1:0] ldbuf_valid_q, ldbuf_valid_d;
  logic [G6LCCfg.NrLoadBufEntries-1:0] ldbuf_flushed_q, ldbuf_flushed_d;
  ldbuf_t [G6LCCfg.NrLoadBufEntries-1:0] ldbuf_q;
  logic ldbuf_empty, ldbuf_full;
  ldbuf_id_t ldbuf_free_index;
  logic      ldbuf_w;
  ldbuf_t    ldbuf_wdata;
  ldbuf_id_t ldbuf_windex;
  logic      ldbuf_r;
  ldbuf_t    ldbuf_rdata;
  ldbuf_id_t ldbuf_rindex;
  // r127: the same pop as a one-hot slot mask (formed beside ldbuf_rindex).
  logic [G6LCCfg.NrLoadBufEntries-1:0] ldbuf_pop_oh;
  ldbuf_id_t ldbuf_last_id_q;
  // A33/A136: owner-invariant companion flops updated on the identical ldbuf_w
  // enable as ldbuf_last_id_q / ldbuf_q[ldbuf_windex], severing the 8:1
  // ldbuf_q[ldbuf_last_id_q].trans_id struct mux ahead of 64-entry cancelled_mask_i.
  logic [G6LCCfg.TRANS_ID_BITS-1:0]    ldbuf_last_tid_q;
  logic [G6LCCfg.NrLoadBufEntries-1:0] ldbuf_last_oh_q;

  // svt-stage: begin L3
  // hyp8 L3/L4/L5: response-wait, align and publish staging.
  // data_rvalid is a pulse — the response word is captured into the slot
  // (rpend_q/rdata_q) and the slot is published only when its LSQ verdict
  // is final (ld_checked_i) and its staged store-forward response has
  // returned (fwd_seen_q). A slot freed without publishing is a
  // tombstone (flushed) or a killed request (rkill_q).
  logic [G6LCCfg.NrLoadBufEntries-1:0] rpend_q;
  logic [G6LCCfg.NrLoadBufEntries-1:0] rkill_q;
  // r51: sticky exception-pending per slot. A tag killed on the entry's
  // own fault (ex_i.valid && !ex_ptw_i at SEND_TAG) owes exactly one
  // exception publish, even when the dummy response is delayed or the
  // publish port is busy. The publish record itself lives in the
  // pending FIFO below; the per-slot bit marks the slot (pub_ok
  // exclusion, lifetime clears).
  logic [G6LCCfg.NrLoadBufEntries-1:0] ex_pend_q;
  logic [G6LCCfg.XLEN-1:0]             rdata_q [G6LCCfg.NrLoadBufEntries];
  logic [G6LCCfg.NrLoadBufEntries-1:0] fwd_reqed_q;
  logic [G6LCCfg.NrLoadBufEntries-1:0] fwd_seen_q;
  logic [G6LCCfg.XLEN-1:0]             fwd_data_q [G6LCCfg.NrLoadBufEntries];
  logic [(G6LCCfg.XLEN/8)-1:0]         fwd_be_q [G6LCCfg.NrLoadBufEntries];
  logic [G6LCCfg.NrLoadBufEntries-1:0] fwd_possible_q;
  ldbuf_id_t rresp_idx;    // slot named by the incoming data_rid
  ldbuf_id_t retire_idx;   // slot publishing this cycle (L5 pick)
  // r51: pending-exception FIFO — shift register, head at index 0, so
  // the deferred publish reads registers (slot/tid/exception record)
  // rather than a variable-indexed slot pick. Depth equals
  // NrLoadBufEntries: a pending entry holds its slot until publish+1,
  // so pendings can never outnumber slots and the FIFO cannot overflow.
  // Publish order is arm order.
  typedef struct packed {
    ldbuf_id_t                        slot;
    // One-hot copy of slot: head checks (response captured, slot
    // liveness, tombstone write) reduce AND/OR on vectors instead of
    // indexing with the binary id.
    logic [G6LCCfg.NrLoadBufEntries-1:0] slot_oh;
    logic [G6LCCfg.TRANS_ID_BITS-1:0] tid;
    exception_t                       ex;
  } pend_entry_t;
  pend_entry_t pend_q [G6LCCfg.NrLoadBufEntries];
  pend_entry_t pend_d [G6LCCfg.NrLoadBufEntries];
  pend_entry_t pend_new;
  localparam int unsigned PEND_CNT_W =
      (G6LCCfg.NrLoadBufEntries <= 1) ? 2 : $clog2(G6LCCfg.NrLoadBufEntries + 1);
  logic [PEND_CNT_W-1:0] pend_cnt_q, pend_cnt_d;
  // Registered head readiness/liveness, evaluated one cycle ahead on
  // pend_d[0] so the publish gate reads registers only.
  logic      pend_rdy_q, pend_rdy_d, pend_dead_q, pend_dead_d;
  logic      ex_pend_any, ex_pend_sel, pend_state_ok, pend_pop;

  // hyp8 H5: speculative-wakeup miss replay. The IQ releases a load's
  // dependents on a countdown calibrated to the D$ hit latency — the
  // response is expected 2 + HypCfg.DcacheHitExtra cycles after the
  // request grant (ldbuf_w). When that window passes with no response
  // captured for the slot, the release was premature (a miss): pulse
  // replay_o once with the slot's transaction id so the dependents
  // re-arm; the real writeback on data_rvalid wakes them firmly when the
  // miss data lands. Forward-covered loads never reach the D$; flushed,
  // killed and cancelled slots are exempt. The age counter equals the
  // threshold for exactly one cycle, so the pulse is one-shot per slot.
  localparam int unsigned LD_HIT_LAT = 2 + HypCfg.DcacheHitExtra;
  localparam int unsigned LD_AGE_W   = (LD_HIT_LAT + 2 <= 2) ? 1
                                     : $clog2(LD_HIT_LAT + 2);
  logic [G6LCCfg.NrLoadBufEntries-1:0][LD_AGE_W-1:0] miss_age_q;
  logic                                            miss_replay;
  logic [G6LCCfg.TRANS_ID_BITS-1:0]                  miss_replay_id;

  

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=load_unit  region=3091  makespan=5.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: ldbuf_flushed_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to ldbuf_flushed_q
// order expect: ldbuf_last_id_q  ready_cycle=1  ready_fo4=4.500  OpenSTA: report_timing -from clk_i -to ldbuf_last_id_q
// order expect: ldbuf_q  ready_cycle=1  ready_fo4=5.500  OpenSTA: report_timing -from clk_i -to ldbuf_q
// order expect: ldbuf_valid_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to ldbuf_valid_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     ldbuf_flushed_q <= …; // sv-timing: cycle 1/1 on clk_i
//     ldbuf_last_id_q <= …; // sv-timing: cycle 1/1 on clk_i
//     ldbuf_q <= …; // sv-timing: cycle 1/1 on clk_i
//     ldbuf_valid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node11501 c=3.50 slack=2.00 */
//     /* node11502 c=3.50 slack=2.00 */
//     /* node11503 c=3.50 slack=2.00 */
//     /* node11504 c=3.50 slack=2.00 */
//     /* node11505 c=3.50 slack=2.00 */
//     /* node11506 c=3.50 slack=2.00 */
//     /* node11507 c=4.50 slack=1.00 */
//     /* node11508 c=5.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=load_unit  region=3096  makespan=26.400 FO4  cycle_count=4  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: load_pa_q  ready_cycle=4  ready_fo4=26.400  OpenSTA: report_timing -from clk_i -to load_pa_q
// order expect: load_pa_v_q  ready_cycle=4  ready_fo4=26.400  OpenSTA: report_timing -from clk_i -to load_pa_v_q
// --- factor stage 1/4  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 1: no capture on this edge (slack) */
//     /* node11513 c=3.50 slack=22.90 */
//     /* node11514 c=3.50 slack=22.90 */
//   end
// end
// --- factor stage 2/4  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 2: no capture on this edge (slack) */
//   end
// end
// --- factor stage 3/4  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 3: no capture on this edge (slack) */
//   end
// end
// --- factor stage 4/4  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     load_pa_q <= …; // sv-timing: cycle 4/4 on clk_i
//     load_pa_v_q <= …; // sv-timing: cycle 4/4 on clk_i
//     /* node11515 c=25.40 slack=1.00 */
//     /* node11516 c=26.40 slack=0.00 */
//     /* node11517 c=26.40 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=load_unit  region=3125  makespan=11.300 FO4  cycle_count=2  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: wpo_cnt_q  ready_cycle=2  ready_fo4=11.300  OpenSTA: report_timing -from clk_i -to wpo_cnt_q
// --- factor stage 1/2  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 1: no capture on this edge (slack) */
//     /* node11546 c=3.50 slack=7.80 */
//   end
// end
// --- factor stage 2/2  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     wpo_cnt_q <= …; // sv-timing: cycle 2/2 on clk_i
//     /* node11547 c=10.30 slack=1.00 */
//     /* node11548 c=11.30 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=load_unit  region=3129  makespan=7.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: hart_q  ready_cycle=1  ready_fo4=4.500  OpenSTA: report_timing -from clk_i -to hart_q
// order expect: owner_q  ready_cycle=1  ready_fo4=4.500  OpenSTA: report_timing -from clk_i -to owner_q
// order expect: pending_q  ready_cycle=1  ready_fo4=7.000  OpenSTA: report_timing -from clk_i -to pending_q
// order expect: size_q  ready_cycle=1  ready_fo4=7.500  OpenSTA: report_timing -from clk_i -to size_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     hart_q <= …; // sv-timing: cycle 1/1 on clk_i
//     owner_q <= …; // sv-timing: cycle 1/1 on clk_i
//     pending_q <= …; // sv-timing: cycle 1/1 on clk_i
//     size_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node11629 c=3.50 slack=4.00 */
//     /* node11630 c=3.50 slack=4.00 */
//     /* node11631 c=3.50 slack=4.00 */
//     /* node11632 c=3.50 slack=4.00 */
//     /* node11633 c=7.00 slack=0.50 */
//     /* node11634 c=4.50 slack=3.00 */
//     /* node11635 c=4.50 slack=3.00 */
//     /* node11636 c=7.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=load_unit  region=3142  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: state_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to state_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     state_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node11665 c=3.50 slack=0.00 */
//     /* node11666 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
assign ldbuf_full = &ldbuf_valid_q;

  //
  //  buffer of outstanding loads

  //  write in the first available slot
  generate
    if (G6LCCfg.NrLoadBufEntries > 1) begin : ldbuf_free_index_multi_gen
      g6lc_hyp_lzc #(
          .WIDTH(G6LCCfg.NrLoadBufEntries),
          .MODE (1'b0)                       // Count leading zeros
      ) lzc_windex_i (
          .in_i   (~ldbuf_valid_q),
          .cnt_o  (ldbuf_free_index),
          .empty_o(ldbuf_empty)
      );
    end else begin : ldbuf_free_index_single_gen
      assign ldbuf_free_index = 1'b0;
    end
  // svt-stage: end L3
  endgenerate

  // hyp8 NrLoadBufEntries is 8, so a response cannot free the only
  // slot in the same cycle a new load allocates it. The depth-1
  // fall-through mux read ldbuf_r and tied issue to the retire scan.
  assign ldbuf_windex = ldbuf_free_index;

  // Row-local `ldbuf_valid_d[gi]` eliminates the dynamic-LHS `ldbuf_valid_d[ldbuf_windex] = 1`
  // penalty off the publish-pop path.
  for (genvar gi = 0; gi < G6LCCfg.NrLoadBufEntries; gi++) begin : gen_ldbuf_vld
    logic alloc_gi, vld_keep_cand, vld_pop_cand;
    assign alloc_gi      = ldbuf_w && (ldbuf_windex == ldbuf_id_t'(gi));
    assign vld_keep_cand = alloc_gi || ldbuf_valid_q[gi];
    assign vld_pop_cand  = alloc_gi || (ldbuf_valid_q[gi] && LDBUF_FALLTHROUGH && ldbuf_w);
    assign ldbuf_valid_d[gi] = ldbuf_pop_oh[gi] ? vld_pop_cand : vld_keep_cand;
  end

  // Flushed flags are per slot. A procedural scan that rewrote one vector
  // put the same-cycle cancel behind a carried chain. Flush still wins over
  // a same-cycle grant, and a cancelled grant is marked in this cycle.
  // OoO zombie mask: same liveness condition the bypass uses for
  // is_speculative_load_miss (cancelled_mask || !sb_live). A load-buffer
  // slot whose tid is dead must tombstone like a cancel — otherwise it can
  // publish into the reused slot's lifetime (the misaligned-entry assert
  // caught exactly this on wrap-misaligned zombies).
  logic [G6LCCfg.NR_SB_ENTRIES-1:0] sb_dead;
  assign sb_dead = G6LCCfg.OoOEn ? ~sb_live_i : '0;
  logic lu_cancel_new;
  assign lu_cancel_new = ldbuf_w &&
      (cancelled_mask_i[ldbuf_wdata.trans_id] || sb_dead[ldbuf_wdata.trans_id]);
  for (genvar gi = 0; gi < G6LCCfg.NrLoadBufEntries; gi++) begin : gen_ldbuf_flush
    logic old_hit, new_hit, hold, same_tid_hit;
    assign old_hit = !flush_i && ldbuf_valid_q[gi]
                  && (cancelled_mask_i[ldbuf_q[gi].trans_id] ||
                      sb_dead[ldbuf_q[gi].trans_id]);
    assign new_hit = !flush_i && lu_cancel_new && (ldbuf_windex == ldbuf_id_t'(gi));
    assign hold    = ldbuf_flushed_q[gi] && !(ldbuf_w && (ldbuf_windex == ldbuf_id_t'(gi)));
    // Same-trans_id replay leftover: tombstone (see ldbuf_comb). The slot
    // stays valid so free_index cannot re-issue its data_id while the stale
    // response is in flight; rpend/drn reclaims it when the response lands.
    assign same_tid_hit = ldbuf_w && (ldbuf_id_t'(gi) != ldbuf_windex) &&
                          ldbuf_valid_q[gi] &&
                          (ldbuf_q[gi].trans_id == ldbuf_wdata.trans_id);
    assign ldbuf_flushed_d[gi] = flush_i || old_hit || new_hit || hold || same_tid_hit;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : ldbuf_ff
    if (!rst_ni) begin
      ldbuf_flushed_q  <= '0;
      ldbuf_valid_q    <= '0;
      ldbuf_last_id_q  <= '0;
      ldbuf_last_tid_q <= '0;
      ldbuf_last_oh_q  <= G6LCCfg.NrLoadBufEntries'(1);
      ldbuf_q          <= '0;
      rpend_q         <= '0;
      rkill_q         <= '0;
      rdata_q         <= '{default: '0};
      fwd_reqed_q     <= '0;
      fwd_seen_q      <= '0;
      fwd_possible_q  <= '0;
      fwd_data_q      <= '{default: '0};
      fwd_be_q        <= '{default: '0};
      miss_age_q      <= '0;
    end else begin
      ldbuf_flushed_q <= ldbuf_flushed_d;
      ldbuf_valid_q   <= ldbuf_valid_d;
      if (ldbuf_w) begin
        ldbuf_last_id_q       <= ldbuf_windex;
        ldbuf_last_tid_q      <= ldbuf_wdata.trans_id;
        ldbuf_last_oh_q       <= G6LCCfg.NrLoadBufEntries'(1) << ldbuf_windex;
        ldbuf_q[ldbuf_windex] <= ldbuf_wdata;
        // fresh slot: no response captured, no forward outstanding
        rpend_q[ldbuf_windex]        <= 1'b0;
        rkill_q[ldbuf_windex]        <= 1'b0;
        fwd_reqed_q[ldbuf_windex]    <= fwd_req_o.valid;
        fwd_seen_q[ldbuf_windex]     <= 1'b0;
        fwd_possible_q[ldbuf_windex] <= 1'b0;
      end
      // L3: capture a response pulse into its slot; a tag killed in the
      // same cycle marks the capture rkill so it drains without publish.
      if (req_port_i.data_rvalid && ldbuf_valid_q[rresp_idx]) begin
        rpend_q[rresp_idx] <= 1'b1;
        rdata_q[rresp_idx] <= req_port_i.data_rdata;
        rkill_q[rresp_idx] <= (rresp_idx == ldbuf_last_id_q) && req_port_o.kill_req;
      end
`ifdef G6LC_MUT_LU_SERIAL_TOMB
      if (ldbuf_r) begin
        rpend_q[ldbuf_rindex] <= 1'b0;
        rkill_q[ldbuf_rindex] <= 1'b0;
      end
`else
      for (int unsigned i = 0; i < G6LCCfg.NrLoadBufEntries; i++) begin
        if (ldbuf_pop_oh[i]) begin
          rpend_q[i] <= 1'b0;
          rkill_q[i] <= 1'b0;
        end
      end
`endif
      // r51: a pending slot whose deferred exception published this
      // cycle is tombstoned; the drn pick frees it next cycle (the
      // publish itself carries no pop, keeping the publish gate out of
      // the ldbuf_valid_d register cone). Under G6LC_MUT_LSU_EXPEND
      // the FIFO never fills so pend_pop is unreachable.
      // r100 (issue 4): the tombstone may only land on the record's own
      // instruction — a slot freed and re-allocated since the push holds a
      // different tid and must stay live.
      if (pend_pop && (|(ldbuf_valid_q & pend_q[0].slot_oh)) &&
          (ldbuf_q[pend_q[0].slot].trans_id == pend_q[0].tid)) begin
        rkill_q <= rkill_q | pend_q[0].slot_oh;
      end
      // hyp8 H5: per-slot age since the D$ request grant (miss replay)
      if (ldbuf_w) begin
        miss_age_q[ldbuf_windex] <= LD_AGE_W'(1);
      end
      for (int unsigned i = 0; i < G6LCCfg.NrLoadBufEntries; i++) begin
        if (!(ldbuf_w && (ldbuf_windex == ldbuf_id_t'(i))) &&
            ldbuf_valid_q[i] && !rpend_q[i] &&
            (miss_age_q[i] != {LD_AGE_W{1'b1}})) begin
          miss_age_q[i] <= miss_age_q[i] + LD_AGE_W'(1);
        end
      end
      // staged forward response lands in its requester's slot
      if (fwd_rsp_i.valid) begin
        fwd_seen_q[fwd_rsp_i.tag]     <= 1'b1;
        fwd_data_q[fwd_rsp_i.tag]     <= fwd_rsp_i.data;
        fwd_be_q[fwd_rsp_i.tag]       <= fwd_rsp_i.be;
        fwd_possible_q[fwd_rsp_i.tag] <= fwd_rsp_i.forward_possible;
      end
    end
  end

  // r51: set on an own-fault SEND_TAG kill of a live entry. A same-cycle
  // ex publish pops the slot in this cycle (ldbuf_valid_d clears), which
  // wins over the set below — pending never arms for a publish that
  // already happened. A slot dying on this edge (flush/cancel/flush-
  // tombstone) drains without ever publishing: ldbuf_flushed_d covers
  // flush_i, the per-slot cancel hit and a same-cycle cancelled grant.
  // r84 LoadExPubStages==2: the same-cycle exception kill pushes the
  // pending record instead of presenting (a_expub gated below). The
  // deferred arm already subsumes ex_pub's predicates — today the push
  // is dead-on-arrival because a_expub pops the slot the same edge —
  // so the LU_EXPEND arm is an explicit no-op on the ==1 profile.
  localparam bit LU_EXPEND = (HypCfg.LoadExPubStages == 2);
  // r127: the TLB answers two cycles after the request (HypCfg.TlbStages >= 2).
  localparam bit LU_TLB_STAGED = (HypCfg.TlbStages >= 2);
  logic ex_pend_set;
  logic ex_pend_slot_live;
  // Same reduction as ex_pub (flushed_d): on a valid slot new_hit is
  // unreachable (the allocator never writes an occupied slot) and hold
  // is covered by !flushed_q, so only flush_i || old_hit must be
  // checked. LDBUF_FALLTHROUGH keeps the full next-cycle form.
  assign ex_pend_slot_live = LDBUF_FALLTHROUGH
      ? (|(ldbuf_last_oh_q & ldbuf_valid_q & ~ldbuf_flushed_d))
      : ((|(ldbuf_last_oh_q & ldbuf_valid_q & ~ldbuf_flushed_q)) &&
         !flush_i && !cancelled_mask_i[ldbuf_last_tid_q]);
`ifdef G6LC_MUT_LSU_EXPEND
  assign ex_pend_set = 1'b0;
`else
  // r100 (issue 4): under LoadExPubStages==1 a same-cycle ex_pub publishes
  // AND pops the slot this edge; the record must not be pushed as well.
  // Tree 5 #5 Boolean absorption (`A && !(A && B) === A && !B`): when
  // !LU_EXPEND && !LDBUF_FALLTHROUGH, every factor of ex_pub except
  // `req_port_i.data_rvalid && (ldbuf_last_id_q == rresp_idx)` is already
  // asserted in the outer conjunction, removing the double traversal of
  // ex_pend_slot_live / cancelled_mask_i (40.85 -> <=35 FO4).
  logic ex_same_cyc_pub;
  assign ex_same_cyc_pub = LDBUF_FALLTHROUGH
      ? ex_pub
      : (req_port_i.data_rvalid && (ldbuf_last_id_q == rresp_idx));
  assign ex_pend_set = (state_q[LU_B_SEND_TAG] && ex_i.valid && !ex_ptw_i &&
                        ex_pend_slot_live && !(!LU_EXPEND && ex_same_cyc_pub)) ||
                       (LU_EXPEND && ex_pub);
`endif

//pragma translate_off
  always_ff @(posedge clk_i) begin : lu_exp_slot_chk
    if (rst_ni) begin
      assert ((ldbuf_last_tid_q === ldbuf_q[ldbuf_last_id_q].trans_id) &&
              (ldbuf_last_oh_q  === (G6LCCfg.NrLoadBufEntries'(1) << ldbuf_last_id_q)))
        else $error("ldbuf_last companion invariant");
    end
    if (rst_ni && ldbuf_valid_q[ldbuf_last_id_q] &&
        (ex_pend_slot_live !=
         (ldbuf_valid_q[ldbuf_last_id_q] &&
          !ldbuf_flushed_d[ldbuf_last_id_q]))) begin
      $error("ex_pend_slot_live reduction");
    end
  end
//pragma translate_on

  // Record pushed at the kill edge: the slot identity, the entry's
  // transaction id and the live exception record (which is only valid
  // this cycle — deferred publish must not read ex_i later).
  always_comb begin : ex_pend_new
    pend_new.slot    = ldbuf_last_id_q;
    pend_new.slot_oh = ldbuf_last_oh_q;
    pend_new.tid     = ldbuf_last_tid_q;
    pend_new.ex      = ex_i;
  end

  // Row-local FIFO update eliminates dynamic-LHS `pend_d[pend_cnt_q - pend_pop]`
  // and exposes `pend_push_at_0` directly so pend_rdy_d / pend_dead_d evaluate
  // off flop-only slot0/slot1 candidates in parallel.
  logic pend_push_at_0;
  assign pend_push_at_0 = pend_pop ? (pend_cnt_q == PEND_CNT_W'(1))
                                   : (pend_cnt_q == '0);

  for (genvar gi = 0; gi < G6LCCfg.NrLoadBufEntries; gi++) begin : gen_ex_pend_row
    logic push_at_gi, wr_new_gi;
    logic [$bits(pend_q[0])-1:0] pend_shift_bits_gi;
    assign push_at_gi = pend_pop ? (pend_cnt_q == PEND_CNT_W'(gi + 1))
                                 : (pend_cnt_q == PEND_CNT_W'(gi));
    assign wr_new_gi  = ex_pend_set && push_at_gi;
    if (gi == G6LCCfg.NrLoadBufEntries - 1) begin : gen_top
      assign pend_shift_bits_gi = pend_q[gi];
    end else begin : gen_shift
      assign pend_shift_bits_gi = pend_pop ? pend_q[gi+1] : pend_q[gi];
    end
    assign pend_d[gi] = wr_new_gi ? pend_new : pend_shift_bits_gi;
  end

  // Pre-select `pend_pop` outcomes BEFORE `ex_pend_set` arrives so `ex_pend_set`
  // drives only a single 2:1 mux (`7.9 -> 2.5 FO4`).
  logic [PEND_CNT_W-1:0] pend_cnt_m1, pend_cnt_p1, cnt_if_set, cnt_if_noset;
  assign pend_cnt_m1  = pend_cnt_q - 1'b1;
  assign pend_cnt_p1  = pend_cnt_q + 1'b1;
  assign cnt_if_set   = pend_pop ? pend_cnt_q  : pend_cnt_p1;
  assign cnt_if_noset = pend_pop ? pend_cnt_m1 : pend_cnt_q;
  assign pend_cnt_d   = ex_pend_set ? cnt_if_set : cnt_if_noset;

  always_ff @(posedge clk_i or negedge rst_ni) begin : ex_pend_ff
    if (!rst_ni) begin
      ex_pend_q   <= '0;
      pend_cnt_q  <= '0;
      pend_rdy_q  <= 1'b0;
      pend_dead_q <= 1'b1;
      for (int i = 0; i < G6LCCfg.NrLoadBufEntries; i++)
        pend_q[i] <= '0;
    end else begin
      pend_q      <= pend_d;
      pend_cnt_q  <= pend_cnt_d;
      pend_rdy_q  <= pend_rdy_d;
      pend_dead_q <= pend_dead_d;
`ifndef G6LC_MUT_LSU_EXPEND
      // Vectorized per-slot ex_pend_q update: clear popped head, set newly
      // armed ldbuf_last_oh_q, and mask by ldbuf_valid_d & ~ldbuf_flushed_d
      // (replaces dynamic ex_pend_q[ldbuf_last_id_q] + procedural loop).
      ex_pend_q <= (((ex_pend_q & ~(pend_pop ? pend_q[0].slot_oh : '0)) |
                     (ex_pend_set ? ldbuf_last_oh_q : '0)) &
                    ldbuf_valid_d & ~ldbuf_flushed_d);
`else
      for (int i = 0; i < G6LCCfg.NrLoadBufEntries; i++) begin
        if (!ldbuf_valid_d[i] || ldbuf_flushed_d[i])
          ex_pend_q[i] <= 1'b0;
      end
`endif
    end
  end

  // page offset is defined as the lower 12 bits, feed through for address checker
  assign page_offset_o = lsu_ctrl_i.vaddr[11:0];
  // R3a: use load **vaddr** as STQ key. Shared MMU dtlb_ppn/paddr is
  // also used by the store path — sampling ppn while a store translates desyncs
  // the key and misses stack RAW (next_tag ld s2 → 0 → by_offset sw 0(s2)
  // store-access-fault mcause=6 @ 0x80012e9c). Bare OpenSBI: VA==PA for DRAM.
  // G1m: valid only while a load is at the LSU head. Always-1 advertised
  // idle/store vaddrs to STQ (false page-offset match + sticky + forward).
  // P4 c.lw then waited ~200k and retired leftover data (a5=0x010dfeec).
  assign load_paddr_valid_o = valid_i;
  // T32: under translation the STQ holds PHYSICAL store addresses, so a
  // virtual key never forwards (pa_eq misses) while the [11:0] interlock
  // still matches -- every stack RAW waits for the STQ to drain, and a
  // younger load parked in WAIT_PAGE_OFFSET on an older *speculative* store
  // deadlocks the older load at the LU input (Linux sched_clock_noinstr:
  // prologue sd ra,40(sp) / epilogue ld ra,40(sp) ahead of the head ld).
  // The key is the load's own translation: taken from the shared MMU port
  // only in a cycle this unit drives translation_req_o (then dtlb_ppn_i is
  // this load's PPN, not a store's), and held while the same load stays at
  // the LU head. Bare mode: ppn == vaddr[PLEN-1:12], the key is unchanged.
  logic                    load_pa_v_q;
  logic [G6LCCfg.PLEN-1:0] load_pa_q, load_pa_now;
  logic                    load_pa_now_v;
  // One bare clear. The compound `flush || !valid || pop` was a select
  // on every bit of the captured physical address. Pop still wins over
  // a same-cycle sample.
  logic                    pa_drop;
  // r43-T T8 countercase: a full registered MMU-response boundary
  // ({dtlb_hit, dtlb_ppn, ex} captured under valid_i && translation_req_o,
  // sticky tr_gnt_q for grant-before-response, resp_rdy WAIT_GNT deferral,
  // staged paddr_ni/ex publish, one-shot fwd_req) measured 37.5 -> 37.5
  // FO4 on analyze-ghz (lu-t8-a.json): the module limiter is the
  // state_q->state_d FSM path through the cancelled_request tail
  // (:1162, never touches the response inputs) and the 36.1 in-path
  // simply relocated onto the new tr_* regs (36.15 unchanged). The
  // request-side reads (tr_idle_ok, spec gates, spec_issue_ok) must stay
  // live regardless, and a SEND_TAG-window late fault cannot be captured
  // by a req-gated record at all. +1 load-use for zero FO4. Reverted.
  // r45: decode the PA-capture window directly instead of reading back
  // translation_req_o (which stays a continuous state decode elsewhere).
  // Under valid_i && dtlb_hit_i the request cone's tr_idle_ok term is
  // constant 1, accept_req_w reduces to !ldbuf_full, and
  // ~cancelled_request reduces to !OoOEn || !cancel_hit — rank-0
  // absorption of those redundant terms on identical inputs; the FSM
  // decode itself is unchanged and still drives translation_req_o.
  // Exact equivalence to the composed form is asserted under
  // translate_off.
  logic                    pa_capture_state;
  // r127: under the staged TLB the request is also presented in the abort
  // state (tr_abort_hold below), so that state joins the capture window
  // and the r45 identity with translation_req_o keeps holding.
  assign pa_capture_state = state_q[1] ||
      (state_q[6] && (G6LCCfg.MmuPresent || G6LCCfg.NonIdemPotenceEn)) ||
      ((state_q[0] || state_q[2]) && !ldbuf_full) ||
      (LU_TLB_STAGED && state_q[LU_B_WAIT_SPEC_LOAD] && !ldbuf_full) ||
      (LU_TLB_STAGED && state_q[LU_B_ABORT_TRANSACTION] && G6LCCfg.MmuPresent);
  assign load_pa_now_v = valid_i && dtlb_hit_i &&
      (!G6LCCfg.OoOEn || !cancel_hit) && pa_capture_state;
  assign load_pa_now   = G6LCCfg.PLEN'({dtlb_ppn_i, lsu_ctrl_i.vaddr[11:0]});
  assign pa_drop = flush_i | ~valid_i | pop_ld_o;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      load_pa_v_q <= 1'b0;
    end else if (pa_drop) begin
      load_pa_v_q <= 1'b0;
    end else if (load_pa_now_v) begin
      load_pa_v_q <= 1'b1;
    end
  end
  // r48: split the deep capture predicate off the 56-bit data register.
  // load_pa_q only has to be right on edges that set load_pa_v_q and on
  // cycles load_pa_v_q holds a live key. While a load is head,
  // lsu_ctrl.fu==LOAD keeps the shared MMU port pointed at this
  // request's own vaddr, so dtlb_ppn_i is this load's lookup — stable
  // because the held head keeps lsu_ctrl_i.vaddr constant and a TLB
  // entry cannot change under a continuously asserted hit (removal
  // drops the hit first; a refill requires a miss-side walk that
  // re-enters a pa_capture_state and recaptures under load_pa_now_v
  // exactly as before). The cheaper valid_i && dtlb_hit_i enable
  // therefore rewrites the same key while the valid bit is set; every
  // consumer reads load_pa_q only through the pa_hold_lo selects gated
  // by load_pa_v_q. Exact equivalence is asserted under translate_off.
  // r126: back to the exact capture qualifier. The r48 argument above
  // ("a TLB entry cannot change under a continuously asserted hit") does
  // not hold on the Linux boot: r125 @1,284,039,107 rewrote a live key
  // outside a capture cycle with a different value (g6lc_pa_shadow_eq;
  // which input moved was not traced).
  // The cheap enable is a timing optimization that must be re-derived
  // with that case covered; correctness first.
  // r127: still the exact qualifier, but one copy of it per lane of the
  // key register (the same expression as load_pa_now_v, asserted below),
  // so the flop enables are not one net behind the publish-side select.
  localparam int unsigned PA_LANES  = 4;
  localparam int unsigned PA_LANE_W = (G6LCCfg.PLEN + PA_LANES - 1) / PA_LANES;
  logic [PA_LANES-1:0] load_pa_en;
  for (genvar gl = 0; gl < PA_LANES; gl++) begin : gen_pa_lane
    localparam int unsigned LO = gl * PA_LANE_W;
    localparam int unsigned HI = ((gl + 1) * PA_LANE_W > G6LCCfg.PLEN) ? G6LCCfg.PLEN
                                                                       : (gl + 1) * PA_LANE_W;
    assign load_pa_en[gl] = valid_i && dtlb_hit_i &&
        (!G6LCCfg.OoOEn || !cancel_hit) && pa_capture_state;
    if (HI > LO) begin : gen_reg
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni)
          load_pa_q[HI-1:LO] <= '0;
        else if (load_pa_en[gl])
          load_pa_q[HI-1:LO] <= load_pa_now[HI-1:LO];
      end
    end
  end
  //pragma translate_off
  always_ff @(posedge clk_i) begin
    if (rst_ni && !$isunknown(load_pa_now_v)) begin
      g6lc_r127_lu_pa_en_copy: assert (load_pa_en === {PA_LANES{load_pa_now_v}})
        else $error("load_unit: equiv load_pa_q lane enables");
    end
  end
  //pragma translate_on
  // One select into every physical-address bit is a 56-way fanout.
  // hyp8 PLEN is 56. Four copies of each select drive 14 bits. Now
  // still wins over the held key, and the held key over the virtual
  // address. Pop still clears the held key in the pop cycle.
  logic [55:0] pa_hold_lo, pa_out_lo;
  logic hold_s0, hold_s1, hold_s2, hold_s3;
  logic now_s0, now_s1, now_s2, now_s3;
  assign hold_s0 = load_pa_v_q;
  assign hold_s1 = load_pa_v_q;
  assign hold_s2 = load_pa_v_q;
  assign hold_s3 = load_pa_v_q;
  assign now_s0 = load_pa_now_v;
  assign now_s1 = load_pa_now_v;
  assign now_s2 = load_pa_now_v;
  assign now_s3 = load_pa_now_v;
  for (genvar b = 0; b < 56; b++) begin : gen_pa_bit
    if (b < 14) begin : gen_b0
      assign pa_hold_lo[b] = hold_s0 ? load_pa_q[b] : lsu_ctrl_i.vaddr[b];
      assign pa_out_lo[b]  = now_s0 ? load_pa_now[b] : pa_hold_lo[b];
    end else if (b < 28) begin : gen_b1
      assign pa_hold_lo[b] = hold_s1 ? load_pa_q[b] : lsu_ctrl_i.vaddr[b];
      assign pa_out_lo[b]  = now_s1 ? load_pa_now[b] : pa_hold_lo[b];
    end else if (b < 42) begin : gen_b2
      assign pa_hold_lo[b] = hold_s2 ? load_pa_q[b] : lsu_ctrl_i.vaddr[b];
      assign pa_out_lo[b]  = now_s2 ? load_pa_now[b] : pa_hold_lo[b];
    end else begin : gen_b3
      assign pa_hold_lo[b] = hold_s3 ? load_pa_q[b] : lsu_ctrl_i.vaddr[b];
      assign pa_out_lo[b]  = now_s3 ? load_pa_now[b] : pa_hold_lo[b];
    end
  end
  assign load_paddr_o = pa_out_lo;
  assign load_trans_id_o = lsu_ctrl_i.trans_id;
  assign load_hart_o = lsu_ctrl_i.hart;
  // feed-through the virtual address for VA translation
  assign vaddr_o = lsu_ctrl_i.vaddr;
  assign hs_ld_st_inst_o = G6LCCfg.RVH ? lsu_ctrl_i.hs_ld_st_inst : 1'b0;
  assign hlvx_inst_o = G6LCCfg.RVH ? lsu_ctrl_i.hlvx_inst : 1'b0;
  // feed-through the transformed instruction for mmu
  assign tinst_o = G6LCCfg.RVH ? lsu_ctrl_i.tinst : '0;
  // this is a read-only interface so set the write enable to 0
  assign req_port_o.data_we = 1'b0;
  assign req_port_o.data_wdata = '0;
  assign req_port_o.cbo_op = g6lc_core_pkg::CBO_NONE;
  // compose the load buffer write data, control is handled in the FSM
  assign ldbuf_wdata = {
    lsu_ctrl_i.trans_id, lsu_ctrl_i.vaddr[G6LCCfg.XLEN_ALIGN_BYTES-1:0], lsu_ctrl_i.operation
  };
  // output address
  // we can now output the lower 12 bit as the index to the cache
  assign req_port_o.address_index = lsu_ctrl_i.vaddr[G6LCCfg.DCACHE_INDEX_WIDTH-1:0];
  // translation from last cycle, again: control is handled in the FSM
  assign req_port_o.address_tag   = paddr_i[G6LCCfg.DCACHE_TAG_WIDTH     +
                                              G6LCCfg.DCACHE_INDEX_WIDTH-1 :
                                              G6LCCfg.DCACHE_INDEX_WIDTH];
  // request id = index of the load buffer's entry
  assign req_port_o.data_id = ldbuf_windex;
  // user field not used
  assign req_port_o.data_wuser = '0;
  // directly forward exception fields (valid bit is set below). r51: the
  // deferred-pending mux lives below, next to the publish pick — a
  // pending publish presents the record captured at its kill edge; every
  // other publish keeps the live ex_i fields.
  assign ex_o.cause = ex_pend_sel ? pend_q[0].ex.cause : ex_i.cause;
  assign ex_o.tval  = ex_pend_sel ? pend_q[0].ex.tval  : ex_i.tval;
  assign ex_o.tval2 = G6LCCfg.RVH
                      ? (ex_pend_sel ? pend_q[0].ex.tval2 : ex_i.tval2)
                      : '0;
  assign ex_o.tinst = G6LCCfg.RVH
                      ? (ex_pend_sel ? pend_q[0].ex.tinst : ex_i.tinst)
                      : '0;
  assign ex_o.gva   = G6LCCfg.RVH
                      ? (ex_pend_sel ? pend_q[0].ex.gva   : ex_i.gva)
                      : 1'b0;

  // Check that NI operations follow the necessary conditions.
  // FSE S2 audit: speculative loads never issue to non-idempotent regions until
  // the controlling branch is resolved (see IDLE: dtlb_hit && !paddr_ni, else
  // WAIT_SPEC_LOAD). DeepSpecEn widens the in-flight window but does not relax
  // this gate — NI still requires NonIdemPotenceEn + store-buffer drain rules.
  logic paddr_ni;
  logic not_commit_time;
  logic inflight_stores;
  logic stall_ni;
  // r42-T R7a countercase: two formulations of "the FSM reads only
  // load_pa_v_q/load_pa_now_v + a 1-bit verdict" both measured worse on
  // analyze-ghz-r4 (57.9 FO4 with the region check on pa_out_lo; 57.1
  // with a captured pa_ni_q selected by load_pa_now_v — the select
  // cascades translation_req_o's FSM decode back into the 37-arm
  // state_d case). An exact-equivalent verdict needs the same
  // protocol answer as R7b (which cycle the shared port's PPN is this
  // load's when a held key exists); deferred to that tier. Reverted.
  assign paddr_ni = config_pkg::is_inside_nonidempotent_regions(
      G6LCCfg, {{52 - G6LCCfg.PPNW{1'b0}}, dtlb_ppn_i, 12'd0}
  );
  assign not_commit_time = commit_tran_id_i != lsu_ctrl_i.trans_id;
  assign inflight_stores = !dcache_wbuffer_not_ni_i ||
                           (G6LCCfg.OoOEn ? !no_st_pending_i : !store_buffer_empty_i);
  assign stall_ni = (inflight_stores || not_commit_time) && (paddr_ni && G6LCCfg.NonIdemPotenceEn);
  // rfix131a-08: a non-idempotent load runs at the head of the window. One
  // that reaches this unit before it is the commit head is handed back
  // (popped, replayed, refetched at commit -- the T33 path) instead of
  // waiting here: the load unit serves the LSU queue in order, so a load
  // parked at its head for commit time holds every load behind it, the
  // queue fills, the issue lane behind it stalls, and the branch that would
  // resolve (or squash) the parked load can no longer issue
  // (hyp8_spec_bus_clean: wrong-path `ld 0x468(a0)` to 0x1000_1468 parked,
  // LSU count 4, the unresolved branch at the commit head never granted).
  logic ni_yield;
  assign ni_yield = G6LCCfg.OoOEn && not_commit_time;

  // R3a: STQ data forward covers this load's bytes (lsu_ctrl.be already sized/aligned)
  logic st_fwd_covers;
  // (store_be & load_be) == load_be is "every requested byte is
  // present". A per-byte OR reduces as a tree; the wide equality
  // left-folded the mask.
  logic [(G6LCCfg.XLEN/8)-1:0] fwd_byte_ok;
  logic                        st_fwd_bytes;
  for (genvar b = 0; b < (G6LCCfg.XLEN / 8); b++) begin : gen_fwd_byte
    assign fwd_byte_ok[b] = ~lsu_ctrl_i.be[b] | st_fwd_be_i[b];
  end
  assign st_fwd_bytes = &fwd_byte_ok;
  // The live st_fwd_* path only owns forwarding when StoreFwdCycles==1. With
  // the pipelined (>1) store-buffer response the fwd_hold_* latch is stale and
  // must never satisfy a cover; gate it off here so both the live FSM and the
  // translate_off reference (which shares this wire) stay bit-exact.
  assign st_fwd_covers = (HypCfg.StoreFwdCycles == 1) &&
                         (G6LCCfg.CohPolicy != config_pkg::COH_OOO) &&
                         st_fwd_valid_i && (|lsu_ctrl_i.be) && st_fwd_bytes;
  // Bare enable for the page-offset forward. The compound guard was
  // the select on that state arm. Same cycle: covered and checked
  // still completes without waiting for data_rvalid.
  logic fwd_final;
  logic ld_checked_head;
  assign ld_checked_head = ld_checked_i[lsu_ctrl_i.trans_id];
  assign fwd_final = st_fwd_covers & ld_checked_head;

  // R3a cont.14: cont.4/10 STQ-empty-for-all-loads under SpeculativeSb made
  // DI force-SI path_offset return -4, while true SI (SpeculativeSb=0, no
  // st_pipeline_busy) advances past /cpus into sbi_trap_handler. Revert to
  // classic the core page-offset interlock only (+ store-side sticky so post-
  // grant loads still wait for wbuffer). Forward covers stack RAW when live.
  // Soft-ladder iter-012: SS-wide st_pipeline_busy + STQ-nofwd was PEEL-negative
  // (fw64d); restored SpeculativeSb gate (smt2 has SpeculativeSb=0).
  logic st_pipeline_busy;
  assign st_pipeline_busy = G6LCCfg.SpeculativeSb && G6LCCfg.SuperscalarEn &&
                            page_offset_matches_i && !st_fwd_covers &&
                            (!store_buffer_empty_i || !dcache_wbuffer_empty_i);
  // r127: the new-request decision of the FSM reads its own copy of the
  // term (same expression), so the D$ request decode above keeps the
  // original net to itself.
  logic st_busy_fsm;
  assign st_busy_fsm = G6LCCfg.SpeculativeSb && G6LCCfg.SuperscalarEn &&
                       page_offset_matches_i && !st_fwd_covers &&
                       (!store_buffer_empty_i || !dcache_wbuffer_empty_i);
  //pragma translate_off
  always_ff @(posedge clk_i) begin
    if (rst_ni && !$isunknown({st_pipeline_busy, st_busy_fsm})) begin
      g6lc_r127_lu_busy_copy: assert (st_busy_fsm === st_pipeline_busy)
        else $error("load_unit: equiv st_pipeline_busy copy");
    end
  end
  // The idle_next concatenation in load_control places the predicates by
  // literal bit position.
  initial begin
    g6lc_r127_lu_state_bits: assert (LU_B_IDLE == 0 && LU_B_WAIT_GNT == 1 && LU_B_SEND_TAG == 2 &&
        LU_B_WAIT_PAGE_OFFSET == 3 && LU_B_ABORT_TRANSACTION == 4 &&
        LU_B_ABORT_TRANSACTION_NI == 5 && LU_B_WAIT_SPEC_LOAD == 9)
      else $fatal(1, "load_unit: idle_next concatenation assumes the LU_B_* positions");
  end
  //pragma translate_on

  // Pulse: load completed from STQ forward this cycle (no D$ request)
  logic st_fwd_done;
  // T33: WAIT_PAGE_OFFSET dwell counter; replay only under OoO (the cancel +
  // commit-time refetch path exists there) and only for a speculative-only
  // match -- a committed/draining store finishes on its own.
  localparam int unsigned WPO_REPLAY_AFTER = 64;
  logic [7:0] wpo_cnt_q;
  logic       lu_replay_fire;
  assign lu_replay_fire = G6LCCfg.OoOEn && page_offset_spec_only_i &&
                          (wpo_cnt_q >= 8'(WPO_REPLAY_AFTER));
  assign lu_replay_id_o = lsu_ctrl_i.trans_id;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) wpo_cnt_q <= '0;
    else if (!state_q[LU_B_WAIT_PAGE_OFFSET] || flush_i) wpo_cnt_q <= '0;
    else if (wpo_cnt_q != 8'hFF) wpo_cnt_q <= wpo_cnt_q + 8'd1;
  end
  // r124: r71 made the commit head non-speculative, but a YOUNGER flagged
  // load that misses the DTLB still ping-pongs IDLE<->WAIT_SPEC_LOAD while
  // the older commit-head load waits behind it in the bypass FIFO: it never
  // reaches commit time, so it never yields (r121/r123diag @441,938,308:
  // tid 30 presented with dtlb_hit=0, treq=0; head tid 18 queued). After
  // WSL_REPLAY_AFTER cycles in that loop the load is handed back exactly
  // like the T33 page-offset case: popped, replayed, refetched at commit.
  localparam int unsigned WSL_REPLAY_AFTER = 32;
  logic [7:0] wsl_cnt_q;
  logic       wsl_replay_fire;
  assign wsl_replay_fire = G6LCCfg.OoOEn && G6LCCfg.SpeculativeSb &&
                           (wsl_cnt_q >= 8'(WSL_REPLAY_AFTER));
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) wsl_cnt_q <= '0;
    else if (flush_i || pop_ld_o || !(state_q[LU_B_IDLE] || state_q[LU_B_WAIT_SPEC_LOAD]))
      wsl_cnt_q <= '0;
    else if (state_q[LU_B_WAIT_SPEC_LOAD] && wsl_cnt_q != 8'hFF)
      wsl_cnt_q <= wsl_cnt_q + 8'd1;
  end
  logic cancelled_request, cancel_hit;
  assign cancel_hit = lsu_ctrl_i.is_speculative_load_miss
                   | cancelled_mask_i[lsu_ctrl_i.trans_id];
  assign cancelled_request = G6LCCfg.OoOEn & valid_i & cancel_hit;
  // Translation request is a state decode, not an output of the FSM
  // process. The PA key samples dtlb_ppn only while this is high; tying
  // it to the process pulled the whole next-state arm onto that sample.
  // State bits are LU_B_IDLE, WAIT_GNT, SEND_TAG, WAIT_TRANSLATION.
  // A localparam index of state_q is billed as a variable index.
  logic tr_idle_ok, accept_req_w;
  logic st_idle, st_gnt, st_tag, st_xlat;
  logic tr_issue_st, tr_issue_acc, tr_issue, tr_xlat_en, tr_or_gx, tr_state;
  // r71: under OoO the bypass never clears the same-cycle speculative flag
  // (the earlier-port branch resolves later and queued entries are not
  // updated), so a DTLB-missing flagged load ping-ponged IDLE<->WAIT_SPEC_LOAD
  // forever (r41a @22,114,642: Linux's first FIX_FDT byte load). The commit
  // head has no older unresolved branch by construction: not speculative.
  logic spec_ld;
  // rfix131a-03: under OoO a load is speculative until it is the commit
  // head -- not "a branch issued on an older port in the same cycle" (the
  // flag), which almost no wrong-path load carries once issue is out of
  // order. A speculative load issues only on a DTLB hit to idempotent
  // memory; it requests no page-table walk and no device access. It waits
  // in WAIT_SPEC_LOAD to become the head and is handed back after the
  // dwell (wsl_replay_fire), so it never holds the loads queued behind it.
  // One definition covers the wrong-path walks (5,389 per boot, vaddr 0 /
  // 4 / 8 / 0x220 ...), the r71 / r124 flagged cases and the
  // non-idempotent hand-back of rfix131a-08.
`ifdef G6LC_MUT_LU_SPEC_FLAG_ONLY
  // Review mutation: the pre-rfix131a definition -- hyp8_spec_walk_clean
  // must show its wrong-path walks.
  assign spec_ld = lsu_ctrl_i.is_speculative_load && (!G6LCCfg.OoOEn || not_commit_time);
`else
  assign spec_ld = G6LCCfg.OoOEn ? not_commit_time : lsu_ctrl_i.is_speculative_load;
`endif
  // Under a staged TLB (LU_TLB_STAGED), a speculative OoO load must probe the
  // DTLB across IDLE/WAIT_SPEC_LOAD so dtlb_hit_i can answer 2 cycles later;
  // g6lc_mmu suppresses PTW walks via lsu_no_walk_i so misses never walk.
  assign tr_idle_ok = !G6LCCfg.SpeculativeSb || LU_TLB_STAGED || dtlb_hit_i || !spec_ld;
  assign accept_req_w = valid_i && !ldbuf_full;
  assign st_idle = state_q[0];
  assign st_gnt  = state_q[1];
  assign st_tag  = state_q[2];
  assign st_xlat = state_q[6];
  assign tr_xlat_en = st_xlat & (G6LCCfg.MmuPresent | G6LCCfg.NonIdemPotenceEn);
  assign tr_issue_st  = st_idle | st_tag;
  assign tr_issue_acc = tr_issue_st & accept_req_w;
  assign tr_issue = tr_issue_acc & tr_idle_ok;
  assign tr_or_gx = st_gnt | tr_xlat_en;
  // r127 (staged TLB only): the abort state keeps the translation request
  // asserted. With a TLB that answers two cycles after the request, the
  // one-cycle hole this state used to leave made the WAIT_GNT cycle sample
  // the answer to a non-request (a miss) and abort again -- a three-cycle
  // livelock on every translated load that is granted before its hit
  // (hyp8_sv39_load; the first translated load of the Linux witness).
  // TlbStages == 1: the term is the constant 0 (the unstaged netlist).
  logic tr_abort_hold, tr_spec_hold;
  assign tr_abort_hold = LU_TLB_STAGED & state_q[LU_B_ABORT_TRANSACTION] & G6LCCfg.MmuPresent;
  assign tr_spec_hold  = LU_TLB_STAGED & state_q[LU_B_WAIT_SPEC_LOAD] & accept_req_w;
  assign tr_state = tr_or_gx | tr_issue | tr_abort_hold | tr_spec_hold;
  assign translation_req_o = ~cancelled_request & tr_state;
  // D$ request is the same decode, not a priority arm inside the FSM.
  // IDLE and SEND_TAG issue only when the load is not speculative-NC,
  // the store pipe is idle, and the page offset does not match a store
  // that still has to train. WAIT_GNT holds the request. A cancel clears it
  // in this cycle, matching the tail of load_control.
  logic spec_issue_ok, lu_issue_now;
  assign spec_issue_ok = !G6LCCfg.SpeculativeSb || !spec_ld
                      || (dtlb_hit_i && !paddr_ni);
  assign lu_issue_now = !page_offset_matches_i
                     && !(st_fwd_covers && !ld_checked_head);
  assign req_port_o.data_req = !cancelled_request && (
      state_q[LU_B_WAIT_GNT] ||
      ((state_q[LU_B_IDLE] || state_q[LU_B_SEND_TAG]) && accept_req_w
       && spec_issue_ok && !st_pipeline_busy && lu_issue_now));

  // ---------------
  // Load Control
  // ---------------
  // Kill is an OR of the state arms. It used to be assigned inside the
  // priority default branch, so the abort arm sat behind every earlier
  // compare. The exception publish still reads this bit in the same cycle.
  logic kill_send, kill_flush, kill_abort, kill_abort_ni, kill_req_w;
`ifdef G6LC_MUT_LSU_EXKILL
  assign kill_send = state_q[LU_B_SEND_TAG] && ex_i.valid;
`else
  assign kill_send = state_q[LU_B_SEND_TAG] && ex_i.valid &&
      (!ex_ptw_i || flush_i || cancelled_mask_i[ldbuf_last_tid_q]);
`endif
  assign kill_flush    = state_q[LU_B_WAIT_FLUSH];
  assign kill_abort    = state_q[LU_B_ABORT_TRANSACTION] && G6LCCfg.MmuPresent;
  assign kill_abort_ni = state_q[LU_B_ABORT_TRANSACTION_NI] && G6LCCfg.NonIdemPotenceEn;
  assign kill_req_w    = kill_send || kill_flush || kill_abort || kill_abort_ni;
  // BEGIN sv-timing auto-correct (balance_mux rewrite)
  // hyp8: sv-timing BalanceMux staging removed; FSM next-state
  // targets are literal again (the ORed arm tree was a timing
  // artifact that collapsed every transition of a state into a
  // single superset value).
  always_comb begin : load_control
    automatic logic accept_req;
    // r127: the new-request decision shared by the IDLE and SEND_TAG arms
    // (see below, after accept_req).
    automatic logic idle_spec_ok, idle_c_fwd, idle_c_iss, idle_base, idle_miss;
    automatic logic idle_p_spec, idle_p_wpo, idle_p_fwd, idle_p_wgnt, idle_p_abort, idle_p_tag,
                    idle_p_ni, idle_p_keep, idle_pop;
    automatic logic [9:0] idle_next;

    // default assignments
    state_d              = state_q;
    // data_req is the continuous decode above.
    // tag control
    req_port_o.kill_req  = kill_req_w;
    req_port_o.tag_valid = 1'b0;
    req_port_o.data_be   = lsu_ctrl_i.be;
    req_port_o.data_size = extract_transfer_size(lsu_ctrl_i.operation);
    req_port_o.data_prot = G6LCCfg.StoramicCheckpointEn ? lsu_ctrl_i.data_prot : 3'b000;
    pop_ld_o             = 1'b0;
    lu_replay_o          = 1'b0;
    st_fwd_done          = 1'b0;

    // Depth-1 fall-through is not this configuration. Accept does not
    // read the retire pop, so a new request is not in series with it.
    accept_req = valid_i && !ldbuf_full;

    // r127: IDLE and SEND_TAG take a new request with the same decision. It
    // is formed once here as mutually exclusive predicates over inputs and
    // store-forward terms (nothing reads state_q), and both arms assign the
    // resulting one-hot target; it used to be a five-deep nest written out
    // in each arm. "keep" is LU_S_IDLE in both arms. The nested form lives
    // on in the reference FSM (rf_state_d / rf_pop_ld_o / rf_st_fwd_done),
    // compared with this every cycle.
    idle_spec_ok = !G6LCCfg.SpeculativeSb || !spec_ld || (dtlb_hit_i && !paddr_ni);
    idle_c_fwd   = page_offset_matches_i && st_fwd_covers && !req_port_i.data_rvalid &&
                   ld_checked_head;
    idle_c_iss   = !page_offset_matches_i && !(st_fwd_covers && !ld_checked_head);
    idle_base    = accept_req && idle_spec_ok && !st_busy_fsm;
    idle_miss    = G6LCCfg.MmuPresent && !dtlb_hit_i;
    idle_p_spec  = accept_req && !idle_spec_ok;
    idle_p_fwd   = idle_base && idle_c_fwd;
    idle_p_wpo   = (accept_req && idle_spec_ok && st_busy_fsm) ||
                   (idle_base && !idle_c_fwd && !idle_c_iss);
    idle_p_wgnt  = idle_base && idle_c_iss && !req_port_i.data_gnt;
    idle_p_abort = idle_base && idle_c_iss && req_port_i.data_gnt && idle_miss;
    idle_p_tag   = idle_base && idle_c_iss && req_port_i.data_gnt && !idle_miss && !stall_ni;
    idle_p_ni    = idle_base && idle_c_iss && req_port_i.data_gnt && !idle_miss && stall_ni &&
                   G6LCCfg.NonIdemPotenceEn;
    // "keep" (stay in / return to IDLE) is formed beside the others, not
    // as their complement: no request, the forward completion, or a
    // granted hit held by stall_ni without the non-idempotent arm.
    idle_p_keep  = !accept_req || idle_p_fwd ||
                   (idle_base && idle_c_iss && req_port_i.data_gnt && !idle_miss && stall_ni &&
                    !G6LCCfg.NonIdemPotenceEn);
    // One predicate per state bit (positions asserted next to st_busy_fsm):
    // {WAIT_SPEC_LOAD, WAIT_WB_EMPTY, WAIT_FLUSH, WAIT_TRANSLATION,
    //  ABORT_TRANSACTION_NI, ABORT_TRANSACTION, WAIT_PAGE_OFFSET, SEND_TAG,
    //  WAIT_GNT, IDLE}.
    idle_next    = {idle_p_spec, 3'b000, idle_p_ni, idle_p_abort, idle_p_wpo, idle_p_tag,
                    idle_p_wgnt, idle_p_keep};
    idle_pop     = idle_p_fwd | idle_p_tag;

    case (1'b1)  // hyp8: one-hot state select
      state_q[LU_B_IDLE]: begin
        state_d = idle_next;  // r127: shared new-request decision (above)
        if (idle_pop) pop_ld_o = 1'b1;
        if (idle_p_fwd) st_fwd_done = 1'b1;
      end

      // wait here for the page offset to not match anymore
      state_q[LU_B_WAIT_PAGE_OFFSET]: begin
        // R3a: complete from STQ forward when bytes are fully covered
        // T39/T44: a covered load WAITS while the result port carries a D$
        // response (data_rvalid); it never falls through to the "re-issue to
        // D$" branch below. Pre-fix, st_pipeline_busy is 0 whenever the
        // forward covers, so one cycle of rvalid from an unrelated load sent
        // the covered load to WAIT_GNT and it read the line the store had not
        // reached yet (HPDCACHE: insert_header's `ld s8,56(s1)` 29 cycles
        // after its `sd`, the 2-hart server1 oops; the single-hart exec oops).
`ifdef G6LC_MUT_LU_FWD_RVALID_FALLTHROUGH
        if (fwd_final && !req_port_i.data_rvalid) begin   // review mutation: the pre-fix shape (+ hyp8 checked gate)
          state_d     = LU_S_IDLE;
          pop_ld_o    = 1'b1;
          st_fwd_done = 1'b1;
`else
        if (fwd_final) begin // hyp8: hold until verdict-final
          if (!req_port_i.data_rvalid) begin
            state_d     = LU_S_IDLE;
            pop_ld_o    = 1'b1;
            st_fwd_done = 1'b1;
          end
`endif
        end else if (st_busy_fsm && lu_replay_fire) begin
          // T33: the only store in the way is speculative and has not left in
          // WPO_REPLAY_AFTER cycles -- it is waiting on retirement, possibly on
          // an older load queued behind this one. Hand this load back: the
          // scoreboard cancels it and refetches from its PC at commit, by which
          // time the store has committed. Linux sched_clock_noinstr deadlock.
          state_d     = LU_S_IDLE;
          pop_ld_o    = 1'b1;
          lu_replay_o = 1'b1;
        end else if (st_busy_fsm) begin
          // hold until STQ + D$ wbuffer drain
          state_d = LU_S_WAIT_PAGE_OFFSET;
        end else begin
          // No in-flight stores (or sticky match only): re-issue to D$
          state_d = LU_S_WAIT_GNT;
        end
      end

      state_q[LU_B_WAIT_SPEC_LOAD]: begin
        // if we have a misspredicted speculative load
        if (G6LCCfg.SpeculativeSb && lsu_ctrl_i.is_speculative_load_miss) begin
          // pop load - but only if we are not getting an rvalid in here - otherwise we will over-write an incoming transaction
          if (!req_port_i.data_rvalid) begin
            state_d  = LU_S_IDLE;
            pop_ld_o = 1'b1;
          end
          // r124: still flagged after WSL_REPLAY_AFTER cycles -- yield to the
          // older loads behind it (see wsl_cnt_q)
        end else if (wsl_replay_fire && spec_ld &&
                     !req_port_i.data_rvalid) begin
          // rfix131a-08: any load still flagged after the dwell yields --
          // a DTLB miss (r124) or a non-idempotent address; both wait for
          // commit time, which the loads queued behind it may be holding.
          state_d     = LU_S_IDLE;
          pop_ld_o    = 1'b1;
          lu_replay_o = 1'b1;
          // if we have a correct prediction this is now a regular load
        end else begin
          state_d = LU_S_IDLE;
        end
      end

      state_q[LU_B_WAIT_GNT]: begin
        // translation_req_o and data_req stay high via the decode above.
        // we finally got a data grant
        if (req_port_i.data_gnt) begin
          // so we send the tag in the next cycle
          if (G6LCCfg.MmuPresent && !dtlb_hit_i) begin
            state_d = LU_S_ABORT_TRANSACTION; // hyp8: literal FSM target (svt balance-mux arm restored)
          end else begin
            if (!stall_ni) begin
              // we got a grant and a hit on the DTLB so we can send the tag in the next cycle
              state_d = LU_S_SEND_TAG; // hyp8: literal FSM target (svt balance-mux arm restored)
              pop_ld_o = 1'b1;
              // translation valid but this is to NC and the WB is not yet empty.
            end else if (G6LCCfg.NonIdemPotenceEn) begin
              state_d = LU_S_ABORT_TRANSACTION_NI;
            end
          end

        end
        // otherwise we keep waiting on our grant
      end
      // we know for sure that the tag we want to send is valid
      state_q[LU_B_SEND_TAG]: begin
        req_port_o.tag_valid = 1'b1;
        // r127: the next request is decided exactly as in IDLE (this arm's
        // default target was LU_S_IDLE too).
        state_d = idle_next;
        if (idle_pop) pop_ld_o = 1'b1;
        if (idle_p_fwd) st_fwd_done = 1'b1;
        // ----------
        // Exception
        // ----------
        // N1d: ex_i (g6lc_mmu_exception) is shared between LSU requesters.
        // A registered-path exception (misaligned, permission, PMP) at
        // SEND_TAG is this load's own fault and kills the tag as upstream did.
        // A PTW-broadcast exception (ex_ptw_i) belongs to a different walk —
        // this load already resolved its translation — so it must not kill a
        // surviving load's tag; that would drop it silently: no result, no
        // phys_valid, no cancel — phys_pending then masks the commit head
        // forever. Flush/cancel still kill: the entry is being squashed.
      end

      state_q[LU_B_WAIT_FLUSH]: begin
        // the D$ arbiter will take care of presenting this to the memory only in case we
        // have an outstanding request
        req_port_o.tag_valid = 1'b1;
        // we've killed the current request so we can go back to idle
        state_d = LU_S_IDLE;
      end

      // These states are one-hot, so each is its own case item. A priority
      // if of all of them in default billed the arms as one chain.
      state_q[LU_B_ABORT_TRANSACTION]: begin
        if (G6LCCfg.MmuPresent) begin
          req_port_o.tag_valid = 1'b1;
          state_d = LU_S_WAIT_TRANSLATION;
        end else begin
          state_d = LU_S_IDLE;
        end
      end
      state_q[LU_B_ABORT_TRANSACTION_NI]: begin
        if (G6LCCfg.NonIdemPotenceEn) begin
          req_port_o.tag_valid = 1'b1;
          state_d = LU_S_WAIT_WB_EMPTY;
        end else begin
          state_d = LU_S_IDLE;
        end
      end
      state_q[LU_B_WAIT_WB_EMPTY]: begin
        if (G6LCCfg.NonIdemPotenceEn && ni_yield) begin
          // rfix131a-08: not the commit head -- hand the load back (the
          // request was killed in ABORT_TRANSACTION_NI the cycle before)
          if (!req_port_i.data_rvalid) begin
            state_d     = LU_S_IDLE;
            pop_ld_o    = 1'b1;
            lu_replay_o = 1'b1;
          end
        end else if (G6LCCfg.NonIdemPotenceEn && dcache_wbuffer_not_ni_i) begin
          state_d = LU_S_WAIT_TRANSLATION;
        end else begin
          state_d = LU_S_IDLE;
        end
      end
      state_q[LU_B_WAIT_TRANSLATION]: begin
        if (G6LCCfg.MmuPresent || G6LCCfg.NonIdemPotenceEn) begin
          if (dtlb_hit_i) state_d = LU_S_WAIT_GNT;
          // Exception wins over the TLB hit in the same cycle.
          if (ex_i.valid) begin
            state_d  = LU_S_IDLE;
            pop_ld_o = ~req_port_i.data_rvalid;
          end
        end else begin
          state_d = LU_S_IDLE;
        end
      end
      default: begin
        state_d = LU_S_IDLE;
      end
    endcase

    if (cancelled_request) begin
      // data_req is cleared by the continuous decode above.
      st_fwd_done = 1'b0;
      pop_ld_o = 1'b1;
      state_d = LU_S_IDLE;
    end

    // if we just flushed and the queue is not empty or we are getting an rvalid this cycle wait in an extra stage
    if (flush_i) begin
      state_d = LU_S_WAIT_FLUSH;
    end
  end

  // track the load data for later usage
  assign ldbuf_w = req_port_o.data_req & req_port_i.data_gnt;

  if (G6LCCfg.CohPolicy == config_pkg::COH_OOO) begin : gen_phys_owner
    logic pending_q;
    logic [G6LCCfg.TRANS_ID_BITS-1:0] owner_q;
    logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] hart_q;
    logic [1:0] size_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        pending_q <= 1'b0;
        owner_q <= '0;
        hart_q <= '0;
        size_q <= '0;
      end else begin
        pending_q <= ldbuf_w && !cancelled_mask_i[lsu_ctrl_i.trans_id];
        if (ldbuf_w) begin
          owner_q <= lsu_ctrl_i.trans_id;
          hart_q <= lsu_ctrl_i.hart;
          size_q <= extract_transfer_size(lsu_ctrl_i.operation);
        end
      end
    end
    // N1d: publish on any tag that was actually delivered (not killed). The
    // shared exception/flush suppressors dropped the one-shot phys event for
    // loads whose scoreboard entry outlived the transient — the LSQ never
    // re-reads it, so a dropped pulse is a permanent phys_pending wedge.
    // Publishing for a dying entry is harmless: the LSQ capture is keyed on
    // id+hart and the entry is torn down by cancel/flush regardless.
    assign phys_valid_o = pending_q && req_port_o.tag_valid && !req_port_o.kill_req &&
                          !flush_i && !cancelled_mask_i[owner_q];
    assign phys_addr_o = paddr_i;
    assign phys_id_o = owner_q;
    assign phys_hart_o = hart_q;
    assign phys_size_o = size_q;
  end else begin : gen_no_phys_owner
    assign phys_valid_o = 1'b0;
    assign phys_addr_o = '0;
    assign phys_id_o = '0;
    assign phys_hart_o = '0;
    assign phys_size_o = '0;
  end

  // ---------------
  // Retire Load
  // ---------------
  // svt-stage: begin L5
  // hyp8 L5 publish. data_rvalid only captures into the slot (rpend_q);
  // the slot is published once (a) the LSQ verdict for its trans_id is
  // final (ld_checked_i — a load cannot commit before its verdict) and
  // (b) its staged store-forward response has returned. Tombstoned
  // (flush/cancel) and killed slots drain without publishing. Exception
  // completions publish immediately: a faulted load produced no data
  // read, so no forward/violation check can apply to it.
  assign rresp_idx = (G6LCCfg.NrLoadBufEntries > 1) ? ldbuf_id_t'(req_port_i.data_rid)
                                                  : ldbuf_id_t'(1'b0);
  // debug: log every dcache load return and whether it lands in a live slot.
  // rvalid && !ldbuf_valid_q[rresp_idx] = dropped return -> permanent load hang.
  // G6LC_SIM_VERBOSE: per-event debug displays are compiled out of the fast
  // functional model (they dominate sim time); +define+G6LC_SIM_VERBOSE restores.
`ifdef G6LC_SIM_VERBOSE
  always_ff @(posedge clk_i) begin : dbg_lu_rvalid
    if (req_port_i.data_rvalid)
      $display("[lurv] t=%0t rid=%0d ridx=%0d vld=%b", $time,
               req_port_i.data_rid, rresp_idx, ldbuf_valid_q[rresp_idx]);
    // A captured response marked rkill drains without publishing -> the load
    // must be re-issued. If kill_req is high on every return the load can
    // never complete (the hang). Decode which kill source is responsible.
    if (req_port_i.data_rvalid && req_port_o.kill_req &&
        (rresp_idx == ldbuf_last_id_q))
      $display("[lkrill] t=%0t ridx=%0d tid=%0d st=%0d ks=%b kf=%b ka=%b kn=%b",
               $time, rresp_idx, ldbuf_q[rresp_idx].trans_id, state_q,
               kill_send, kill_flush, kill_abort, kill_abort_ni);
  end
`endif

  // debug: NI-abort livelock probe. Each ABORT_TRANSACTION_NI entry records
  // whether the load is the commit head (not_commit_time) and which stall
  // term holds stall_ni; WAIT_WB_EMPTY records whether ni_yield hands it back.
`ifdef G6LC_SIM_VERBOSE
  logic [9:0] lu_prev_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin : dbg_lu_prev
    if (!rst_ni) lu_prev_q <= '0;
    else        lu_prev_q <= state_q;
  end
  always_ff @(posedge clk_i) begin : dbg_ni
    if (state_q[LU_B_ABORT_TRANSACTION_NI] && lu_prev_q[LU_B_WAIT_GNT])
      $display("[niabort] t=%0t tid=%0d cmt=%0d nct=%b ins=%b pni=%b wbn=%b nsp=%b sbe=%b ooo=%b",
               $time, lsu_ctrl_i.trans_id, commit_tran_id_i,
               not_commit_time, inflight_stores, paddr_ni,
               dcache_wbuffer_not_ni_i, no_st_pending_i, store_buffer_empty_i,
               G6LCCfg.OoOEn);
    if (state_q[LU_B_WAIT_WB_EMPTY] && ni_yield && !req_port_i.data_rvalid)
      $display("[niyield] t=%0t tid=%0d cmt=%0d", $time,
               lsu_ctrl_i.trans_id, commit_tran_id_i);
  end
`endif
  // Publish mask: one bit per slot, same predicate as the reference scan
  // (response captured, not tombstoned, LSQ verdict final, forward
  // resolved). Lowest index wins, which is what `if (!valid_o)` kept.
  // valid_o still means "this slot's trans_id and data".
  localparam int unsigned NLD = (G6LCCfg.NrLoadBufEntries > 0) ? G6LCCfg.NrLoadBufEntries : 1;
  localparam int unsigned LD_IDX_W = (NLD <= 1) ? 1 : $clog2(NLD);
  // Precompute flop-only per-slot readiness (`pub_slot_rdy[i]`) ahead of
  // `ld_checked_i` / `sb_dead`, and separate debug `lublk_d` fanout off `pub_ok`.
  // slot_rdy_nr is pub_slot_rdy with the rpend term factored out: the
  // publish pick ANDs rpend back on, while the IqGrantWake data_rvalid
  // early-wake predictor uses it directly (the response pulse itself is
  // what sets rpend next cycle). chk_live_ok is hoisted to module scope so
  // both consumers share the same ld_checked/sb_dead per-slot cone.
  logic [NLD-1:0] pub_ok, pub_slot_rdy, pub_ok_dbg;
  logic [NLD-1:0] slot_rdy_nr, chk_live_ok;
  for (genvar i = 0; i < NLD; i++) begin : gen_pub_ok
    assign slot_rdy_nr[i]  = (ldbuf_valid_q[i] & ~ldbuf_flushed_q[i]) &
                             (~rkill_q[i] & ~ex_pend_q[i] & (~fwd_reqed_q[i] | fwd_seen_q[i]));
    assign pub_slot_rdy[i] = rpend_q[i] & slot_rdy_nr[i];
    assign chk_live_ok[i]  = ld_checked_i[ldbuf_q[i].trans_id] & ~sb_dead[ldbuf_q[i].trans_id];
    assign pub_ok[i]       = pub_slot_rdy[i] & chk_live_ok[i];
    assign pub_ok_dbg[i]   = pub_slot_rdy[i] & chk_live_ok[i];
  end
  // IqGrantWake: rve_ok[i] predicts slot i publishes clean data next cycle
  // — every pub_ok term except rpend (implied by the incoming data_rvalid)
  // plus the cancelled-mask the publish arm applies at presentation. The
  // kill/exception same-cycle guards live in rve_fire below (they key on
  // rresp_idx == ldbuf_last_id_q, the only slot a same-cycle kill_req or
  // SEND_TAG exception can land on).
  logic [NLD-1:0] rve_ok;
  for (genvar i = 0; i < NLD; i++) begin : gen_rve_ok
    assign rve_ok[i] = slot_rdy_nr[i] & chk_live_ok[i] &
                       !cancelled_mask_i[ldbuf_q[i].trans_id];
  end
  logic rve_fire;
  assign rve_fire = HypCfg.IqGrantWake && req_port_i.data_rvalid && !flush_i &&
                    rve_ok[rresp_idx] &&
                    !((rresp_idx == ldbuf_last_id_q) && req_port_o.kill_req) &&
                    !((rresp_idx == ldbuf_last_id_q) && ex_i.valid && !ex_ptw_i &&
                      state_q[LU_B_SEND_TAG]);
  assign load_rvalid_early_v_o   = rve_fire;
  assign load_rvalid_early_tid_o = ldbuf_q[rresp_idx].trans_id;
  logic [NLD-1:0] lublk_d;
`ifdef G6LC_SIM_VERBOSE
  logic [NLD-1:0] lublk_q;
`endif
  for (genvar gi = 0; gi < NLD; gi++) begin : gen_lublk
    assign lublk_d[gi] = rpend_q[gi] && ldbuf_valid_q[gi] && !pub_ok_dbg[gi];
  end
`ifdef G6LC_SIM_VERBOSE
  always_ff @(posedge clk_i or negedge rst_ni) begin : dbg_lublk
    if (!rst_ni) begin
      lublk_q <= '0;
    end else begin
      lublk_q <= lublk_d;
      for (int i = 0; i < NLD; i++)
        if (lublk_d[i] & ~lublk_q[i])
          $display("[lublk] t=%0t slot=%0d tid=%0d chk=%b fwd_r=%b fwd_s=%b fl=%b rk=%b ex=%b",
                   $time, i, ldbuf_q[i].trans_id,
                   ld_checked_i[ldbuf_q[i].trans_id],
                   fwd_reqed_q[i], fwd_seen_q[i],
                   ldbuf_flushed_q[i], rkill_q[i], ex_pend_q[i]);
    end
  end
`endif
  // Periodic publish-gate census: every 32768 cycles, if any slot is blocked,
  // dump the full term vector for every blocked slot plus the stall terms.
  // Distinguishes a permanently-stuck pub_ok term from abort/replay churn.
  logic [15:0] pub_cyc;
  always_ff @(posedge clk_i or negedge rst_ni) begin : dbg_pubcensus
    if (!rst_ni) begin
      pub_cyc <= '0;
    end else begin
      pub_cyc <= pub_cyc + 16'd1;
      if ((pub_cyc & 16'h7fff) == 16'h7fff && (|lublk_d)) begin
        $display("[pubc] t=%0t st=%0d stall_ni=%b ins=%b nct=%b pni=%b wbn=%b nsp=%b sbe=%b lsu_rdy=%b",
                 $time, state_q, stall_ni, inflight_stores, not_commit_time,
                 paddr_ni, dcache_wbuffer_not_ni_i, no_st_pending_i,
                 store_buffer_empty_i, req_port_i.data_gnt);
        for (int i = 0; i < NLD; i++)
          if (lublk_d[i])
            $display("[pubc]   slot=%0d tid=%0d chk=%b fwd_r=%b fwd_s=%b fl=%b rk=%b ex=%b pend=%b",
                     i, ldbuf_q[i].trans_id,
                     ld_checked_i[ldbuf_q[i].trans_id],
                     fwd_reqed_q[i], fwd_seen_q[i],
                     ldbuf_flushed_q[i], rkill_q[i], ex_pend_q[i],
                     rpend_q[i]);
      end
    end
  end
  // Drain mask, outside rvalid_output. A procedural scan that rewrote
  // ldbuf_r sat after the publish arm and was billed in series with it.
  // Lowest index wins, the same rule as that scan. Publish and the
  // exception arm still own the slot when they fire.
  logic [NLD-1:0] drn_ok;
  // r129 (LoadExPubStages==2 only; hyp8-osbi-scalar-r127n-deep
  // @254,915,572): the kill-cycle push leaves its slot tombstoned by the
  // capture (rkill) while the record still waits for a safe FSM state. If
  // the next request was taken in the kill cycle and sits in WAIT_GNT, the
  // record cannot present, the slot drained anyway, its pending bit fell
  // with it and the record was dropped as dead: the exception was lost.
  // A slot with a live pending record now stays until the record pops
  // (pend_pop clears the bit; the drain follows one cycle later, as for a
  // deferred record). Under ==1 the term is the constant 1.
  for (genvar di = 0; di < NLD; di++) begin : gen_drn_ok
`ifdef G6LC_MUT_LU_EXPEND_DROP
    // MUTANT: the pre-r129 drain, blind to the live pending record.
    assign drn_ok[di] = rpend_q[di] && ldbuf_valid_q[di] &&
                        (ldbuf_flushed_q[di] || rkill_q[di]);
`else
    assign drn_ok[di] = rpend_q[di] && ldbuf_valid_q[di] &&
                        (ldbuf_flushed_q[di] ||
                         (rkill_q[di] && !(LU_EXPEND && ex_pend_q[di])));
`endif
  end

  // r44: parallel prefix priority masks + balanced masked-OR gathers.
  // Each direction first computes a one-hot first-eligible mask
  // (lowest slot index wins, `!(|ok[j-1:0])` is the prefix exclude),
  // then a padded binary OR tree reduces the mask-gated index/payload
  // leaves. The publish tree carries the slot's merged response word —
  // the per-byte D$/forward overlay evaluated unmasked at the leaf — so
  // rvalid_output and L4 never re-gather by index. pub_select_oh adds
  // the empty case: when no slot is eligible, leaf 0 is selected so the
  // root carries slot 0's payload/index — the same default the old
  // `retire_idx = '0` select produced (exception arm included).
  localparam int unsigned PLEAVES = (NLD <= 1) ? 1 : (1 << $clog2(NLD));
  typedef struct packed {
    ldbuf_t                  meta;
    logic [G6LCCfg.XLEN-1:0] word;
  } pub_payload_t;
  logic [NLD-1:0]                     pub_oh, pub_select_oh, drn_oh;
  logic [2*PLEAVES-1:1][LD_IDX_W-1:0] pub_itree, drn_itree;
  pub_payload_t [2*PLEAVES-1:1]       pub_ptree;
  logic [LD_IDX_W-1:0]                pub_idx_w;
  logic                             pub_any;
  logic                             ex_pub;
  logic [LD_IDX_W-1:0]                drn_idx_w;
  logic                             drn_any;
  assign pub_any = |pub_ok;
  assign drn_any = |drn_ok;
  assign ex_pend_any = (pend_cnt_q != '0);
  // r51: the head record publishes once its slot's (dummy) response is
  // captured — strict priority over the data tree. Readiness is
  // registered one cycle ahead on the next head (pend_d[0]): pushing
  // to an empty FIFO makes the new record head, a pop makes the next
  // entry head, otherwise the current head's rpend keeps accumulating.
  // r84: under LU_EXPEND the ex_pub push coincides with the slot's
  // response — rpend_q lands at the same edge as the record, so the
  // arriving response must mark the head ready or the publish slips
  // to +2. Gated to the ex_pub push (ex_pub ⇒ rresp_idx ==
  // ldbuf_last_id_q == pend_new.slot) so deferred records keep their
  // exact capture+2 readiness; dead under ==1.
  logic [G6LCCfg.NrLoadBufEntries-1:0] live_rpend_oh;
  assign live_rpend_oh = (LU_EXPEND && ex_pub)
                         ? (G6LCCfg.NrLoadBufEntries'(1) << rresp_idx)
                         : '0;
  // Pre-evaluate `ex_pend_set=1` vs `ex_pend_set=0` cases of `pend_rdy_d` and
  // `pend_dead_d` off `pend_pop` first so `ex_pend_set` drives a single 2:1 mux.
  logic pend_rdy_s0, pend_rdy_s1, pend_rdy_new;
  logic rdy_if_set, rdy_if_noset;
  logic dead0_noset, dead0_set, dead1_noset, dead1_set, dead_if_set, dead_if_noset;
  assign pend_rdy_s0  = |((rpend_q | live_rpend_oh) & pend_q[0].slot_oh);
  assign pend_rdy_new = |((rpend_q | live_rpend_oh) & pend_new.slot_oh);
  assign dead0_noset  = !(|(ex_pend_q & pend_q[0].slot_oh));
  assign dead0_set    = dead0_noset && !(pend_q[0].slot_oh == pend_new.slot_oh);
  if (G6LCCfg.NrLoadBufEntries > 1) begin : gen_pend_s1
    assign pend_rdy_s1 = |((rpend_q | live_rpend_oh) & pend_q[1].slot_oh);
    assign dead1_noset = !(|(ex_pend_q & pend_q[1].slot_oh));
    assign dead1_set   = dead1_noset && !(pend_q[1].slot_oh == pend_new.slot_oh);
  end else begin : gen_pend_s1_1
    assign pend_rdy_s1 = pend_rdy_s0;
    assign dead1_noset = dead0_noset;
    assign dead1_set   = dead0_set;
  end
  assign rdy_if_noset  = pend_pop      ? pend_rdy_s1  : pend_rdy_s0;
  assign rdy_if_set    = pend_push_at_0 ? pend_rdy_new : rdy_if_noset;
  assign dead_if_noset = pend_pop      ? dead1_noset  : dead0_noset;
  assign dead_if_set   = pend_push_at_0 ? 1'b0        : (pend_pop ? dead1_set : dead0_set);
  assign pend_rdy_d    = ex_pend_set ? rdy_if_set  : rdy_if_noset;
  assign pend_dead_d   = ex_pend_set ? dead_if_set : dead_if_noset;
  // r51 state gate: a pending publish must never race the FSM-head
  // publish arms below (translation fault, speculative write-off, STQ
  // forward completion — the combinational trans_id_o overrides in
  // rvalid_output). Those arms fire only in WAIT_TRANSLATION /
  // WAIT_SPEC_LOAD / IDLE / WAIT_GNT / WAIT_PAGE_OFFSET, so the
  // complement states are unconditionally safe; the rest are safe with
  // no head — !valid_i gates IDLE/WAIT_GNT via accept_req and the WT/
  // SPEC arms directly, while WPO's fwd_final site is the one head
  // publish not gated by valid_i, so WPO is excluded outright (it
  // resolves bounded through the wpo_cnt replay timeout). Waited
  // states resolve bounded and an empty head drains to !valid_i, so
  // the pending publish is never starved. The pending pop is deferred
  // (the record's slot is marked rkill_q; the drn pick frees it next
  // cycle), keeping this gate out of the ldbuf_valid_d register cone.
  // r127: the two state-only parts of this gate are registered beside the
  // state register (written from state_d on the same edge), so the pending
  // publish select starts from two dedicated flops instead of the widely
  // read state vector. Same value every cycle (asserted below).
  logic pend_st_set_q, pend_st_nwpo_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      pend_st_set_q  <= 1'b0;  // reset state is LU_S_IDLE
      pend_st_nwpo_q <= 1'b1;
    end else begin
      pend_st_set_q  <= state_d[LU_B_SEND_TAG] | state_d[LU_B_ABORT_TRANSACTION] |
                        state_d[LU_B_ABORT_TRANSACTION_NI] | state_d[LU_B_WAIT_FLUSH] |
                        state_d[LU_B_WAIT_WB_EMPTY];
      pend_st_nwpo_q <= !state_d[LU_B_WAIT_PAGE_OFFSET];
    end
  end
  assign pend_state_ok = pend_st_set_q | (!valid_i && pend_st_nwpo_q);
  //pragma translate_off
  always_ff @(posedge clk_i) begin
    if (rst_ni) begin
      g6lc_r127_lu_pend_state_eq: assert (pend_state_ok ===
          (state_q[LU_B_SEND_TAG] | state_q[LU_B_ABORT_TRANSACTION] |
           state_q[LU_B_ABORT_TRANSACTION_NI] | state_q[LU_B_WAIT_FLUSH] |
           state_q[LU_B_WAIT_WB_EMPTY] |
           (!valid_i && !state_q[LU_B_WAIT_PAGE_OFFSET])))
        else $error("load_unit: equiv pend_state_ok registered parts");
    end
  end
  //pragma translate_on
  // A dead head pops unconditionally (precise drop — free the queue
  // slot); a live head pops only on publish (ready + safe state).
  // flush_i stays live: a flush kills every entry this cycle.
  assign ex_pend_sel = ex_pend_any && pend_rdy_q && !pend_dead_q &&
                       !flush_i && pend_state_ok;
  assign pend_pop    = ex_pend_any &&
                       (pend_dead_q || flush_i ||
                        (pend_rdy_q && pend_state_ok));
  for (genvar j = 0; j < NLD; j++) begin : gen_pub_priority
    if (j == 0) begin
      assign pub_oh[j] = pub_ok[j];
      assign drn_oh[j] = drn_ok[j];
    end else begin
      assign pub_oh[j] = pub_ok[j] && !(|pub_ok[j-1:0]);
      assign drn_oh[j] = drn_ok[j] && !(|drn_ok[j-1:0]);
    end
    if (j == 0) assign pub_select_oh[j] = pub_oh[j] || !pub_any;
    else        assign pub_select_oh[j] = pub_oh[j];
  end
  for (genvar j = 0; j < PLEAVES; j++) begin : gen_pub_leaf
    if (j < NLD) begin : gen_real_leaf
      pub_payload_t slot_payload;
      assign slot_payload.meta = ldbuf_q[j];
      for (genvar b = 0; b < G6LCCfg.XLEN / 8; b++) begin : gen_leaf_word
        assign slot_payload.word[b*8 +: 8] =
            (fwd_possible_q[j] && fwd_be_q[j][b])
                ? fwd_data_q[j][b*8 +: 8]
                : rdata_q[j][b*8 +: 8];
      end
      assign pub_itree[PLEAVES+j] = pub_oh[j] ? LD_IDX_W'(j) : '0;
      assign drn_itree[PLEAVES+j] = drn_oh[j] ? LD_IDX_W'(j) : '0;
      assign pub_ptree[PLEAVES+j] = pub_select_oh[j] ? slot_payload : '0;
    end else begin : gen_pad_leaf
      assign pub_itree[PLEAVES+j] = '0;
      assign drn_itree[PLEAVES+j] = '0;
      assign pub_ptree[PLEAVES+j] = '0;
    end
  end
  for (genvar n = 1; n < PLEAVES; n++) begin : gen_pub_node
    assign pub_itree[n] = pub_itree[2*n] | pub_itree[2*n+1];
    assign drn_itree[n] = drn_itree[2*n] | drn_itree[2*n+1];
    assign pub_ptree[n] = pub_ptree[2*n] | pub_ptree[2*n+1];
  end
  assign pub_idx_w   = pub_itree[1];
  assign drn_idx_w   = drn_itree[1];
  assign ldbuf_rdata = pub_ptree[1].meta;
  // A140: direct per-bit OR-gather for publish trans_id off one-hot pub_oh
  // (bypasses pub_select_oh -> 120b pub_ptree on trans_id_o).
  logic [G6LCCfg.TRANS_ID_BITS-1:0] pub_tid_w;
  for (genvar tb = 0; tb < G6LCCfg.TRANS_ID_BITS; tb++) begin : gen_pub_tid_bit
    logic [NLD-1:0] tcol;
    for (genvar j = 0; j < NLD; j++) begin : gen_pub_tid_j
      assign tcol[j] = pub_oh[j] & ldbuf_q[j].trans_id[tb];
    end
    assign pub_tid_w[tb] = |tcol;
  end
  // Same predicate as the old exception arm, using kill_req_w rather than
  // the FSM output so the kill OR is not behind load_control.
  // flushed_d reduction: on a valid slot new_hit is unreachable
  // (allocator never writes an occupied slot) and hold is covered by
  // !flushed_q, so only flush_i || old_hit must be checked.
  // r115-E115-L1: split the 9-term ex_pub AND into slot-side and
  // context-side cones so the analyzer prices the two indexed-read and
  // kill/exception subtrees in parallel instead of one flat compare
  // node. Pure regrouping of && — identical boolean function.
  // `ex_ctx_ok` asserts `ldbuf_last_id_q == rresp_idx`, so inside `ex_pub`
  // indexing by flopped `ldbuf_last_id_q` is tautologically identical to
  // indexing by `rresp_idx` while eliminating 3 runtime `data_rid` muxes.
  logic ex_ctx_ok, ex_pub_slot_ok, last_slot_live;
  logic [G6LCCfg.TRANS_ID_BITS-1:0] last_slot_tid;
  assign last_slot_live = |(ldbuf_last_oh_q & ldbuf_valid_q & ~ldbuf_flushed_q);
  assign last_slot_tid  = ldbuf_last_tid_q;
  assign ex_pub_slot_ok = (req_port_i.data_rvalid && !flush_i) &&
                          (last_slot_live && !cancelled_mask_i[last_slot_tid]);
  assign ex_ctx_ok  = (ldbuf_last_id_q == rresp_idx) &&
                      ex_i.valid && !ex_ptw_i && state_q[LU_B_SEND_TAG];
  //pragma translate_off
  logic ex_slot_ok, rf_ex_ctx_ok;
  assign ex_slot_ok     = req_port_i.data_rvalid && ldbuf_valid_q[rresp_idx] &&
                          !ldbuf_flushed_q[rresp_idx] &&
                          !flush_i &&
                          !cancelled_mask_i[ldbuf_q[rresp_idx].trans_id];
  assign rf_ex_ctx_ok = ((ldbuf_last_id_q == rresp_idx) || !kill_req_w) &&
                        ex_i.valid && !ex_ptw_i && state_q[LU_B_SEND_TAG];
  always_ff @(posedge clk_i) begin
    if (rst_ni && !$isunknown({rf_ex_ctx_ok, ex_ctx_ok})) begin
      g6lc_r127_lu_exctx_eq: assert ((ex_ctx_ok === rf_ex_ctx_ok) &&
                                     ((ex_pub_slot_ok && ex_ctx_ok) === (ex_slot_ok && ex_ctx_ok)))
        else $error("load_unit: equiv ex_ctx_ok");
    end
  end
  //pragma translate_on
  assign ex_pub = ex_pub_slot_ok && ex_ctx_ok;

  // F15: the three FSM-head completion arms below (translation fault,
  // mispredicted-speculative write-off, STQ-forward completion) override
  // valid_o/trans_id_o unconditionally. Their !data_rvalid guards came
  // from the in-order core where publish == rvalid; under hyp8 L5 a
  // slot publishes >=1 cycle after its rvalid (once ld_checked_i is
  // final), so the data publish pick can coincide with a head
  // completion — the slot would be popped while its completion is
  // never presented (a lost load writeback). The data arm yields to
  // the head arms; the head arms themselves are unchanged.
  logic head_pub_wt, head_pub_spec, head_pub_fwd, head_pub;
  logic pub_fire;
  assign head_pub_wt   = (G6LCCfg.MmuPresent || G6LCCfg.NonIdemPotenceEn) &&
                         state_q[LU_B_WAIT_TRANSLATION] &&
                         !req_port_i.data_rvalid && ex_i.valid && valid_i &&
                         !cancelled_request;
  assign head_pub_spec = G6LCCfg.SpeculativeSb &&
                         state_q[LU_B_WAIT_SPEC_LOAD] &&
                         lsu_ctrl_i.is_speculative_load_miss &&
                         !req_port_i.data_rvalid && valid_i &&
                         !cancelled_request;
  // F15b: shallow superset of st_fwd_done built from registered state
  // and port signals only (the FSM output itself is the deepest
  // load_control product and dragged the pop path to 42.0 FO4).
  // IDLE arm: st_fwd_done implies accept_req && !st_pipeline_busy &&
  // page_offset_matches_i && st_fwd_covers && !data_rvalid &&
  // ld_checked_head in state_q[IDLE] ⊂ this predicate; the
  // WAIT_PAGE_OFFSET arm implies fwd_final && !data_rvalid =
  // st_fwd_covers && ld_checked_head && !data_rvalid in state_q[WPO]
  // ⊂ this predicate. st_fwd_done |-> head_pub_fwd is asserted in the
  // translate_off block; the data arm merely yields a few extra rare
  // cycles — a one-cycle delay for the slot, never a loss.
  assign head_pub_fwd  = !req_port_i.data_rvalid && st_fwd_covers &&
                         ld_checked_head &&
                         (state_q[LU_B_IDLE] || state_q[LU_B_WAIT_PAGE_OFFSET]);
  assign head_pub      = head_pub_wt | head_pub_spec | head_pub_fwd;
`ifdef G6LC_MUT_LU_PUB_COLLIDE
  // MUTANT: the pre-F15 ungated pick — a head completion steals a
  // popped slot's completion.
  assign pub_fire = pub_any;
`else
  assign pub_fire = pub_any && !head_pub;
`endif

  // r76 L5 one-hot arms (A22 exclusive arms / A104 OneHotSelect): the
  // 7-arm last-writer-wins chain below was a 41-FO4 independent-LHS
  // bundle. These predicates reproduce the chain's win/lose order
  // exactly — pend > expub > data for the slot arms (EXPEND mutant
  // swaps data over expub and drops pend), the FSM-head completions
  // override the presented fields (never the pops), and drn pops only
  // when no slot arm did.
  logic a_pend, a_expub, a_data, a_drn, a_head;
`ifdef G6LC_MUT_LSU_EXPEND
  assign a_pend  = 1'b0;
  assign a_data  = pub_fire;
  assign a_expub = ex_pub && !a_data;
`else
  assign a_pend  = ex_pend_sel;
  assign a_expub = !LU_EXPEND && ex_pub && !a_pend;
  // r84: the a_expub reads in the data/drain masks are LU_EXPEND
  // ternaries so the constant fold drops the ex_pub cone from the
  // output path under ==2 (under ==1 each folds to !a_expub).
  // r127: the same win/lose order written on the raw requests, so the
  // data and drain arms are not in series behind the expub arm:
  //   data = pub_fire & !pend & !expub        = pub_fire & !pend & !ex_pub
  //   drn  = drn_any & !expub & !data
  //        = drn_any & (pend | (!ex_pub & !pub_fire))
  // (ex_pub terms drop under LU_EXPEND, as before).
  assign a_data  = pub_fire && !a_pend && (LU_EXPEND ? 1'b1 : !ex_pub);
  assign a_drn   = drn_any &&
                   (a_pend || ((LU_EXPEND ? 1'b1 : !ex_pub) && !pub_fire));
`endif
  assign a_head = head_pub;        // wt | spec | fwd (fwd = st_fwd_done)
`ifdef G6LC_MUT_LSU_EXPEND
  assign a_drn  = drn_any && (LU_EXPEND ? 1'b1 : !a_expub) && !a_data;
`endif
  for (genvar gi = 0; gi < G6LCCfg.NrLoadBufEntries; gi++) begin : gen_pop_oh
    // Parallel tombstone drain: ready flushed/killed ldbuf slots need no
    // writeback port and are disjoint from pub_ok/ex_pub, so free ALL ready
    // tombstones immediately (even while a_data or a_expub publishes) to
    // relieve post-flush ldbuf_full stalls (305k cycles in r127m).
    // `pub_oh[gi]` already implies `pub_any == 1`, so `pub_oh[gi] && a_data_allow`
    // is tautologically identical to `a_data && pub_oh[gi]` without `pub_any -> pub_fire`!
`ifdef G6LC_MUT_LU_SERIAL_TOMB
    assign ldbuf_pop_oh[gi] =
        ((LU_EXPEND ? 1'b0 : a_expub) && (ldbuf_id_t'(rresp_idx) == ldbuf_id_t'(gi))) |
        (a_data && pub_oh[gi]) |
        (a_drn  && drn_oh[gi]);
`else
  `ifdef G6LC_MUT_LSU_EXPEND
    assign ldbuf_pop_oh[gi] =
        ((LU_EXPEND ? 1'b0 : a_expub) && (ldbuf_id_t'(rresp_idx) == ldbuf_id_t'(gi))) |
        (a_data && pub_oh[gi]) |
        drn_ok[gi];
  `else
    logic a_data_allow;
    `ifdef G6LC_MUT_LU_NO_HEAD_GATE
      assign a_data_allow = !a_pend && (LU_EXPEND ? 1'b1 : !ex_pub);
    `else
      assign a_data_allow = !head_pub && !a_pend && (LU_EXPEND ? 1'b1 : !ex_pub);
    `endif
    assign ldbuf_pop_oh[gi] =
        ((LU_EXPEND ? 1'b0 : a_expub) && (ldbuf_id_t'(rresp_idx) == ldbuf_id_t'(gi))) |
        (a_data_allow && pub_oh[gi]) |
        drn_ok[gi];
  `endif
`endif
  end
  //pragma translate_off
  // r127 equivalence: the pre-r127 serial arm order and the indexed pop.
  logic rf_a_data, rf_a_drn;
  assign rf_a_data = pub_fire && !a_pend && (LU_EXPEND ? 1'b1 : !a_expub);
  assign rf_a_drn  = drn_any && (LU_EXPEND ? 1'b1 : !a_expub) && !rf_a_data;
  always_ff @(posedge clk_i) begin
    if (rst_ni && !$isunknown({a_pend, ex_pub, pub_fire, drn_any})) begin
`ifndef G6LC_MUT_LSU_EXPEND
      g6lc_r127_lu_arms_eq: assert (a_data === rf_a_data && a_drn === rf_a_drn)
        else $error("load_unit: equiv publish arms");
`endif
`ifdef G6LC_MUT_LU_SERIAL_TOMB
      g6lc_r127_lu_pop_eq: assert (ldbuf_pop_oh ===
          (ldbuf_r ? (G6LCCfg.NrLoadBufEntries'(1) << ldbuf_rindex) : '0))
        else $error("load_unit: equiv pop mask");
`else
      g6lc_r127_lu_pop_eq: assert (ldbuf_pop_oh ===
          (((LU_EXPEND ? 1'b0 : a_expub) ? (G6LCCfg.NrLoadBufEntries'(1) << rresp_idx) : '0) |
           (a_data ? (G6LCCfg.NrLoadBufEntries'(1) << pub_idx_w) : '0) |
           drn_ok))
        else $error("load_unit: equiv pop mask");
`endif
    end
  end
  //pragma translate_on
`ifdef G6LC_MUT_LU_L5_ARMS
  // MUTANT: unmasked presentation — a head completion ORs its tid over
  // a concurrent ex/data arm's; the equivalence below must trip.
  localparam logic L5_AMASK = 1'b1;
`else
  localparam logic L5_AMASK = 1'b0;
`endif

  // decoupled rvalid/publish process
  always_comb begin : rvalid_output
    // G1l: leftover D$ rvalid with rid of a free slot must not pop or
    // retire (stale trans_id / rdata → P4 c.lw a5=0x010dfeec while
    // DRAM[fdt+0x28]=1). NrLoadBufEntries>1 so no fall-through same-cycle
    // grant+rvalid. Flush-phantom is already handled above.
    ldbuf_r    = 1'b0;
    ldbuf_rindex = '0;
    retire_idx = '0;
    trans_id_o = ldbuf_q[0].trans_id;
    valid_o    = 1'b0;
    ex_o.valid = 1'b0;

    // publish pick: the pub tree root already names the lowest eligible
    // slot, and pub_ptree[1] carries its meta + merged word.
    // r51: exception publications take strict priority over the data
    // tree — a faulted entry's one-shot publish may not be stolen by an
    // unrelated slot's data. The pending arm serves deferred kills, the
    // ex arm the same-cycle kill. Under G6LC_MUT_LSU_EXPEND the pending
    // arm is absent and the data tree outranks the exception arm again.
    // one-hot presentation (r76): each output is a masked-OR over the
    // arm predicates. The slot-arm presentation terms are masked by
    // !a_head to reproduce today's override (a head completion kept
    // the presented fields when it coincided with an ex/data arm);
    // the pops are the same unmasked set as today.
    // r84: under LU_EXPEND the ex arm never presents — every a_expub
    // read below is wrapped `LU_EXPEND ? 0 : a_expub` so the
    // constant-condition fold drops the same-cycle ex_pub cone from
    // the presentation muxes (under ==1 each ternary folds to a_expub).
    valid_o    = (a_pend | a_head) | ((LU_EXPEND ? 1'b0 : a_expub) | a_data);
    ex_o.valid = ((a_pend | head_pub_wt) | (LU_EXPEND ? 1'b0 : a_expub)) &&
                 !(head_pub_spec | st_fwd_done);
    // Balanced OR-tree + `last_slot_tid` (exact when `a_expub == 1`) +
    // `a_pend | a_head | pub_fire` absorption cuts `trans_id_o` from 8.0 -> ~3.5 FO4.
    begin
      logic [G6LCCfg.TRANS_ID_BITS-1:0] tid_t0, tid_t1, tid_t2, tid_t3, tid_t4;
      logic slot_mask, any_live_arm;
      slot_mask    = L5_AMASK | !a_head;
      any_live_arm = (a_pend | a_head | pub_fire) | (LU_EXPEND ? 1'b0 : ex_pub);
      tid_t0 = {G6LCCfg.TRANS_ID_BITS{a_pend & slot_mask}} & pend_q[0].tid;
      tid_t1 = {G6LCCfg.TRANS_ID_BITS{(LU_EXPEND ? 1'b0 : a_expub) & slot_mask}} & last_slot_tid;
      tid_t2 = {G6LCCfg.TRANS_ID_BITS{a_data & slot_mask}} & pub_tid_w;
      tid_t3 = {G6LCCfg.TRANS_ID_BITS{a_head}} & lsu_ctrl_i.trans_id;
      tid_t4 = {G6LCCfg.TRANS_ID_BITS{~any_live_arm}} & ldbuf_q[0].trans_id;
      trans_id_o = ((tid_t0 | tid_t3) | tid_t4) | (tid_t1 | tid_t2);
    end
    ldbuf_r      = (LU_EXPEND ? 1'b0 : a_expub) | a_data | a_drn;
    ldbuf_rindex = ({LD_IDX_W{LU_EXPEND ? 1'b0 : a_expub}} &
                    ldbuf_id_t'(rresp_idx))
                 | ({LD_IDX_W{a_data}}  & ldbuf_id_t'(pub_idx_w))
                 | ({LD_IDX_W{a_drn}}   & ldbuf_id_t'(drn_idx_w));
    retire_idx   = {LD_IDX_W{a_data}} & ldbuf_id_t'(pub_idx_w);
  end

  // svt-stage: end L5
  // svt-stage: begin L2
  // hyp8 L2: staged forward request — fired when the D$ request commits
  // (ldbuf_w) and the load's physical address is already resolved. The
  // store buffer answers StoreFwdCycles cycles later on fwd_rsp_i; the
  // tag re-pairs the response with this ldbuf slot. Under
  // StoreFwdCycles==1 the live st_fwd_* path below owns forwarding and
  // no request is raised.
  assign fwd_req_o.valid = (HypCfg.StoreFwdCycles > 1) && ldbuf_w &&
                           (dtlb_hit_i || !G6LCCfg.MmuPresent);
  assign fwd_req_o.pa    = load_paddr_o;
  assign fwd_req_o.size  = extract_transfer_size(lsu_ctrl_i.operation);
  assign fwd_req_o.tid   = lsu_ctrl_i.trans_id;
  assign fwd_req_o.hart  = lsu_ctrl_i.hart;
  assign fwd_req_o.tag   = ldbuf_windex;

  // svt-stage: end L2
  // hyp8 H5: fire once when a granted slot's response has not arrived by
  // the expected hit-latency cycle (2 + DcacheHitExtra after the grant).
  // A same-cycle rvalid for the slot is still a hit; lowest slot index
  // wins when several expire together.
  always_comb begin
    miss_replay    = 1'b0;
    miss_replay_id = '0;
    for (int unsigned i = G6LCCfg.NrLoadBufEntries; i > 0; i--) begin
      if (ldbuf_valid_q[i-1] && !rpend_q[i-1] &&
          !ldbuf_flushed_q[i-1] && !rkill_q[i-1] &&
          !cancelled_mask_i[ldbuf_q[i-1].trans_id] &&
          (miss_age_q[i-1] == LD_AGE_W'(LD_HIT_LAT)) &&
          !(req_port_i.data_rvalid && (rresp_idx == ldbuf_id_t'(i-1)))) begin
        miss_replay    = 1'b1;
        miss_replay_id = ldbuf_q[i-1].trans_id;
      end
    end
  end

  // hyp8: IQ re-arm sources — the T33 speculative-store replay OR the D$
  // miss slot-timeout (H5). Coincident losers are carried by the dispatch
  // merge's pending set.
  assign replay_o     = lu_replay_o | miss_replay;
  assign replay_tid_o = lu_replay_o ? lu_replay_id_o : miss_replay_id;


  // latch physical address for the tag cycle (one cycle after applying the index)
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (~rst_ni) begin
      state_q <= LU_S_IDLE;
    end else begin
      state_q <= state_d;
    end
  end

  // ---------------
  // Sign Extend
  // ---------------
  // R3a: mux D$ rdata vs STQ forward; operation/offset from active source
  logic [G6LCCfg.XLEN-1:0]                 load_rdata;
  logic [G6LCCfg.XLEN_ALIGN_BYTES-1:0]     load_addr_offset;
  fu_op                                    load_operation;

  // svt-stage: begin L4
  // hyp8 L4/L5: the publishing slot's captured response is merged with
  // its staged forward response — forward bytes override the D$ word
  // wherever the buffer flagged forward_possible (byte-exact youngest-
  // writer data owned by the store buffer side). r44: the merge rides
  // the publish tree, so this is a read of the root payload, not an
  // indexed gather.
  logic [G6LCCfg.XLEN-1:0] fwd_merged_data;
  assign fwd_merged_data = pub_ptree[1].word;

  assign load_rdata = st_fwd_done ? st_fwd_data_i : fwd_merged_data;
  assign load_addr_offset = st_fwd_done
                              ? lsu_ctrl_i.vaddr[G6LCCfg.XLEN_ALIGN_BYTES-1:0]
                              : ldbuf_rdata.address_offset;
  assign load_operation = st_fwd_done ? lsu_ctrl_i.operation : ldbuf_rdata.operation;

  // r81: L4 result formation lives in g6lc_lu_result (caller-purpose
  // segment; verbatim extraction, see that file's header).
  g6lc_lu_result #(.G6LCCfg(G6LCCfg)) i_lu_result (
      .load_rdata       (load_rdata),
      .load_addr_offset (load_addr_offset),
      .load_operation   (load_operation),
      .mbe_i            (mbe_i),
      .result_o         (result_o)
  );

  ///////////////////////////////////////////////////////

  //pragma translate_off
  initial begin
    assert (G6LCCfg.DcacheIdWidth >= REQ_ID_BITS)
    else $fatal(1, "DcacheIdWidth parameter is not wide enough to encode pending loads");
    assert (LU_B_IDLE == 0 && LU_B_WAIT_GNT == 1 && LU_B_SEND_TAG == 2
         && LU_B_WAIT_TRANSLATION == 6)
    else $fatal(1, "load_unit translation state bits drifted from the literals");
    assert (G6LCCfg.PLEN == 56 && G6LCCfg.VLEN >= 56)
    else $fatal(1, "load_unit physical-address bit mux is the hyp8 PLEN");
  end
  // True when this buffer entry is a misaligned load — mirrors the LSU's
  // data_misaligned_detection coverage (integer, FP and hypervisor loads).
  function automatic logic offset_misaligned(input g6lc_core_pkg::fu_op op,
                                             input logic [G6LCCfg.XLEN_ALIGN_BYTES-1:0] off);
    unique case (op)
      g6lc_core_pkg::LW, g6lc_core_pkg::LWU, g6lc_core_pkg::FLW,
      g6lc_core_pkg::HLV_W, g6lc_core_pkg::HLV_WU, g6lc_core_pkg::HLVX_WU:
        return off[1:0] != 2'b00;
      g6lc_core_pkg::LH, g6lc_core_pkg::LHU, g6lc_core_pkg::FLH,
      g6lc_core_pkg::HLV_H, g6lc_core_pkg::HLV_HU, g6lc_core_pkg::HLVX_HU:
        return off[0] != 1'b0;
      g6lc_core_pkg::LD, g6lc_core_pkg::FLD, g6lc_core_pkg::HLV_D:
        return G6LCCfg.IS_XLEN64 && |off;
      default:
        return 1'b0;
    endcase
  endfunction
  // True when a misaligned load WRAPS the natural 8-byte window -- the only
  // shape zicclsm splits or the MMU can fault as a unit. Non-wrapping
  // misaligned loads (LH off 1/3/5, LW off 1/2/3) pass through unsplit BY
  // DESIGN under RVZicclsm and retire correct data through the normal
  // extraction path (g6lc_lu_result shifts by the recorded offset), so they
  // must NOT be tracked as exception-owed entries. rfix131a/F4: the kernel
  // boot died at this assertion on exactly such a correct completion (the
  // LH/LW-at-small-offset print/memcpy shape), reproducible in M-mode in
  // 490 cycles by mc_zicclsm_nonwrap_probe.
  function automatic logic offset_misaligned_wraps(input g6lc_core_pkg::fu_op op,
                                                   input logic [G6LCCfg.XLEN_ALIGN_BYTES-1:0] off);
    unique case (op)
      g6lc_core_pkg::LW, g6lc_core_pkg::LWU, g6lc_core_pkg::FLW,
      g6lc_core_pkg::HLV_W, g6lc_core_pkg::HLV_WU, g6lc_core_pkg::HLVX_WU:
        return unsigned'(off) > 4;   // 4-byte access crossing the window
      g6lc_core_pkg::LH, g6lc_core_pkg::LHU, g6lc_core_pkg::FLH,
      g6lc_core_pkg::HLV_H, g6lc_core_pkg::HLV_HU, g6lc_core_pkg::HLVX_HU:
        return off == 7;             // 2-byte access crossing the window
      g6lc_core_pkg::LD, g6lc_core_pkg::FLD, g6lc_core_pkg::HLV_D:
        return G6LCCfg.IS_XLEN64 && |off;
      default:
        return 1'b0;
    endcase
  endfunction
  // A misaligned load is granted before its exception is known, so a
  // misaligned offset in the load buffer is legal. The contract is precise
  // delivery: the entry completes once, with the misaligned exception, and its
  // data return is killed rather than retired. r51 made the completion
  // deferred: the killed tag's dummy response may land cycles after the
  // kill (or coincide with an unrelated publish), so the property tracks
  // each misaligned slot across its lifetime — at its pop it must either
  // publish the exception (same-cycle kill or the rkill_q marker of an
  // earlier kill), have already published it via the WAIT_TRANSLATION
  // head arm (mis_done_q, the DTLB-miss abort path), or pop as a precise
  // drop (tombstoned/cancelled/flushed). A silent drain of a live entry
  // — the r30-class lost completion — still fails. Under address
  // translation the grant can precede a DTLB miss (T27); the aborted
  // request's slot drains after the head-arm publish, which mis_done_q
  // records. misaligned_entry_no_data keeps the "never retires data"
  // half in every case.
  logic [NLD-1:0] mis_trk_q, mis_done_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      mis_trk_q  <= '0;
      mis_done_q <= '0;
    end else begin
      for (int i = 0; i < NLD; i++) begin
        if (ldbuf_w && ldbuf_windex == ldbuf_id_t'(i) &&
            (G6LCCfg.RVZicclsm
             ? offset_misaligned_wraps(ldbuf_wdata.operation, ldbuf_wdata.address_offset)
             : offset_misaligned(ldbuf_wdata.operation, ldbuf_wdata.address_offset)))
          mis_trk_q[i] <= 1'b1;
        else if (ldbuf_pop_oh[i])
          mis_trk_q[i] <= 1'b0;
        // r129: the same four causes the pop-cycle check accepts (r124);
        // under LoadExPubStages==2 the record presents the cycle before
        // its slot drains, so the drain relies on this bit.
        if (valid_o && ex_o.valid &&
            (ex_o.cause == riscv::LD_ADDR_MISALIGNED ||
             ex_o.cause == riscv::LD_ACCESS_FAULT ||
             ex_o.cause == riscv::LOAD_PAGE_FAULT ||
             ex_o.cause == riscv::LOAD_GUEST_PAGE_FAULT) &&
            trans_id_o == ldbuf_q[i].trans_id)
          mis_done_q[i] <= 1'b1;
        else if (ldbuf_pop_oh[i])
          mis_done_q[i] <= 1'b0;
      end
    end
  end
  for (genvar gi = 0; gi < NLD; gi++) begin : gen_misaligned_entry_check
    misaligned_entry_excepts :
    assert property (@(posedge clk_i) disable iff (~rst_ni)
        (mis_trk_q[gi] && ldbuf_pop_oh[gi]) |->
          // r124 (@475,300,009): the privileged spec lets a misaligned
          // load report its page/access fault instead of the misaligned
          // exception ("may have either higher or lower priority"); the
          // WAIT_TRANSLATION head arm publishes the MMU fault for the tid.
          (valid_o && ex_o.valid &&
           (ex_o.cause == riscv::LD_ADDR_MISALIGNED ||
            ex_o.cause == riscv::LD_ACCESS_FAULT ||
            ex_o.cause == riscv::LOAD_PAGE_FAULT ||
            ex_o.cause == riscv::LOAD_GUEST_PAGE_FAULT) &&
           (trans_id_o == ldbuf_q[gi].trans_id) &&
           ((req_port_o.kill_req && ldbuf_last_id_q == ldbuf_id_t'(gi)) ||
            rkill_q[gi] || ex_pend_q[gi])) ||
          mis_done_q[gi] ||
          // r100 (issue 4, hyp8-osbi-scalar-r103d2 @32,048,297): the
          // ABORT_TRANSACTION path — granted, DTLB miss, kill_abort — can
          // see the killed tag's 1-cycle-hit response in the kill cycle
          // itself; the L3 capture marks the slot rkill and it drains the
          // next cycle, one cycle BEFORE the WAIT_TRANSLATION head arm
          // re-presents ex_i and publishes the misaligned exception. The
          // request is still at the bypass head, so the completion is owed
          // by the FSM-head arm, not by the slot: a drain with the head
          // still owning this tid is precise.
          (rkill_q[gi] && valid_i && !pop_ld_o &&
           (lsu_ctrl_i.trans_id == ldbuf_q[gi].trans_id)) ||
          (ldbuf_flushed_q[gi] ||
           cancelled_mask_i[ldbuf_q[gi].trans_id] || flush_i))
    else $error("misaligned load buffer slot %0d popped without its exception (state_q=%b kill=%b valid_o=%b ex_o=%b ex_o.cause=%h tid_o=%0d slot_tid=%0d rkill=%b done=%b flushed=%b canc=%b flush=%b pend=%b rvalid=%b rid=%0d last=%0d)",
        gi, state_q, req_port_o.kill_req, valid_o, ex_o.valid, ex_o.cause,
        trans_id_o, ldbuf_q[gi].trans_id, rkill_q[gi], mis_done_q[gi],
        ldbuf_flushed_q[gi], cancelled_mask_i[ldbuf_q[gi].trans_id],
        flush_i, ex_pend_q[gi], req_port_i.data_rvalid,
        req_port_i.data_rid, ldbuf_last_id_q);
  end
  misaligned_entry_no_data :
  assert property (@(posedge clk_i) disable iff (~rst_ni)
      ldbuf_r && valid_o && !ex_o.valid |->
        !(G6LCCfg.RVZicclsm
          ? offset_misaligned_wraps(ldbuf_rdata.operation, ldbuf_rdata.address_offset)
          : offset_misaligned(ldbuf_rdata.operation, ldbuf_rdata.address_offset)))
  else $error("misaligned load buffer entry retired with data");
  misaligned_tval :
  assert property (@(posedge clk_i) disable iff (~rst_ni)
      valid_o && ex_o.valid && ex_o.cause == riscv::LD_ADDR_MISALIGNED
      |-> (G6LCCfg.TvalEn ? ex_o.tval[G6LCCfg.XLEN_ALIGN_BYTES-1:0] != '0 : ex_o.tval == '0))
  else $error("misaligned load tval does not follow TvalEn");
  // r51: a kill-cycle response must be for the killed tag itself (the
  // dummy, on its own rid — rresp_idx is the response identity, not the
  // publish pick) or for a legitimately outstanding request. r30's
  // latching of the publish index conflated the two; the deferred
  // pending arm also makes a response delayed past the kill cycle legal
  // (the LSU no longer requires same-cycle presence).
  send_tag_kill_rvalid :
  assert property (@(posedge clk_i) disable iff (~rst_ni)
      (state_q[LU_B_SEND_TAG] && req_port_o.kill_req &&
       req_port_i.data_rvalid && (rresp_idx != ldbuf_last_id_q))
      |-> ldbuf_valid_q[rresp_idx] && !ldbuf_flushed_q[rresp_idx] &&
          !rkill_q[rresp_idx])
  else $error("SEND_TAG kill-cycle response for a dead/reused slot (state_q=%b rvalid=%b did=%0d rid=%0d rresp_idx=%0d rindex=%0d last_id=%0d pub_any=%b pend_any=%b ex_i.v=%b ex_i.cause=%h ex_ptw=%b flush=%b canc_hit=%b canc_mask=%b)",
      state_q, req_port_i.data_rvalid, req_port_o.data_id,
      req_port_i.data_rid, rresp_idx, ldbuf_rindex, ldbuf_last_id_q,
      pub_any, ex_pend_any, ex_i.valid, ex_i.cause, ex_ptw_i, flush_i,
      cancel_hit, cancelled_mask_i[ldbuf_q[ldbuf_last_id_q].trans_id]);

  // r51: a pending publish may land on the cancel edge (the data path
  // already tolerates that — the scoreboard drops WBs to cancelled
  // tids), but a cancel one cycle earlier must have been caught by the
  // sticky ex_pend_q clear: the record's tid was dead before this
  // cycle began, so the head must have been dropped, not published.
  ex_pend_sticky_drop :
  assert property (@(posedge clk_i) disable iff (~rst_ni)
      !(ex_pend_sel &&
        $past(cancelled_mask_i[pend_q[0].tid]) &&
        (pend_q[0].tid == $past(pend_q[0].tid))))
  else $error("pending exception published for a tid cancelled last cycle (sticky clear missed it) slot=%0d tid=%0d ex_pend=%b",
      pend_q[0].slot, pend_q[0].tid, ex_pend_q[pend_q[0].slot]);

  // r44 pub/drain select miter: the priority-mask + masked-OR trees
  // are compared every cycle against an independent ascending first-hit
  // scan (the form they replaced) — the selected index, the any flags,
  // the ldbuf meta readout and the merged forward word must all agree.
  // multi/pfwd count the non-vacuous cases: >=2 simultaneously eligible
  // slots, and a published slot whose forward overlay covers some but
  // not all bytes.
  logic [LD_IDX_W-1:0]       ref_pub_idx, ref_drn_idx;
  logic                      ref_pub_any, ref_drn_any;
  logic [G6LCCfg.XLEN-1:0]   ref_pub_word;
  always_comb begin
    ref_pub_idx = '0;
    ref_pub_any = 1'b0;
    for (int unsigned i = 0; i < NLD; i++) begin
      if (!ref_pub_any && pub_ok[i]) begin
        ref_pub_any = 1'b1;
        ref_pub_idx = LD_IDX_W'(i);
      end
    end
    ref_drn_idx = '0;
    ref_drn_any = 1'b0;
    for (int unsigned i = 0; i < NLD; i++) begin
      if (!ref_drn_any && drn_ok[i]) begin
        ref_drn_any = 1'b1;
        ref_drn_idx = LD_IDX_W'(i);
      end
    end
    for (int unsigned b = 0; b < G6LCCfg.XLEN / 8; b++) begin
      ref_pub_word[b*8 +: 8] =
          (fwd_possible_q[ref_pub_idx] && fwd_be_q[ref_pub_idx][b])
              ? fwd_data_q[ref_pub_idx][b*8 +: 8]
              : rdata_q[ref_pub_idx][b*8 +: 8];
    end
  end
  int unsigned pub_tree_checked_n = 0;
  int unsigned pub_tree_multi_n   = 0;
  int unsigned pub_tree_pfwd_n    = 0;
  always_ff @(posedge clk_i) begin
    if (rst_ni) begin
      pub_tree_checked_n <= pub_tree_checked_n + 1;
      if ($countones(pub_ok) > 1)
        pub_tree_multi_n <= pub_tree_multi_n + 1;
      if (pub_any && fwd_possible_q[pub_idx_w] &&
          (fwd_be_q[pub_idx_w] != '0) && (fwd_be_q[pub_idx_w] != '1))
        pub_tree_pfwd_n <= pub_tree_pfwd_n + 1;
      g6lc_pub_oh1 : assert ($onehot(pub_select_oh))
        else $error("load_unit: pub_select_oh not onehot: %b", pub_select_oh);
      g6lc_pub_tree_eq : assert (
          pub_any === ref_pub_any && pub_idx_w === ref_pub_idx &&
          drn_any === ref_drn_any && drn_idx_w === ref_drn_idx &&
          ldbuf_rdata === ldbuf_q[ref_pub_idx] &&
          fwd_merged_data === ref_pub_word)
        else $error("load_unit: pub tree diverged from first-hit scan (pub %b/%b idx %0d/%0d drn %b/%b idx %0d/%0d)",
                    pub_any, ref_pub_any, pub_idx_w, ref_pub_idx,
                    drn_any, ref_drn_any, drn_idx_w, ref_drn_idx);
    end
  end
  // F15: a slot popped by the data publish arm is the slot presented —
  // the FSM-head completion arms may never steal a popped slot's port
  // slot. lu_f15_collide_n counts the collision cycles the gate
  // actually arbitrates (evidence, not a correctness condition).
  // r129-deep: the antecedent is a_data, not ldbuf_r && pub_fire. ldbuf_r
  // also rises on the a_drn drain pop (a dead slot freed while an
  // unrelated pending exception publishes, a_pend=1 & drn_any=1 &
  // pub_any=1); that pop legitimately presents pend_q[0].tid, not the
  // drained slot's tid, so the broad form false-fires (rindex=5 tid=12
  // vs presented tid_o=15 at cycle 375,989,307). a_data is exactly the
  // data-publish pop the property documents.
  lu_pop_is_presented :
  assert property (@(posedge clk_i) disable iff (~rst_ni)
      a_data |->
          (valid_o && (trans_id_o == ldbuf_q[ldbuf_rindex].trans_id)))
    else $error("load_unit F15: data-publish pop not presented (rindex=%0d tid=%0d tid_o=%0d valid=%b head=%b%b%b pend=%b drn=%b pubidx=%0d drnidx=%0d)",
                ldbuf_rindex, ldbuf_q[ldbuf_rindex].trans_id, trans_id_o,
                valid_o, head_pub_wt, head_pub_spec, head_pub_fwd,
                a_pend, a_drn, pub_idx_w, drn_idx_w);
  int unsigned lu_f15_collide_n = 0;
  always_ff @(posedge clk_i) begin
    if (rst_ni && pub_any && head_pub)
      lu_f15_collide_n <= lu_f15_collide_n + 1;
  end
  // F15b: the superset obligation — a real forward completion is always
  // inside the shallow predicate.
  lu_fwd_superset :
  assert property (@(posedge clk_i) disable iff (~rst_ni)
      st_fwd_done |-> head_pub_fwd)
    else $error("load_unit F15b: st_fwd_done outside head_pub_fwd (state=%b covers=%b checked=%b rvalid=%b)",
                state_q, st_fwd_covers, ld_checked_head,
                req_port_i.data_rvalid);

  // r76 L5 onehot: the old 7-arm last-writer-wins chain kept verbatim
  // as ref_*; the masked-OR form must match it every cycle. The
  // pend/expub slot arms are provably exclusive with a_head (the state
  // gates in ex_pend_sel/ex_pub exclude exactly the states the head
  // arms fire in) — asserted directly.
  logic                      ref_valid, ref_ex_valid, ref_r;
  logic [G6LCCfg.TRANS_ID_BITS-1:0] ref_tid;
  ldbuf_id_t                 ref_rindex, ref_retire;
  always_comb begin : ref_l5_chain
    ref_valid   = 1'b0;
    ref_ex_valid = 1'b0;
    ref_tid     = ldbuf_q[0].trans_id;
    ref_r       = 1'b0;
    ref_rindex  = '0;
    ref_retire  = '0;
`ifdef G6LC_MUT_LSU_EXPEND
    if (pub_fire) begin
      ref_retire = ldbuf_id_t'(pub_idx_w); ref_valid = 1'b1;
      ref_tid = pub_ptree[1].meta.trans_id; ref_r = 1'b1;
      ref_rindex = ref_retire;
    end else if (ex_pub) begin
      ref_tid = ldbuf_q[rresp_idx].trans_id; ref_valid = 1'b1;
      ref_ex_valid = 1'b1; ref_r = 1'b1; ref_rindex = rresp_idx;
    end
`else
    if (ex_pend_sel) begin
      ref_tid = pend_q[0].tid; ref_valid = 1'b1; ref_ex_valid = 1'b1;
    end else if (ex_pub) begin
      ref_tid = ldbuf_q[rresp_idx].trans_id; ref_valid = 1'b1;
      ref_ex_valid = 1'b1; ref_r = 1'b1; ref_rindex = rresp_idx;
    end else if (pub_fire) begin
      ref_retire = ldbuf_id_t'(pub_idx_w); ref_valid = 1'b1;
      ref_tid = pub_ptree[1].meta.trans_id; ref_r = 1'b1;
      ref_rindex = ref_retire;
    end
`endif
    if (!ref_r && drn_any) begin
      ref_r = 1'b1; ref_rindex = ldbuf_id_t'(drn_idx_w);
    end
    if (head_pub_wt) begin
      ref_tid = lsu_ctrl_i.trans_id; ref_valid = 1'b1;
      ref_ex_valid = 1'b1;
    end
    if (head_pub_spec) begin
      ref_tid = lsu_ctrl_i.trans_id; ref_valid = 1'b1;
      ref_ex_valid = 1'b0;
    end
    if (st_fwd_done) begin
      ref_tid = lsu_ctrl_i.trans_id; ref_valid = 1'b1;
      ref_ex_valid = 1'b0;
    end
  end
  int unsigned lu_l5_oh_n = 0;
  lu_l5_onehot_eq :
  assert property (@(posedge clk_i) disable iff (~rst_ni)
      (!LU_EXPEND) |->
      ({valid_o, ex_o.valid, trans_id_o, ldbuf_r, ldbuf_rindex,
        retire_idx} ===
       {ref_valid, ref_ex_valid, ref_tid, ref_r, ref_rindex, ref_retire}))
    else $error("load_unit L5 onehot: arms %b != ref %b (arms=%b)",
                {valid_o, ex_o.valid, trans_id_o, ldbuf_r, ldbuf_rindex,
                 retire_idx},
                {ref_valid, ref_ex_valid, ref_tid, ref_r, ref_rindex,
                 ref_retire},
                {a_pend, a_expub, a_data, a_drn, a_head});
  // r84 LU_EXPEND contract: under LoadExPubStages==2 every same-cycle
  // exception kill pushes the pending record (the deferred arm already
  // covers it; the explicit arm documents the mapping) and the record
  // presents via a_pend — the ref chain's ex_pub arm maps to the push,
  // not the presentation, so lu_l5_onehot_eq gates itself off.
  lu_exp_push :
  assert property (@(posedge clk_i) disable iff (~rst_ni)
      (LU_EXPEND && ex_pub) |-> ex_pend_set)
    else $error("load_unit LU_EXPEND: ex_pub without a pending-record push");
  int unsigned lu_exp_push_n = 0, lu_exp_pres_n = 0;
  always_ff @(posedge clk_i) begin
    if (rst_ni) begin
      if (LU_EXPEND && ex_pub)
        lu_exp_push_n <= lu_exp_push_n + 1;
      if (LU_EXPEND && a_pend)
        lu_exp_pres_n <= lu_exp_pres_n + 1;
    end
  end
  lu_l5_arm_exclusive :
  assert property (@(posedge clk_i) disable iff (~rst_ni)
      $onehot0({a_pend | a_expub, a_head}))
    else $error("load_unit L5 onehot: slot arm coincides with head");
  always_ff @(posedge clk_i) begin
    if (rst_ni)
      lu_l5_oh_n <= lu_l5_oh_n + 1;
  end
  // r76 B1 countercase: the LoadPubStages==2 registered publish record
  // (L5a select + L5b present) measured 47.0 FO4 vs the ==1 arm's 42.0
  // on analyze-r76-lu-deep (limiter the pre-existing :1053 FSM path —
  // in-stage L5 fell to 36.1 but the module max rose). Reverted to the
  // ==1-only publish; the config field remains declared for a retry.
  // r45: the direct pa_capture_state decode must equal the composed form
  // valid_i && translation_req_o && dtlb_hit_i every cycle — the
  // absorption identity the rewrite is proved by, checked on the live
  // inputs (tr_idle_ok / accept_req_w / cancelled_request stay live).
  always_ff @(posedge clk_i) begin
    if (rst_ni) begin
      g6lc_pa_now_eq : assert (load_pa_now_v ===
                               (valid_i && translation_req_o && dtlb_hit_i))
        else $error("load_unit: load_pa_now_v diverged from translation_req_o decode");
    end
  end
  // r48: free-running data-capture equivalence — the shadow replays the
  // pre-r48 load_pa_now_v-gated capture; whenever the held key is live it
  // must bit-match the register the cheap qualifier actually wrote.
  logic [G6LCCfg.PLEN-1:0] shadow_pa_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni)
      shadow_pa_q <= '0;
    else if (load_pa_now_v)
      shadow_pa_q <= load_pa_now;
  end
  always_ff @(posedge clk_i) begin
    if (rst_ni) begin
      g6lc_pa_shadow_eq : assert (!load_pa_v_q || (load_pa_q === shadow_pa_q))
        else $error("load_unit: free-running load_pa_q diverged from capture shadow");
    end
  end
  final begin
    if ($test$plusargs("equiv_report"))
      $display("[equiv] load_unit pub_tree: checked=%0d multi=%0d pfwd=%0d",
               pub_tree_checked_n, pub_tree_multi_n, pub_tree_pfwd_n);
    $display("[equiv] load_unit F15 head_pub&pub_any: n=%0d",
             lu_f15_collide_n);
    $display("[equiv] load_unit L5 onehot: checked=%0d", lu_l5_oh_n);
    if (LU_EXPEND)
      $display("[equiv] load_unit expend: pushed=%0d presented=%0d",
               lu_exp_push_n, lu_exp_pres_n);
  end
  //pragma translate_on

  // svt-stage: end L4
  // svt-stage: class L2 value
  // svt-stage: class L3 value
  // svt-stage: class L4 value
  // svt-stage: class L5 value

  //pragma translate_off
  // hyp8: verbatim pre-onehot load_control as the equivalence reference. The
  // encoded next-state rf_state_d must equal the one-hot state_d's encoding
  // every cycle; sideband outputs must match bit-for-bit.
  function automatic logic [3:0] lu_oh2enc(input logic [9:0] oh);
    lu_oh2enc = '0;
    for (int i = 0; i < 10; i++) if (oh[i]) lu_oh2enc |= 4'(i);
  endfunction
  logic [3:0] rf_state_q, rf_state_d;
  logic rf_translation_req_o, rf_pop_ld_o, rf_lu_replay_o, rf_st_fwd_done;
  dcache_req_i_t rf_req_port_o;

  always_comb begin : load_control_dec
    rf_state_q = lu_oh2enc(state_q);
  end
  always_comb begin : load_control_ref
    automatic logic accept_req;

    // default assignments
    rf_state_d              = rf_state_q;
    rf_translation_req_o    = 1'b0;
    rf_req_port_o.data_req  = 1'b0;
    // tag control
    rf_req_port_o.kill_req  = 1'b0;
    rf_req_port_o.tag_valid = 1'b0;
    rf_req_port_o.data_be   = lsu_ctrl_i.be;
    rf_req_port_o.data_size = extract_transfer_size(lsu_ctrl_i.operation);
    rf_req_port_o.data_prot = G6LCCfg.StoramicCheckpointEn ? lsu_ctrl_i.data_prot : 3'b000;
    rf_pop_ld_o             = 1'b0;
    rf_lu_replay_o          = 1'b0;
    rf_st_fwd_done          = 1'b0;

    // In 4'(LU_B_IDLE) and 4'(LU_B_SEND_TAG) states, this unit can accept a new load request
    // when the load buffer is not full or if there is a response and the
    // load buffer is in fall-through mode
    accept_req           = valid_i && !ldbuf_full;

    case (rf_state_q)
      4'(LU_B_IDLE): begin
        if (accept_req) begin
          // start the translation process even though we do not know if the addresses match this should ease timing
          // don't start the translation for speculative loads that miss on tlb
          rf_translation_req_o = (!G6LCCfg.SpeculativeSb || LU_TLB_STAGED || dtlb_hit_i || !spec_ld);
          // check if load is speculative and non idempotent, if it is then stall and wait for branch result
          if (!G6LCCfg.SpeculativeSb || !spec_ld || (dtlb_hit_i && !paddr_ni)) begin
            // R3a: if STQ can fully satisfy this load, complete from forward
            // (no D$ request). Closes stack *nextoffset RAW without waiting for
            // STQ drain + wbuffer. Partial coverage still waits in 4'(LU_B_WAIT_PAGE_OFFSET).
            // R3a cont.4/5: wait until STQ + D$ wbuffer empty (unless forward).
            if (st_pipeline_busy) begin
              rf_state_d = 4'(LU_B_WAIT_PAGE_OFFSET); // hyp8: literal FSM target (svt balance-mux arm restored)
            end else if (page_offset_matches_i && st_fwd_covers && !req_port_i.data_rvalid &&
                         ld_checked_head) begin // hyp8: publish only verdict-final
              rf_state_d = 4'(LU_B_IDLE); // hyp8: literal FSM target (svt balance-mux arm restored)
              rf_pop_ld_o    = 1'b1;
              rf_st_fwd_done = 1'b1;
              // hyp8: a covered load whose verdict is not yet final waits
              // (forward data would otherwise be consumed unchecked); a
              // non-matching or unchecked-covered load still issues to D$.
            end else if (!page_offset_matches_i &&
                         !(st_fwd_covers && !ld_checked_head)) begin
              // make a load request to memory
              rf_req_port_o.data_req = 1'b1;
              // we got no data grant so wait for the grant before sending the tag
              if (!req_port_i.data_gnt) begin
                rf_state_d = 4'(LU_B_WAIT_GNT); // hyp8: literal FSM target (svt balance-mux arm restored)
              end else begin
                if (G6LCCfg.MmuPresent && !dtlb_hit_i) begin
                  rf_state_d = 4'(LU_B_ABORT_TRANSACTION); // hyp8: literal FSM target (svt balance-mux arm restored)
                end else begin
                  if (!stall_ni) begin
                    // we got a grant and a hit on the DTLB so we can send the tag in the next cycle
                    rf_state_d = 4'(LU_B_SEND_TAG); // hyp8: literal FSM target (svt balance-mux arm restored)
                    rf_pop_ld_o = 1'b1;
                    // translation valid but this is to NC and the WB is not yet empty.
                  end else if (G6LCCfg.NonIdemPotenceEn) begin
                    rf_state_d = 4'(LU_B_ABORT_TRANSACTION_NI);
                  end
                end
              end
            end else begin
              // wait for the store buffer to train and the page offset to not match anymore
              // (or until STQ forward fully covers)
              rf_state_d = 4'(LU_B_WAIT_PAGE_OFFSET); // hyp8: literal FSM target (svt balance-mux arm restored)
            end
          end else begin
            // check branch result on the next cycle
            rf_state_d = 4'(LU_B_WAIT_SPEC_LOAD); // hyp8: literal FSM target (svt balance-mux arm restored)
          end
        end
      end

      // wait here for the page offset to not match anymore
      4'(LU_B_WAIT_PAGE_OFFSET): begin
        // R3a: complete from STQ forward when bytes are fully covered
        // T39/T44: a covered load WAITS while the result port carries a D$
        // response (data_rvalid); it never falls through to the "re-issue to
        // D$" branch below. Pre-fix, st_pipeline_busy is 0 whenever the
        // forward covers, so one cycle of rvalid from an unrelated load sent
        // the covered load to 4'(LU_B_WAIT_GNT) and it read the line the store had not
        // reached yet (HPDCACHE: insert_header's `ld s8,56(s1)` 29 cycles
        // after its `sd`, the 2-hart server1 oops; the single-hart exec oops).
`ifdef G6LC_MUT_LU_FWD_RVALID_FALLTHROUGH
        if (st_fwd_covers && !req_port_i.data_rvalid &&
            ld_checked_head) begin   // review mutation: the pre-fix shape (+ hyp8 checked gate)
          rf_state_d     = 4'(LU_B_IDLE);
          rf_pop_ld_o    = 1'b1;
          rf_st_fwd_done = 1'b1;
`else
        if (st_fwd_covers && ld_checked_head) begin // hyp8: hold until verdict-final
          if (!req_port_i.data_rvalid) begin
            rf_state_d     = 4'(LU_B_IDLE);
            rf_pop_ld_o    = 1'b1;
            rf_st_fwd_done = 1'b1;
          end
`endif
        end else if (st_pipeline_busy && lu_replay_fire) begin
          // T33: the only store in the way is speculative and has not left in
          // WPO_REPLAY_AFTER cycles -- it is waiting on retirement, possibly on
          // an older load queued behind this one. Hand this load back: the
          // scoreboard cancels it and refetches from its PC at commit, by which
          // time the store has committed. Linux sched_clock_noinstr deadlock.
          rf_state_d     = 4'(LU_B_IDLE);
          rf_pop_ld_o    = 1'b1;
          rf_lu_replay_o = 1'b1;
        end else if (st_pipeline_busy) begin
          // hold until STQ + D$ wbuffer drain
          rf_state_d = 4'(LU_B_WAIT_PAGE_OFFSET);
        end else begin
          // No in-flight stores (or sticky match only): re-issue to D$
          rf_state_d = 4'(LU_B_WAIT_GNT);
        end
      end

      4'(LU_B_WAIT_SPEC_LOAD): begin
        if (LU_TLB_STAGED && accept_req) rf_translation_req_o = 1'b1;
        // if we have a misspredicted speculative load
        if (G6LCCfg.SpeculativeSb && lsu_ctrl_i.is_speculative_load_miss) begin
          // pop load - but only if we are not getting an rvalid in here - otherwise we will over-write an incoming transaction
          if (!req_port_i.data_rvalid) begin
            rf_state_d  = 4'(LU_B_IDLE);
            rf_pop_ld_o = 1'b1;
          end
        end else if (wsl_replay_fire && spec_ld &&
                     !req_port_i.data_rvalid) begin
          rf_state_d     = 4'(LU_B_IDLE);
          rf_pop_ld_o    = 1'b1;
          rf_lu_replay_o = 1'b1;
          // if we have a correct prediction this is now a regular load
        end else begin
          rf_state_d = 4'(LU_B_IDLE);
        end
      end

      4'(LU_B_WAIT_GNT): begin
        // keep the translation request up
        rf_translation_req_o   = 1'b1;
        // keep the request up
        rf_req_port_o.data_req = 1'b1;
        // we finally got a data grant
        if (req_port_i.data_gnt) begin
          // so we send the tag in the next cycle
          if (G6LCCfg.MmuPresent && !dtlb_hit_i) begin
            rf_state_d = 4'(LU_B_ABORT_TRANSACTION); // hyp8: literal FSM target (svt balance-mux arm restored)
          end else begin
            if (!stall_ni) begin
              // we got a grant and a hit on the DTLB so we can send the tag in the next cycle
              rf_state_d = 4'(LU_B_SEND_TAG); // hyp8: literal FSM target (svt balance-mux arm restored)
              rf_pop_ld_o = 1'b1;
              // translation valid but this is to NC and the WB is not yet empty.
            end else if (G6LCCfg.NonIdemPotenceEn) begin
              rf_state_d = 4'(LU_B_ABORT_TRANSACTION_NI);
            end
          end

        end
        // otherwise we keep waiting on our grant
      end
      // we know for sure that the tag we want to send is valid
      4'(LU_B_SEND_TAG): begin
        rf_req_port_o.tag_valid = 1'b1;
        rf_state_d = 4'(LU_B_IDLE);

        if (accept_req) begin
          // start the translation process even though we do not know if the addresses match this should ease timing
          // don't start the translation for speculative loads that miss on tlb
          rf_translation_req_o = (!G6LCCfg.SpeculativeSb || LU_TLB_STAGED || dtlb_hit_i || !spec_ld);
          // check if load is speculative and non idempotent, if it is then stall and wait for branch result
          if (!G6LCCfg.SpeculativeSb || !spec_ld || (dtlb_hit_i && !paddr_ni)) begin
            // check if the page offset matches with a store, if it does stall and wait
            // R3a: STQ forward path (mirror 4'(LU_B_IDLE))
            if (st_pipeline_busy) begin
              rf_state_d = 4'(LU_B_WAIT_PAGE_OFFSET); // hyp8: literal FSM target (svt balance-mux arm restored)
            end else if (page_offset_matches_i && st_fwd_covers && !req_port_i.data_rvalid &&
                         ld_checked_head) begin // hyp8: publish only verdict-final
              rf_state_d = 4'(LU_B_IDLE); // hyp8: literal FSM target (svt balance-mux arm restored)
              rf_pop_ld_o    = 1'b1;
              rf_st_fwd_done = 1'b1;
              // hyp8: a covered load whose verdict is not yet final waits
              // (forward data would otherwise be consumed unchecked); a
              // non-matching or unchecked-covered load still issues to D$.
            end else if (!page_offset_matches_i &&
                         !(st_fwd_covers && !ld_checked_head)) begin
              // make a load request to memory
              rf_req_port_o.data_req = 1'b1;
              // we got no data grant so wait for the grant before sending the tag
              if (!req_port_i.data_gnt) begin
                rf_state_d = 4'(LU_B_WAIT_GNT); // hyp8: literal FSM target (svt balance-mux arm restored)
              end else begin
                // we got a grant so we can send the tag in the next cycle
                if (G6LCCfg.MmuPresent && !dtlb_hit_i) begin
                  rf_state_d = 4'(LU_B_ABORT_TRANSACTION); // hyp8: literal FSM target (svt balance-mux arm restored)
                end else begin
                  if (!stall_ni) begin
                    // we got a grant and a hit on the DTLB so we can send the tag in the next cycle
                    rf_state_d = 4'(LU_B_SEND_TAG); // hyp8: literal FSM target (svt balance-mux arm restored)
                    rf_pop_ld_o = 1'b1;
                    // translation valid but this is to NC and the WB is not yet empty.
                  end else if (G6LCCfg.NonIdemPotenceEn) begin
                    rf_state_d = 4'(LU_B_ABORT_TRANSACTION_NI);
                  end
                end
              end
            end else begin
              // wait for the store buffer to train and the page offset to not match anymore
              rf_state_d = 4'(LU_B_WAIT_PAGE_OFFSET); // hyp8: literal FSM target (svt balance-mux arm restored)
            end
          end else begin
            // check branch result on the next cycle
            rf_state_d = 4'(LU_B_WAIT_SPEC_LOAD); // hyp8: literal FSM target (svt balance-mux arm restored)
          end
        end
        // ----------
        // Exception
        // ----------
        // N1d: ex_i (g6lc_mmu_exception) is shared between LSU requesters.
        // A registered-path exception (misaligned, permission, PMP) at
        // 4'(LU_B_SEND_TAG) is this load's own fault and kills the tag as upstream did.
        // A PTW-broadcast exception (ex_ptw_i) belongs to a different walk —
        // this load already resolved its translation — so it must not kill a
        // surviving load's tag; that would drop it silently: no result, no
        // phys_valid, no cancel — phys_pending then masks the commit head
        // forever. Flush/cancel still kill: the entry is being squashed.
`ifdef G6LC_MUT_LSU_EXKILL
        // MUTANT: unconditional kill on any shared exception (drops live loads)
        if (ex_i.valid) begin
          rf_req_port_o.kill_req = 1'b1;
        end
`else
        if (ex_i.valid && (!ex_ptw_i || flush_i ||
                           cancelled_mask_i[ldbuf_q[ldbuf_last_id_q].trans_id])) begin
          rf_req_port_o.kill_req = 1'b1;
        end
`endif
      end

      4'(LU_B_WAIT_FLUSH): begin
        // the D$ arbiter will take care of presenting this to the memory only in case we
        // have an outstanding request
        rf_req_port_o.kill_req = 1'b1;
        rf_req_port_o.tag_valid = 1'b1;
        // we've killed the current request so we can go back to idle
        rf_state_d = 4'(LU_B_IDLE);
      end

      default: begin
        // abort the previous request - free the D$ arbiter
        // we are here because of a TLB miss, we need to abort the current request and give way for the
        // PTW walker to satisfy the TLB miss
        if (rf_state_q == 4'(LU_B_ABORT_TRANSACTION) && G6LCCfg.MmuPresent) begin
          if (LU_TLB_STAGED) rf_translation_req_o = 1'b1;  // r127: held under the staged TLB
          rf_req_port_o.kill_req = 1'b1;
          rf_req_port_o.tag_valid = 1'b1;
          // wait until the WB is empty
          rf_state_d = 4'(LU_B_WAIT_TRANSLATION);
        end else if (rf_state_q == 4'(LU_B_ABORT_TRANSACTION_NI) && G6LCCfg.NonIdemPotenceEn) begin
          rf_req_port_o.kill_req = 1'b1;
          rf_req_port_o.tag_valid = 1'b1;
          // re-do the request
          rf_state_d = 4'(LU_B_WAIT_WB_EMPTY);
        end else if (rf_state_q == 4'(LU_B_WAIT_WB_EMPTY) && G6LCCfg.NonIdemPotenceEn && ni_yield) begin
          // rfix131a-08: hand back a non-idempotent load that is not the commit head
          if (!req_port_i.data_rvalid) begin
            rf_state_d     = 4'(LU_B_IDLE);
            rf_pop_ld_o    = 1'b1;
            rf_lu_replay_o = 1'b1;
          end
        end else if (rf_state_q == 4'(LU_B_WAIT_WB_EMPTY) && G6LCCfg.NonIdemPotenceEn && dcache_wbuffer_not_ni_i) begin
          // Wait until the write-back buffer is empty in the data cache.
          // the write buffer is empty, so let's go and re-do the translation.
          rf_state_d = 4'(LU_B_WAIT_TRANSLATION);
        end else if(rf_state_q == 4'(LU_B_WAIT_TRANSLATION) && (G6LCCfg.MmuPresent || G6LCCfg.NonIdemPotenceEn)) begin
          rf_translation_req_o = 1'b1;
          // we've got a hit and we can continue with the request process
          if (dtlb_hit_i) rf_state_d = 4'(LU_B_WAIT_GNT);

          // we got an exception
          if (ex_i.valid) begin
            // the next state will be the idle state
            rf_state_d  = 4'(LU_B_IDLE);
            // pop load - but only if we are not getting an rvalid in here - otherwise we will over-write an incoming transaction
            rf_pop_ld_o = ~req_port_i.data_rvalid;
          end
        end else begin
          rf_state_d = 4'(LU_B_IDLE);
        end
      end
    endcase

    if (cancelled_request) begin
      rf_req_port_o.data_req = 1'b0;
      rf_translation_req_o = 1'b0;
      rf_st_fwd_done = 1'b0;
      rf_pop_ld_o = 1'b1;
      rf_state_d = 4'(LU_B_IDLE);
    end

    // if we just flushed and the queue is not empty or we are getting an rvalid this cycle wait in an extra stage
    if (flush_i) begin
      rf_state_d = 4'(LU_B_WAIT_FLUSH);
    end
  end
  assert property (@(posedge clk_i) disable iff (!rst_ni) $onehot(state_q))
    else $fatal(1, "load_unit hyp8 one-hot FSM: state_q not one-hot");
  assert property (@(posedge clk_i) disable iff (!rst_ni) state_d == (10'(1) << rf_state_d))
    else $fatal(1, "load_unit hyp8 one-hot FSM next-state mismatch");
  assert property (@(posedge clk_i) disable iff (!rst_ni) rf_translation_req_o == translation_req_o)
    else $fatal(1, "load_unit hyp8 translation_req_o mismatch");
  // req_port_o is partly continuous-assign (data_we/data_wdata/cbo_op/
  // address_*/data_id/data_wuser at the module level) — the reference comb
  // only covers the FSM-owned fields, so the compare is field-scoped.
  assert property (@(posedge clk_i) disable iff (!rst_ni)
                   rf_req_port_o.data_req  == req_port_o.data_req  &&
                   rf_req_port_o.kill_req  == req_port_o.kill_req  &&
                   rf_req_port_o.tag_valid == req_port_o.tag_valid &&
                   rf_req_port_o.data_be   == req_port_o.data_be   &&
                   rf_req_port_o.data_size == req_port_o.data_size)
    else $fatal(1, "load_unit hyp8 req_port_o mismatch");
  assert property (@(posedge clk_i) disable iff (!rst_ni) rf_pop_ld_o == pop_ld_o)
    else $fatal(1, "load_unit hyp8 pop_ld_o mismatch");
  assert property (@(posedge clk_i) disable iff (!rst_ni) rf_lu_replay_o == lu_replay_o)
    else $fatal(1, "load_unit hyp8 lu_replay_o mismatch");
  assert property (@(posedge clk_i) disable iff (!rst_ni) rf_st_fwd_done == st_fwd_done)
    else $fatal(1, "load_unit hyp8 st_fwd_done mismatch");
  //pragma translate_on

//pragma translate_off
  // +ld_state: load-FSM gate-term probe (diagnostic only). One line each
  // time the union of the accept/issue/hold terms moves — a parked load
  // leaves its holding term readable as the last line (the r6-diag wedge
  // needed every gate verbatim, not an inferred state).
  // Window: +trace_from=<c>/+trace_to=<c> (default 0..3000).
  // +smt_flow_trace or +ld_state additionally enables:
  //   [ldfsm]  every state_q transition, printed whether or not valid_i is
  //            set — an input whose queue entry vanished mid-transaction
  //            must not silence the FSM record.
  //   [ldport] per-cycle dcache load-port handshake (req/gnt/tag/kill/rvalid).
  // Each windowed line is $fflush'd so an unhandled $error/$stop cannot
  // strand the last cycles in the C stdio buffer.
  bit ld_state_tr;
  bit ld_diag_tr;
  int unsigned ld_state_cyc = 0;
  int unsigned ld_tr_lo, ld_tr_hi;
  logic [49+G6LCCfg.TRANS_ID_BITS:0] ld_sig, ld_sig_q = '0;
  logic [9:0] ld_fsm_q = '0;
  initial begin
    ld_state_tr = $test$plusargs("ld_state");
    ld_diag_tr  = $test$plusargs("smt_flow_trace");
    ld_tr_lo = 0;
    ld_tr_hi = 3000;
    void'($value$plusargs("trace_from=%d", ld_tr_lo));
    void'($value$plusargs("trace_to=%d", ld_tr_hi));
  end

  assign ld_sig = {
      state_q,                                            // 10
      valid_i, accept_req_w, ldbuf_full,                  // 3
      req_port_o.data_req, req_port_i.data_gnt,
      req_port_i.data_rvalid,                             // 3
      req_port_o.kill_req, req_port_o.tag_valid, pop_ld_o,// 3
      page_offset_matches_i, page_offset_spec_only_i,
      st_pipeline_busy,                                   // 3
      st_fwd_covers, store_buffer_empty_i,
      dcache_wbuffer_empty_i,                             // 3
      spec_issue_ok, lu_issue_now, cancelled_request,     // 3
      translation_req_o, dtlb_hit_i, ex_i.valid, flush_i, // 4
      lu_replay_o,                                        // 1
      wpo_cnt_q,                                          // 8
      ldbuf_valid_q,                                      // 8
      load_pa_v_q,                                        // 1
      lsu_ctrl_i.trans_id                                 // TRANS_ID_BITS
  };

  always @(posedge clk_i) begin
    if (!rst_ni) begin
      ld_state_cyc = 0;
      ld_sig_q = '0;
      ld_fsm_q = '0;
    end else begin
      ld_state_cyc++;
      if (ld_state_tr && (ld_state_cyc >= ld_tr_lo) &&
          (ld_state_cyc <= ld_tr_hi) && (ld_sig != ld_sig_q)) begin
        $display("[ldst] c=%0d st=%b v=%b acc=%b lbf=%b ldb=%b dreq=%b gnt=%b rvld=%b kill=%b tv=%b pop=%b pom=%b poso=%b stb=%b fwd=%b sbe=%b wbe=%b spok=%b isn=%b cnc=%b treq=%b dtlb=%b exv=%b fls=%b rpl=%b wpo=%0d pav=%b tid=%0d va=%x pa=%x",
                 ld_state_cyc, state_q, valid_i, accept_req_w, ldbuf_full,
                 ldbuf_valid_q, req_port_o.data_req, req_port_i.data_gnt,
                 req_port_i.data_rvalid, req_port_o.kill_req,
                 req_port_o.tag_valid, pop_ld_o, page_offset_matches_i,
                 page_offset_spec_only_i, st_pipeline_busy, st_fwd_covers,
                 store_buffer_empty_i, dcache_wbuffer_empty_i, spec_issue_ok,
                 lu_issue_now, cancelled_request, translation_req_o,
                 dtlb_hit_i, ex_i.valid, flush_i, lu_replay_o, wpo_cnt_q,
                 load_pa_v_q, lsu_ctrl_i.trans_id, lsu_ctrl_i.vaddr,
                 load_pa_q);
        $fflush;
      end
      ld_sig_q = ld_sig;
      if ((ld_state_tr || ld_diag_tr) && (ld_state_cyc >= ld_tr_lo) &&
          (ld_state_cyc <= ld_tr_hi)) begin
        if (state_q != ld_fsm_q) begin
          $display("[ldfsm] c=%0d st=%b->%b tid=%0d slm=%b dreq=%b gnt=%b rvld=%b kill=%b tv=%b exv=%b exptw=%b cnc=%b cmask=%b pop=%b fls=%b",
                   ld_state_cyc, ld_fsm_q, state_q, lsu_ctrl_i.trans_id,
                   lsu_ctrl_i.is_speculative_load_miss,
                   req_port_o.data_req, req_port_i.data_gnt,
                   req_port_i.data_rvalid, req_port_o.kill_req,
                   req_port_o.tag_valid, ex_i.valid, ex_ptw_i,
                   cancelled_request,
                   cancelled_mask_i[lsu_ctrl_i.trans_id], pop_ld_o,
                   flush_i);
          $fflush;
        end
        $display("[ldport] c=%0d dreq=%b gnt=%b tv=%b kill=%b rvld=%b did=%0d rid=%0d",
                 ld_state_cyc, req_port_o.data_req, req_port_i.data_gnt,
                 req_port_o.tag_valid, req_port_o.kill_req,
                 req_port_i.data_rvalid, req_port_o.data_id,
                 req_port_i.data_rid);
        $fflush;
      end
      ld_fsm_q = state_q;
    end
  end
//pragma translate_on

  // G6LC-DBG impossible-read probe: record each load slot's request vaddr at
  // grant (ldbuf_w) so the D$ response captured into rdata_q[rresp_idx] can be
  // correlated to the exact address it claims to serve. Consumed only by the
  // translate_off dump below; no functional effect.
  logic [G6LCCfg.XLEN-1:0] probe_vaddr_q [G6LCCfg.NrLoadBufEntries];
  always_ff @(posedge clk_i or negedge rst_ni) begin : probe_vaddr_ff
    if (!rst_ni) begin
      for (int unsigned i = 0; i < G6LCCfg.NrLoadBufEntries; i++)
        probe_vaddr_q[i] <= '0;
    end else if (ldbuf_w) begin
      probe_vaddr_q[ldbuf_windex] <= G6LCCfg.XLEN'(lsu_ctrl_i.vaddr);
    end
  end

  // G6LC-DBG: dump per load response + publish to ldprobe_rvfi.txt (CWD of the
  // model). C <time> <vaddr> <tid> <rid> <rdata> is the D$ word captured into
  // the slot; P <time> <tid> <word> is the data publish leaving the LSU.
  // Offline analysis groups captures by vaddr and flags isolated divergent
  // reads, then compares each publish word against its slot's captured rdata.
  // translate_off so it cannot affect synthesis; $fopen failure is non-fatal.
`ifdef VERILATOR
  integer ldp_fd;
  // G6LC-DBG probes are opt-in: each *_rvfi.txt writer is off unless
  // +G6LC_DBG_PROBES (all) or its own +G6LC_DBG_<name> is passed. Unconditional
  // fopen+fdisplay produced ~6.5 GB ldprobe per 2G-cycle boot and, with the
  // other three probes, ~41 GB/run -- enough to fill the remote disk.
  // ($fopen is a system task, not a ternary operand -- gate procedurally.)
  initial begin
    if ($test$plusargs("G6LC_DBG_PROBES") || $test$plusargs("G6LC_DBG_LD"))
      ldp_fd = $fopen("ldprobe_rvfi.txt", "w");
    else
      ldp_fd = -1;
  end
  always_ff @(posedge clk_i) begin : ldprobe_dump
    if (ldp_fd != -1 && req_port_i.data_rvalid &&
        ldbuf_valid_q[rresp_idx] && !ldbuf_flushed_q[rresp_idx]) begin
      $fdisplay(ldp_fd, "C %0d %h %h %h %h", $time,
                probe_vaddr_q[rresp_idx],
                ldbuf_q[rresp_idx].trans_id,
                req_port_i.data_rid,
                req_port_i.data_rdata);
    end
    if (ldp_fd != -1 && valid_o && !ex_o.valid) begin
      $fdisplay(ldp_fd, "P %0d %h %h", $time, trans_id_o, fwd_merged_data);
    end
    // D <time> <vaddr> <tid> <rid> <new_rdata> <old_rdata>: a SECOND D$
    // response for a slot that already captured one (rpend_q set, not yet
    // popped). Two responses sharing one rid = the stale-binding precondition
    // for the impossible-read; whichever lands last wins rdata_q.
    if (ldp_fd != -1 && req_port_i.data_rvalid &&
        ldbuf_valid_q[rresp_idx] && rpend_q[rresp_idx]) begin
      $fdisplay(ldp_fd, "D %0d %h %h %h %h %h", $time,
                probe_vaddr_q[rresp_idx],
                ldbuf_q[rresp_idx].trans_id,
                req_port_i.data_rid,
                req_port_i.data_rdata,
                rdata_q[rresp_idx]);
    end
  end
`endif

endmodule

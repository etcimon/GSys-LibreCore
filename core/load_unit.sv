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
  import ariane_pkg::*;
#(
    parameter config_pkg::cva6_cfg_t CVA6Cfg = config_pkg::cva6_cfg_empty,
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
    input logic [CVA6Cfg.NR_SB_ENTRIES-1:0] cancelled_mask_i,
    // Load request is valid - LSU_BYPASS
    input logic valid_i,
    // Load request input - LSU_BYPASS
    input lsu_ctrl_t lsu_ctrl_i,
    // Pop the load request from the LSU bypass FIFO - LSU_BYPASS
    output logic pop_ld_o,
    // Load unit result is valid - ISSUE_STAGE
    output logic valid_o,
    // Load transaction ID - ISSUE_STAGE
    output logic [CVA6Cfg.TRANS_ID_BITS-1:0] trans_id_o,
    // Load result - ISSUE_STAGE
    output logic [CVA6Cfg.XLEN-1:0] result_o,
    // Load exception - ISSUE_STAGE
    output exception_t ex_o,
    // Data Endian mode - CSR_REGFILE
    input logic mbe_i,
    // Request address translation - MMU
    output logic translation_req_o,
    // Virtual address - MMU
    output logic [CVA6Cfg.VLEN-1:0] vaddr_o,
    // Transformed trap instruction out - MMU
    output logic [31:0] tinst_o,
    // Instruction is a hyp load store instruction - MMU
    output logic hs_ld_st_inst_o,
    // Hyp load store with execute permissions - MMU
    output logic hlvx_inst_o,
    // Physical address - MMU
    input logic [CVA6Cfg.PLEN-1:0] paddr_i,
    // Excepted which appears before load - MMU
    input exception_t ex_i,
    // ex_i came from the shared PTW-error broadcast rather than this load's
    // own registered translation result - MMU
    input logic ex_ptw_i,
    // Data TLB hit - MMU
    input logic dtlb_hit_i,
    // Physical page number from the DTLB - MMU
    input logic [CVA6Cfg.PPNW-1:0] dtlb_ppn_i,
    // Page offset for address checking - STORE_UNIT
    output logic [11:0] page_offset_o,
    // R3a: full load paddr when DTLB hit - STORE_UNIT / STQ match
    output logic [CVA6Cfg.PLEN-1:0] load_paddr_o,
    output logic                    load_paddr_valid_o,
    // OoO: program-order identity of the querying load. A store may only be
    // observed by a load that follows it in program order; under OoO issue the
    // store buffer can hold younger stores, so an address match is not enough.
    output logic [CVA6Cfg.TRANS_ID_BITS-1:0] load_trans_id_o,
    // T6b: hart of the querying load — the store buffer's speculative
    // forwarding is same-hart only under OoO multi-hart. Constant-0 else.
    output logic [$clog2(CVA6Cfg.NrHarts > 1 ? CVA6Cfg.NrHarts : 2)-1:0] load_hart_o,
    // Indicates if the page offset matches a store unit entry - STORE_UNIT
    input logic page_offset_matches_i,
    // T33: that match is against the speculative STQ only - STORE_UNIT
    input logic page_offset_spec_only_i,
    // T33: give the parked load back to the scoreboard (cancel + commit-time
    // refetch, the LSQ mem_violation path) so an older load can use the unit
    output logic lu_replay_o,
    output logic [CVA6Cfg.TRANS_ID_BITS-1:0] lu_replay_id_o,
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
    input logic [CVA6Cfg.XLEN-1:0]     st_fwd_data_i,
    input logic [(CVA6Cfg.XLEN/8)-1:0] st_fwd_be_i,
    // Transaction ID of the committing instruction - COMMIT_STAGE
    input logic [CVA6Cfg.TRANS_ID_BITS-1:0] commit_tran_id_i,
    // Data cache request out - CACHES
    input dcache_req_o_t req_port_i,
    // Data cache request in - CACHES
    output dcache_req_i_t req_port_o,
    // Presence of non-idempotent operations in the D$ write buffer - CACHES
    input logic dcache_wbuffer_not_ni_i,
    // R3a cont.10: D$ write buffer empty (all committed stores visible in D$)
    input logic dcache_wbuffer_empty_i,
    output logic phys_valid_o,
    output logic [CVA6Cfg.PLEN-1:0] phys_addr_o,
    output logic [CVA6Cfg.TRANS_ID_BITS-1:0] phys_id_o,
    output logic [$clog2(CVA6Cfg.NrHarts > 1 ? CVA6Cfg.NrHarts : 2)-1:0] phys_hart_o,
    output logic [1:0] phys_size_o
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

  enum logic [3:0] {
    IDLE,
    WAIT_GNT,
    SEND_TAG,
    WAIT_PAGE_OFFSET,
    ABORT_TRANSACTION,
    ABORT_TRANSACTION_NI,
    WAIT_TRANSLATION,
    WAIT_FLUSH,
    WAIT_WB_EMPTY,
    WAIT_SPEC_LOAD
  }
      state_d, state_q;

  // in order to decouple the response interface from the request interface,
  // we need a a buffer which can hold all inflight memory load requests
  typedef struct packed {
    logic [CVA6Cfg.TRANS_ID_BITS-1:0]    trans_id;        // scoreboard identifier
    logic [CVA6Cfg.XLEN_ALIGN_BYTES-1:0] address_offset;  // least significant bits of the address
    fu_op                                operation;       // type of load
  } ldbuf_t;


  // to support a throughput of one load per cycle, if the number of entries
  // of the load buffer is 1, implement a fall-through mode. This however
  // adds a combinational path between the request and response interfaces
  // towards the cache.
  localparam logic LDBUF_FALLTHROUGH = (CVA6Cfg.NrLoadBufEntries == 1);
  localparam int unsigned REQ_ID_BITS = CVA6Cfg.NrLoadBufEntries > 1 ? $clog2(
      CVA6Cfg.NrLoadBufEntries
  ) : 1;

  typedef logic [REQ_ID_BITS-1:0] ldbuf_id_t;

  logic [CVA6Cfg.NrLoadBufEntries-1:0] ldbuf_valid_q, ldbuf_valid_d;
  logic [CVA6Cfg.NrLoadBufEntries-1:0] ldbuf_flushed_q, ldbuf_flushed_d;
  ldbuf_t [CVA6Cfg.NrLoadBufEntries-1:0] ldbuf_q;
  logic ldbuf_empty, ldbuf_full;
  ldbuf_id_t ldbuf_free_index;
  logic      ldbuf_w;
  ldbuf_t    ldbuf_wdata;
  ldbuf_id_t ldbuf_windex;
  logic      ldbuf_r;
  ldbuf_t    ldbuf_rdata;
  ldbuf_id_t ldbuf_rindex;
  ldbuf_id_t ldbuf_last_id_q;

  assign ldbuf_full = &ldbuf_valid_q;

  //
  //  buffer of outstanding loads

  //  write in the first available slot
  generate
    if (CVA6Cfg.NrLoadBufEntries > 1) begin : ldbuf_free_index_multi_gen
      lzc #(
          .WIDTH(CVA6Cfg.NrLoadBufEntries),
          .MODE (1'b0)                       // Count leading zeros
      ) lzc_windex_i (
          .in_i   (~ldbuf_valid_q),
          .cnt_o  (ldbuf_free_index),
          .empty_o(ldbuf_empty)
      );
    end else begin : ldbuf_free_index_single_gen
      assign ldbuf_free_index = 1'b0;
    end
  endgenerate

  assign ldbuf_windex = (LDBUF_FALLTHROUGH && ldbuf_r) ? ldbuf_rindex : ldbuf_free_index;

  always_comb begin : ldbuf_comb
    ldbuf_flushed_d = ldbuf_flushed_q;
    ldbuf_valid_d   = ldbuf_valid_q;

    //  Free read entry (in the case of fall-through mode, free the entry
    //  only if there is no pending load)
    if (ldbuf_r && (!LDBUF_FALLTHROUGH || !ldbuf_w)) begin
      ldbuf_valid_d[ldbuf_rindex] = 1'b0;
    end
    //  Track a new outstanding operation in the load buffer
    if (ldbuf_w) begin
      ldbuf_flushed_d[ldbuf_windex] = 1'b0;
      ldbuf_valid_d[ldbuf_windex]   = 1'b1;
    end
    //  In case of flush, raise the flushed flag in all slots, including any
    //  slot just allocated by ldbuf_w in the same cycle.  This branch must
    //  appear after ldbuf_w so that flush_i wins the lexical priority contest
    //  for the newly written slot; if it appeared before, a simultaneous
    //  data_gnt would clear flushed_d[windex] back to 0 and the slot would
    //  survive the flush, later producing a phantom valid_o writeback.
    if (flush_i) begin
      ldbuf_flushed_d = '1;
    end
    // FSE S4: younger-only — flush only cancelled TIDs (keep older loads)
    if (|cancelled_mask_i && !flush_i) begin
      for (int unsigned i = 0; i < CVA6Cfg.NrLoadBufEntries; i++) begin
        if (ldbuf_valid_q[i] && cancelled_mask_i[ldbuf_q[i].trans_id])
          ldbuf_flushed_d[i] = 1'b1;
        // also cancel a same-cycle allocation
        if (ldbuf_w && cancelled_mask_i[ldbuf_wdata.trans_id] &&
            (ldbuf_windex == ldbuf_id_t'(i)))
          ldbuf_flushed_d[i] = 1'b1;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : ldbuf_ff
    if (!rst_ni) begin
      ldbuf_flushed_q <= '0;
      ldbuf_valid_q   <= '0;
      ldbuf_last_id_q <= '0;
      ldbuf_q         <= '0;
    end else begin
      ldbuf_flushed_q <= ldbuf_flushed_d;
      ldbuf_valid_q   <= ldbuf_valid_d;
      if (ldbuf_w) begin
        ldbuf_last_id_q       <= ldbuf_windex;
        ldbuf_q[ldbuf_windex] <= ldbuf_wdata;
      end
    end
  end

  // G6LC-DBG impossible-read probe: record each load slot's request vaddr at
  // grant time so the D$ response (data_rdata) can be correlated to the exact
  // address it claims to serve. Consumed only by the translate_off dump below.
  logic [CVA6Cfg.XLEN-1:0] probe_vaddr_q [CVA6Cfg.NrLoadBufEntries];
  always_ff @(posedge clk_i or negedge rst_ni) begin : probe_vaddr_ff
    if (!rst_ni) begin
      for (int unsigned i = 0; i < CVA6Cfg.NrLoadBufEntries; i++)
        probe_vaddr_q[i] <= '0;
    end else if (ldbuf_w) begin
      probe_vaddr_q[ldbuf_windex] <= CVA6Cfg.XLEN'(lsu_ctrl_i.vaddr);
    end
  end

  // G6LC-DBG: dump (vaddr, trans_id, data_rdata) for every load response to
  // ldprobe_rvfi.txt (CWD of the model). Offline analysis joins this against
  // the RVFI store stream to recover the architecturally-expected value and
  // split D$-wrong-data from scoreboard/writeback crossing. translate_off so
  // it cannot affect synthesis; $fopen failure is non-fatal.
`ifdef VERILATOR
  integer ldp_fd;
  // Opt-in like the hyp-workspace G6LC-DBG probes: +G6LC_DBG_PROBES or
  // +G6LC_DBG_LD, else ldprobe_rvfi.txt is not opened.
  // ($fopen is a system task, not a ternary operand -- gate procedurally.)
  initial begin
    if ($test$plusargs("G6LC_DBG_PROBES") || $test$plusargs("G6LC_DBG_LD"))
      ldp_fd = $fopen("ldprobe_rvfi.txt", "w");
    else
      ldp_fd = -1;
  end
  always_ff @(posedge clk_i) begin : ldprobe_dump
    if (ldp_fd != -1 && req_port_i.data_rvalid &&
        ldbuf_valid_q[ldbuf_rindex] && !ldbuf_flushed_q[ldbuf_rindex]) begin
      $fdisplay(ldp_fd, "%0d %h %h %h", $time,
                probe_vaddr_q[ldbuf_rindex],
                ldbuf_q[ldbuf_rindex].trans_id,
                req_port_i.data_rdata);
    end
  end
`endif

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
  logic [CVA6Cfg.PLEN-1:0] load_pa_q, load_pa_now;
  logic                    load_pa_now_v;
  assign load_pa_now_v = valid_i && translation_req_o && dtlb_hit_i;
  assign load_pa_now   = CVA6Cfg.PLEN'({dtlb_ppn_i, lsu_ctrl_i.vaddr[11:0]});
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      load_pa_v_q <= 1'b0;
      load_pa_q   <= '0;
    end else if (flush_i || !valid_i || pop_ld_o) begin
      load_pa_v_q <= 1'b0;
    end else if (load_pa_now_v) begin
      load_pa_v_q <= 1'b1;
      load_pa_q   <= load_pa_now;
    end
  end
  assign load_paddr_o = load_pa_now_v ? load_pa_now :
                        load_pa_v_q   ? load_pa_q   : CVA6Cfg.PLEN'(lsu_ctrl_i.vaddr);
  assign load_trans_id_o = lsu_ctrl_i.trans_id;
  assign load_hart_o = lsu_ctrl_i.hart;
  // feed-through the virtual address for VA translation
  assign vaddr_o = lsu_ctrl_i.vaddr;
  assign hs_ld_st_inst_o = CVA6Cfg.RVH ? lsu_ctrl_i.hs_ld_st_inst : 1'b0;
  assign hlvx_inst_o = CVA6Cfg.RVH ? lsu_ctrl_i.hlvx_inst : 1'b0;
  // feed-through the transformed instruction for mmu
  assign tinst_o = CVA6Cfg.RVH ? lsu_ctrl_i.tinst : '0;
  // this is a read-only interface so set the write enable to 0
  assign req_port_o.data_we = 1'b0;
  if (CVA6Cfg.StoramicCheckpointEn) begin : gen_data_origin
    assign req_port_o.data_prot = lsu_ctrl_i.data_prot;
  end
  assign req_port_o.data_wdata = '0;
  assign req_port_o.cbo_op = ariane_pkg::CBO_NONE;
  // compose the load buffer write data, control is handled in the FSM
  assign ldbuf_wdata = {
    lsu_ctrl_i.trans_id, lsu_ctrl_i.vaddr[CVA6Cfg.XLEN_ALIGN_BYTES-1:0], lsu_ctrl_i.operation
  };
  // output address
  // we can now output the lower 12 bit as the index to the cache
  assign req_port_o.address_index = lsu_ctrl_i.vaddr[CVA6Cfg.DCACHE_INDEX_WIDTH-1:0];
  // translation from last cycle, again: control is handled in the FSM
  assign req_port_o.address_tag   = paddr_i[CVA6Cfg.DCACHE_TAG_WIDTH     +
                                              CVA6Cfg.DCACHE_INDEX_WIDTH-1 :
                                              CVA6Cfg.DCACHE_INDEX_WIDTH];
  // request id = index of the load buffer's entry
  assign req_port_o.data_id = ldbuf_windex;
  // user field not used
  assign req_port_o.data_wuser = '0;
  // directly forward exception fields (valid bit is set below)
  assign ex_o.cause = ex_i.cause;
  assign ex_o.tval = ex_i.tval;
  assign ex_o.tval2 = CVA6Cfg.RVH ? ex_i.tval2 : '0;
  assign ex_o.tinst = CVA6Cfg.RVH ? ex_i.tinst : '0;
  assign ex_o.gva = CVA6Cfg.RVH ? ex_i.gva : 1'b0;

  // Check that NI operations follow the necessary conditions.
  // FSE S2 audit: speculative loads never issue to non-idempotent regions until
  // the controlling branch is resolved (see IDLE: dtlb_hit && !paddr_ni, else
  // WAIT_SPEC_LOAD). DeepSpecEn widens the in-flight window but does not relax
  // this gate — NI still requires NonIdemPotenceEn + store-buffer drain rules.
  logic paddr_ni;
  logic not_commit_time;
  logic inflight_stores;
  logic stall_ni;
  assign paddr_ni = config_pkg::is_inside_nonidempotent_regions(
      CVA6Cfg, {{52 - CVA6Cfg.PPNW{1'b0}}, dtlb_ppn_i, 12'd0}
  );
  assign not_commit_time = commit_tran_id_i != lsu_ctrl_i.trans_id;
  assign inflight_stores = !dcache_wbuffer_not_ni_i ||
                           (CVA6Cfg.OoOEn ? !no_st_pending_i : !store_buffer_empty_i);
  assign stall_ni = (inflight_stores || not_commit_time) && (paddr_ni && CVA6Cfg.NonIdemPotenceEn);

  // R3a: STQ data forward covers this load's bytes (lsu_ctrl.be already sized/aligned)
  logic st_fwd_covers;
  assign st_fwd_covers = (CVA6Cfg.CohPolicy != config_pkg::COH_OOO) &&
                         st_fwd_valid_i && (|lsu_ctrl_i.be) &&
                         ((st_fwd_be_i & lsu_ctrl_i.be) == lsu_ctrl_i.be);

  // R3a cont.14: cont.4/10 STQ-empty-for-all-loads under SpeculativeSb made
  // DI force-SI path_offset return -4, while true SI (SpeculativeSb=0, no
  // st_pipeline_busy) advances past /cpus into sbi_trap_handler. Revert to
  // classic Ariane page-offset interlock only (+ store-side sticky so post-
  // grant loads still wait for wbuffer). Forward covers stack RAW when live.
  // Soft-ladder iter-012: SS-wide st_pipeline_busy + STQ-nofwd was PEEL-negative
  // (fw64d); restored SpeculativeSb gate (smt2 has SpeculativeSb=0).
  logic st_pipeline_busy;
  assign st_pipeline_busy = CVA6Cfg.SpeculativeSb && CVA6Cfg.SuperscalarEn &&
                            page_offset_matches_i && !st_fwd_covers &&
                            (!store_buffer_empty_i || !dcache_wbuffer_empty_i);

  // In-order multi-hart page-offset hold (see WAIT_PAGE_OFFSET). Limited to
  // Storamic builds so every other in-order SMT configuration keeps its
  // qualified behaviour; the hazard itself is not Storamic-specific
  // (AGENTS-todo.md, load_unit interlock audit).
  localparam bit LuSmtHold = !CVA6Cfg.OoOEn && CVA6Cfg.NrHarts > 1 &&
                             (CVA6Cfg.StoramicEn || CVA6Cfg.StoramicIoEn);

  // Pulse: load completed from STQ forward this cycle (no D$ request)
  logic st_fwd_done;
  // T33: WAIT_PAGE_OFFSET dwell counter; replay only under OoO (the cancel +
  // commit-time refetch path exists there) and only for a speculative-only
  // match -- a committed/draining store finishes on its own.
  localparam int unsigned WPO_REPLAY_AFTER = 64;
  logic [7:0] wpo_cnt_q;
  logic       lu_replay_fire;
  assign lu_replay_fire = CVA6Cfg.OoOEn && page_offset_spec_only_i &&
                          (wpo_cnt_q >= 8'(WPO_REPLAY_AFTER));
  assign lu_replay_id_o = lsu_ctrl_i.trans_id;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) wpo_cnt_q <= '0;
    else if (state_q != WAIT_PAGE_OFFSET || flush_i) wpo_cnt_q <= '0;
    else if (wpo_cnt_q != 8'hFF) wpo_cnt_q <= wpo_cnt_q + 8'd1;
  end
  logic cancelled_request;
  assign cancelled_request = CVA6Cfg.OoOEn && valid_i &&
      (lsu_ctrl_i.is_speculative_load_miss || cancelled_mask_i[lsu_ctrl_i.trans_id]);

  // ---------------
  // Load Control
  // ---------------
  logic accept_req;
  assign accept_req = valid_i && (!ldbuf_full || (LDBUF_FALLTHROUGH && ldbuf_r));

  // Translation admission does not depend on the store hazard/forward verdict.
  // Keep it outside the request FSM: that verdict consumes this load's PA.
  // Preserve the existing cancellation priority and WAIT_GNT/WAIT_TRANSLATION
  // behavior, including cycles with no new accepted load.
  always_comb begin : translation_control
    translation_req_o = 1'b0;
    case (state_q)
      IDLE, SEND_TAG:
        if (accept_req)
          translation_req_o = !CVA6Cfg.SpeculativeSb || dtlb_hit_i ||
                              !lsu_ctrl_i.is_speculative_load;
      WAIT_GNT: translation_req_o = 1'b1;
      WAIT_TRANSLATION:
        if (CVA6Cfg.MmuPresent || CVA6Cfg.NonIdemPotenceEn)
          translation_req_o = 1'b1;
      default: ;
    endcase
    if (cancelled_request) translation_req_o = 1'b0;
  end

  always_comb begin : load_control

    // default assignments
    state_d              = state_q;
    req_port_o.data_req  = 1'b0;
    // tag control
    req_port_o.kill_req  = 1'b0;
    req_port_o.tag_valid = 1'b0;
    req_port_o.data_be   = lsu_ctrl_i.be;
    req_port_o.data_size = extract_transfer_size(lsu_ctrl_i.operation);
    pop_ld_o             = 1'b0;
    lu_replay_o          = 1'b0;
    st_fwd_done          = 1'b0;

    // In IDLE and SEND_TAG states, this unit can accept a new load request
    // when the load buffer is not full or if there is a response and the
    // load buffer is in fall-through mode

    case (state_q)
      IDLE: begin
        if (accept_req) begin
          // start the translation process even though we do not know if the addresses match this should ease timing
          // don't start the translation for speculative loads that miss on tlb
          // check if load is speculative and non idempotent, if it is then stall and wait for branch result
          if (!CVA6Cfg.SpeculativeSb || !lsu_ctrl_i.is_speculative_load || (dtlb_hit_i && !paddr_ni)) begin
            // R3a: if STQ can fully satisfy this load, complete from forward
            // (no D$ request). Closes stack *nextoffset RAW without waiting for
            // STQ drain + wbuffer. Partial coverage still waits in WAIT_PAGE_OFFSET.
            // R3a cont.4/5: wait until STQ + D$ wbuffer empty (unless forward).
            if (st_pipeline_busy) begin
              state_d = WAIT_PAGE_OFFSET;
            end else if (page_offset_matches_i && st_fwd_covers && !req_port_i.data_rvalid) begin
              state_d     = IDLE;
              pop_ld_o    = 1'b1;
              st_fwd_done = 1'b1;
            end else if (!page_offset_matches_i) begin
              // make a load request to memory
              req_port_o.data_req = 1'b1;
              // we got no data grant so wait for the grant before sending the tag
              if (!req_port_i.data_gnt) begin
                state_d = WAIT_GNT;
              end else begin
                if (CVA6Cfg.MmuPresent && !dtlb_hit_i) begin
                  state_d = ABORT_TRANSACTION;
                end else begin
                  if (!stall_ni) begin
                    // we got a grant and a hit on the DTLB so we can send the tag in the next cycle
                    state_d  = SEND_TAG;
                    pop_ld_o = 1'b1;
                    // translation valid but this is to NC and the WB is not yet empty.
                  end else if (CVA6Cfg.NonIdemPotenceEn) begin
                    state_d = ABORT_TRANSACTION_NI;
                  end
                end
              end
            end else begin
              // wait for the store buffer to train and the page offset to not match anymore
              // (or until STQ forward fully covers)
              state_d = WAIT_PAGE_OFFSET;
            end
          end else begin
            // check branch result on the next cycle
            state_d = WAIT_SPEC_LOAD;
          end
        end
      end

      // wait here for the page offset to not match anymore
      WAIT_PAGE_OFFSET: begin
        // R3a: complete from STQ forward when bytes are fully covered
        // T39/T44: a covered load WAITS while the result port carries a D$
        // response (data_rvalid); it never falls through to the "re-issue to
        // D$" branch below. Pre-fix, st_pipeline_busy is 0 whenever the
        // forward covers, so one cycle of rvalid from an unrelated load sent
        // the covered load to WAIT_GNT and it read the line the store had not
        // reached yet (HPDCACHE: insert_header's `ld s8,56(s1)` 29 cycles
        // after its `sd`, the 2-hart server1 oops; the single-hart exec oops).
`ifdef G6LC_MUT_LU_FWD_RVALID_FALLTHROUGH
        if (st_fwd_covers && !req_port_i.data_rvalid) begin   // review mutation: the pre-fix shape
          state_d     = IDLE;
          pop_ld_o    = 1'b1;
          st_fwd_done = 1'b1;
`else
        if (st_fwd_covers) begin
          if (!req_port_i.data_rvalid) begin
            state_d     = IDLE;
            pop_ld_o    = 1'b1;
            st_fwd_done = 1'b1;
          end
`endif
        end else if (st_pipeline_busy && lu_replay_fire) begin
          // T33: the only store in the way is speculative and has not left in
          // WPO_REPLAY_AFTER cycles -- it is waiting on retirement, possibly on
          // an older load queued behind this one. Hand this load back: the
          // scoreboard cancels it and refetches from its PC at commit, by which
          // time the store has committed. Linux sched_clock_noinstr deadlock.
          state_d     = IDLE;
          pop_ld_o    = 1'b1;
          lu_replay_o = 1'b1;
        end else if (st_pipeline_busy) begin
          // hold until STQ + D$ wbuffer drain
          state_d = WAIT_PAGE_OFFSET;
        end else if (!CVA6Cfg.OoOEn && CVA6Cfg.NrHarts == 1 && page_offset_matches_i) begin
          // In-order single hart: st_pipeline_busy is constant 0 without
          // SpeculativeSb+SuperscalarEn, so falling through here re-issued an
          // uncovered load (non-cacheable, or partially covered) to the D$
          // while the older matching store was still speculative; if commit
          // was held (slow older instruction, Storamic pause) the load read
          // the bytes the store had not written yet. The matching store is
          // strictly older and commits without this load, and the sticky match
          // clears once the D$ write buffer drains, so the classic interlock
          // (wait until the match clears) is live here.
          state_d = WAIT_PAGE_OFFSET;
        end else if (LuSmtHold && page_offset_matches_i &&
                     (not_commit_time || !page_offset_spec_only_i)) begin
          // In-order multi-hart, Storamic builds only (LuSmtHold): same hazard
          // as the single-hart branch above. The match is held while it can
          // still be an older store: before this load is the commit head the
          // older stores of its hart have not all retired, and a commit-queue,
          // write-buffer or sticky match drains by itself. Once the load is
          // the commit head and only speculative entries match, every older
          // store has left the speculative queue, so what remains is a
          // retained (G1ah fwd_keep) or younger entry that would never clear:
          // release, as before.
          state_d = WAIT_PAGE_OFFSET;
        end else begin
          // No in-flight stores (or sticky match only): re-issue to D$
          state_d = WAIT_GNT;
        end
      end

      WAIT_SPEC_LOAD: begin
        // if we have a misspredicted speculative load
        if (CVA6Cfg.SpeculativeSb && lsu_ctrl_i.is_speculative_load_miss) begin
          // pop load - but only if we are not getting an rvalid in here - otherwise we will over-write an incoming transaction
          if (!req_port_i.data_rvalid) begin
            state_d  = IDLE;
            pop_ld_o = 1'b1;
          end
          // if we have a correct prediction this is now a regular load
        end else begin
          state_d = IDLE;
        end
      end

      WAIT_GNT: begin
        // keep the translation request up
        // keep the request up
        req_port_o.data_req = 1'b1;
        // we finally got a data grant
        if (req_port_i.data_gnt) begin
          // so we send the tag in the next cycle
          if (CVA6Cfg.MmuPresent && !dtlb_hit_i) begin
            state_d = ABORT_TRANSACTION;
          end else begin
            if (!stall_ni) begin
              // we got a grant and a hit on the DTLB so we can send the tag in the next cycle
              state_d  = SEND_TAG;
              pop_ld_o = 1'b1;
              // translation valid but this is to NC and the WB is not yet empty.
            end else if (CVA6Cfg.NonIdemPotenceEn) begin
              state_d = ABORT_TRANSACTION_NI;
            end
          end

        end
        // otherwise we keep waiting on our grant
      end
      // we know for sure that the tag we want to send is valid
      SEND_TAG: begin
        req_port_o.tag_valid = 1'b1;
        state_d = IDLE;

        if (accept_req) begin
          // start the translation process even though we do not know if the addresses match this should ease timing
          // don't start the translation for speculative loads that miss on tlb
          // check if load is speculative and non idempotent, if it is then stall and wait for branch result
          if (!CVA6Cfg.SpeculativeSb || !lsu_ctrl_i.is_speculative_load || (dtlb_hit_i && !paddr_ni)) begin
            // check if the page offset matches with a store, if it does stall and wait
            // R3a: STQ forward path (mirror IDLE)
            if (st_pipeline_busy) begin
              state_d = WAIT_PAGE_OFFSET;
            end else if (page_offset_matches_i && st_fwd_covers && !req_port_i.data_rvalid) begin
              state_d     = IDLE;
              pop_ld_o    = 1'b1;
              st_fwd_done = 1'b1;
            end else if (!page_offset_matches_i) begin
              // make a load request to memory
              req_port_o.data_req = 1'b1;
              // we got no data grant so wait for the grant before sending the tag
              if (!req_port_i.data_gnt) begin
                state_d = WAIT_GNT;
              end else begin
                // we got a grant so we can send the tag in the next cycle
                if (CVA6Cfg.MmuPresent && !dtlb_hit_i) begin
                  state_d = ABORT_TRANSACTION;
                end else begin
                  if (!stall_ni) begin
                    // we got a grant and a hit on the DTLB so we can send the tag in the next cycle
                    state_d  = SEND_TAG;
                    pop_ld_o = 1'b1;
                    // translation valid but this is to NC and the WB is not yet empty.
                  end else if (CVA6Cfg.NonIdemPotenceEn) begin
                    state_d = ABORT_TRANSACTION_NI;
                  end
                end
              end
            end else begin
              // wait for the store buffer to train and the page offset to not match anymore
              state_d = WAIT_PAGE_OFFSET;
            end
          end else begin
            // check branch result on the next cycle
            state_d = WAIT_SPEC_LOAD;
          end
        end
        // ----------
        // Exception
        // ----------
        // N1d: ex_i (cva6_mmu_exception) is shared between LSU requesters.
        // A registered-path exception (misaligned, permission, PMP) at
        // SEND_TAG is this load's own fault and kills the tag as upstream did.
        // A PTW-broadcast exception (ex_ptw_i) belongs to a different walk —
        // this load already resolved its translation — so it must not kill a
        // surviving load's tag; that would drop it silently: no result, no
        // phys_valid, no cancel — phys_pending then masks the commit head
        // forever. Flush/cancel still kill: the entry is being squashed.
`ifdef G6LC_MUT_LSU_EXKILL
        // MUTANT: unconditional kill on any shared exception (drops live loads)
        if (ex_i.valid) begin
          req_port_o.kill_req = 1'b1;
        end
`else
        if (ex_i.valid && (!ex_ptw_i || flush_i ||
                           cancelled_mask_i[ldbuf_q[ldbuf_last_id_q].trans_id])) begin
          req_port_o.kill_req = 1'b1;
        end
`endif
      end

      WAIT_FLUSH: begin
        // the D$ arbiter will take care of presenting this to the memory only in case we
        // have an outstanding request
        req_port_o.kill_req = 1'b1;
        req_port_o.tag_valid = 1'b1;
        // we've killed the current request so we can go back to idle
        state_d = IDLE;
      end

      default: begin
        // abort the previous request - free the D$ arbiter
        // we are here because of a TLB miss, we need to abort the current request and give way for the
        // PTW walker to satisfy the TLB miss
        if (state_q == ABORT_TRANSACTION && CVA6Cfg.MmuPresent) begin
          req_port_o.kill_req = 1'b1;
          req_port_o.tag_valid = 1'b1;
          // wait until the WB is empty
          state_d = WAIT_TRANSLATION;
        end else if (state_q == ABORT_TRANSACTION_NI && CVA6Cfg.NonIdemPotenceEn) begin
          req_port_o.kill_req = 1'b1;
          req_port_o.tag_valid = 1'b1;
          // re-do the request
          state_d = WAIT_WB_EMPTY;
        end else if (state_q == WAIT_WB_EMPTY && CVA6Cfg.NonIdemPotenceEn && dcache_wbuffer_not_ni_i) begin
          // Wait until the write-back buffer is empty in the data cache.
          // the write buffer is empty, so let's go and re-do the translation.
          state_d = WAIT_TRANSLATION;
        end else if(state_q == WAIT_TRANSLATION && (CVA6Cfg.MmuPresent || CVA6Cfg.NonIdemPotenceEn)) begin
          // we've got a hit and we can continue with the request process
          if (dtlb_hit_i) state_d = WAIT_GNT;

          // we got an exception
          if (ex_i.valid) begin
            // the next state will be the idle state
            state_d  = IDLE;
            // pop load - but only if we are not getting an rvalid in here - otherwise we will over-write an incoming transaction
            pop_ld_o = ~req_port_i.data_rvalid;
          end
        end else begin
          state_d = IDLE;
        end
      end
    endcase

    if (cancelled_request) begin
      req_port_o.data_req = 1'b0;
      st_fwd_done = 1'b0;
      pop_ld_o = 1'b1;
      state_d = IDLE;
    end

    // if we just flushed and the queue is not empty or we are getting an rvalid this cycle wait in an extra stage
    if (flush_i) begin
      state_d = WAIT_FLUSH;
    end
  end

  // track the load data for later usage
  assign ldbuf_w = req_port_o.data_req & req_port_i.data_gnt;

  if (CVA6Cfg.CohPolicy == config_pkg::COH_OOO) begin : gen_phys_owner
    logic pending_q;
    logic [CVA6Cfg.TRANS_ID_BITS-1:0] owner_q;
    logic [$clog2(CVA6Cfg.NrHarts > 1 ? CVA6Cfg.NrHarts : 2)-1:0] hart_q;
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
  assign ldbuf_rindex = (CVA6Cfg.NrLoadBufEntries > 1) ? ldbuf_id_t'(req_port_i.data_rid) : ldbuf_id_t'(1'b0),
      ldbuf_rdata = ldbuf_q[ldbuf_rindex];

  // decoupled rvalid process
  always_comb begin : rvalid_output
    // G1l: leftover D$ rvalid with rid of a free slot must not pop or
    // retire (stale trans_id / rdata → P4 c.lw a5=0x010dfeec while
    // DRAM[fdt+0x28]=1). NrLoadBufEntries>1 so no fall-through same-cycle
    // grant+rvalid. Flush-phantom is already handled above.
    //  read the pending load buffer
    ldbuf_r    = req_port_i.data_rvalid && ldbuf_valid_q[ldbuf_rindex];
    trans_id_o = ldbuf_q[ldbuf_rindex].trans_id;
    valid_o    = 1'b0;
    ex_o.valid = 1'b0;

    // we got an rvalid and its corresponding request was not flushed
    if (req_port_i.data_rvalid && ldbuf_valid_q[ldbuf_rindex] &&
        !ldbuf_flushed_q[ldbuf_rindex]) begin
      // if the response corresponds to the last request, check that we are not killing it
      if ((ldbuf_last_id_q != ldbuf_rindex) || !req_port_o.kill_req) valid_o = 1'b1;
      // the output is also valid if we got an exception. An exception arrives one cycle after
      // dtlb_hit_i is asserted, i.e. when we are in SEND_TAG. Otherwise, the exception
      // corresponds to the next request that is already being translated (see below).
      if (ex_i.valid && !ex_ptw_i && (state_q == SEND_TAG)) begin
        valid_o    = 1'b1;
        ex_o.valid = 1'b1;
      end
    end

    // an exception occurred during translation
    // exceptions can retire out-of-order -> but we need to give priority to non-excepting load and stores
    // so we simply check if we got an rvalid if so we prioritize it by not retiring the exception - we simply go for another
    // round in the load FSM
    if ((CVA6Cfg.MmuPresent || CVA6Cfg.NonIdemPotenceEn) && (state_q == WAIT_TRANSLATION) && !req_port_i.data_rvalid && ex_i.valid && valid_i && !cancelled_request) begin
      trans_id_o = lsu_ctrl_i.trans_id;
      valid_o = 1'b1;
      ex_o.valid = 1'b1;
    end

    // raise valid when removing a misspredicted speculative load
    if (CVA6Cfg.SpeculativeSb && (state_q == WAIT_SPEC_LOAD) && lsu_ctrl_i.is_speculative_load_miss && !req_port_i.data_rvalid && valid_i && !cancelled_request) begin
      trans_id_o = lsu_ctrl_i.trans_id;
      valid_o = 1'b1;
      ex_o.valid = 1'b0;
    end

    // R3a: STQ store→load forward completion (no D$ rvalid / ldbuf slot)
    if (st_fwd_done) begin
      trans_id_o = lsu_ctrl_i.trans_id;
      valid_o    = 1'b1;
      ex_o.valid = 1'b0;
    end
  end


  // latch physical address for the tag cycle (one cycle after applying the index)
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (~rst_ni) begin
      state_q <= IDLE;
    end else begin
      state_q <= state_d;
    end
  end

  // ---------------
  // Sign Extend
  // ---------------
  logic [CVA6Cfg.XLEN-1:0] shifted_data;
  // R3a: mux D$ rdata vs STQ forward; operation/offset from active source
  logic [CVA6Cfg.XLEN-1:0]                 load_rdata;
  logic [CVA6Cfg.XLEN_ALIGN_BYTES-1:0]     load_addr_offset;
  fu_op                                    load_operation;

  assign load_rdata = st_fwd_done ? st_fwd_data_i : req_port_i.data_rdata;
  assign load_addr_offset = st_fwd_done
                              ? lsu_ctrl_i.vaddr[CVA6Cfg.XLEN_ALIGN_BYTES-1:0]
                              : ldbuf_rdata.address_offset;
  assign load_operation = st_fwd_done ? lsu_ctrl_i.operation : ldbuf_rdata.operation;

  // realign as needed
  // address_offset is just the last three bits of the load address which select the byte address within the word
  assign shifted_data = load_rdata >> {load_addr_offset, 3'b000};

  // The code here is legacy - from the days before CVA6 was Big Endian Capable :)
  /*// result mux (leaner code, but more logic stages.
    // can be used instead of the code below (in between //result mux fast) if timing is not so critical)
    always_comb begin
        unique case (ldbuf_rdata.operation)
            LWU:        result_o = shifted_data[31:0];
            LHU:        result_o = shifted_data[15:0];
            LBU:        result_o = shifted_data[7:0];
            LW:         result_o = 64'(signed'(shifted_data[31:0]));
            LH:         result_o = 64'(signed'(shifted_data[15:0]));
            LB:         result_o = 64'(signed'(shifted_data[ 7:0]));
            default:    result_o = shifted_data;
        endcase
    end  */

  /*
  // BIG ENDIAN CAPABLE result mux
  // Can be used instead of the code below (in between "BIG ENDIAN CAPABLE result mux fast" and "end BIG ENDIAN CAPABLE result mux fast") if timing is not so critical.
  // This code has been tested and is functionally identical to "BIG ENDIAN CAPABLE result mux fast", and while commented out it still aids in the readability of load_unit.sv.
  always_comb begin
      unique case (ldbuf_rdata.operation)
          LWU:        result_o = 64'(unsigned'(mbe_i ? {<<8{shifted_data[31:0]}} : shifted_data[31:0]));
          LHU:        result_o = 64'(unsigned'(mbe_i ? {<<8{shifted_data[15:0]}} : shifted_data[15:0]));
          LBU:        result_o = 64'(unsigned'(shifted_data[7:0]));
          LW:         result_o = 64'(signed'(mbe_i ? {<<8{shifted_data[31:0]}} : shifted_data[31:0]));
          LH:         result_o = 64'(signed'(mbe_i ? {<<8{shifted_data[15:0]}} : shifted_data[15:0]));
          LB:         result_o = 64'(signed'(shifted_data[ 7:0]));
          default:    result_o = mbe_i ? {<<8{shifted_data}} : shifted_data;
      endcase
  end
  */

  // BIG ENDIAN CAPABLE result mux fast
  logic [CVA6Cfg.XLEN-1:0] endian_data;

  // Reversing the order of the Bytes in the data loaded from memory if mbe=1 -> which comes from the CSRregfile meaning the processor is in Big Endian Mode.
  // If mbe=1 then the processor should treat Data memory as Big Endian. The internals of CVA6 are Little endian, so we achieve this by Reversing the Byte Order to Little Endian when it enters the processor through a Load.
  always_comb begin
    endian_data = shifted_data;
    if (mbe_i) begin
      case (load_operation)
        LB, LBU, HLV_B, HLV_BU, FLB: begin
          // If we are just loading a byte, then this needs not be touched
          endian_data[7:0] = {shifted_data[7:0]};
        end
        LH, LHU, HLV_H, HLV_HU, HLVX_HU, FLH: begin
          endian_data[15:0] = {<<8{shifted_data[15:0]}};
        end
        LW, LWU, HLV_W, HLV_WU, HLVX_WU, FLW, AMO_LRW, AMO_SCW, AMO_SWAPW, AMO_ADDW,
        AMO_ANDW, AMO_ORW, AMO_XORW, AMO_MAXW, AMO_MAXWU, AMO_MINW, AMO_MINWU: begin
          endian_data[31:0] = {<<8{shifted_data[31:0]}};
        end
        default: begin
          endian_data[CVA6Cfg.XLEN-1:0] = {<<8{shifted_data[CVA6Cfg.XLEN-1:0]}};
        end
      endcase
    end
  end

  // result mux fast
  logic [        (CVA6Cfg.XLEN/8)-1:0] rdata_sign_bits;
  logic [CVA6Cfg.XLEN_ALIGN_BYTES-1:0] rdata_offset;
  logic rdata_sign_bit, rdata_is_signed, rdata_is_fp_signed;


  // prepare these signals for faster selection in the next cycle
  assign rdata_is_signed    =   load_operation inside {ariane_pkg::LW,  ariane_pkg::LH,  ariane_pkg::LB, ariane_pkg::HLV_W, ariane_pkg::HLV_H, ariane_pkg::HLV_B};
  assign rdata_is_fp_signed =   load_operation inside {ariane_pkg::FLW, ariane_pkg::FLH, ariane_pkg::FLB};
  // If we are in Big Endian Mode, we don't need to add anything to the address offset to find the byte that contains the sign bit, as it is always the lowest addressed byte that has the sign bit.
  assign rdata_offset       = ((load_operation inside {ariane_pkg::LW,  ariane_pkg::FLW, ariane_pkg::HLV_W}) && CVA6Cfg.IS_XLEN64 && (~mbe_i)) ? load_addr_offset + 3 :
                                ( load_operation inside {ariane_pkg::LH,  ariane_pkg::FLH, ariane_pkg::HLV_H} && (~mbe_i))                     ? load_addr_offset + 1 :
                                                                                                                         load_addr_offset;

  for (genvar i = 0; i < (CVA6Cfg.XLEN / 8); i++) begin : gen_sign_bits
    assign rdata_sign_bits[i] = load_rdata[(i+1)*8-1];
  end


  // select correct sign bit in parallel to result shifter above
  // pull to 0 if unsigned
  assign rdata_sign_bit = (rdata_is_signed && rdata_sign_bits[rdata_offset]) || (CVA6Cfg.FpPresent && rdata_is_fp_signed);

  // result mux
  always_comb begin
    unique case (load_operation)
      ariane_pkg::LW, ariane_pkg::LWU, ariane_pkg::HLV_W, ariane_pkg::HLV_WU, ariane_pkg::HLVX_WU:
      result_o = {{CVA6Cfg.XLEN - 32{rdata_sign_bit}}, endian_data[31:0]};
      ariane_pkg::LH, ariane_pkg::LHU, ariane_pkg::HLV_H, ariane_pkg::HLV_HU, ariane_pkg::HLVX_HU:
      result_o = {{CVA6Cfg.XLEN - 32 + 16{rdata_sign_bit}}, endian_data[15:0]};
      ariane_pkg::LB, ariane_pkg::LBU, ariane_pkg::HLV_B, ariane_pkg::HLV_BU:
      result_o = {{CVA6Cfg.XLEN - 32 + 24{rdata_sign_bit}}, endian_data[7:0]};
      default: begin
        // FLW, FLH and FLB have been defined here in default case to improve Code Coverage
        if (CVA6Cfg.FpPresent) begin
          unique case (load_operation)
            ariane_pkg::FLW: begin
              result_o = {{CVA6Cfg.XLEN - 32{rdata_sign_bit}}, endian_data[31:0]};
            end
            ariane_pkg::FLH: begin
              result_o = {{CVA6Cfg.XLEN - 32 + 16{rdata_sign_bit}}, endian_data[15:0]};
            end
            ariane_pkg::FLB: begin
              result_o = {{CVA6Cfg.XLEN - 32 + 24{rdata_sign_bit}}, endian_data[7:0]};
            end
            default: begin
              result_o = endian_data[CVA6Cfg.XLEN-1:0];
            end
          endcase
        end else begin
          result_o = endian_data[CVA6Cfg.XLEN-1:0];
        end
      end
    endcase
  end
  // end BIG ENDIAN CAPABLE result mux fast

  ///////////////////////////////////////////////////////
  // assertions
  ///////////////////////////////////////////////////////

  //pragma translate_off
  initial
    assert (CVA6Cfg.DcacheIdWidth >= REQ_ID_BITS)
    else $fatal(1, "DcacheIdWidth parameter is not wide enough to encode pending loads");
  // True when this buffer entry is a misaligned load — mirrors the LSU's
  // data_misaligned_detection coverage (integer, FP and hypervisor loads).
  function automatic logic offset_misaligned(input ariane_pkg::fu_op op,
                                             input logic [CVA6Cfg.XLEN_ALIGN_BYTES-1:0] off);
    unique case (op)
      ariane_pkg::LW, ariane_pkg::LWU, ariane_pkg::FLW,
      ariane_pkg::HLV_W, ariane_pkg::HLV_WU, ariane_pkg::HLVX_WU:
        return off[1:0] != 2'b00;
      ariane_pkg::LH, ariane_pkg::LHU, ariane_pkg::FLH,
      ariane_pkg::HLV_H, ariane_pkg::HLV_HU, ariane_pkg::HLVX_HU:
        return off[0] != 1'b0;
      ariane_pkg::LD, ariane_pkg::FLD, ariane_pkg::HLV_D:
        return CVA6Cfg.IS_XLEN64 && |off;
      default:
        return 1'b0;
    endcase
  endfunction
  // A misaligned load is granted before its exception is known, so a
  // misaligned offset in the load buffer is legal. The contract is precise
  // delivery: the entry completes once, with the misaligned exception, and its
  // data return is killed rather than retired. The killed request is answered
  // by the data cache with a dummy rvalid in the kill cycle. Under address
  // translation the grant can precede a DTLB miss (T27, the Linux unaligned-
  // access probe right after satp was written): the request is then aborted
  // with a kill and no completion, the walk runs, and the re-issued load
  // delivers the exception -- so the cycle after the grant is either the
  // exception completion or the translation abort; misaligned_entry_no_data
  // keeps the "never retires data" half in both cases.
  if (!CVA6Cfg.RVZicclsm) begin : gen_misalign_trap_asserts
  misaligned_entry_excepts :
  assert property (@(posedge clk_i) disable iff (~rst_ni)
      ldbuf_w && offset_misaligned(ldbuf_wdata.operation, ldbuf_wdata.address_offset)
      |=> (valid_o && ex_o.valid && ex_o.cause == riscv::LD_ADDR_MISALIGNED && req_port_o.kill_req) ||
          (req_port_o.kill_req && !valid_o &&
           (state_q == ABORT_TRANSACTION || state_q == ABORT_TRANSACTION_NI || state_q == WAIT_FLUSH)))
  else $error("misaligned load buffer entry did not complete with LD_ADDR_MISALIGNED and a killed request");
  misaligned_entry_no_data :
  assert property (@(posedge clk_i) disable iff (~rst_ni)
      ldbuf_r && valid_o && !ex_o.valid |-> !offset_misaligned(ldbuf_rdata.operation, ldbuf_rdata.address_offset))
  else $error("misaligned load buffer entry retired with data");
  end
  misaligned_tval :
  assert property (@(posedge clk_i) disable iff (~rst_ni)
      valid_o && ex_o.valid && ex_o.cause == riscv::LD_ADDR_MISALIGNED
      |-> (CVA6Cfg.TvalEn ? ex_o.tval[CVA6Cfg.XLEN_ALIGN_BYTES-1:0] != '0 : ex_o.tval == '0))
  else $error("misaligned load tval does not follow TvalEn");
  // A killed tag is always answered by a dummy rvalid for that same request —
  // the exception writeback relies on it to retire exactly once.
  send_tag_kill_rvalid :
  assert property (@(posedge clk_i) disable iff (~rst_ni)
      (state_q == SEND_TAG && req_port_o.kill_req)
      |-> req_port_i.data_rvalid && (ldbuf_rindex == ldbuf_last_id_q))
  else $error("SEND_TAG kill without the matching dummy data_rvalid");
  //pragma translate_on

endmodule

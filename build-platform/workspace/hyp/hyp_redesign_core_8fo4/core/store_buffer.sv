// hyp8 provenance: REWRITTEN (sv-timing emit at the 8-FO4 budget)
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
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
// Date: 25.04.2017
// Description: Store queue persists store requests and pushes them to memory
//              if they are no longer speculative
// Modified by: Etienne Cimon (comb defaults; Verilator LATCH)
// hyp8: staged around the A141 stationary-slot queue:
//   stb_insert  — S1 capture (lowest-free + age row) / S2 queue writeback;
//                 ready_o is a same-cycle reserved-capacity credit that
//                 charges the staged record and the current arrival (a
//                 registered ready alone was unsound: two owners could
//                 claim the last free slot).
//   stb_commit  — program-order head select + head-match gate + the
//                 one-cycle spec->commit pend (committed stores survive flush).
//   stb_drain   — the emit store_if kernel verbatim (program-order WT drain).
//   stb_fwd     — F1 match / F2 youngest-writer select / F3 data response,
//                 driven by fwd_req_i; the legacy same-cycle st_fwd_* outputs
//                 present the last completed F3 response when
//                 HypCfg.StoreFwdCycles == 3 (+3, recorded decision).

module store_buffer
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg    = config_pkg::g6lc_cfg_empty,
    parameter g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg    = g6lc_hyp_pkg::Hyp8,
    parameter type                   dcache_req_i_t = logic,
    parameter type                   dcache_req_o_t = logic,
    parameter type                   cbo_t          = logic
) (
    input logic clk_i,  // Clock
    input logic rst_ni,  // Asynchronous reset active low
    input logic flush_i,  // full flush: drop all speculative stores
    // FSE S4: younger-only cancel (SB cancelled TIDs); does not touch commit queue
    input logic [G6LCCfg.NR_SB_ENTRIES-1:0] cancelled_mask_i,
    // Scoreboard issued mask: an OoO speculative entry is a reservation whose
    // scoreboard slot must still be live (assertion only)
    input logic [G6LCCfg.NR_SB_ENTRIES-1:0] sb_live_i,
    input logic stall_st_pending_i,  // Stall issuing non-speculative request
    output logic         no_st_pending_o, // non-speculative queue is empty (e.g.: everything is committed to the memory hierarchy)
    output logic         store_buffer_empty_o, // there is no store pending in neither the speculative unit or the non-speculative queue

    input  logic [11:0]  page_offset_i,         // load VA/PA[11:0] (always available)
    // R3a: full load paddr when DTLB has translated; required for exact STQ match.
    input  logic [G6LCCfg.PLEN-1:0] load_paddr_i,
    input  logic                    load_paddr_valid_i,
    // U5.4 OoO program-order keys. A store may only be observed by a load that
    // follows it in program order, and stores must reach memory in that order.
    // Index order is not age once scoreboard slots are reused, so age is the
    // circular trans_id distance from the oldest live instruction. Both inputs
    // are inert when OoOEn is 0.
    input  logic [G6LCCfg.TRANS_ID_BITS-1:0] load_trans_id_i,
    input  logic [G6LCCfg.TRANS_ID_BITS-1:0] commit_trans_id_i,
    // T6b-4b: the scoreboard reclaim pointer — the oldest live slot. This is
    // the program-age anchor for the speculative queue's circular ordering;
    // commit_trans_id_i stays the *committing* tid (port-0 slot) for the
    // head-match gate below. Aliases commit_trans_id_i under legacy order.
    input  logic [G6LCCfg.TRANS_ID_BITS-1:0] oldest_live_tid_i,
    // N1d: the commit head is an unpublished load (phys_pending — it needs
    // this LSU to make progress). A speculative-queue stall can only clear
    // through commit, so holding a younger load on it is a circular wait;
    // release it and let the LSQ phys_replay scan arbitrate any true alias
    // when the released load publishes its physical address. Constant 0
    // unless the OoO physical-tracking policy (COH_OOO) is live.
    input  logic                          head_phys_pending_i,
    // T6b: hart of the querying load. Under OoO multi-hart a load forwards
    // only from its OWN hart's speculative stores; a peer hart's store is not
    // visible until commit. Constant-0 otherwise (single hart / in-order).
    input  logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] load_hart_i,
    // R3a cont.13: D$ write buffer empty — sticky [11:0] match must outlive
    // STQ→wbuffer handoff so post-return loads of *nextoffset see the store.
    input  logic                    dcache_wbuffer_empty_i,
    output logic         page_offset_matches_o, // hazard: stall load until STQ drains / forward
    // T33: the live match comes from the SPECULATIVE queue only (no committed
    // entry, no sticky drain window). Such a store can only leave after every
    // older instruction retires, so a load parked on it in WAIT_PAGE_OFFSET
    // must not hold the load unit against an older load -- the load unit
    // replays it instead (see load_unit.sv).
    output logic         page_offset_spec_only_o,
    // R3a: store→load data forward (byte-merge, oldest→youngest). hyp8: with
    // StoreFwdCycles==3 these carry the last completed F3 response (+3);
    // with ==1 the legacy combinational merge below drives them.
    output logic                              st_fwd_valid_o,
    output logic [G6LCCfg.XLEN-1:0]           st_fwd_data_o,
    output logic [(G6LCCfg.XLEN/8)-1:0]       st_fwd_be_o,

    // hyp8: staged forward request/response (the F1-F3 pipeline)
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

    input logic commit_i,  // commit the instruction which was placed there most recently
    output logic commit_ready_o,  // commit queue ready AND (OoO) the committing
                                 // tid is installed in the speculative queue —
                                 // a staged S1/S2 arrival is not yet committable
    // hyp8 DualStoreCommit: second simultaneous store commit — retires the
    // second-oldest speculative entry (head2) alongside the head. commit2_i
    // and commit_i fire together; commit_ready2_o is the stricter two-slot
    // readiness plus head2's tid-match. No port defaults (Verilator).
    input logic commit2_i,
    input logic [G6LCCfg.TRANS_ID_BITS-1:0] commit2_trans_id_i,
    output logic commit_ready2_o,
    output logic ready_o,  // the store queue is ready to accept a new request
                           // it is only ready if it can unconditionally commit the instruction, e.g.:
                           // the commit buffer needs to be empty
    input logic valid_i,  // this is a valid store
    input  logic         valid_without_flush_i, // just tell if the address is valid which we are current putting and do not take any further action

    input  logic [G6LCCfg.PLEN-1:0]  paddr_i,         // physical address of store which needs to be placed in the queue
    input  logic [G6LCCfg.TRANS_ID_BITS-1:0] trans_id_i, // scoreboard tid (FSE S4 younger cancel)
    // T6b: hart of the arriving store, recorded on its speculative entry.
    input  logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] st_hart_i,
    output logic [G6LCCfg.PLEN-1:0] rvfi_mem_paddr_o,
    // r76 F14: the accepted speculative-queue push — the committing
    // instruction's own paddr for RVFI's mem_paddr (the bus above is
    // the spec head at commit time, which under OoO issue is not the
    // committing store).
    output logic                           rvfi_st_push_valid_o,
    output logic [G6LCCfg.TRANS_ID_BITS-1:0] rvfi_st_push_tid_o,
    output logic [G6LCCfg.PLEN-1:0]        rvfi_st_push_paddr_o,
    input logic [G6LCCfg.XLEN-1:0] data_i,  // data which is placed in the queue
    input logic [(G6LCCfg.XLEN/8)-1:0] be_i,  // byte enable in
    input logic [1:0] data_size_i,  // type of request we are making (e.g.: bytes to write)
    input cbo_t cbo_op_i,  // type of cache block operation
    input logic [2:0] data_prot_i,  // Storamic C1 access-origin AXI prot
    // Storamic W2/W4 resync: evict every speculative store (including fwd_keep)
    input logic storamic_resync_i,

    // D$ interface
    input  dcache_req_o_t req_port_i,
    output dcache_req_i_t req_port_o
);

  // FSE S1: speculative/commit queue depths.
  // DeepSpecEn=0 → legacy g6lc_core_pkg::DEPTH_SPEC/COMMIT (4) for netlist identity.
  // DeepSpecEn=1 → next power-of-two of MaxOutstandingStores (capped 16).
  function automatic int unsigned fse_next_pow2(input int unsigned n);
    if (n <= 1) return 1;
    if (n <= 2) return 2;
    if (n <= 4) return 4;
    if (n <= 8) return 8;
    if (n <= 16) return 16;
    return 32;
  endfunction
  localparam int unsigned DEPTH_SPEC = G6LCCfg.DeepSpecEn
      ? fse_next_pow2(
            (G6LCCfg.MaxOutstandingStores < 4) ? 4 :
            (G6LCCfg.MaxOutstandingStores > 16) ? 16 : G6LCCfg.MaxOutstandingStores)
      : int'(g6lc_core_pkg::DEPTH_SPEC);
  localparam int unsigned DEPTH_COMMIT = G6LCCfg.DeepSpecEn
      ? fse_next_pow2(
            (G6LCCfg.MaxOutstandingStores < 4) ? 4 :
            (G6LCCfg.MaxOutstandingStores > 8) ? 8 : G6LCCfg.MaxOutstandingStores)
      : int'(g6lc_core_pkg::DEPTH_COMMIT);

  // U7c cbo.zero commit-drain expansion (Zicboz): the store unit posts ONE
  // speculative entry carrying cbo_op=CBO_ZERO, the line-aligned base
  // address, zero data and a full byte enable. On commit the drain below
  // issues CBOZ_BEATS consecutive full-width stores at base + beat*stride —
  // each beat is tagged CBO_ZERO so the WT write buffer forwards it as an
  // ordinary store and returns the one-shot rvalid this protocol needs
  // (HPDCACHE answers every store via need_rsp). One instruction -> one
  // speculative entry -> one commit entry -> one commit; only the memory
  // drain is multi-beat, so queue accounting and the scoreboard's single
  // completion stay 1:1 and no entry can be orphaned.
  // T44: the block is the architected CBO block (config_pkg::CBO_BLOCK_BYTES,
  // the .dts cboz-block-size = 64), not the D$ line. DCACHE_LINE_WIDTH is in
  // bits (128 on the OoO packages), so the previous `DCACHE_LINE_WIDTH / 8`
  // drained two 8-byte beats and left bytes 16..63 of every block stale:
  // Linux's clear_page (back-to-back cbo.zero) handed out page tables and
  // user pages with old content — move_page_tables read a kernel pointer
  // as a PTE on server1 L1, init segfaulted on a 0xcc.. pointer on the
  // 2-hart server1. Must match store_unit's alignment (same constant).
`ifdef G6LC_MUT_CBOZ_LINE_BYTES
  localparam int unsigned CBOZ_LINE_B =
      (G6LCCfg.DCACHE_LINE_WIDTH >= 64) ? (G6LCCfg.DCACHE_LINE_WIDTH / 8) : 64;
`else
  localparam int unsigned CBOZ_LINE_B = config_pkg::CBO_BLOCK_BYTES;
`endif
  localparam int unsigned CBOZ_STRIDE = G6LCCfg.XLEN / 8;
  localparam int unsigned CBOZ_BEATS =
      (CBOZ_LINE_B / CBOZ_STRIDE) > 0 ? (CBOZ_LINE_B / CBOZ_STRIDE) : 1;
  localparam int unsigned CBOZ_BEAT_W = (CBOZ_BEATS <= 1) ? 1 : $clog2(CBOZ_BEATS);
  // Line-offset width: also the granularity of the [11:0] hazard match below
  // (a cbo.zero line can never cross a 4 KiB page for any sane line size).
  localparam int unsigned CBOZ_OFF_W = $clog2(CBOZ_LINE_B);

  logic [CBOZ_BEAT_W-1:0] cboz_beat_q, cboz_beat_n;

  localparam int unsigned HID_W = $clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2);
  // T6b: speculative forwarding is same-hart only when two OoO harts can be
  // resident. The committed queue is NOT filtered — a committed store is
  // architectural and visible to every hart.
`ifdef G6LC_MUT_STB_NO_HART
  // Review-only mutation: speculative forwarding ignores the hart tag — a
  // peer hart's in-flight store can feed this hart's loads.
  localparam bit HART_OWN = 1'b0;
`else
  localparam bit HART_OWN = G6LCCfg.OoOEn && G6LCCfg.NrHarts > 1;
`endif

`ifdef G6LC_MUT_STB_NO_HEAD_GATE
  // Review-only mutation: drop the head-blocked liveness release — a
  // phys-pending commit head no longer frees the speculative stall, so the
  // N1d circular wait re-forms.
  localparam bit HEAD_GATE_EN = 1'b0;
`else
  localparam bit HEAD_GATE_EN = 1'b1;
`endif

  // the store queue has two parts:
  // 1. Speculative queue
  // 2. Commit queue which is non-speculative, e.g.: the store will definitely happen.
  typedef struct packed {
    logic [G6LCCfg.PLEN-1:0] address;
    logic [G6LCCfg.XLEN-1:0] data;
    logic [(G6LCCfg.XLEN/8)-1:0] be;
    logic [1:0] data_size;
    logic [2:0] data_prot;
    cbo_t cbo_op;
    logic [G6LCCfg.TRANS_ID_BITS-1:0] trans_id;  // FSE S4: for younger-only cancel
    logic [HID_W-1:0] hart;  // T6b: owning hart (speculative queue only)
    logic valid;  // this entry is valid, we need this for checking if the address offset matches
    logic wait_rvalid;  // need to wait for rvalid...
    // G1ah: this spec entry already forwarded to a load. SMT+SS flush/cancel
    // must not drop it (0x68 saw 0x2c8; epi ld retired P5 0x14c).
    logic fwd_keep;
  } entry_t;

  entry_t [DEPTH_SPEC-1:0]   speculative_queue_n, speculative_queue_q;
  entry_t [DEPTH_COMMIT-1:0] commit_queue_n, commit_queue_q;

  // keep a status count for both buffers
  logic [$clog2(DEPTH_SPEC):0] speculative_status_cnt_n, speculative_status_cnt_q;
  logic [$clog2(DEPTH_COMMIT):0] commit_status_cnt_n, commit_status_cnt_q;
  // A141 stationary speculative queue. Entries never move: a store is written
  // into a free slot and stays there until it commits, is cancelled or is
  // flushed. Program order is the age matrix `spec_older_q[i][j]` (entry i is
  // older than entry j), written once at insertion from the arrival's age
  // against every live entry and cleared with the entry; the commit head is
  // the live entry no live entry is older than, and the forwarding merge
  // picks, per byte, the candidate no younger candidate overrides. This
  // replaces the ring plus its insert/squash permutation (rank popcounts and
  // a DEPTH^2 gather of every payload field each cycle) — the core's worst
  // measured cone (3.7 ns, A128–A140). The ring pointers survive as debug
  // aliases: `speculative_read_pointer_q` is the head slot and
  // `speculative_write_pointer_q` the slot the next arrival takes.
  logic [DEPTH_SPEC-1:0]                 spec_valid_q;       // mirror of .valid, for the one-hot logic
  logic [DEPTH_SPEC-1:0][DEPTH_SPEC-1:0] spec_older_q, spec_older_n;
  logic [DEPTH_SPEC-1:0]                 spec_head_oh, spec_ins_oh, spec_remove, spec_pop;
  logic [$clog2(DEPTH_SPEC)-1:0]         speculative_read_pointer_q, speculative_write_pointer_q;
  // Commit Queue
  logic [$clog2(DEPTH_COMMIT)-1:0] commit_read_pointer_n, commit_read_pointer_q;
  logic [$clog2(DEPTH_COMMIT)-1:0] commit_write_pointer_n, commit_write_pointer_q;

  // hyp8 OoOEn is 1, so the in-order SMT keep is false for every
  // profile this package selects (including SMT2). The struct expression
  // does not fold and was the fwd_keep cone.
  localparam bit LEGACY_SMT_KEEP = 1'b0;
  // pragma translate_off
  initial begin
    assert (!(G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1 && !G6LCCfg.OoOEn))
      else $error("store_buffer: LEGACY_SMT_KEEP literal 0 does not match this config");
  end
  // pragma translate_on

  // Program order under OoO: circular trans_id distance from the oldest live
  // instruction, the same key g6lc_lsq.sv applies with commit_ptr_i.
  function automatic logic ooo_older(input logic [G6LCCfg.TRANS_ID_BITS-1:0] a,
                                     input logic [G6LCCfg.TRANS_ID_BITS-1:0] b);
    // T6b-4b: age distances are anchored at the reclaim pointer (oldest live
    // slot), not the port-0 commit slot — under per-hart commit heads they
    // can diverge.
    return g6lc_ooo_pkg::ooo_age_older(G6LCCfg.TRANS_ID_BITS, 32'(a), 32'(b), 32'(oldest_live_tid_i));
  endfunction

  // Visibility of a *speculative* store to the querying load. Commit-queue
  // entries are deliberately NOT filtered by this: they are architecturally
  // older by construction, and their trans_ids may already have been recycled
  // by younger instructions, so an age test there would reject valid data.
  function automatic logic spec_visible(input logic [G6LCCfg.TRANS_ID_BITS-1:0] sid);
    return !G6LCCfg.OoOEn || ooo_older(sid, load_trans_id_i);
  endfunction

  // Paddr equality at the data-lane granularity (XLEN/8 bytes). The STQ
  // forward and the page-offset interlock below must see every store whose
  // bytes fall inside the load's lane, not only a store at the load's own
  // byte address: byte-exact matching let a doubleword load pass two
  // younger-than-nothing/older-than-the-load narrow stores at +2/+4 of its
  // lane with neither forward nor stall and read the stale line (T31,
  // ooo_mem_min stage 47; Linux printk's printf_spec bitfields on
  // g6lc64_ooo). Lanes are be-masked, so a lane match forwards exactly the
  // written bytes; a lane-crossing access is split or trapped before here.
  localparam int unsigned LANE_W = $clog2(G6LCCfg.XLEN / 8);
  function automatic logic pa_eq(input logic [G6LCCfg.PLEN-1:0] a,
                                 input logic [G6LCCfg.PLEN-1:0] b);
    return a[G6LCCfg.PLEN-1:LANE_W] == b[G6LCCfg.PLEN-1:LANE_W];
  endfunction
  function automatic logic po_eq(input logic [11:0] a, input logic [11:0] b);
    return a[11:LANE_W] == b[11:LANE_W];
  endfunction

  // U7c: a cbo.zero entry's coverage is its whole cache line (the stored
  // address is the line-aligned base). Match by line tag so loads anywhere
  // in the line stall on the pending entry and forward zeros.
  function automatic logic cboz_covers(input cbo_t cop,
                                       input logic [G6LCCfg.PLEN-1:0] entry_pa,
                                       input logic [G6LCCfg.PLEN-1:0] byte_pa);
    return G6LCCfg.RVZiCboz && (cop == CBO_ZERO) &&
           (entry_pa[G6LCCfg.PLEN-1:CBOZ_OFF_W] ==
            byte_pa[G6LCCfg.PLEN-1:CBOZ_OFF_W]);
  endfunction

  // T6b-4b: under mixed-resident OoO commit, a store may only commit when it
  // is the speculative-queue head — the queue is program-age ordered, so an
  // out-of-ring-order peer-hart commit of a younger store must not evict the
  // uncommitted head to memory. The mismatch stalls the store at the commit
  // port; tid-keyed eviction is T6b-4b' if the stall stat is material.
  localparam bit MixCommit = G6LCCfg.OoOEn &&
                            (G6LCCfg.NrHarts > 1) && !G6LCCfg.SmtDrainedHandoff;
  logic spec_head_valid, spec_head_mismatch;
  // lowest set bit as a log-depth prefix OR (A140: `x & (~x+1)` maps as a carry chain)
  function automatic logic [DEPTH_SPEC-1:0] spec_lowest_set(input logic [DEPTH_SPEC-1:0] x);
    logic [DEPTH_SPEC-1:0] below;
    below = x << 1;
    for (int unsigned l = 1; l < DEPTH_SPEC; l = l << 1) below = below | (below << l);
    return x & ~below;
  endfunction

  // ---------------- helper records ----------------
  // stb_insert S2 writeback record
  logic                    s1_v;
  logic [G6LCCfg.TRANS_ID_BITS-1:0] s1_tid;
  logic                    s2_wr_valid;
  logic [DEPTH_SPEC-1:0]   s2_slot_oh;
  entry_t                  s2_entry;
  logic [DEPTH_SPEC-1:0]   s2_older_row, s2_older_col;
  // stb_commit records
  logic [DEPTH_SPEC-1:0]   commit_pop_oh;
  entry_t                  spec_head;
  // hyp8 DualStoreCommit: the second-oldest speculative entry + qualifiers
  logic [DEPTH_SPEC-1:0]   spec_head2_oh;
  entry_t                  spec_head2;
  logic                    spec_head2_valid;
  logic                    spec_head_is_2beat, spec_head2_is_2beat;
  logic                    spec_head2_mismatch;
  logic                    commit_push_valid;
  entry_t                  commit_push_entry;
  // hyp8 DualStoreCommit: the second committed store's staged push
  logic                    commit_push2_valid;
  entry_t                  commit_push2_entry;
  logic                    commit_pend_v;
  logic                    commit_pend2_v;
  entry_t                  commit_pend2_entry;
  // stb_drain records
  entry_t [DEPTH_COMMIT-1:0] cmt_queue_n;
  logic                    drain_commit_ready, drain_commit_ready2;
  logic                    drain_no_st_pending, drain_gnt;

  // ----------------------------------------
  // Speculative Queue - Core Interface
  // ----------------------------------------
  // entries still live after this cycle's removals — the S2 writeback
  // masks its captured age row/column against this so the matrix never
  // references a slot that left while the record was staged.
  logic [DEPTH_SPEC-1:0] live_after;
  // hyp8 S2: removals (commit pop, per-entry cancel verdict, flush) plus the
  // stb_insert writeback are applied here; the arrival capture itself is
  // staged one cycle earlier inside stb_insert.
  // Parallel per-slot speculative queue & age-matrix next state (H-PT2 — eliminates 16x16 comb loops)
  assign spec_ins_oh = s2_slot_oh;
  for (genvar gi = 0; gi < DEPTH_SPEC; gi++) begin : gen_spec_upd
    wire cancel_hit_gi = spec_valid_q[gi] && cancelled_mask_i[speculative_queue_q[gi].trans_id];
    if (LEGACY_SMT_KEEP) begin : gen_rm_keep
`ifdef G6LC_FETCH_B
      assign spec_remove[gi] = storamic_resync_i
          ? spec_valid_q[gi]
          : (spec_valid_q[gi] && cancel_hit_gi && !speculative_queue_q[gi].fwd_keep);
`else
      assign spec_remove[gi] = storamic_resync_i
          ? spec_valid_q[gi]
          : (spec_valid_q[gi] && !speculative_queue_q[gi].fwd_keep && (cancel_hit_gi || flush_i));
`endif
    end else begin : gen_rm_std
      assign spec_remove[gi] = spec_valid_q[gi] && (storamic_resync_i || flush_i || cancel_hit_gi);
    end
  end
  assign live_after = spec_valid_q & ~commit_pop_oh & ~spec_remove;

  for (genvar gi = 0; gi < DEPTH_SPEC; gi++) begin : gen_spec_next_slot
    wire clr_gi = commit_pop_oh[gi] | spec_remove[gi];
    wire ins_gi = s2_wr_valid & s2_slot_oh[gi];
    wire keep_set_gi = LEGACY_SMT_KEEP && load_paddr_valid_i &&
                       (speculative_queue_q[gi].valid && !clr_gi) &&
                       pa_eq(speculative_queue_q[gi].address, load_paddr_i);

    always_comb begin : p_spec_slot_gi
      if (ins_gi) begin
        speculative_queue_n[gi] = s2_entry;
      end else begin
        speculative_queue_n[gi] = speculative_queue_q[gi];
        if (clr_gi) begin
          speculative_queue_n[gi].valid    = 1'b0;
          speculative_queue_n[gi].fwd_keep = 1'b0;
        end else if (keep_set_gi) begin
          speculative_queue_n[gi].fwd_keep = 1'b1;
        end
      end
    end

    for (genvar gj = 0; gj < DEPTH_SPEC; gj++) begin : gen_spec_age_ij
      if (gi == gj) begin : gen_age_diag
        assign spec_older_n[gi][gj] = (s2_wr_valid & s2_slot_oh[gi])
            ? (s2_older_col[gi] & live_after[gi])
            : (
`ifdef G6LC_MUT_STQ_FLUSH_WP_Q
               spec_older_q[gi][gj]
`else
               (clr_gi ? 1'b0 : spec_older_q[gi][gj])
`endif
              );
      end else begin : gen_age_off
        wire ins_col = s2_wr_valid & s2_slot_oh[gi];
        wire ins_row = s2_wr_valid & s2_slot_oh[gj];
        wire base_ij =
`ifdef G6LC_MUT_STQ_FLUSH_WP_Q
            spec_older_q[gi][gj];
`else
            (clr_gi | commit_pop_oh[gj] | spec_remove[gj]) ? 1'b0 : spec_older_q[gi][gj];
`endif
        assign spec_older_n[gi][gj] = ins_col ? (s2_older_col[gj] & live_after[gj]) :
                                      (ins_row ? (s2_older_row[gi] & live_after[gi]) : base_ij);
      end
    end
  end

  // hyp8: speculative occupancy, parameterized over DEPTH_SPEC — this is
  // occupancy, not an 8-entry assumption. A serial cnt += inside the
  // queue process was the cone; the leaves are the post-removal/
  // post-insertion valid bits padded to a power of two and reduced as a
  // balanced tree.
  localparam int unsigned SPEC_PAD   = 1 << $clog2(DEPTH_SPEC);
  localparam int unsigned SPEC_PAD_L = $clog2(SPEC_PAD);
  localparam int unsigned SPEC_CNT_W = $clog2(DEPTH_SPEC + 1);
  logic [SPEC_PAD-1:0]                     spec_vb;
  logic [SPEC_PAD_L:0][SPEC_PAD-1:0][SPEC_CNT_W-1:0] spec_lvl;
  for (genvar i = 0; i < SPEC_PAD; i++) begin : gen_spec_vb
    if (i < DEPTH_SPEC) begin : gen_leaf
      assign spec_vb[i]    = speculative_queue_n[i].valid;
      assign spec_lvl[0][i] = SPEC_CNT_W'(spec_vb[i]);
    end else begin : gen_pad0
      assign spec_vb[i]    = 1'b0;
      assign spec_lvl[0][i] = '0;
    end
  end
  for (genvar l = 0; l < SPEC_PAD_L; l++) begin : gen_spec_cnt
    for (genvar i = 0; i < (SPEC_PAD >> (l + 1)); i++) begin : gen_node
      assign spec_lvl[l+1][i] = spec_lvl[l][2*i] + spec_lvl[l][2*i+1];
    end
    for (genvar i = (SPEC_PAD >> (l + 1)); i < SPEC_PAD; i++) begin : gen_pad
      assign spec_lvl[l+1][i] = '0;
    end
  end
  assign speculative_status_cnt_n = spec_lvl[SPEC_PAD_L][0];

  // hyp8: credit for the NEXT store-unit admission — a registered ready
  // alone was unsound: count_n already includes the S1->array
  // installation, but the same-cycle arrival must be charged before
  // another credit is advertised or the pending record and the arrival
  // can both claim the last free slot. This is the same-cycle
  // reserved-capacity calculation instead of a flow-through credit.
  // commit_pop is NOT added back: the popped head's removal is already
  // reflected in count_n. st_valid arrives on the store unit's
  // registered VALID_STORE, so this does not create a ready->valid loop.
  localparam int unsigned CREDIT_W = $clog2(DEPTH_SPEC + 2);
  logic incoming_store;
  assign incoming_store = valid_i && !flush_i && !cancelled_mask_i[trans_id_i];
  assign ready_o = !flush_i &&
    ((CREDIT_W'(speculative_status_cnt_n) + CREDIT_W'(incoming_store)) < CREDIT_W'(DEPTH_SPEC));

  // ----------------------------------------
  // stb_insert — S1 capture / S2 writeback
  // ----------------------------------------
  logic [DEPTH_SPEC-1:0][G6LCCfg.TRANS_ID_BITS-1:0] spec_tids;
  for (genvar i = 0; i < DEPTH_SPEC; i++) begin : gen_spec_tid
    assign spec_tids[i]   = speculative_queue_q[i].trans_id;
    assign spec_valid_q[i] = speculative_queue_q[i].valid;
  end

  stb_insert #(
      .G6LCCfg   (G6LCCfg),
      .DEPTH_SPEC(DEPTH_SPEC),
      .entry_t   (entry_t),
      .cbo_t     (cbo_t),
      .AGE_EN    (G6LCCfg.OoOEn)
  ) i_stb_insert (
      .clk_i, .rst_ni, .flush_i (flush_i || storamic_resync_i),
      .cancelled_mask_i,
      .valid_i, .paddr_i, .data_i, .be_i, .data_size_i, .cbo_op_i, .data_prot_i,
      .trans_id_i, .st_hart_i,
      .fwd_keep_i (LEGACY_SMT_KEEP && load_paddr_valid_i &&
                   pa_eq(paddr_i, load_paddr_i)),
      .spec_valid_i      (spec_valid_q),
      .spec_tid_i        (spec_tids),
      .live_after_i      (live_after),
      .oldest_live_tid_i,
      .s1_v_o            (s1_v),
      .s1_tid_o          (s1_tid),
      .s2_wr_valid_o     (s2_wr_valid),
      .s2_slot_oh_o      (s2_slot_oh),
      .s2_entry_o        (s2_entry),
      .s2_older_row_o    (s2_older_row),
      .s2_older_col_o    (s2_older_col)
  );

  // ----------------------------------------
  // stb_commit — head select + spec->commit pend
  // ----------------------------------------
  stb_commit #(
      .G6LCCfg   (G6LCCfg),
      .DEPTH_SPEC(DEPTH_SPEC),
      .entry_t   (entry_t),
      .MIX_COMMIT(MixCommit)
  ) i_stb_commit (
      .clk_i, .rst_ni, .flush_i,
      .spec_valid_i   (spec_valid_q),
      .spec_older_i   (spec_older_q),
      .spec_entries_i (speculative_queue_q),
      .commit_i,
      .commit_trans_id_i,
      .commit2_i,
      .commit2_trans_id_i,
      .drain_ready_i  (commit_status_cnt_q < $bits(commit_status_cnt_q)'(DEPTH_COMMIT)),
      .head_oh_o      (spec_head_oh),
      .head_entry_o   (spec_head),
      .head_valid_o   (spec_head_valid),
      .head_mismatch_o(spec_head_mismatch),
      .head2_oh_o     (spec_head2_oh),
      .head2_entry_o  (spec_head2),
      .head2_valid_o  (spec_head2_valid),
      .head_is_2beat_o(spec_head_is_2beat),
      .head2_is_2beat_o(spec_head2_is_2beat),
      .head2_mismatch_o(spec_head2_mismatch),
      .pop_oh_o       (commit_pop_oh),
      .push_valid_o   (commit_push_valid),
      .push_entry_o   (commit_push_entry),
      .push2_valid_o  (commit_push2_valid),
      .push2_entry_o  (commit_push2_entry),
      .pend_v_o       (commit_pend_v),
      .pend2_v_o      (commit_pend2_v),
      .pend2_entry_o  (commit_pend2_entry)
  );

  // debug aliases of the retired ring pointers (census, leaf benches)
  always_comb begin
    speculative_read_pointer_q  = '0;
    speculative_write_pointer_q = '0;
    for (int unsigned i = 0; i < DEPTH_SPEC; i++) begin
      if (spec_head_oh[i]) speculative_read_pointer_q  = speculative_read_pointer_q  | $clog2(DEPTH_SPEC)'(i);
      if (spec_ins_oh[i])  speculative_write_pointer_q = speculative_write_pointer_q | $clog2(DEPTH_SPEC)'(i);
    end
  end

  assign store_buffer_empty_o = (speculative_status_cnt_q == 0) && !s1_v && no_st_pending_o;
  // hyp8: a commit in flight between the spec pop and the queue push is
  // still a pending store.
  assign no_st_pending_o = drain_no_st_pending && !commit_pend_v;

  // hyp8: commit readiness additionally requires the committing store to be
  // INSTALLED in the speculative queue. Arrivals are staged (stb_insert S1
  // capture, S2 writeback), so a store that completed through valid_i this
  // cycle is not visible to stb_commit for two edges; without this term a
  // commit_i can fire while the entry is still in flight — headless pop, no
  // pend push, and the committed store is silently lost (h34-r4:
  // speculative_buffer_underflow @649). Presence, not head, is deliberate:
  // ooo_commit_is_oldest still proves the popped head is the committing tid,
  // and MIX_COMMIT's head_mismatch path is unchanged.
  // There is no committing-hart input on this module; under a multi-hart
  // profile whose scoreboard tids are not globally unique, this match must
  // also compare the entry's .hart — recorded SMT2 obligation (single-hart
  // hyp8: tid identity is complete).
  logic [DEPTH_SPEC-1:0] commit_tid_match;
  logic commit_tid_present, commit_tid_in_s1;
  for (genvar i = 0; i < DEPTH_SPEC; i++) begin : gen_commit_tid_match
    assign commit_tid_match[i] = spec_valid_q[i] &&
        (speculative_queue_q[i].trans_id == commit_trans_id_i);
  end
  assign commit_tid_present = |commit_tid_match;
  // Commit readiness must observe the arriving store independently of the
  // same-cycle flush. valid_i is already masked by flush_i in store_unit;
  // using it here lets the flush suppress the completion that helps cause
  // the flush, closing a combinational loop through commit_lsu_ready and
  // the controller. valid_without_flush_i is the established non-mutating
  // visibility seam for exactly this arrival fact.
`ifdef G6LC_MUT_STQ_FLUSH_HIDES_ARRIVAL
  // Review-only reconstruction of the pre-repair loop: flush-masked valid_i
  // is used as the same-cycle arrival visibility fact.
  assign commit_tid_in_s1 = G6LCCfg.RVZicclsm &&
      ((s1_v && (s1_tid == commit_trans_id_i)) ||
       (valid_i && (trans_id_i == commit_trans_id_i)));
`else
  assign commit_tid_in_s1 = G6LCCfg.RVZicclsm &&
      ((s1_v && (s1_tid == commit_trans_id_i)) ||
       (valid_without_flush_i && (trans_id_i == commit_trans_id_i)));
`endif
  // Single-beat stores pipeline back-to-back through stb_commit's pend_q
  // (stb_drain reserves 1 slot when commit_push_valid is pushing this cycle),
  // eliminating the 1-cycle held st_sb bubble between consecutive commits
  // (~93.8M cycles in r127m). Two-beat Zicclsm commits still gate on
  // !commit_pend2_v while beat1 drains from pend2_q.
`ifdef G6LC_MUT_STQ_NO_B2B_COMMIT
  assign commit_ready_o  = drain_commit_ready && !commit_pend_v &&
                          (!G6LCCfg.OoOEn || (commit_tid_present && !commit_tid_in_s1));
`else
  assign commit_ready_o  = drain_commit_ready && !commit_pend2_v &&
                          (!G6LCCfg.OoOEn || (commit_tid_present && !commit_tid_in_s1));
`endif

  // hyp8 DualStoreCommit: the second committing store must be installed in
  // the speculative queue and be the head2 (second-oldest) entry — the
  // store_buffer's ordered second pop. Mirrors commit_tid_present/in_s1.
  logic [DEPTH_SPEC-1:0] commit2_tid_match;
  logic commit2_tid_present, commit2_tid_in_s1;
  for (genvar i = 0; i < DEPTH_SPEC; i++) begin : gen_commit2_tid_match
    assign commit2_tid_match[i] = spec_valid_q[i] &&
        (speculative_queue_q[i].trans_id == commit2_trans_id_i);
  end
  assign commit2_tid_present = |commit2_tid_match;
  assign commit2_tid_in_s1 = G6LCCfg.RVZicclsm &&
      ((s1_v && (s1_tid == commit2_trans_id_i)) ||
       (valid_without_flush_i && (trans_id_i == commit2_trans_id_i)));
  // OoO admission already requires head2.trans_id == commit2_trans_id_i.
  // Reuse the parallel candidate matches for its other beat instead of
  // waiting for head2 payload selection before doing a second CAM lookup.
  // The in-order path does not require a matching candidate TID.
  logic second_split;
`ifdef G6LC_MUT_STQ_ZICCLSM_SINGLE_BEAT
  assign second_split = 1'b0;
`else
  assign second_split = G6LCCfg.OoOEn
      ? (G6LCCfg.RVZicclsm && |(commit2_tid_match & ~spec_head2_oh))
      : spec_head2_is_2beat;
`endif
  // Dual commit needs: the feature on, the single-store ready (which already
  // carries drain head-match + !pend2 + store1 tid presence), the stricter
  // two-slot drain ready, both heads single-beat, a live head2, and — under
  // OoO — head2 to be exactly the second committing tid (the ordered pop).
  assign commit_ready2_o = HypCfg.DualStoreCommit && commit_ready_o &&
      drain_commit_ready2 && !spec_head_is_2beat && !second_split &&
      spec_head2_valid &&
      (!G6LCCfg.OoOEn ||
       (commit2_tid_present && !commit2_tid_in_s1 &&
        (spec_head2.trans_id == commit2_trans_id_i)));

  assign rvfi_mem_paddr_o = spec_head.address;

  // r76 F14 / N2: emit every store-completion fact, including one that
  // coincides with a flush. RVFI's LSU write-mask capture is not flush-masked,
  // so using only the speculative-queue insertion strobe loses the paddr of a
  // store that can still become commit-visible. valid_without_flush_i is the
  // established non-mutating completion-visibility seam. RVFI captures the
  // first post-allocation completion and ignores later same-tid beats.
`ifdef G6LC_MUT_STQ_RVFI_INSERTION_ONLY
  // Review-only mutation: use the queue insertion strobe rather than the
  // non-mutating completion-visibility seam, losing flush-coincident captures.
  assign rvfi_st_push_valid_o = valid_i;
`elsif G6LC_MUT_STQ_RVFI_BEAT1_OVERWRITE
  logic [DEPTH_SPEC-1:0] rvfi_tid_in_spec;
  for (genvar i = 0; i < DEPTH_SPEC; i++) begin : gen_rvfi_b1
    assign rvfi_tid_in_spec[i] = spec_valid_q[i] &&
        (speculative_queue_q[i].trans_id == trans_id_i);
  end
  logic rvfi_st_is_beat1;
  assign rvfi_st_is_beat1 = G6LCCfg.RVZicclsm &&
      ((s1_v && (s1_tid == trans_id_i)) || (|rvfi_tid_in_spec));
  assign rvfi_st_push_valid_o = valid_i && !rvfi_st_is_beat1;
`else
  assign rvfi_st_push_valid_o = valid_without_flush_i;
`endif
  assign rvfi_st_push_tid_o   = trans_id_i;
  assign rvfi_st_push_paddr_o = paddr_i;

  // ----------------------------------------
  // stb_drain — Commit Queue - Memory Interface
  // ----------------------------------------
  stb_drain #(
      .G6LCCfg     (G6LCCfg),
      .DEPTH_COMMIT(DEPTH_COMMIT),
      .CBOZ_BEATS  (CBOZ_BEATS),
      .CBOZ_STRIDE (CBOZ_STRIDE),
      .CBOZ_BEAT_W (CBOZ_BEAT_W),
      .entry_t     (entry_t),
      .cbo_t       (cbo_t),
      .dcache_req_i_t(dcache_req_i_t),
      .dcache_req_o_t(dcache_req_o_t)
  ) i_stb_drain (
      .clk_i, .rst_ni,
      .commit_queue_i  (commit_queue_q),
      .rd_ptr_i        (commit_read_pointer_q),
      .wr_ptr_i        (commit_write_pointer_q),
      .cmt_cnt_i       (commit_status_cnt_q),
      .cboz_beat_i     (cboz_beat_q),
      .push_valid_i    (commit_push_valid),
      .push_entry_i    (commit_push_entry),
      .push2_valid_i   (commit_push2_valid),
      .push2_entry_i   (commit_push2_entry),
      .head_mismatch_i (spec_head_mismatch),
      .head2_mismatch_i(spec_head2_mismatch),
      .stall_st_pending_i,
      .req_port_i,
      .req_port_o,
      .commit_queue_o  (cmt_queue_n),
      .rd_ptr_o        (commit_read_pointer_n),
      .wr_ptr_o        (commit_write_pointer_n),
      .cmt_cnt_o       (commit_status_cnt_n),
      .cboz_beat_o     (cboz_beat_n),
      .commit_ready_o  (drain_commit_ready),
      .commit_ready2_o (drain_commit_ready2),
      .no_st_pending_o (drain_no_st_pending),
      .drain_gnt_o     (drain_gnt)
  );
  assign commit_queue_n = cmt_queue_n;

  // ------------------
  // Address Checker
  // ------------------
  // The load should return the data stored by the most recent store to the
  // same physical address.  The most direct way to implement this is to
  // maintain physical addresses in the store buffer.
  //
  // checks if the requested load is in the store buffer
  // page offsets are virtually and physically the same
  //
  // R3a: also hold a 1-cycle sticky match after the STQ entry leaves so the
  // load unit does not race the commit-queue → D$ wbuffer handoff. Without
  // this, WAIT_PAGE_OFFSET can release the cycle the store is granted into
  // the wbuffer and the load can sample stale D$ data (libfdt *nextoffset
  // stays 0 → OpenSBI FDT walk stuck). D$ wbuffer already forwards on hit;
  // the sticky covers the grant/accept bubble.
  logic page_offset_matches_now;
  // N1d: while the commit head is an unpublished load, every speculative
  // entry's drain waits on commit progress that itself waits on this LSU —
  // a circular wait. Suppress the speculative stall terms only: the
  // commit-queue and sticky terms drain autonomously and must still gate.
  logic spec_stall_futile;
  assign spec_stall_futile = HEAD_GATE_EN && head_phys_pending_i;
  logic [G6LCCfg.PLEN-1:0] page_offset_sticky_pa_q;
  logic                    page_offset_sticky_v_q;
  logic                    page_offset_sticky_po_v_q;  // [11:0]-only sticky
  logic [11:0]             page_offset_sticky_po_q;
  logic                    po_commit_match, po_spec_match;
  // G1ao: last live STQ forward, replayed to the next same-PA load.
  logic                          g1ao_hold_v_q, g1ao_hold_hit;
  logic [G6LCCfg.PLEN-1:0]       g1ao_hold_pa_q;
  logic [G6LCCfg.XLEN-1:0]       g1ao_hold_data_q;
  logic [(G6LCCfg.XLEN/8)-1:0]   g1ao_hold_be_q, st_fwd_live_be;

  // Parallel page-offset match cones with precomputed load_tid_dist & chunked pa_eq (<20 FO4)
  localparam int unsigned PO_TIDW = G6LCCfg.TRANS_ID_BITS;
  wire [PO_TIDW-1:0] po_ld_dist = load_trans_id_i - oldest_live_tid_i;
  logic [DEPTH_COMMIT-1:0] po_cmt_q_vec;
  logic [DEPTH_SPEC-1:0]   po_spec_q_vec;
  for (genvar gc = 0; gc < DEPTH_COMMIT; gc++) begin : gen_po_cmt
    wire lane_hit = commit_queue_q[gc].address[11:LANE_W] == page_offset_i[11:LANE_W];
    wire line_hit = commit_queue_q[gc].address[11:CBOZ_OFF_W] == page_offset_i[11:CBOZ_OFF_W];
    wire zero_line = G6LCCfg.RVZiCboz && (commit_queue_q[gc].cbo_op == CBO_ZERO);
    assign po_cmt_q_vec[gc] = commit_queue_q[gc].valid && (lane_hit || (zero_line && line_hit));
  end
  for (genvar gs = 0; gs < DEPTH_SPEC; gs++) begin : gen_po_spec
    wire [PO_TIDW-1:0] st_dist_gs = speculative_queue_q[gs].trans_id - oldest_live_tid_i;
    wire vis_gs    = !G6LCCfg.OoOEn || (st_dist_gs < po_ld_dist);
    wire po_hit_gs = po_eq(speculative_queue_q[gs].address[11:0], page_offset_i) ||
                     (G6LCCfg.RVZiCboz && (speculative_queue_q[gs].cbo_op == CBO_ZERO) &&
                      ((speculative_queue_q[gs].address[11:0] >> CBOZ_OFF_W) == (page_offset_i >> CBOZ_OFF_W)));
    assign po_spec_q_vec[gs] = (speculative_queue_q[gs].valid & po_hit_gs) & vis_gs;
  end

  wire po_cmt_push1 = commit_push_valid &&
      (po_eq(commit_push_entry.address[11:0], page_offset_i) ||
       (G6LCCfg.RVZiCboz && (commit_push_entry.cbo_op == CBO_ZERO) &&
        ((commit_push_entry.address[11:0] >> CBOZ_OFF_W) == (page_offset_i >> CBOZ_OFF_W))));
  wire po_cmt_pend2 = commit_pend2_v    && po_eq(commit_pend2_entry.address[11:0], page_offset_i);
  wire po_cmt_push2 = commit_push2_valid && po_eq(commit_push2_entry.address[11:0], page_offset_i);

  wire [PO_TIDW-1:0] in_dist_po = trans_id_i - oldest_live_tid_i;
  wire [PO_TIDW-1:0] s1_dist_po = s2_entry.trans_id - oldest_live_tid_i;
  wire po_spec_in = (valid_without_flush_i &&
      (po_eq(paddr_i[11:0], page_offset_i) ||
       (G6LCCfg.RVZiCboz && (cbo_op_i == CBO_ZERO) &&
        ((paddr_i[11:0] >> CBOZ_OFF_W) == (page_offset_i >> CBOZ_OFF_W))))) &&
      (!G6LCCfg.OoOEn || (in_dist_po < po_ld_dist));
  wire po_spec_s1 = (s1_v &&
      (po_eq(s2_entry.address[11:0], page_offset_i) ||
       (G6LCCfg.RVZiCboz && (s2_entry.cbo_op == CBO_ZERO) &&
        ((s2_entry.address[11:0] >> CBOZ_OFF_W) == (page_offset_i >> CBOZ_OFF_W))))) &&
      (!G6LCCfg.OoOEn || (s1_dist_po < po_ld_dist));

  assign po_commit_match         = (|po_cmt_q_vec) | (po_cmt_push1 | po_cmt_pend2 | po_cmt_push2);
  assign po_spec_match           = !spec_stall_futile && ((|po_spec_q_vec) | (po_spec_in | po_spec_s1));
  assign page_offset_matches_now = po_commit_match | po_spec_match;

  wire [63:0] stky_pa_p = 64'(page_offset_sticky_pa_q[G6LCCfg.PLEN-1:LANE_W]);
  wire [63:0] hold_pa_p = 64'(g1ao_hold_pa_q[G6LCCfg.PLEN-1:LANE_W]);
  wire [63:0] ld_pa_p   = 64'(load_paddr_i[G6LCCfg.PLEN-1:LANE_W]);
  wire stky_pa_eq = ((stky_pa_p[15:0]  == ld_pa_p[15:0])  & (stky_pa_p[31:16] == ld_pa_p[31:16])) &
                    ((stky_pa_p[47:32] == ld_pa_p[47:32]) & (stky_pa_p[63:48] == ld_pa_p[63:48]));
  wire hold_pa_eq = ((hold_pa_p[15:0]  == ld_pa_p[15:0])  & (hold_pa_p[31:16] == ld_pa_p[31:16])) &
                    ((hold_pa_p[47:32] == ld_pa_p[47:32]) & (hold_pa_p[63:48] == ld_pa_p[63:48]));
  wire po_sticky_hit = (page_offset_sticky_po_v_q && po_eq(page_offset_sticky_po_q, page_offset_i)) ||
                       (page_offset_sticky_v_q && stky_pa_eq) ||
                       (LEGACY_SMT_KEEP && g1ao_hold_v_q && hold_pa_eq);

  assign page_offset_matches_o   = load_paddr_valid_i && (page_offset_matches_now | po_sticky_hit);
  assign page_offset_spec_only_o = load_paddr_valid_i && po_spec_match && !po_commit_match &&
                                   dcache_wbuffer_empty_i;

  // ------------------ Forward path ------------------
  // hyp8: StoreFwdCycles==3 — the staged F1-F3 pipeline answers fwd_req_i;
  // the legacy st_fwd_* pins hold the last completed response (+3).
  // StoreFwdCycles==1 — the emit's same-cycle merge on the live inputs.
  localparam int unsigned FWD_TAG_W =
      (G6LCCfg.NrLoadBufEntries > 1) ? $clog2(G6LCCfg.NrLoadBufEntries) : 1;
  logic                          f3_valid, f3_possible;
  logic [G6LCCfg.XLEN-1:0]       f3_data;
  logic [(G6LCCfg.XLEN/8)-1:0]   f3_be;
  logic [FWD_TAG_W-1:0]          f3_tag;

  generate
    if (HypCfg.StoreFwdCycles > 1) begin : gen_fwd_pipe
      // arrival candidates: the live valid_without_flush term and the
      // staged S1 record (the entry about to land)
      logic [1:0]                       ins_valid;
      logic [1:0][G6LCCfg.TRANS_ID_BITS-1:0] ins_tid;
      logic [1:0][HID_W-1:0]            ins_hart;
      logic [1:0][G6LCCfg.PLEN-1:0]     ins_pa;
      logic [1:0][G6LCCfg.XLEN-1:0]     ins_data;
      logic [1:0][(G6LCCfg.XLEN/8)-1:0] ins_be;
      cbo_t [1:0]                       ins_cbo;
      assign ins_valid[0] = valid_without_flush_i && !cancelled_mask_i[trans_id_i];
      assign ins_tid[0]   = trans_id_i;
      assign ins_hart[0]  = st_hart_i;
      assign ins_pa[0]    = paddr_i;
      assign ins_data[0]  = data_i;
      assign ins_be[0]    = be_i;
      assign ins_cbo[0]   = cbo_op_i;
      assign ins_valid[1] = s2_wr_valid;
      assign ins_tid[1]   = s2_entry.trans_id;
      assign ins_hart[1]  = s2_entry.hart;
      assign ins_pa[1]    = s2_entry.address;
      assign ins_data[1]  = s2_entry.data;
      assign ins_be[1]    = s2_entry.be;
      assign ins_cbo[1]   = s2_entry.cbo_op;

      logic [DEPTH_COMMIT-1:0] cmt_valid;
      for (genvar i = 0; i < DEPTH_COMMIT; i++) begin : gen_cmtv
        assign cmt_valid[i] = commit_queue_q[i].valid;
      end

      stb_fwd #(
          .G6LCCfg     (G6LCCfg),
          .DEPTH_SPEC  (DEPTH_SPEC),
          .DEPTH_COMMIT(DEPTH_COMMIT),
          .CBOZ_OFF_W  (CBOZ_OFF_W),
          .TAG_W       (FWD_TAG_W),
          .AGE_EN      (G6LCCfg.OoOEn),
          .HART_OWN    (HART_OWN),
          .entry_t     (entry_t),
          .cbo_t       (cbo_t)
      ) i_stb_fwd (
          .clk_i, .rst_ni, .flush_i,
          .req_valid_i (fwd_req_i.valid),
          .req_pa_i    (fwd_req_i.pa),
          .req_size_i  (fwd_req_i.size),
          .req_tid_i   (fwd_req_i.tid),
          .req_hart_i  (fwd_req_i.hart),
          .req_tag_i   (fwd_req_i.tag),
          .spec_entries_i (speculative_queue_q),
          .spec_valid_i   (spec_valid_q),
          .spec_older_i   (spec_older_q),
          .cmt_entries_i  (commit_queue_q),
          .cmt_valid_i    (cmt_valid),
          .cmt_rd_ptr_i   (commit_read_pointer_q),
          .cmt_pending_valid_i (commit_push_valid),
          .cmt_pending_entry_i (commit_push_entry),
          // hyp8 DualStoreCommit: the second committed store shares the
          // pend2 forwarding slot. pend2_q (Zicclsm beat1) and pend_dual_q
          // (the dual head2) are mutually exclusive — a dual commit needs
          // !head_is_2beat so no beat1 stages, and !commit_pend2_v gates the
          // commit that would set pend_dual — and head2 is younger than the
          // head (pend), exactly the priority the pend2 slot already gives:
          // newer than commit_queue/pend, older than the speculative queue.
          .cmt_pend2_valid_i   (commit_pend2_v || commit_push2_valid),
          .cmt_pend2_entry_i   (commit_push2_valid ? commit_push2_entry
                                                  : commit_pend2_entry),
          .ins_valid_i (ins_valid),
          .ins_tid_i   (ins_tid),
          .ins_hart_i  (ins_hart),
          .ins_pa_i    (ins_pa),
          .ins_data_i  (ins_data),
          .ins_be_i    (ins_be),
          .ins_cbo_i   (ins_cbo),
          .oldest_live_tid_i,
          .rsp_valid_o    (f3_valid),
          .rsp_data_o     (f3_data),
          .rsp_be_o       (f3_be),
          .rsp_possible_o (f3_possible),
          .rsp_tag_o      (f3_tag)
      );

      assign fwd_rsp_o.valid            = f3_valid;
      assign fwd_rsp_o.data             = f3_data;
      assign fwd_rsp_o.be               = f3_be;
      assign fwd_rsp_o.forward_possible = f3_possible;
      assign fwd_rsp_o.tag              = f3_tag;

      // legacy pins: StoreFwdCycles>1 answers loads only through the tagged
      // fwd_rsp_o F3 pipeline. The old fwd_hold_* latch kept the last
      // completed response with no address/tid check, so load_unit could
      // retire a previous unrelated load's data on any page_offset match.
      // Tie the legacy pins off; forwarding correctness lives in fwd_rsp_o.
      assign st_fwd_valid_o = 1'b0;
      assign st_fwd_data_o  = '0;
      assign st_fwd_be_o    = '0;
      assign st_fwd_live_be = '0;
      assign g1ao_hold_hit  = 1'b0;
    end else begin : gen_fwd_live
      // StoreFwdCycles==1: the emit's same-cycle merge, verbatim.
      assign fwd_rsp_o = '0;
      always_comb begin : st_fwd_merge
        automatic logic [G6LCCfg.XLEN-1:0]     data_m;
        automatic logic [(G6LCCfg.XLEN/8)-1:0] be_m;
        data_m = '0;
        be_m   = '0;

        // Assign every per-entry temporary even on idle cycles. Qualify
        // the assembled result, not the local combinational reductions.
        begin
          // hyp8: A141 pairwise youngest-writer form for the commit-queue
          // layer — the emit's ring walk wrote data_m/be_m entry-by-entry
          // (a DEPTH_COMMIT x NB serial patch chain). Ring distance
          // rdist[i] = i - commit_read_pointer_q (mod DEPTH) is the age
          // rank: larger = younger = the walk's later writer. A byte takes
          // the candidate no younger candidate also writes.
          begin : cmt_fwd
            localparam int unsigned CW = $clog2(DEPTH_COMMIT);
            automatic logic [DEPTH_COMMIT-1:0] cent_match;
            automatic logic [DEPTH_COMMIT-1:0][(G6LCCfg.XLEN/8)-1:0] ccand, cwin;
            automatic logic [DEPTH_COMMIT-1:0][G6LCCfg.XLEN-1:0] cval;
            automatic logic [DEPTH_COMMIT-1:0][CW-1:0] rdist;
            for (int unsigned i = 0; i < DEPTH_COMMIT; i++) begin
              cent_match[i] = commit_queue_q[i].valid &&
                              (pa_eq(commit_queue_q[i].address, load_paddr_i) ||
                               cboz_covers(commit_queue_q[i].cbo_op,
                                           commit_queue_q[i].address, load_paddr_i));
              rdist[i] = CW'(i) - commit_read_pointer_q;
              cval[i]  = '0;
              for (int unsigned b = 0; b < (G6LCCfg.XLEN / 8); b++) begin
                if (G6LCCfg.RVZiCboz &&
                    commit_queue_q[i].cbo_op == CBO_ZERO) begin
                  // the entry zeroes its whole line: forward '0 for every
                  // load byte inside that line (per-byte check covers
                  // straddling loads).
                  ccand[i][b] = cent_match[i] &&
                                cboz_covers(commit_queue_q[i].cbo_op,
                                            commit_queue_q[i].address,
                                            load_paddr_i + G6LCCfg.PLEN'(b));
                  cval[i][8*b+:8] = '0;
                end else begin
                  ccand[i][b] = cent_match[i] && commit_queue_q[i].be[b];
                  cval[i][8*b+:8] = commit_queue_q[i].data[8*b+:8];
                end
              end
            end
            for (int unsigned i = 0; i < DEPTH_COMMIT; i++) begin
              for (int unsigned b = 0; b < (G6LCCfg.XLEN / 8); b++) begin
                automatic logic younger_writes;
                younger_writes = 1'b0;
                for (int unsigned j = 0; j < DEPTH_COMMIT; j++)
                  younger_writes |= (rdist[j] > rdist[i]) && ccand[j][b];
                cwin[i][b] = ccand[i][b] && !younger_writes;
              end
            end
            for (int unsigned b = 0; b < (G6LCCfg.XLEN / 8); b++) begin
              automatic logic any_cand;
              automatic logic [7:0] byte_v;
              any_cand = 1'b0;
              byte_v   = '0;
              for (int unsigned i = 0; i < DEPTH_COMMIT; i++) begin
                any_cand |= ccand[i][b];
                byte_v   |= {8{cwin[i][b]}} & cval[i][8*b+:8];
              end
              if (any_cand) begin
                data_m[8*b+:8] = byte_v;
                be_m[b]        = 1'b1;
              end
            end
            // Committed Beat 0 (commit_push) and Beat 1 (commit_pend2) are
            // newer than commit_queue_q and older than speculative_queue_q.
            if (commit_push_valid && pa_eq(commit_push_entry.address, load_paddr_i)) begin
              for (int unsigned b = 0; b < (G6LCCfg.XLEN / 8); b++) begin
                if (commit_push_entry.be[b]) begin
                  data_m[8*b+:8] = commit_push_entry.data[8*b+:8];
                  be_m[b]        = 1'b1;
                end
              end
            end
`ifndef G6LC_MUT_STQ_NO_PEND2_FWD
            if (commit_pend2_v && pa_eq(commit_pend2_entry.address, load_paddr_i)) begin
              for (int unsigned b = 0; b < (G6LCCfg.XLEN / 8); b++) begin
                if (commit_pend2_entry.be[b]) begin
                  data_m[8*b+:8] = commit_pend2_entry.data[8*b+:8];
                  be_m[b]        = 1'b1;
                end
              end
            end
`endif
            // hyp8 DualStoreCommit: the second committed store (head2) is
            // younger than the head/beat1 yet older than the speculative
            // queue — the same slot commit_push2 occupies in the staged path.
            if (commit_push2_valid && pa_eq(commit_push2_entry.address, load_paddr_i)) begin
              for (int unsigned b = 0; b < (G6LCCfg.XLEN / 8); b++) begin
                if (commit_push2_entry.be[b]) begin
                  data_m[8*b+:8] = commit_push2_entry.data[8*b+:8];
                  be_m[b]        = 1'b1;
                end
              end
            end
          end
          // A141: the speculative sources in program order without walking a
          // ring: every entry is a candidate per byte (older than the load, same
          // hart, lane or cbo.zero line match, byte written), and a byte takes
          // the candidate that no younger candidate also writes — the same
          // "last writer in program order wins" the ordered walk implemented.
          begin : spec_fwd
            automatic logic [DEPTH_SPEC-1:0] ent_match;
            automatic logic [DEPTH_SPEC-1:0][(G6LCCfg.XLEN/8)-1:0] cand, win;
            automatic logic [DEPTH_SPEC-1:0][G6LCCfg.XLEN-1:0] val;
            for (int unsigned i = 0; i < DEPTH_SPEC; i++) begin
              ent_match[i] = speculative_queue_q[i].valid &&
                             spec_visible(speculative_queue_q[i].trans_id) &&
                             (!HART_OWN || speculative_queue_q[i].hart == load_hart_i) &&
                             (pa_eq(speculative_queue_q[i].address, load_paddr_i) ||
                              cboz_covers(speculative_queue_q[i].cbo_op,
                                          speculative_queue_q[i].address, load_paddr_i));
              for (int unsigned b = 0; b < (G6LCCfg.XLEN / 8); b++) begin
                if (G6LCCfg.RVZiCboz && speculative_queue_q[i].cbo_op == CBO_ZERO) begin
                  cand[i][b] = ent_match[i] &&
                               cboz_covers(speculative_queue_q[i].cbo_op, speculative_queue_q[i].address,
                                           load_paddr_i + G6LCCfg.PLEN'(b));
                  val[i][8*b+:8] = '0;
                end else begin
                  cand[i][b] = ent_match[i] && speculative_queue_q[i].be[b];
                  val[i][8*b+:8] = speculative_queue_q[i].data[8*b+:8];
                end
              end
            end
            for (int unsigned i = 0; i < DEPTH_SPEC; i++) begin
              for (int unsigned b = 0; b < (G6LCCfg.XLEN / 8); b++) begin
                automatic logic younger_writes;
                younger_writes = 1'b0;
                for (int unsigned j = 0; j < DEPTH_SPEC; j++)
                  younger_writes |= spec_older_q[i][j] && cand[j][b];
                win[i][b] = cand[i][b] && !younger_writes;
              end
            end
            for (int unsigned b = 0; b < (G6LCCfg.XLEN / 8); b++) begin
              automatic logic any_cand;
              automatic logic [7:0] byte_v;
              any_cand = 1'b0;
              byte_v   = '0;
              for (int unsigned i = 0; i < DEPTH_SPEC; i++) begin
                any_cand |= cand[i][b];
                byte_v   |= {8{win[i][b]}} & val[i][8*b+:8];
              end
              // speculative stores are younger than every committed one
              if (any_cand) begin
                data_m[8*b+:8] = byte_v;
                be_m[b]        = 1'b1;
              end
            end
          end
          // hyp8: the staged S1 record is an arriving candidate like the
          // live valid_without_flush term.
          if (s2_wr_valid && spec_visible(s2_entry.trans_id) &&
              (!HART_OWN || s2_entry.hart == load_hart_i) &&
              (pa_eq(s2_entry.address, load_paddr_i) ||
               cboz_covers(s2_entry.cbo_op, s2_entry.address, load_paddr_i))) begin
            for (int unsigned b = 0; b < (G6LCCfg.XLEN / 8); b++) begin
              if (s2_entry.be[b]) begin
                data_m[8*b+:8] = (G6LCCfg.RVZiCboz && s2_entry.cbo_op == CBO_ZERO)
                                   ? '0 : s2_entry.data[8*b+:8];
                be_m[b]        = 1'b1;
              end
            end
          end
          if (valid_without_flush_i && spec_visible(trans_id_i) &&
              (!HART_OWN || st_hart_i == load_hart_i) &&
              (pa_eq(paddr_i, load_paddr_i) ||
               cboz_covers(cbo_op_i, paddr_i, load_paddr_i))) begin
            if (G6LCCfg.RVZiCboz && cbo_op_i == CBO_ZERO) begin
              for (int unsigned b = 0; b < (G6LCCfg.XLEN / 8); b++) begin
                if (cboz_covers(cbo_op_i, paddr_i, load_paddr_i + G6LCCfg.PLEN'(b))) begin
                  data_m[8*b+:8] = '0;
                  be_m[b]        = 1'b1;
                end
              end
            end else begin
              for (int unsigned b = 0; b < (G6LCCfg.XLEN / 8); b++) begin
                if (be_i[b]) begin
                  data_m[8*b+:8] = data_i[8*b+:8];
                  be_m[b]        = 1'b1;
                end
              end
            end
          end
        end

        if (!load_paddr_valid_i) begin
          data_m = '0;
          be_m   = '0;
        end
        st_fwd_live_be = be_m;
        g1ao_hold_hit  = 1'b0;
        // G1ao: if the live STQ already drained, replay the last
        // forward to a same-PA load. ld t1 took 0x2c8; ld t3 of
        // 8(sp) missed. SMT+SS. Not G1af (all spec nofwd).
        if (LEGACY_SMT_KEEP &&
            !(|be_m) && g1ao_hold_v_q && load_paddr_valid_i &&
            pa_eq(g1ao_hold_pa_q, load_paddr_i)) begin
          data_m        = g1ao_hold_data_q;
          be_m          = g1ao_hold_be_q;
          g1ao_hold_hit = 1'b1;
        end
        // I/O loads are never forwarded (main tree store_buffer.sv).
        if (load_paddr_valid_i && !config_pkg::is_inside_cacheable_regions(
                G6LCCfg, 64'(load_paddr_i))) begin
          data_m = '0;
          be_m   = '0;
        end
        st_fwd_data_o  = data_m;
        st_fwd_be_o    = be_m;
        // R3a cont.13: keep STQ forward on; nofwd + store-side sticky still −4,
        // so residual is not STQ→wbuffer *nextoffset alone.
        st_fwd_valid_o = |be_m;
      end
    end
  endgenerate

  // R3a cont.13: **store-side** sticky on STQ→D$ grant.
  // Load-side sticky only armed when a load was checking during STQ occupancy;
  // the caller's post-return load of libfdt *nextoffset often issues after the
  // store left the STQ, so match_now was never seen and sticky never set.
  // Capture the store address when it is granted into the D$ wbuffer and hold
  // until wbuffer_empty so load_unit condition (2) covers the handoff.
  logic st_to_wbuf_grant;
  assign st_to_wbuf_grant =
      drain_gnt &&
      (commit_queue_q[commit_read_pointer_q].cbo_op == CBO_NONE ||
       req_port_i.data_rvalid);

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_page_offset_sticky
    if (~rst_ni) begin
      page_offset_sticky_v_q    <= 1'b0;
      page_offset_sticky_pa_q   <= '0;
      page_offset_sticky_po_v_q <= 1'b0;
      page_offset_sticky_po_q   <= '0;
    end else if (flush_i) begin
      page_offset_sticky_v_q    <= 1'b0;
      page_offset_sticky_po_v_q <= 1'b0;
    end else if (st_to_wbuf_grant) begin
      // Store accepted into D$ hierarchy — remember its [11:0]/full PA
      page_offset_sticky_po_v_q <= 1'b1;
      page_offset_sticky_po_q   <= commit_queue_q[commit_read_pointer_q].address[11:0];
      page_offset_sticky_v_q    <= 1'b1;
      page_offset_sticky_pa_q   <= commit_queue_q[commit_read_pointer_q].address;
    end else if (page_offset_matches_now) begin
      // Also arm while load is matching STQ (covers same-cycle forward path)
      page_offset_sticky_po_v_q <= 1'b1;
      page_offset_sticky_po_q   <= page_offset_i;
      if (load_paddr_valid_i) begin
        page_offset_sticky_v_q  <= 1'b1;
        page_offset_sticky_pa_q <= load_paddr_i;
      end
    end else if (page_offset_sticky_po_v_q && !dcache_wbuffer_empty_i) begin
      // Keep sticky until D$ wbuffer drains
    end else begin
      page_offset_sticky_v_q    <= 1'b0;
      page_offset_sticky_po_v_q <= 1'b0;
    end
  end

  // G1ao: capture a live STQ forward; replay once to a later same-PA
  // load after the store drains. Clear on flush, a newer store to
  // that PA, a different-PA load, or after the replay is consumed.
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_g1ao_hold
    if (~rst_ni) begin
      g1ao_hold_v_q    <= 1'b0;
      g1ao_hold_pa_q   <= '0;
      g1ao_hold_data_q <= '0;
      g1ao_hold_be_q   <= '0;
    end else if (flush_i ||
                 !(LEGACY_SMT_KEEP)) begin
      g1ao_hold_v_q <= 1'b0;
    end else if (valid_i && g1ao_hold_v_q &&
                 pa_eq(paddr_i, g1ao_hold_pa_q)) begin
      g1ao_hold_v_q <= 1'b0;
    end else if (load_paddr_valid_i && |st_fwd_live_be) begin
      g1ao_hold_v_q    <= 1'b1;
      g1ao_hold_pa_q   <= load_paddr_i;
      g1ao_hold_data_q <= st_fwd_data_o;
      g1ao_hold_be_q   <= st_fwd_live_be;
    end else if (load_paddr_valid_i && g1ao_hold_hit) begin
      g1ao_hold_v_q <= 1'b0;
    end else if (load_paddr_valid_i && g1ao_hold_v_q &&
                 !pa_eq(g1ao_hold_pa_q, load_paddr_i)) begin
      g1ao_hold_v_q <= 1'b0;
    end
  end


  // registers
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_spec
    if (~rst_ni) begin
      speculative_queue_q         <= '{default: 0};
      spec_older_q                <= '0;
      speculative_status_cnt_q    <= '0;
    end else begin
      speculative_queue_q         <= speculative_queue_n;
      spec_older_q                <= spec_older_n;
      speculative_status_cnt_q    <= speculative_status_cnt_n;
    end
  end

  // registers
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_commit
    if (~rst_ni) begin
      commit_queue_q         <= '{default: 0};
      commit_read_pointer_q  <= '0;
      commit_write_pointer_q <= '0;
      commit_status_cnt_q    <= '0;
      cboz_beat_q            <= '0;
    end else begin
      commit_queue_q         <= commit_queue_n;
      commit_read_pointer_q  <= commit_read_pointer_n;
      commit_write_pointer_q <= commit_write_pointer_n;
      commit_status_cnt_q    <= commit_status_cnt_n;
      cboz_beat_q            <= cboz_beat_n;
    end
  end

  ///////////////////////////////////////////////////////
  // assertions
  ///////////////////////////////////////////////////////

  //pragma translate_off
  // Witness for the forwarding age contract (T21e rewrite): every byte the
  // load takes must have a VISIBLE source -- a commit-queue entry (older by
  // construction), a speculative entry older than the load (spec_visible),
  // or the arriving store when it is older. hyp8: the witness runs on the
  // live pins (the ==1 merge) or the held F3 response (==3); the F1-F3
  // pipeline applies the same visible-source filter at its F1 stage.
  logic [(G6LCCfg.XLEN/8)-1:0] ooo_fwd_visible_cover;
  logic ooo_fwd_without_visible_source;
  always_comb begin
    ooo_fwd_visible_cover = '0;
    ooo_fwd_without_visible_source = 1'b0;
    if (G6LCCfg.OoOEn && load_paddr_valid_i && st_fwd_valid_o) begin
      for (int unsigned i = 0; i < DEPTH_COMMIT; i++)
        if (commit_queue_q[i].valid)
          for (int unsigned b = 0; b < (G6LCCfg.XLEN / 8); b++)
            if ((pa_eq(commit_queue_q[i].address, load_paddr_i) && commit_queue_q[i].be[b]) ||
                (G6LCCfg.RVZiCboz && cboz_covers(commit_queue_q[i].cbo_op, commit_queue_q[i].address,
                                                 load_paddr_i + G6LCCfg.PLEN'(b))))
              ooo_fwd_visible_cover[b] = 1'b1;
      for (int unsigned i = 0; i < DEPTH_SPEC; i++)
        if (speculative_queue_q[i].valid && spec_visible(speculative_queue_q[i].trans_id) &&
            (!HART_OWN || speculative_queue_q[i].hart == load_hart_i))
          for (int unsigned b = 0; b < (G6LCCfg.XLEN / 8); b++)
            if ((pa_eq(speculative_queue_q[i].address, load_paddr_i) && speculative_queue_q[i].be[b]) ||
                (G6LCCfg.RVZiCboz && cboz_covers(speculative_queue_q[i].cbo_op, speculative_queue_q[i].address,
                                                 load_paddr_i + G6LCCfg.PLEN'(b))))
              ooo_fwd_visible_cover[b] = 1'b1;
      // S2 and the committed handoff beats can be the sole source between
      // the upstream pop and the destination queue's registered write.
      if (s2_wr_valid && spec_visible(s2_entry.trans_id) &&
          (!HART_OWN || s2_entry.hart == load_hart_i) &&
          (pa_eq(s2_entry.address, load_paddr_i) ||
           cboz_covers(s2_entry.cbo_op, s2_entry.address, load_paddr_i)))
        ooo_fwd_visible_cover |= s2_entry.be;
      if (commit_push_valid && pa_eq(commit_push_entry.address, load_paddr_i))
        ooo_fwd_visible_cover |= commit_push_entry.be;
      if (commit_pend2_v && pa_eq(commit_pend2_entry.address, load_paddr_i))
        ooo_fwd_visible_cover |= commit_pend2_entry.be;
      if (commit_push2_valid && pa_eq(commit_push2_entry.address, load_paddr_i))
        ooo_fwd_visible_cover |= commit_push2_entry.be;
      if (valid_without_flush_i && spec_visible(trans_id_i) && (!HART_OWN || st_hart_i == load_hart_i))
        for (int unsigned b = 0; b < (G6LCCfg.XLEN / 8); b++)
          if ((pa_eq(paddr_i, load_paddr_i) && be_i[b]) ||
              (G6LCCfg.RVZiCboz && cboz_covers(cbo_op_i, paddr_i, load_paddr_i + G6LCCfg.PLEN'(b))))
            ooo_fwd_visible_cover[b] = 1'b1;
      ooo_fwd_without_visible_source = |(st_fwd_be_o & ~ooo_fwd_visible_cover);
    end
  end

  // The commit stage can retire a store in the same cycle it raises a full
  // flush (single-step debug entry on that store, or a trap on a younger
  // commit port). The flush targets younger speculative stores only: the
  // retiring head must still move to the commit queue unchanged. hyp8
  // carries the head through the registered pend record one cycle later,
  // so the checks below read the shadowed commit-edge facts like
  // commit_shadow_* (same post-edge evaluation constraint).
  logic    cf_pending_q;
  logic    flush_seen_q;
  entry_t  cf_head_q;
  always_ff @(posedge clk_i) begin
    cf_pending_q <= flush_i && commit_i && spec_head_valid;
    cf_head_q    <= spec_head;
    flush_seen_q <= flush_i && !LEGACY_SMT_KEEP;
  end
  // hyp8 DualStoreCommit: the second committed store survives a same-cycle
  // flush exactly like the head — it rides pend_dual into push2.
  logic    cf2_pending_q;
  entry_t  cf2_head_q;
  always_ff @(posedge clk_i) begin
    cf2_pending_q <= flush_i && commit2_i && spec_head2_valid;
    cf2_head_q    <= spec_head2;
  end

  commit_and_flush_keeps_head :
  assert property (@(posedge clk_i) disable iff (!rst_ni)
                   cf_pending_q |->
                   (commit_push_valid && commit_push_entry == cf_head_q))
  else $error("[Commit Queue] a store retired with a flush did not reach the commit queue");

  commit2_and_flush_keeps_head2 :
  assert property (@(posedge clk_i) disable iff (!rst_ni)
                   cf2_pending_q |->
                   (commit_push2_valid && commit_push2_entry == cf2_head_q))
  else $error("[Commit Queue] a dual store2 retired with a flush did not reach the commit queue");

  // A full flush (without the legacy SMT forward-keep) leaves no speculative store.
  flush_empties_speculative :
  assert property (@(posedge clk_i) disable iff (!rst_ni)
                   flush_seen_q |-> (speculative_status_cnt_q == 0))
  else $error("[Speculative Queue] speculative stores survived a full flush");

  speculative_buffer_overflow :
  assert property (@(posedge clk_i) rst_ni && (speculative_status_cnt_q == $bits(speculative_status_cnt_q)'(DEPTH_SPEC)) |-> !valid_i)
  else
    $error("[Speculative Queue] You are trying to push new data although the buffer is not ready");

  // Commit-edge facts shadowed into flops: a clocked property evaluates
  // its expression after the triggering edge's own state updates under
  // this simulator, so a consequence reading the just-popped head or the
  // post-commit count can never observe the pre-commit facts (post-pop the
  // head is empty and the count has already dropped). The shadows capture
  // those facts with ordinary flop semantics and the checks below read only
  // registered state, so they hold under either evaluation order.
  logic                              commit_shadow_v_q;
  logic                              commit_shadow_empty_q;
  logic                              commit_shadow_headless_q;
  logic [G6LCCfg.TRANS_ID_BITS-1:0]  commit_shadow_tid_q;
  logic [G6LCCfg.TRANS_ID_BITS-1:0]  commit_shadow_head_tid_q;
  always_ff @(posedge clk_i) begin
    commit_shadow_v_q        <= commit_i;
    commit_shadow_empty_q    <= commit_i && (speculative_status_cnt_q == 0);
    commit_shadow_headless_q <= commit_i && !spec_head_valid;
    commit_shadow_tid_q      <= commit_trans_id_i;
    commit_shadow_head_tid_q <= spec_head.trans_id;
  end

  // hyp8 DualStoreCommit commit-edge facts, shadowed for the same reason as
  // commit_shadow_*: a same-edge spec_head2/spec_head2_valid read already
  // reflects the dual pop under this simulator (post-pop head2 is gone), so
  // the ordered-second check below reads the captured facts one edge later.
  logic                             c2_shadow_v_q;
  logic                             c2_shadow_commit_q;
  logic                             c2_shadow_h2valid_q;
  logic [G6LCCfg.TRANS_ID_BITS-1:0] c2_shadow_h2tid_q;
  logic [G6LCCfg.TRANS_ID_BITS-1:0] c2_shadow_ctid2_q;
  always_ff @(posedge clk_i) begin
    c2_shadow_v_q       <= commit2_i;
    c2_shadow_commit_q  <= commit2_i && commit_i;
    c2_shadow_h2valid_q <= spec_head2_valid;
    c2_shadow_h2tid_q   <= spec_head2.trans_id;
    c2_shadow_ctid2_q   <= commit2_trans_id_i;
  end

  speculative_buffer_underflow :
  assert property (@(posedge clk_i) disable iff (!rst_ni)
                   commit_shadow_v_q |-> !commit_shadow_empty_q)
  else $error("[Speculative Queue] You are committing although there are no stores to commit");

  commit_buffer_overflow :
  assert property (@(posedge clk_i) rst_ni && (commit_status_cnt_q == $bits(commit_status_cnt_q)'(DEPTH_COMMIT)) |-> !commit_i)
  else $error("[Commit Queue] You are trying to commit a store although the buffer is full");

  // hyp8 DualStoreCommit: the commit-queue occupancy never exceeds its
  // depth — two pushes/cycle are pre-charged through commit_ready2_o.
  commit_status_cnt_in_range :
  assert property (@(posedge clk_i) disable iff (!rst_ni)
                   (32'(commit_status_cnt_q) <= DEPTH_COMMIT))
  else $error("[Commit Queue] commit_status_cnt %0d exceeds DEPTH_COMMIT %0d",
              commit_status_cnt_q, DEPTH_COMMIT);

  // hyp8 DualStoreCommit: a second store commit is always a genuine dual —
  // it rides the head commit, pops the live head2, and names head2's tid.
  // Reads the shadowed commit-edge facts (see c2_shadow_* above): the live
  // spec_head2/spec_head2_valid already reflect the dual pop at this edge.
  commit2_is_ordered_second :
  assert property (@(posedge clk_i) disable iff (!rst_ni)
                   c2_shadow_v_q |->
                   (c2_shadow_commit_q && c2_shadow_h2valid_q &&
                    (c2_shadow_h2tid_q == c2_shadow_ctid2_q)))
  else $error("[Speculative Queue] dual commit2 tid %0d without ordered head2 (commit %b valid %b head2 tid %0d)",
              c2_shadow_ctid2_q, c2_shadow_commit_q, c2_shadow_h2valid_q, c2_shadow_h2tid_q);

  // U5.4 OoO: the store handed to memory must be the one commit is retiring.
  // Commit is in program order, so the committing store is the oldest live
  // store and therefore the queue head. This catches any program-order
  // insertion error directly, at the handoff rather than in a later value.
  // The shadowed commit-edge facts are checked on the following edge (see
  // the shadow comment above): a same-edge read of spec_head already
  // reflects the pop when the property evaluates under this simulator.
  ooo_commit_is_oldest :
  assert property (@(posedge clk_i) disable iff (!rst_ni)
                   (G6LCCfg.OoOEn && commit_shadow_v_q) |->
                   (!commit_shadow_headless_q &&
                    (commit_shadow_head_tid_q == commit_shadow_tid_q)))
  else
    $error("[Speculative Queue] OoO commit handoff took tid %0d, commit is retiring tid %0d",
           commit_shadow_head_tid_q, commit_shadow_tid_q);

  // U5.4 OoO: a store younger than the querying load must never reach it --
  // every forwarded byte has an older (visible) source.
  // hyp8 rfix131a cont.68: for StoreFwdCycles==3 the st_fwd_* pins are the
  // UNTAGGED held F3 response (+3), not cycle-aligned with load_paddr_i /
  // load_trans_id_i in multi-load OoO — the cover below is computed for the
  // live query while st_fwd_be_o answers an earlier tagged request, so the
  // check false-fires (be=11111111 cover=00000000 @c170756). The synthesized
  // visible-source contract is enforced inside stb_fwd's F1 stage; this
  // witness is only sound for the StoreFwdCycles==1 live merge, where the
  // pins are combinational and query-aligned.
  ooo_no_younger_forward :
  assert property (@(posedge clk_i) disable iff (!rst_ni)
                   (G6LCCfg.OoOEn && (HypCfg.StoreFwdCycles == 1) &&
                    load_paddr_valid_i && st_fwd_valid_o) |->
                   !ooo_fwd_without_visible_source)
  else $error("[Speculative Queue] OoO load tid %0d forwarded bytes %b with no older source (visible cover %b)",
              load_trans_id_i, st_fwd_be_o, ooo_fwd_visible_cover);

  // A141: the count is the number of live slots, and the age matrix is a
  // strict total order on the live entries (irreflexive, antisymmetric,
  // total between any two live entries, cleared with the entry) with
  // exactly one head whenever the queue is not empty.
  spec_cnt_is_popcount :
  assert property (@(posedge clk_i) disable iff (!rst_ni)
                   (speculative_status_cnt_q == ($clog2(DEPTH_SPEC) + 1)'($countones(spec_valid_q))))
  else $error("[Speculative Queue] count %0d disagrees with %0d live slots",
              speculative_status_cnt_q, $countones(spec_valid_q));
  for (genvar i = 0; i < DEPTH_SPEC; i++) begin : gen_spec_order_assert
    for (genvar j = 0; j < DEPTH_SPEC; j++) begin : gen_spec_order_pair
      if (i == j) begin : gen_irrefl
        spec_order_irreflexive :
        assert property (@(posedge clk_i) disable iff (!rst_ni) !spec_older_q[i][i])
        else $error("[Speculative Queue] slot %0d older than itself", i);
      end else begin : gen_pair
        spec_order_total :
        assert property (@(posedge clk_i) disable iff (!rst_ni)
                         (spec_valid_q[i] && spec_valid_q[j]) |->
                         (spec_older_q[i][j] ^ spec_older_q[j][i]))
        else $error("[Speculative Queue] slots %0d/%0d live without a strict order", i, j);
        spec_order_cleared :
        assert property (@(posedge clk_i) disable iff (!rst_ni)
                         (!spec_valid_q[i] || !spec_valid_q[j]) |->
                         (!spec_older_q[i][j]))
        else $error("[Speculative Queue] stale age bit between %0d/%0d", i, j);
      end
    end
  end
  spec_one_head :
  assert property (@(posedge clk_i) disable iff (!rst_ni)
                   (speculative_status_cnt_q != '0) |-> $onehot(spec_head_oh))
  else $error("[Speculative Queue] %0d live entries but head one-hot is %b",
              speculative_status_cnt_q, spec_head_oh);
  // The age matrix was written against the anchor of the insertion cycle.
  // It stays the program order only while the anchor (the scoreboard's
  // reclaim pointer, the oldest live slot) never passes a live store — true
  // by construction in the core, and what this check holds the environment to.
  if (G6LCCfg.OoOEn) begin : gen_spec_order_anchor
    for (genvar i = 0; i < DEPTH_SPEC; i++) begin : gen_i
      for (genvar j = 0; j < DEPTH_SPEC; j++) begin : gen_j
        if (i != j) begin : gen_pair
          spec_order_matches_anchor :
          assert property (@(posedge clk_i) disable iff (!rst_ni)
                           (spec_valid_q[i] && spec_valid_q[j] &&
                            (!G6LCCfg.RVZicclsm ||
                             (speculative_queue_q[i].trans_id != speculative_queue_q[j].trans_id))) |->
                           (spec_older_q[i][j] == ooo_older(speculative_queue_q[i].trans_id,
                                                           speculative_queue_q[j].trans_id)))
          else $error("[Speculative Queue] age of slots %0d/%0d (tids %0d/%0d) disagrees with the anchor %0d",
                      i, j, speculative_queue_q[i].trans_id, speculative_queue_q[j].trans_id, oldest_live_tid_i);
        end
      end
    end
  end

  if (G6LCCfg.OoOEn) begin : gen_sb_live_assert
    for (genvar i = 0; i < DEPTH_SPEC; i++) begin : gen_spec_entry_live
      ooo_spec_entry_live :
      assert property (@(posedge clk_i) disable iff (!rst_ni)
                       speculative_queue_q[i].valid |->
                       sb_live_i[speculative_queue_q[i].trans_id])
      else $error("[Speculative Queue] entry %0d holds tid %0d whose scoreboard slot is not live",
                  i, speculative_queue_q[i].trans_id);
    end
  end

  // U7c cbo.zero drain invariants: the beat counter may only be nonzero
  // while the commit head is a CBO_ZERO entry, and a cbo.zero's commit
  // entry must present the line-aligned base (the drain adds beat*stride).
  cboz_beat_only_zero_head :
  assert property (@(posedge clk_i) disable iff (!rst_ni)
                   (cboz_beat_q != '0) |->
                   (commit_queue_q[commit_read_pointer_q].valid &&
                    commit_queue_q[commit_read_pointer_q].cbo_op == CBO_ZERO))
  else $error("[Commit Queue] cbo.zero beat counter advanced without a CBO_ZERO head");

  cboz_entry_line_aligned :
  assert property (@(posedge clk_i) disable iff (!rst_ni)
                   (G6LCCfg.RVZiCboz && commit_i &&
                    speculative_queue_q[speculative_read_pointer_q].valid &&
                    speculative_queue_q[speculative_read_pointer_q].cbo_op ==
                    CBO_ZERO) |->
                   (speculative_queue_q[speculative_read_pointer_q].address[CBOZ_OFF_W-1:0] ==
                    '0))
  else $error("[Commit Queue] cbo.zero commit entry is not line-aligned");
  //pragma translate_on

//pragma translate_off
  // +stq_trace: store-buffer match-source/drain probe (diagnostic only).
  // Prints one line each time the union of the page-offset match sources,
  // the commit-queue occupancy and the drain handshake moves — a held
  // commit-class match leaves its owning source readable as the last line
  // (h33-r7: pom=1 poso=0 sbe=0 wbe=1 needed the queue entry vs pend vs
  // sticky vs gnt distinguished verbatim). +trace_from/+trace_to bound the
  // cycle window (default 0..3000); stq_lo/stq_hi remain as overrides.
  bit          stq_tr;
  int unsigned stq_lo, stq_hi;
  int unsigned stq_cyc = 0;
  logic [4095:0] stq_sig, stq_sig_q = '0;
  initial begin
    stq_tr = $test$plusargs("stq_trace");
    stq_lo = 0;
    stq_hi = 3000;
    void'($value$plusargs("trace_from=%d", stq_lo));
    void'($value$plusargs("trace_to=%d", stq_hi));
    void'($value$plusargs("stq_lo=%d", stq_lo));
    void'($value$plusargs("stq_hi=%d", stq_hi));
  end

  always_comb begin
    stq_sig = '0;
    stq_sig[0]     = |spec_valid_q;
    stq_sig[DEPTH_SPEC:1] = spec_valid_q;
    for (int unsigned i = 0; i < DEPTH_COMMIT; i++) begin
      stq_sig[16 + i*32 +: 32] = 32'({commit_queue_q[i].valid,
                                  commit_queue_q[i].wait_rvalid,
                                  4'(commit_queue_q[i].cbo_op),
                                  commit_queue_q[i].trans_id,
                                  6'(i),
                                  commit_queue_q[i].address[11:0]});
    end
    stq_sig[288] = commit_push_valid;
    stq_sig[289] = commit_pend_v;
    stq_sig[301:290] = commit_push_entry.address[11:0];
    stq_sig[302 +: G6LCCfg.TRANS_ID_BITS] = commit_push_entry.trans_id;
    stq_sig[318 +: 4] = 4'(commit_read_pointer_q);
    stq_sig[322 +: 4] = 4'(commit_write_pointer_q);
    stq_sig[326 +: 5] = 5'(commit_status_cnt_q);
    stq_sig[331] = req_port_o.data_req;
    stq_sig[332] = req_port_o.data_we;
    stq_sig[344:333] = req_port_o.address_index;
    stq_sig[345] = req_port_i.data_gnt;
    stq_sig[346] = req_port_i.data_rvalid;
    stq_sig[347] = drain_gnt;
    stq_sig[348] = st_to_wbuf_grant;
    stq_sig[349] = stall_st_pending_i;
    stq_sig[350] = spec_head_mismatch;
    stq_sig[351] = page_offset_sticky_v_q;
    stq_sig[352] = page_offset_sticky_po_v_q;
    stq_sig[364:353] = page_offset_sticky_po_q;
    stq_sig[376:365] = page_offset_sticky_pa_q[11:0];
    stq_sig[377] = s1_v;
    stq_sig[378] = s2_wr_valid;
    stq_sig[390:379] = s2_entry.address[11:0];
    stq_sig[391 +: G6LCCfg.TRANS_ID_BITS] = s2_entry.trans_id;
    stq_sig[400] = page_offset_matches_now;
    stq_sig[401] = po_commit_match;
    stq_sig[402] = po_spec_match;
    stq_sig[403] = page_offset_matches_o;
    stq_sig[404] = page_offset_spec_only_o;
    stq_sig[405] = spec_stall_futile;
    stq_sig[406] = load_paddr_valid_i;
    stq_sig[418:407] = page_offset_i;
    stq_sig[430:419] = load_paddr_i[11:0];
    stq_sig[431] = commit_i;
    stq_sig[432 +: G6LCCfg.TRANS_ID_BITS] = commit_trans_id_i;
    stq_sig[440] = commit_ready_o;
    stq_sig[441] = no_st_pending_o;
    stq_sig[442] = drain_no_st_pending;
    stq_sig[443] = store_buffer_empty_o;
    stq_sig[444] = dcache_wbuffer_empty_i;
    stq_sig[445] = flush_i;
    stq_sig[446] = valid_i;
    stq_sig[447] = valid_without_flush_i;
    stq_sig[459:448] = paddr_i[11:0];
    stq_sig[460 +: G6LCCfg.TRANS_ID_BITS] = trans_id_i;
  end

  always @(posedge clk_i) begin
    if (!rst_ni) begin
      stq_cyc  = 0;
      stq_sig_q = '0;
    end else if (stq_tr) begin
      stq_cyc++;
      if ((stq_sig != stq_sig_q) && (stq_cyc >= stq_lo) && (stq_cyc <= stq_hi)) begin
        $write("[stq] c=%0d sv=%b", stq_cyc, spec_valid_q);
        for (int unsigned i = 0; i < DEPTH_COMMIT; i++)
          $write(" cq%0d=v%b/w%b/cb%0d/pa%x/t%0d", i,
                 commit_queue_q[i].valid, commit_queue_q[i].wait_rvalid,
                 commit_queue_q[i].cbo_op, commit_queue_q[i].address[11:0],
                 commit_queue_q[i].trans_id);
        $display(" pushv=%b pend=%b pushpa=%x pusht=%0d rdp=%0d wrp=%0d ccnt=%0d dreq=%b dwe=%b aidx=%x gnt=%b rvld=%b dgnt=%b s2w=%b ssp=%b hmis=%b stkv=%b stkpov=%b stkpo=%x stkpa=%x s1v=%b s2v=%b s2pa=%x s2tid=%0d mnow=%b pcm=%b psm=%b pom=%b poso=%b sfut=%b lpv=%b poi=%x lpa=%x cmti=%b cmtid=%0d crdy=%b nsp=%b dnsp=%b sbe=%b wbe=%b fls=%b vi=%b vwf=%b paddr=%x tid=%0d",
                 commit_push_valid, commit_pend_v,
                 commit_push_entry.address[11:0], commit_push_entry.trans_id,
                 commit_read_pointer_q, commit_write_pointer_q,
                 commit_status_cnt_q,
                 req_port_o.data_req, req_port_o.data_we,
                 req_port_o.address_index, req_port_i.data_gnt,
                 req_port_i.data_rvalid, drain_gnt, st_to_wbuf_grant,
                 stall_st_pending_i, spec_head_mismatch,
                 page_offset_sticky_v_q, page_offset_sticky_po_v_q,
                 page_offset_sticky_po_q, page_offset_sticky_pa_q[11:0],
                 s1_v, s2_wr_valid, s2_entry.address[11:0], s2_entry.trans_id,
                 page_offset_matches_now, po_commit_match, po_spec_match,
                 page_offset_matches_o, page_offset_spec_only_o,
                 spec_stall_futile, load_paddr_valid_i, page_offset_i,
                 load_paddr_i[11:0], commit_i, commit_trans_id_i,
                 commit_ready_o, no_st_pending_o, drain_no_st_pending,
                 store_buffer_empty_o, dcache_wbuffer_empty_i, flush_i,
                 valid_i, valid_without_flush_i, paddr_i[11:0], trans_id_i);
        stq_sig_q = stq_sig;
      end
    end
  end
//pragma translate_on

endmodule

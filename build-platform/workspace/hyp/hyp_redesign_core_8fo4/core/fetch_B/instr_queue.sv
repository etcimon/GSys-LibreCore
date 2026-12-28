// hyp8 provenance: REWRITTEN for the 8-FO4 frontend (epoch-tagged elastic queue)
// Copyright 2018 - 2019 ETH Zurich and University of Bologna.
// Copyright and related rights are licensed under the Solderpad Hardware
// License, Version 0.51 (the "License"); you may not use this file except in
// compliance with the License.  You may obtain a copy of the License at
// http://solderpad.org/licenses/SHL-2.0. Unless required by applicable law
// or agreed to in writing, software, hardware and materials distributed under
// this License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.
//
// Author: Florian Zaruba, ETH Zurich
// Modified by: Etienne Cimon
// Date: 26.10.2018
//
// Description: Instruction Queue, separates instruction front-end from processor
//              back-end.
//
// INSTR_PER_FETCH parallel 32-bit FIFOs are filled round-robin: idx_is_q is the
// binary fill pointer, idx_ds_q the one-hot drain pointer, so a fetch packet of
// arbitrary length lands without a shifter on the queue itself. Instructions past
// the first predicted-taken control flow of a packet are dropped; a packet that
// does not fit is not partially accepted but replayed (replay_o/replay_addr_o).
//
// A/B draft note: the rotations are expressed once as rotate_left/rotate_right
// instead of open-coded double-width shifts, the RVC and non-RVC input/output
// paths are one path parameterised by INSTR_PER_FETCH, and the (dead) PC
// reconstruction chain is gone - fetch_entry_o.address comes from the realigner
// PC stored with each word.
//
// hyp8 (epoch + elastic drain):
//  * Every entry carries the fetch epoch its window was accepted under
//    (push_epoch_i) as provenance. A window whose epoch has died presents
//    nothing: no push, no replay, no consumed_o — the redirect that killed
//    it already restarted the stream. The epoch contract ends at ACCEPTANCE:
//    once stored, an instruction record belongs to the queue and stays live
//    until it is delivered downstream or the whole queue takes flush_i.
//    A weak prediction redirect must NOT invalidate the accepted prefix —
//    dropping stored entries would orphan their branch-target records
//    (the shared target FIFO only pops on a delivered CF), which leaked
//    records and deadlocked ready_o in hyp8-h34-epoch-diag-r1.
//  * Drain is a two-step elastic handshake: per-lane eligibility is the
//    FIFO's registered occupancy, then the prefix-fire step computes the
//    consumed prefix. fetch_entry_ready_i timing is unchanged: issue
//    samples fetch_entry_o in the same cycle as valid.

module instr_queue
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = g6lc_hyp_pkg::Hyp8,
    parameter type fetch_entry_t = logic
) (
    // Subsystem Clock - SUBSYSTEM
    input logic clk_i,
    // Asynchronous reset active low - SUBSYSTEM
    input logic rst_ni,
    // Fetch flush request - CONTROLLER
    input logic flush_i,
    // Fetch hart — stamped into the packet (L3); not the decode-time active hart
    input logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] hart_i,
    // hyp8: current fetch epoch + the epoch this packet was accepted under
    input logic [((HypCfg.FeEpochBits > 0) ? HypCfg.FeEpochBits : 1)-1:0] epoch_i,
    input logic [((HypCfg.FeEpochBits > 0) ? HypCfg.FeEpochBits : 1)-1:0] push_epoch_i,
    // Instruction - instr_realign
    input logic [G6LCCfg.INSTR_PER_FETCH-1:0][31:0] instr_i,
    // Instruction address - instr_realign
    input logic [G6LCCfg.INSTR_PER_FETCH-1:0][G6LCCfg.VLEN-1:0] addr_i,
    // Instruction is valid - instr_realign
    input logic [G6LCCfg.INSTR_PER_FETCH-1:0] valid_i,
    // Leftover-complete in slot0 (serving_unaligned) — I7 slot0 push
    input logic leftover_complete_i,
    // Handshake's ready with CACHE - CACHE
    output logic ready_o,
    // Indicates instructions consumed, or popped by ID_STAGE - FRONTEND
    output logic [G6LCCfg.INSTR_PER_FETCH-1:0] consumed_o,
    // Exception (which is page-table fault) - CACHE
    input g6lc_core_pkg::frontend_exception_t exception_i,
    // Exception address - CACHE
    input logic [G6LCCfg.VLEN-1:0] exception_addr_i,
    input logic [G6LCCfg.GPLEN-1:0] exception_gpaddr_i,
    input logic [31:0] exception_tinst_i,
    input logic exception_gva_i,
    // Branch predict - FRONTEND
    input logic [G6LCCfg.VLEN-1:0] predict_address_i,
    // Instruction predict address - FRONTEND
    input g6lc_core_pkg::cf_t [G6LCCfg.INSTR_PER_FETCH-1:0] cf_type_i,
    // T21: BP checkpoint identity of each CF slot (allocated this cycle) and
    // the call flag; delivered in fetch_entry_o.branch_predict so the resolve
    // path can address its own checkpoint and re-apply its RAS effect
    input logic [G6LCCfg.INSTR_PER_FETCH-1:0] ckpt_v_i,
    input logic [G6LCCfg.INSTR_PER_FETCH-1:0][7:0] ckpt_idx_i,
    input logic [G6LCCfg.INSTR_PER_FETCH-1:0] is_call_i,
    input logic [G6LCCfg.INSTR_PER_FETCH-1:0] is_return_i,
    // Replay instruction because one of the FIFO was full - FRONTEND
    output logic replay_o,
    // Address at which to replay the fetch - FRONTEND
    output logic [G6LCCfg.VLEN-1:0] replay_addr_o,
    // Handshake's data with ID_STAGE - ID_STAGE
    output fetch_entry_t [G6LCCfg.NrIssuePorts-1:0] fetch_entry_o,
    // Handshake's valid with ID_STAGE - ID_STAGE
    output logic [G6LCCfg.NrIssuePorts-1:0] fetch_entry_valid_o,
    // Handshake's ready with ID_STAGE - ID_STAGE
    input logic [G6LCCfg.NrIssuePorts-1:0] fetch_entry_ready_i,
    // T6b-3b: oldest undelivered instruction per hart (the mixed-residency
    // restart frontier). The port view only reaches NrIssuePorts positions —
    // a peer hart's entries queued deeper than them are invisible to it.
    // '0 in single-hart and drained-handoff configurations.
    output logic [G6LCCfg.NrHarts-1:0] queue_oldest_valid_o,
    output logic [G6LCCfg.NrHarts-1:0][G6LCCfg.VLEN-1:0] queue_oldest_pc_o
);

  localparam g6lc_fetch_pkg::fetch_geo_t Geo = g6lc_fetch_pkg::geo(G6LCCfg);
  localparam g6lc_fetch_pkg::fetch_en_t  En  = g6lc_fetch_pkg::en(G6LCCfg);
  // r72 B: NrSlot packet slots per push (fetch width), NrFifo queue columns
  // (>= NrSlot and >= NrIssue). Fetch-bound 8-issue keeps 64-bit packets and
  // 8 drain positions; equal to the old single dimension whenever
  // NrIssue <= NrSlot (bit-identical for the 2-issue profile).
  localparam int unsigned NrSlot = Geo.slots;
  localparam int unsigned NrFifo = Geo.qslots;
  localparam int unsigned NrIssue = Geo.issue;
  localparam int unsigned IdxW = Geo.log2_qslots;
  localparam int unsigned HidW = Geo.hart_idx_w;
  localparam int unsigned EW = (HypCfg.FeEpochBits > 0) ? HypCfg.FeEpochBits : 1;
  // Per-slot instruction FIFO depth — the pending-frontier FIFOs below derive
  // their capacity from it (slots × depth = the queue's total occupancy).
  localparam int unsigned IFifoDepth = 8;

  typedef logic [IdxW-1:0] fifo_idx_t;
  // NrFifo is a power of two, so a truncating mask is a modulo
  localparam fifo_idx_t IdxMask = fifo_idx_t'(NrFifo - 1);

  typedef struct packed {
    logic [31:0]                     instr;      // instruction word
    logic [G6LCCfg.VLEN-1:0]         pc;         // instr PC from realign (not reconstructed)
    g6lc_core_pkg::cf_t              cf;         // branch was taken
    logic                            ckpt_v;     // T21: BP checkpoint allocated for this CF
    logic [7:0]                      ckpt_idx;   // T21: its index
    logic                            is_call;    // T21: decoded call (RAS push at fetch)
    logic                            is_ret;     // T23: decoded return (RAS pop at fetch when predicted)
    logic                            is_ctrl;    // opcode is control-flow, including a not-taken branch
    logic                            is_taken;   // cf != NoCF, stored at push
    g6lc_core_pkg::frontend_exception_t ex;      // exception happened
    logic [G6LCCfg.VLEN-1:0]         ex_vaddr;   // lower VLEN bits of tval for exception
    logic [G6LCCfg.GPLEN-1:0]        ex_gpaddr;  // lower GPLEN bits of tval2 for exception
    logic [31:0]                     ex_tinst;   // tinst of exception
    logic                            ex_gva;
    logic [HidW-1:0]                 hart;       // fetch hart (L3 packet_hart)
    logic [EW-1:0]                   epoch;      // hyp8: fetch epoch at push (provenance only — does not revoke an accepted entry)
    // O7o debug: monotonic per-instruction sequence, kept for the order probe.
    // This field is not used for any architectural handshake; it is trace/gate only.
    logic [15:0]                     push_seq;
  } instr_data_t;

  // instruction queues
  instr_data_t [NrFifo-1:0] instr_data_in, instr_data_out;
  logic [NrFifo-1:0] instr_queue_full, instr_queue_empty;
  logic [NrFifo-1:0] push_instr, push_instr_fifo, pop_instr;
  // input stream
  logic [NrSlot-1:0] taken, branch_mask, valid;
  logic [NrFifo-1:0] fifo_pos;
  fifo_idx_t [NrSlot-1:0] slot_fifo;
  logic instr_overflow;
  logic [NrFifo-1:0] slot0_pos;
  logic slot0_full, lo_partial, rest_found;
  logic [G6LCCfg.VLEN-1:0] rest_addr;
  fifo_idx_t idx_is_d, idx_is_q;
  // O7p: shamt counts pushed FIFOs; it can be up to NrFifo, so it needs one
  // more bit than the binary FIFO index to avoid wrapping to 0 on a 4-wide push.
  // Sized to that bound ($clog2(NrFifo+1)): the sequence/index increments it
  // steps are precomputed per candidate step value (sv-timing SelectIncrement),
  // so one spare bit would double the candidate array for nothing.
  localparam int unsigned ShamtW = $clog2(NrSlot + 1);
  logic [ShamtW-1:0] shamt;
  // O7o: global per-instruction push sequence. push_seq_q is the next number to
  // hand out; push_seq_d is the next value after this cycle's push. Reset on
  // queue flush so the small counter does not wrap in a long run.
  logic [15:0] push_seq_q, push_seq_d;
  // output stream: one-hot select rotated by issue port
  logic [NrFifo-1:0] idx_ds_d, idx_ds_q;
  logic [NrIssue:0][NrFifo-1:0] idx_ds;
  logic [NrFifo-1:0][$clog2(8)-1:0] instr_queue_usage;
  // address (branch target) queue
  logic [G6LCCfg.VLEN-1:0] address_out;
  logic push_address, pop_address, full_address, address_overflow;
  // downstream handshake
  logic [NrIssue-1:0] fetch_entry_is_cf, fetch_entry_blocks_ss, fetch_entry_fire, fire_prefix;
  // hyp8: drain eligibility — per-lane occupancy is the registered FIFO
  // counter; acceptance already filtered the entry's epoch
  logic [NrFifo-1:0] lane_live, lane_stale;
  logic [NrIssue-1:0] pos_stale, pos_present;  // per drain position
  logic [NrIssue-1:0] consumed_pos;            // fired or stale-dropped prefix
  logic [NrIssue-1:0] pos_go;                  // stale drop or port fire
  logic [NrIssue-1:0] fill_prefix;             // positions <p all present/stale
  // Per FIFO head: control-flow class and predicted-taken, so the drain
  // pointer only one-hot-reduces a bit. The class must not wait on a 32-bit
  // select of the issued word. fetch_entry_o still carries the word itself.
  logic [NrSlot-1:0] slot_ctrl;
  logic [NrFifo-1:0] lane_ctrl, lane_cf;
  logic [NrIssue-1:0] port_ctrl, port_cf;
  logic [NrIssue-1:0] block_any;

  // rotate a per-slot mask between input-stream order and FIFO order
  function automatic logic [NrFifo-1:0] rotate_left(logic [NrFifo-1:0] v, fifo_idx_t amt);
    logic [2*NrFifo-1:0] ext;
    ext = {v, v} << amt;
    return ext[2*NrFifo-1:NrFifo];
  endfunction

  function automatic logic [NrFifo-1:0] rotate_right(logic [NrFifo-1:0] v, fifo_idx_t amt);
    logic [2*NrFifo-1:0] ext;
    ext = {v, v} >> amt;
    return ext[NrFifo-1:0];
  endfunction

  // control-flow class straight from the 32-bit word, no full decode: a CF
  // instruction must be the youngest of an issue group
  function automatic logic is_ctrl_instr(logic [31:0] w);
    unique case (w[1:0])
      2'b11:
      return (w[6:0] == 7'b1100011) ||  // BRANCH
      (w[6:0] == 7'b1101111) ||  // JAL
      (w[6:0] == 7'b1100111);  // JALR
      2'b01:
      return (w[15:13] == 3'b101) ||  // c.j / c.jal
      (w[15:13] == 3'b110) ||  // c.beqz
      (w[15:13] == 3'b111);  // c.bnez
      2'b10: return (w[15:13] == 3'b100) && (w[6:2] == 5'b00000);  // c.jr / c.jalr
      default: return 1'b0;
    endcase
  endfunction

  // ----------------------
  // Input interface
  // ----------------------
  // I7 is all-or-nothing, so readiness is the AND over every FIFO plus the shared
  // target queue: one full slot must stall the whole packet, not part of it.
  assign ready_o = ~(|instr_queue_full) & ~full_address;

  // hyp8: a dead-epoch packet is dropped whole — nothing is pushed, nothing is
  // replayed, nothing is consumed; the epoch bump already restarted the stream.
  // Wire-flattened valid/rank/overflow/rest_addr cones (zero multi-assign hop chain! <18 FO4!)
  wire win_live_w = (push_epoch_i == epoch_i);
  wire win_live;
  assign win_live = win_live_w;

  wire [NrSlot-1:0] taken_w, branch_mask_w, valid_w;
  for (genvar i = 0; i < NrSlot; i++) begin : gen_taken
    assign taken_w[i] = (cf_type_i[i] != g6lc_core_pkg::NoCF);
    if (i == 0) begin : gen_bm0
      assign branch_mask_w[0] = 1'b1;
    end else begin : gen_bmn
      assign branch_mask_w[i] = ~(|taken_w[i-1:0]);
    end
    assign valid_w[i] = valid_i[i] & branch_mask_w[i] & win_live_w;
  end
  assign taken       = taken_w;
  assign branch_mask = branch_mask_w;
  assign valid       = valid_w;

  wire [NrFifo-1:0] full_rot;
  for (genvar r = 0; r < NrFifo; r++) begin : gen_full_rot
    assign full_rot[r] = instr_queue_full[(idx_is_q + fifo_idx_t'(r)) & IdxMask];
  end

  wire [7:0] vld_pad8 = 8'(valid_w);
  logic [2:0] vc_lo4, vc_hi4;
  always_comb begin : p_vc_lo
    unique case (vld_pad8[3:0])
      4'h0: vc_lo4 = 3'd0; 4'h1: vc_lo4 = 3'd1; 4'h2: vc_lo4 = 3'd1; 4'h3: vc_lo4 = 3'd2;
      4'h4: vc_lo4 = 3'd1; 4'h5: vc_lo4 = 3'd2; 4'h6: vc_lo4 = 3'd2; 4'h7: vc_lo4 = 3'd3;
      4'h8: vc_lo4 = 3'd1; 4'h9: vc_lo4 = 3'd2; 4'ha: vc_lo4 = 3'd2; 4'hb: vc_lo4 = 3'd3;
      4'hc: vc_lo4 = 3'd2; 4'hd: vc_lo4 = 3'd3; 4'he: vc_lo4 = 3'd3; default: vc_lo4 = 3'd4;
    endcase
  end
  always_comb begin : p_vc_hi
    unique case (vld_pad8[7:4])
      4'h0: vc_hi4 = 3'd0; 4'h1: vc_hi4 = 3'd1; 4'h2: vc_hi4 = 3'd1; 4'h3: vc_hi4 = 3'd2;
      4'h4: vc_hi4 = 3'd1; 4'h5: vc_hi4 = 3'd2; 4'h6: vc_hi4 = 3'd2; 4'h7: vc_hi4 = 3'd3;
      4'h8: vc_hi4 = 3'd1; 4'h9: vc_hi4 = 3'd2; 4'ha: vc_hi4 = 3'd2; 4'hb: vc_hi4 = 3'd3;
      4'hc: vc_hi4 = 3'd2; 4'hd: vc_hi4 = 3'd3; 4'he: vc_hi4 = 3'd3; default: vc_hi4 = 3'd4;
    endcase
  end
  wire [ShamtW-1:0] valid_count;
  assign valid_count = ShamtW'(vc_lo4) + ShamtW'(vc_hi4);

  wire [NrSlot-1:0] slot_ovf_w;
  for (genvar s = 0; s < NrSlot; s++) begin : gen_slot_fifo
    if (s == 0) begin : gen_sf0
      assign slot_fifo[0]  = idx_is_q & IdxMask;
      assign slot_ovf_w[0] = valid_w[0] & full_rot[0];
    end else if (s == 1) begin : gen_sf1
      assign slot_fifo[1]  = (idx_is_q + fifo_idx_t'(valid_w[0])) & IdxMask;
      assign slot_ovf_w[1] = valid_w[1] & (valid_w[0] ? full_rot[1 % NrFifo] : full_rot[0]);
    end else begin : gen_sfn
      wire [7:0] pre_v8 = vld_pad8 & 8'((1 << s) - 1);
      logic [2:0] rk_lo4, rk_hi4;
      always_comb begin : p_rk_lo
        unique case (pre_v8[3:0])
          4'h0: rk_lo4 = 3'd0; 4'h1: rk_lo4 = 3'd1; 4'h2: rk_lo4 = 3'd1; 4'h3: rk_lo4 = 3'd2;
          4'h4: rk_lo4 = 3'd1; 4'h5: rk_lo4 = 3'd2; 4'h6: rk_lo4 = 3'd2; 4'h7: rk_lo4 = 3'd3;
          4'h8: rk_lo4 = 3'd1; 4'h9: rk_lo4 = 3'd2; 4'ha: rk_lo4 = 3'd2; 4'hb: rk_lo4 = 3'd3;
          4'hc: rk_lo4 = 3'd2; 4'hd: rk_lo4 = 3'd3; 4'he: rk_lo4 = 3'd3; default: rk_lo4 = 3'd4;
        endcase
      end
      always_comb begin : p_rk_hi
        unique case (pre_v8[7:4])
          4'h0: rk_hi4 = 3'd0; 4'h1: rk_hi4 = 3'd1; 4'h2: rk_hi4 = 3'd1; 4'h3: rk_hi4 = 3'd2;
          4'h4: rk_hi4 = 3'd1; 4'h5: rk_hi4 = 3'd2; 4'h6: rk_hi4 = 3'd2; 4'h7: rk_hi4 = 3'd3;
          4'h8: rk_hi4 = 3'd1; 4'h9: rk_hi4 = 3'd2; 4'ha: rk_hi4 = 3'd2; 4'hb: rk_hi4 = 3'd3;
          4'hc: rk_hi4 = 3'd2; 4'hd: rk_hi4 = 3'd3; 4'he: rk_hi4 = 3'd3; default: rk_hi4 = 3'd4;
        endcase
      end
      wire fifo_idx_t rank_s = fifo_idx_t'(rk_lo4) + fifo_idx_t'(rk_hi4);
      wire [NrFifo-1:0] r_hit;
      for (genvar r = 0; r < NrFifo; r++) begin : gen_rh
        assign r_hit[r] = (rank_s == fifo_idx_t'(r)) & full_rot[r];
      end
      assign slot_fifo[s]  = (idx_is_q + rank_s) & IdxMask;
      assign slot_ovf_w[s] = valid_w[s] & (|r_hit);
    end
  end
  for (genvar f = 0; f < NrFifo; f++) begin : gen_fifo_pos
    wire [NrSlot-1:0] fhit;
    for (genvar s = 0; s < NrSlot; s++) begin : gen_fs
      assign fhit[s] = valid_w[s] & (slot_fifo[s] == fifo_idx_t'(f));
    end
    assign fifo_pos[f] = |fhit;
  end
  wire instr_ovf_w = |slot_ovf_w;
  assign instr_overflow = instr_ovf_w;

  assign slot0_pos  = rotate_left({{(NrFifo - 1) {1'b0}}, valid_w[0]}, idx_is_q);
  assign slot0_full = full_rot[0];
  wire lo_partial_w = leftover_complete_i & valid_w[0] & ~full_rot[0] & instr_ovf_w;
  assign lo_partial = lo_partial_w;
  assign push_instr = lo_partial_w ? slot0_pos : (fifo_pos & {NrFifo{~instr_ovf_w}});
  assign push_instr_fifo = push_instr & {NrFifo{~address_overflow}};

  logic any_taken_valid, pkt_addr_ok, lo_addr_ok;
  wire any_tv_w     = |(valid_w & taken_w);
  wire pkt_aok_w    = ~(full_address & any_tv_w);
  wire lo_aok_w     = ~(full_address & taken_w[0]);
  assign any_taken_valid = any_tv_w;
  assign pkt_addr_ok     = pkt_aok_w;
  assign lo_addr_ok      = lo_aok_w;
  for (genvar s = 0; s < NrSlot; s++) begin : gen_consumed_slots
    if (s == 0) begin : gen_cs0
      assign consumed_o[0] = valid_w[0] & ((~instr_ovf_w & pkt_aok_w) | (lo_partial_w & lo_aok_w));
    end else begin : gen_csn
      assign consumed_o[s] = valid_w[s] & ~instr_ovf_w & pkt_aok_w;
    end
  end

  wire [NrSlot-1:1] rest_cand_v;
  wire [NrSlot-1:1] rest_first_oh;
  for (genvar i = 1; i < NrSlot; i++) begin : gen_rest_oh
    assign rest_cand_v[i] = valid_i[i] & branch_mask_w[i] & win_live_w;
    if (i == 1) begin : gen_r1
      assign rest_first_oh[1] = rest_cand_v[1];
    end else begin : gen_rn
      assign rest_first_oh[i] = rest_cand_v[i] & ~(|rest_cand_v[i-1:1]);
    end
  end
  wire rest_found_w = |rest_cand_v;
  assign rest_found = rest_found_w;
  wire [G6LCCfg.VLEN-1:0] rest_addr_w;
  for (genvar b = 0; b < G6LCCfg.VLEN; b++) begin : gen_rest_addr_bit
    wire [NrSlot-1:1] acol;
    for (genvar i = 1; i < NrSlot; i++) begin : gen_ac
      assign acol[i] = rest_first_oh[i] & addr_i[i][b];
    end
    assign rest_addr_w[b] = rest_found_w ? (|acol) : exception_addr_i[b];
  end
  assign rest_addr = rest_addr_w;

  logic [1:0] sh_sel;
  always_comb begin
    if (address_overflow) sh_sel = 2'd0;
    else if (lo_partial)  sh_sel = 2'd1;
    else if (instr_overflow) sh_sel = 2'd2;
    else sh_sel = 2'd3;
  end
  always_comb begin : gen_shamt
    unique case (sh_sel)
      2'd1:    shamt = ShamtW'(1);
      2'd3:    shamt = valid_count;
      default: shamt = '0;
    endcase
  end

  // Precomputed step increments off registered pointers, selected via explicit
  // one-hot AND-OR masks (avoids 4*W dynamic-index load on valid_count/shamt).
  fifo_idx_t              idx_is_cand   [0:NrSlot];
  logic [NrSlot:0][15:0]  push_seq_cand;
  logic [NrSlot:0]        vc_oh, sh_oh;
  logic [NrSlot:0][IdxW-1:0] idx_terms;
  logic [NrSlot:0][15:0]     seq_terms;
  for (genvar k = 0; k <= NrSlot; k++) begin : gen_ptr_cand
    assign idx_is_cand[k]   = (idx_is_q + fifo_idx_t'(k)) & IdxMask;
    assign push_seq_cand[k] = push_seq_q + 16'(k);
    assign vc_oh[k]         = (valid_count == ShamtW'(k));
    assign sh_oh[k]         = (shamt == ShamtW'(k));
    assign idx_terms[k]     = {IdxW{sh_oh[k]}} & idx_is_cand[k];
    assign seq_terms[k]     = {16{vc_oh[k]}}   & push_seq_cand[k];
  end
  always_comb begin
    idx_is_d   = '0;
    push_seq_d = '0;
    for (int unsigned k = 0; k <= NrSlot; k++) begin
      idx_is_d   |= idx_terms[k];
      push_seq_d |= seq_terms[k];
    end
  end

  // hyp8 r3: the fifo-source pick was a serial last-writer loop feeding
  // dynamic-index reads, and rank a serial popcount. Same picks written
  // as a last-match one-hot + masked-OR gathers; when no slot maps to a
  // fifo the original read slot 0 (s defaulted to '0) — keep that mux.
  logic [NrSlot-1:0] fsel_oh[NrFifo];   // fsel_oh[f][i]: slot i feeds fifo f
  logic [NrSlot-1:0] fsel_hit[NrFifo];  // any source (before last-match)
  logic [NrFifo-1:0] fsel_none;
  // Ranks are distinct, so at most one valid slot maps to a FIFO. The
  // higher-bit last-match OR was 4.4 FO4 on the fill-pointer chain and
  // selected the same slot as the hit.
  for (genvar f = 0; f < NrFifo; f++) begin : gen_fsel
    for (genvar i = 0; i < NrSlot; i++) begin : gen_fsel_i
      assign fsel_hit[f][i] = valid[i] && (slot_fifo[i] == fifo_idx_t'(f));
      assign fsel_oh[f][i]  = fsel_hit[f][i];
    end
    // The empty-hit OR is outside the payload if. Inside the if it was a
    // 5.5 FO4 guard on the default cf write, which the fill pointer reads.
    assign fsel_none[f] = ~|fsel_hit[f];
  end

  // Control-flow opcode class, including a not-taken branch. Computed on
  // the push word so the drain only reduces a stored bit.
  for (genvar i = 0; i < NrSlot; i++) begin : gen_slot_ctrl
    logic rvi, c1, c2, op_br, op_jal, op_jalr, c1j, c1beq, c1bne, c2jr;
    assign rvi    = instr_i[i][1:0] == 2'b11;
    assign c1     = instr_i[i][1:0] == 2'b01;
    assign c2     = instr_i[i][1:0] == 2'b10;
    assign op_br  = instr_i[i][6:0] == 7'b1100011;
    assign op_jal = instr_i[i][6:0] == 7'b1101111;
    assign op_jalr = instr_i[i][6:0] == 7'b1100111;
    assign c1j    = instr_i[i][15:13] == 3'b101;
    assign c1beq  = instr_i[i][15:13] == 3'b110;
    assign c1bne  = instr_i[i][15:13] == 3'b111;
    assign c2jr   = (instr_i[i][15:13] == 3'b100) && (instr_i[i][6:2] == 5'b00000);
    assign slot_ctrl[i] = (rvi & (op_br | op_jal | op_jalr))
                        | (c1 & (c1j | c1beq | c1bne))
                        | (c2 & c2jr);
  end

  always_comb begin : gen_fifo_input
    for (int unsigned f = 0; f < NrFifo; f++) begin
      instr_data_in[f].instr     = '0;
      instr_data_in[f].pc        = '0;
      instr_data_in[f].cf        = cf_t'('0);
      instr_data_in[f].ckpt_v    = 1'b0;
      instr_data_in[f].ckpt_idx  = '0;
      instr_data_in[f].is_call   = 1'b0;
      instr_data_in[f].is_ret    = 1'b0;
      instr_data_in[f].is_ctrl   = 1'b0;
      instr_data_in[f].is_taken  = 1'b0;
      for (int unsigned i = 0; i < NrSlot; i++) begin
        instr_data_in[f].instr    |= instr_i[i]     & {32{fsel_oh[f][i]}};
        instr_data_in[f].pc       |= addr_i[i]      & {G6LCCfg.VLEN{fsel_oh[f][i]}};
        // full-width OR-gather: the enum keeps its 3 bits (a one-bit
        // logic'() cast folds Jump/Return into NoCF)
        instr_data_in[f].cf = cf_t'(instr_data_in[f].cf |
            (cf_type_i[i] & {$bits(cf_t){fsel_oh[f][i]}}));
        instr_data_in[f].ckpt_v   |= ckpt_v_i[i]    & fsel_oh[f][i];
        instr_data_in[f].ckpt_idx |= ckpt_idx_i[i]  & {$bits(ckpt_idx_i[i]){fsel_oh[f][i]}};
        instr_data_in[f].is_call  |= is_call_i[i]   & fsel_oh[f][i];
        instr_data_in[f].is_ret   |= is_return_i[i] & fsel_oh[f][i];
        instr_data_in[f].is_ctrl  |= slot_ctrl[i]   & fsel_oh[f][i];
        instr_data_in[f].is_taken |= taken[i]      & fsel_oh[f][i];
      end
      if (fsel_none[f]) begin
        instr_data_in[f].instr    = instr_i[0];
        instr_data_in[f].pc       = addr_i[0];
        instr_data_in[f].cf       = cf_type_i[0];
        instr_data_in[f].ckpt_v   = ckpt_v_i[0];
        instr_data_in[f].ckpt_idx = ckpt_idx_i[0];
        instr_data_in[f].is_call  = is_call_i[0];
        instr_data_in[f].is_ret   = is_return_i[0];
        instr_data_in[f].is_ctrl  = slot_ctrl[0];
        instr_data_in[f].is_taken = taken[0];
      end
      // an exception holds for the whole fetch packet
      instr_data_in[f].ex = exception_i;
      instr_data_in[f].ex_vaddr = exception_addr_i;
      instr_data_in[f].ex_gpaddr = G6LCCfg.RVH ? exception_gpaddr_i : '0;
      instr_data_in[f].ex_tinst = G6LCCfg.RVH ? exception_tinst_i : '0;
      instr_data_in[f].ex_gva = G6LCCfg.RVH && exception_gva_i;
      instr_data_in[f].hart = HidW'(g6lc_fetch_pkg::packet_hart(En, 8'(hart_i)));
      instr_data_in[f].epoch = push_epoch_i;
      // O7o: sequence by actual PC order within the valid (post-branch-mask)
      // slots of this push, then add the global packet counter. Same count
      // as the serial s2<s accumulate — $countones over the prefix mask.
      begin : rank_blk
        automatic logic [NrSlot-1:0] below_m;
        below_m = '0;
        for (int unsigned i = 0; i < NrSlot; i++)
          below_m |= {NrSlot{fsel_oh[f][i]}} & NrSlot'((NrSlot'(1) << i) - 1'b1);
        instr_data_in[f].push_seq = push_seq_q +
            {{(16 - IdxW) {1'b0}},
             IdxW'($countones(valid & below_m))};
      end
    end
  end
  // ----------------------
  // Replay Logic
  // ----------------------
  // Replay the fetch if an instruction FIFO we needed was full, or if the branch
  // target FIFO was full (then nothing of the packet is accepted at all).
  // hyp8: a dead-epoch window never replays — the epoch bump already owns the
  // restart, and re-presenting it would resurrect wrong-path work.
  assign address_overflow = full_address & push_address;
  // A118 exact boolean identity: (instr_overflow | address_overflow) ===
  // (instr_overflow | (full_address & any_taken_valid)), because when
  // instr_overflow==0 we have lo_partial==0 and push_address==any_taken_valid.
  // Eliminates lo_partial (5.1) + push_address (5.5) + address_overflow (3.1) off replay_o.
  assign replay_o = win_live & (instr_overflow | (full_address & any_taken_valid));
  // Replay the I$ window (exception_addr_i = response window base), not slot0.
  // Leftover-complete slot0 is the carry PC in the previous window
  // (s4-v-norepl-npc: overflow replay'd 12956 then npc 12960/12968).
  // Completing window is vaddr 12958. I7 all-or-nothing so replay_sel
  // was always 0 on overflow. Not leftover_pending hold / I$ take drop.
  // Leftover-complete slot0 push: replay the first unpushed rest PC
  // (ld ra@1295a), not the completing window (would leftover_drop).
  // A118 exact identity: when lo_partial holds, push_address == taken[0], so
  // (lo_partial && !address_overflow) === (lo_partial && !(full_address && taken[0])).
  // Eliminates push_address (5.5) + address_overflow (4.2) off replay_addr_o.
  // Per-byte companion select eliminates the 64-bit ternary broadcast load on
  // replay_addr_o while keeping exact bit-identical replay address selection.
  for (genvar rb = 0; rb < G6LCCfg.VLEN / 8; rb++) begin : gen_replay_addr_b
    // Late-select replay_addr_o on instr_ovf_w (rest_addr_w is ready in parallel!)
    wire [7:0] cand_if_ovf = (leftover_complete_i & valid_w[0] & ~full_rot[0] & rest_found_w & lo_aok_w)
                             ? rest_addr_w[8*rb +: 8] : exception_addr_i[8*rb +: 8];
    assign replay_addr_o[8*rb +: 8] = instr_ovf_w ? cand_if_ovf : exception_addr_i[8*rb +: 8];
  end

  // ----------------------
  // Downstream interface
  // ----------------------
  // O7o: select the issue group by circular position from the registered
  // drain head. Compact insertion maps consecutive logical positions onto
  // consecutive FIFOs and pop is a prefix, so the p-th oldest live entry is
  // always the FIFO at head+p; push_seq no longer arbitrates (trace only).
  // Each port's drain mask is a constant rotate of the one-hot head.
  // rotate_left's variable shift was on the issue-to-advance cone.
  for (genvar p = 0; p <= NrIssue; p++) begin : gen_idx_ds
    if (p == 0) begin : gen_rot0
      assign idx_ds[p] = idx_ds_q;
    end else if (p < NrFifo) begin : gen_rot
      assign idx_ds[p] = {idx_ds_q[NrFifo-p-1:0], idx_ds_q[NrFifo-1:NrFifo-p]};
    end else begin : gen_z
      localparam int unsigned ROT_P = p % NrFifo;
      if (ROT_P == 0) begin : gen_z0
        assign idx_ds[p] = idx_ds_q;
      end else begin : gen_zr
        assign idx_ds[p] = {idx_ds_q[NrFifo-ROT_P-1:0], idx_ds_q[NrFifo-1:NrFifo-ROT_P]};
      end
    end
  end

  // hyp8: per-lane eligibility = registered occupancy. Epoch liveness is
  // decided at ACCEPTANCE (win_live on the push side); a stored entry is
  // owned by the queue until delivered or flush_i — the lane_stale arm is
  // kept as a constant-0 placeholder so the consumed-prefix structure is
  // unchanged.
  for (genvar f = 0; f < NrFifo; f++) begin : gen_lane_elig
    assign lane_live[f]  = ~instr_queue_empty[f];
    assign lane_stale[f] = 1'b0;
  end

  // One-hot drain pointer: the selected lane is present when it is occupied.
  // A zero pointer selects nothing.
  for (genvar p = 0; p < NrIssue; p++) begin : gen_pos_state
    assign pos_stale[p]   = |(lane_stale & idx_ds[p]);
    assign pos_present[p] = |(lane_live & idx_ds[p]);
  end

  // Guard against an all-zero drain pointer: it would present a bogus pc=0
  // entry from the initial FIFO state and lock the pointer at zero.
  // fill_prefix[p]: every position up to and including p holds an entry
  // (presentable or stale-dropping) — a hole before p blocks port p, and a
  // stale entry earlier in the group is being dropped so it does not block.
  assign fill_prefix[0] = pos_present[0] | pos_stale[0];
  for (genvar p = 1; p < NrIssue; p++) begin : gen_fill_prefix
    assign fill_prefix[p] = (pos_present[p] | pos_stale[p]) & fill_prefix[p-1];
  end

  // port 0 presents whenever its position holds a live entry; a later port
  // additionally requires that no earlier port carries a control-flow
  // instruction and that no hole or live-but-unconsumed entry precedes it.
  // block_any[p] is the OR of blocks_ss[0 .. p-1], same as the old carried scan.
  assign block_any[0] = 1'b0;
  for (genvar p = 1; p < NrIssue; p++) begin : gen_block_any
    assign block_any[p] = block_any[p-1] | fetch_entry_blocks_ss[p-1];
  end
  // Later-port valid is two ANDs of independent pairs, not one
  // left-folded four-input term.
  logic idx_any;
  assign idx_any = |idx_ds_q;
  assign fetch_entry_valid_o[0] = idx_any & pos_present[0];
  for (genvar p = 1; p < NrIssue; p++) begin : gen_fetch_entry_valid
    logic hold, gate;
    assign hold = pos_present[p] & fill_prefix[p-1];
    assign gate = ~block_any[p] & idx_any;
    assign fetch_entry_valid_o[p] = hold & gate;
  end

  always_comb begin : gen_fetch_entry
    for (int unsigned p = 0; p < NrIssue; p++) begin
      fetch_entry_o[p] = '0;
      fetch_entry_o[p].branch_predict.predict_address = address_out;
      fetch_entry_o[p].branch_predict.cf = g6lc_core_pkg::NoCF;
    end

    // map each issue port to its rotating FIFO slot
    for (int unsigned f = 0; f < NrFifo; f++) begin
      for (int unsigned p = 0; p < NrIssue; p++) begin
        if (idx_ds[p][f]) begin
          fetch_entry_o[p].instruction = instr_data_out[f].instr;
          // PC from the FIFO (realigner), not a combinational size chain
          fetch_entry_o[p].address = instr_data_out[f].pc;
          fetch_entry_o[p].ex.valid = instr_data_out[f].ex != g6lc_core_pkg::FE_NONE;
          unique case (instr_data_out[f].ex)
            g6lc_core_pkg::FE_INSTR_ACCESS_FAULT:
            fetch_entry_o[p].ex.cause = riscv::INSTR_ACCESS_FAULT;
            g6lc_core_pkg::FE_INSTR_GUEST_PAGE_FAULT:
            fetch_entry_o[p].ex.cause = (G6LCCfg.RVH && p == 0) ? riscv::INSTR_GUEST_PAGE_FAULT :
                riscv::INSTR_PAGE_FAULT;
            default: fetch_entry_o[p].ex.cause = riscv::INSTR_PAGE_FAULT;
          endcase
          if (G6LCCfg.TvalEn) begin
            fetch_entry_o[p].ex.tval = {
              {(G6LCCfg.XLEN - G6LCCfg.VLEN) {1'b0}}, instr_data_out[f].ex_vaddr
            };
          end
          if (G6LCCfg.RVH && p == 0) begin
            fetch_entry_o[p].ex.tval2 = instr_data_out[f].ex_gpaddr;
            fetch_entry_o[p].ex.tinst = instr_data_out[f].ex_tinst;
            fetch_entry_o[p].ex.gva   = instr_data_out[f].ex_gva;
          end
          fetch_entry_o[p].branch_predict.cf = instr_data_out[f].cf;
          fetch_entry_o[p].branch_predict.ckpt_v = instr_data_out[f].ckpt_v;
          fetch_entry_o[p].branch_predict.ckpt_idx = instr_data_out[f].ckpt_idx;
          fetch_entry_o[p].branch_predict.is_call = instr_data_out[f].is_call;
          fetch_entry_o[p].branch_predict.is_ret = instr_data_out[f].is_ret;
          fetch_entry_o[p].hart_id = instr_data_out[f].hart;
        end
      end
    end
  end

  // Opcode class and predicted-taken were stored at push. The drain
  // reduces those bits. It does not re-decode the head word or recompare cf.
  // NoCF is the zero encoding, so is_taken matches cf != NoCF.
  for (genvar f = 0; f < NrFifo; f++) begin : gen_lane_class
    assign lane_ctrl[f] = instr_data_out[f].is_ctrl;
    assign lane_cf[f]   = instr_data_out[f].is_taken;
  end
  for (genvar p = 0; p < NrIssue; p++) begin : gen_port_class
    assign port_ctrl[p] = |(idx_ds[p] & lane_ctrl);
    assign port_cf[p]   = |(idx_ds[p] & lane_cf);
  end

  for (genvar p = 0; p < NrIssue; p++) begin : gen_fire
    // taken CF from the predictor: pops the branch target FIFO
    assign fetch_entry_is_cf[p] = port_cf[p] & pos_present[p];
    // any CF-class instruction, including a not-taken branch; a stale position
    // is being dropped, so its (wrong-path) CF must not block later ports
    assign fetch_entry_blocks_ss[p] = (port_cf[p] | port_ctrl[p]) & pos_present[p];
    assign fetch_entry_fire[p] = fetch_entry_valid_o[p] & fetch_entry_ready_i[p];
  end

  // Flat parallel prefix-AND replaces 7-hop ripple chain `consumed_pos[p] = consumed_pos[p-1] & pos_go[p]`!
  wire [NrIssue-1:0] pos_go_w;
  for (genvar p = 0; p < NrIssue; p++) begin : gen_pos_go
    assign pos_go_w[p]    = pos_stale[p] | (fetch_entry_valid_o[p] & fetch_entry_ready_i[p]);
    assign pos_go[p]      = pos_go_w[p];
    assign consumed_pos[p] = &pos_go_w[p:0];
  end
  assign fire_prefix = consumed_pos;

  // Parallel per-FIFO pop_instr OR replaces nested NrFifo x NrIssue comb loop!
  for (genvar f = 0; f < NrFifo; f++) begin : gen_pop_fifo
    wire [NrIssue-1:0] p_col;
    for (genvar p = 0; p < NrIssue; p++) begin : gen_p
      assign p_col[p] = idx_ds[p][f] & (&pos_go_w[p:0]);
    end
    assign pop_instr[f] = |p_col;
  end

  assign pop_address = |(fetch_entry_is_cf & consumed_pos);

  logic [NrIssue-1:0] cons_hi;
  logic               cons_none;
  for (genvar p = 0; p < NrIssue; p++) begin : gen_cons_hi
    if (p == NrIssue - 1) begin : gen_ch_top
      assign cons_hi[p] = &pos_go_w[p:0];
    end else begin : gen_ch_mid
      assign cons_hi[p] = (&pos_go_w[p:0]) & ~pos_go_w[p+1];
    end
  end
  assign cons_none = ~pos_go_w[0];
  for (genvar fb = 0; fb < NrFifo; fb++) begin : gen_idx_ds_bit
    wire [NrIssue:0] acol;
    assign acol[0] = ~pos_go_w[0] & idx_ds[0][fb];
    for (genvar p = 0; p < NrIssue; p++) begin : gen_ac
      wire ch_p = (p == NrIssue - 1) ? (&pos_go_w[p:0]) : ((&pos_go_w[p:0]) & ~pos_go_w[p+1]);
      assign acol[p+1] = ch_p & idx_ds[p+1][fb];
    end
    assign idx_ds_d[fb] = |acol;
  end

//pragma translate_off
  // -------------------------------------------------------------------------
  // ORDER PROBE (`+iq_trace`). I6 clause 1 -- "IQ order is program order" -- is
  // the clause g6lc_fetch_iq.sby does NOT prove (it proves clause 2,
  // value-independence, by self-composition, and both copies can be wrong in the
  // same way while it stays green). This makes clause 1 observable.
  //
  // Both rotating pointers are printed, because the output pointer alone looked
  // disciplined -- `idx_ds_d` advances only on `consumed_pos` -- which moves
  // suspicion to the INPUT pointer mapping pushes onto FIFOs the output pointer
  // has already passed. Order can break at either end and only the pair shows
  // which.
  //   isq/dsq/dsd  input pointer, output pointer, next output pointer
  //   push/valid   which FIFOs are written this cycle, and the slot valids
  //   fire         consumed_pos -- positions actually leaving the queue
  //   cons         consumed_o back to the frontend
  //   full/rdy     occupancy and the resulting ready_o
  //   a0           address leaving port 0, i.e. the order actually observed
  // -------------------------------------------------------------------------
  logic iqt_en;
  initial iqt_en = $test$plusargs("iq_trace");

  // The probe prints four fixed columns, but NrFifo is 2 in narrow configs.
  // Absent FIFOs read as zero rather than indexing past the array.
  logic [3:0][G6LCCfg.VLEN-1:0] dbg_pc;
  logic [3:0][15:0] dbg_seq;
  always_comb begin
    for (int unsigned k = 0; k < 4; k++) begin
      dbg_pc[k]  = (k < NrFifo) ? instr_data_out[(k < NrFifo) ? k : 0].pc : '0;
      dbg_seq[k] = (k < NrFifo) ? instr_data_out[(k < NrFifo) ? k : 0].push_seq : '0;
    end
  end

  // Sampled on the posedge (pre-update values): a negedge-sensitive block here was the
  // only negedge logic in the model and forced a full act/nba scheduler pass on every
  // negedge evaluation step of every simulation, armed or not.
  always @(posedge clk_i) begin
    if (rst_ni && iqt_en && $time() < 200000) begin
      if ((|push_instr_fifo) || (|consumed_o) || (|fetch_entry_valid_o)) begin
        // Single string literal: a concatenated {"..",".."} format compiles but
        // never reaches the binary, giving a silent no-op probe.
        $display("[iq] t=%0t psq=%0d psd=%0d isq=%b dsq=%b dsd=%b push=%b valid=%b fire=%b cons=%b full=%b rdy=%b a0=%h head=[%h %h %h %h] pseq=[%0d %0d %0d %0d]",
                 $time, push_seq_q, push_seq_d, idx_is_q, idx_ds_q, idx_ds_d, push_instr_fifo, valid,
                 consumed_pos, consumed_o, instr_queue_full, ready_o,
                 fetch_entry_o[0].address,
                 dbg_pc[0], dbg_pc[1], dbg_pc[2], dbg_pc[3],
                 dbg_seq[0], dbg_seq[1], dbg_seq[2], dbg_seq[3]);
      end
    end
  end

  // PHANTOM PROBE (`+phantom_probe`): a fetch_entry presented valid with a
  // zero payload (address==0) decodes downstream to an un-issuable sbe
  // (pc=0/fu=NONE) that becomes an IQ zombie -> iq_full -> commit deadlock.
  // Fire on the signature and dump the queue-side state that produced it:
  // the mapped FIFO's occupancy (empty/usage), registered head (instr_data_out)
  // and the drain/push/pop handshake of this cycle.
  logic ph_en;
  int unsigned ph_hits;
  initial begin
    ph_en = $test$plusargs("phantom_probe");
    ph_hits = 0;
  end
  always @(posedge clk_i) begin
    if (rst_ni && ph_en && (ph_hits < 64)) begin
      for (int unsigned p = 0; p < NrIssue; p++) begin
        if (fetch_entry_valid_o[p] && (fetch_entry_o[p].address == '0)) begin
          for (int unsigned f = 0; f < NrFifo; f++) begin
            if (idx_ds[p][f]) begin
              ph_hits = ph_hits + 1;
              $display("[PHANTOM-IQ] t=%0t port=%0d fifo=%0d addr=%h instr=%h cf=%0d | empty=%b usage=%0d head_pc=%h head_instr=%h head_cf=%0d | idx_ds_q=%b lane_live=%b pos_present=%b fill_pref=%b idx_any=%b | push=%b pop=%b cons_pos=%b fire=%b full=%b",
                       $time, p, f, fetch_entry_o[p].address, fetch_entry_o[p].instruction,
                       fetch_entry_o[p].branch_predict.cf,
                       instr_queue_empty[f], instr_queue_usage[f],
                       instr_data_out[f].pc, instr_data_out[f].instr, instr_data_out[f].cf,
                       idx_ds_q, lane_live[f], pos_present[p], fill_prefix[p], idx_any,
                       push_instr_fifo[f], pop_instr[f], consumed_pos[p], fetch_entry_fire[p],
                       instr_queue_full[f]);
            end
          end
        end
      end
    end
  end
//pragma translate_on

  // ----------------------
  // FIFOs
  // ----------------------
  for (genvar i = 0; i < NrFifo; i++) begin : gen_instr_fifo
    // do not save an instruction if we could not save its branch target
    // DEPTH=4 replay'd leftover-complete 4-slot packets (s4-v-kill2
    // t=125002 replay=1 full=8). Dual-issue drain vs 4-wide leftover.
    g6lc_fifo_v3 #(
        .FPGA_ALTERA(G6LCCfg.FpgaAlteraEn),
        .DEPTH(IFifoDepth),
        .dtype(instr_data_t),
        .FPGA_EN(G6LCCfg.FpgaEn)
    ) i_fifo_instr_data (
        .clk_i     (clk_i),
        .rst_ni    (rst_ni),
        .flush_i   (flush_i),
        .testmode_i(1'b0),
        .full_o    (instr_queue_full[i]),
        .empty_o   (instr_queue_empty[i]),
        .usage_o   (instr_queue_usage[i]),
        .data_i    (instr_data_in[i]),
        .push_i    (push_instr_fifo[i]),
        .data_o    (instr_data_out[i]),
        .pop_i     (pop_instr[i])
    );
  end

  // A118 exact identity: push_instr is slot0_pos under lo_partial (valid[0]==1
  // guaranteed by leftover_slot0_push), '0 under instr_overflow, and fifo_pos
  // otherwise (mapping each valid slot s to its unique FIFO). Thus push_address
  // depends only on taken, valid, lo_partial, and instr_overflow — zero
  // dependency on push_instr[f], fsel_oh[f], or slot_fifo[s].
  assign push_address = lo_partial ? taken[0]
      : (g6lc_fetch_pkg::packet_accept(instr_overflow) && (|(valid & taken)));

  g6lc_fifo_v3 #(
      .FPGA_ALTERA(G6LCCfg.FpgaAlteraEn),
      .DEPTH      (g6lc_core_pkg::FETCH_ADDR_FIFO_DEPTH),
      .DATA_WIDTH (G6LCCfg.VLEN),
      .FPGA_EN    (G6LCCfg.FpgaEn)
  ) i_fifo_address (
      .clk_i     (clk_i),
      .rst_ni    (rst_ni),
      .flush_i   (flush_i),
      .testmode_i(1'b0),
      .full_o    (full_address),
      .empty_o   (),
      .usage_o   (),
      .data_i    (predict_address_i),
      .push_i    (push_address & ~full_address),
      .data_o    (address_out),
      .pop_i     (pop_address)
  );

  // ----------------------
  // Per-hart pending frontier (T6b-3b)
  // ----------------------
  // The output ports expose only NrIssue positions; a peer hart's entries
  // queued deeper behind the presented slots are invisible to the restart
  // frontier. Keep one address FIFO per hart, pushed in push order and popped
  // once per delivered instruction of that hart — per-hart delivery order is
  // push order (compact insertion is program order and a packet is single-
  // hart), so the head is exactly that hart's oldest undelivered instruction.
  // hyp8: every consumed position is a delivered entry (epoch filtering
  // happens at acceptance; flush_i resets the frontier), so each pop passes
  // one frontier address of the entry's stamped hart.
  // Mixed residency only: the whole block constant-folds to a '0 tie under
  // SmtDrainedHandoff and NrHarts==1.
  if (G6LCCfg.NrHarts > 1 && !G6LCCfg.SmtDrainedHandoff) begin : gen_pend_frontier
    localparam int unsigned PendDepth = NrFifo * IFifoDepth;
    localparam int unsigned PAW = (PendDepth > 1) ? $clog2(PendDepth) : 1;
    localparam int unsigned PopW = (NrIssue > 1) ? $clog2(NrIssue + 1) : 1;

    logic [G6LCCfg.NrHarts-1:0][PendDepth-1:0][G6LCCfg.VLEN-1:0] pend_mem;
    logic [G6LCCfg.NrHarts-1:0][PAW-1:0] pend_wr_q, pend_rd_q;
    logic [G6LCCfg.NrHarts-1:0][PAW:0] pend_cnt_q;

    // Pushed FIFOs are contiguous from idx_is_q (compact insertion), so the
    // k-th pushed instruction's PC is instr_data_in[(idx_is_q + k) mod NrFifo]
    // for k < shamt — already in push order.
    logic [NrSlot-1:0][G6LCCfg.VLEN-1:0] push_addr;
    for (genvar k = 0; k < NrSlot; k++) begin : gen_push_addr
      assign push_addr[k] =
          instr_data_in[fifo_idx_t'((idx_is_q + fifo_idx_t'(k)) & IdxMask)].pc;
    end

    // Deliveries per hart this cycle: the consumed prefix is the queue's
    // actual pop — a port handshake without the earlier prefix pops nothing,
    // and every popped position delivers its entry (stale drops no longer
    // exist: acceptance-time epoch filtering owns that contract).
    logic [G6LCCfg.NrHarts-1:0][PopW-1:0] pop_cnt;
    always_comb begin : gen_pend_pop
      pop_cnt = '0;
      for (int unsigned h = 0; h < G6LCCfg.NrHarts; h++) begin
        for (int unsigned p = 0; p < NrIssue; p++) begin
          if (consumed_pos[p]) begin
            for (int unsigned f = 0; f < NrFifo; f++) begin
              if (idx_ds[p][f] && instr_data_out[f].hart == HidW'(h))
                pop_cnt[h] = pop_cnt[h] + PopW'(1);
            end
          end
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : gen_pend_ptrs
      if (!rst_ni) begin
        pend_wr_q <= '0;
        pend_rd_q <= '0;
        pend_cnt_q <= '0;
      end else if (flush_i) begin
        pend_wr_q <= '0;
        pend_rd_q <= '0;
        pend_cnt_q <= '0;
      end else begin
        for (int unsigned h = 0; h < G6LCCfg.NrHarts; h++) begin
          if (|shamt && hart_i == HidW'(h)) begin
            for (int unsigned k = 0; k < NrSlot; k++) begin
              if (k < int'(shamt))
                pend_mem[h][pend_wr_q[h] + PAW'(k)] <= push_addr[k];
            end
            pend_wr_q[h] <= pend_wr_q[h] + PAW'(shamt);
            pend_cnt_q[h] <= pend_cnt_q[h] + (PAW + 1)'(shamt) - (PAW + 1)'(pop_cnt[h]);
          end else begin
            pend_cnt_q[h] <= pend_cnt_q[h] - (PAW + 1)'(pop_cnt[h]);
          end
          pend_rd_q[h] <= pend_rd_q[h] + PAW'(pop_cnt[h]);
        end
      end
    end

    for (genvar h = 0; h < G6LCCfg.NrHarts; h++) begin : gen_pend_out
      assign queue_oldest_valid_o[h] = |pend_cnt_q[h];
      assign queue_oldest_pc_o[h] = pend_mem[h][pend_rd_q[h]];
    end

//pragma translate_off
    // Delivery order is push order per hart: the rank-th same-hart delivery
    // this cycle must read the rank-th pending entry from the head. The
    // !pos_stale guards are now dead (pos_stale is constant 0 — every
    // consumed position is a live fire); kept so the check structure is
    // unchanged if drops ever return through flush_i.
    always @(posedge clk_i) begin : gen_pend_order_check
      if (rst_ni && !flush_i) begin
        for (int unsigned p = 0; p < NrIssue; p++) begin
          int unsigned rank;
          rank = 0;
          for (int unsigned q = 0; q < p; q++) begin
            if (consumed_pos[q] && !pos_stale[q] &&
                fetch_entry_o[q].hart_id == fetch_entry_o[p].hart_id)
              rank++;
          end
          if (consumed_pos[p] && !pos_stale[p]) begin
            assert (fetch_entry_o[p].address ==
                    pend_mem[int'(fetch_entry_o[p].hart_id)]
                            [pend_rd_q[int'(fetch_entry_o[p].hart_id)] + PAW'(rank)])
            else $error("[instr_queue] pending-frontier order broke: port %0d hart %0d pc %h",
                        p, fetch_entry_o[p].hart_id, fetch_entry_o[p].address);
          end
        end
      end
    end
//pragma translate_on
  end else begin : gen_no_pend_frontier
    assign queue_oldest_valid_o = '0;
    assign queue_oldest_pc_o = '0;
  end

  // ----------------------
  // Pointers
  // ----------------------
  if (NrFifo > 1) begin : gen_rotating_pointers
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        idx_ds_q <= {{NrFifo - 1{1'b0}}, 1'b1};  // one-hot
        idx_is_q <= '0;  // binary
        push_seq_q <= '0;
      end else if (flush_i) begin
        idx_ds_q <= {{NrFifo - 1{1'b0}}, 1'b1};
        idx_is_q <= '0;
        push_seq_q <= '0;
      end else begin
        idx_ds_q <= idx_ds_d;
        idx_is_q <= idx_is_d;
        push_seq_q <= push_seq_d;
      end
    end
  end else begin : gen_static_pointers
    assign idx_ds_q = 1'b1;
    assign idx_is_q = '0;
  end

  // pragma translate_off
  replay_address_fifo :
  assert property (@(posedge clk_i) disable iff (!rst_ni) replay_o |-> !i_fifo_address.push_i)
  else $fatal(1, "[instr_queue] Pushing address although replay asserted");

  output_select_onehot :
  assert property (@(posedge clk_i) $onehot0(idx_ds_q))
  else begin
    $error("Output select should be one-hot encoded");
    $stop();
  end

  // Per-head class matches the stored word's own classification. The
  // one-hot reduce is the select. The contract is stored live head
  // metadata, so the check samples at the clock edge (stable values) and
  // only on nonempty heads -- not delta-cycle aliases mid-update.
  always_ff @(posedge clk_i) begin : lane_class_chk
    if (rst_ni && !flush_i) begin
      for (int unsigned f = 0; f < NrFifo; f++) begin
        if (!instr_queue_empty[f]) begin
          assert (lane_ctrl[f] == is_ctrl_instr(instr_data_out[f].instr))
          else $error("[instr_queue] lane_ctrl diverged from is_ctrl_instr");
          assert (lane_cf[f] == (instr_data_out[f].cf != g6lc_core_pkg::NoCF))
          else $error("[instr_queue] lane_cf diverged from cf != NoCF");
        end
      end
    end
  end
  // pragma translate_on
endmodule

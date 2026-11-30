// Modified by: Etienne Cimon (2026) - A139 pipeline-design comments.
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
// Date: 19.04.2017
// Description: Load Store Unit, handles address calculation and memory interface signals


// ------------------
// LSU Control
// ------------------
// The LSU consists of two independent blocks which share a common address translation block.
// One block is the load unit, the other one is the store unit. They will signal their readiness
// with separate signals. If they are not ready the LSU control should keep the last applied signals stable.
// Furthermore it can be the case that another request for one of the two store units arrives in which case
// the LSU control should sample it and store it for later application to the units. It does so, by storing it in a
// two element FIFO. This is necessary as we only know very late in the cycle whether the load/store will succeed (address check,
// TLB hit mainly). So we better unconditionally allow another request to arrive and store this request in case we need to.
module lsu_bypass
  import ariane_pkg::*;
#(
    parameter config_pkg::cva6_cfg_t CVA6Cfg = config_pkg::cva6_cfg_empty,
    parameter type lsu_ctrl_t = logic,
    parameter type bp_resolve_t = logic
) (
    // Subsystem Clock - SUBSYSTEM
    input logic clk_i,
    // Asynchronous reset active low - SUBSYSTEM
    input logic rst_ni,
    // TO_BE_COMPLETED - TO_BE_COMPLETED
    input logic flush_i,
    input logic [CVA6Cfg.NR_SB_ENTRIES-1:0] cancelled_mask_i,
    // Scoreboard issued mask. cancelled_mask_i is transient across the
    // commit-drop boundary; an entry already posted into this queue can
    // outlive that window. Treat loss of scoreboard liveness as the same
    // dead-owner evidence and make the bypass sticky mark cover it.
    input logic [CVA6Cfg.NR_SB_ENTRIES-1:0] sb_live_i,

    // TO_BE_COMPLETED - TO_BE_COMPLETED
    input lsu_ctrl_t lsu_req_i,
    // TO_BE_COMPLETED - TO_BE_COMPLETED
    input logic      lsu_req_valid_i,
    // TO_BE_COMPLETED - TO_BE_COMPLETED
    input logic      pop_ld_i,
    // TO_BE_COMPLETED - TO_BE_COMPLETED
    input logic      pop_st_i,

    // Result from branch unit - EX_STAGE
    input bp_resolve_t resolved_branch_i,

    // TO_BE_COMPLETED - TO_BE_COMPLETED
    output lsu_ctrl_t lsu_ctrl_o,
    // TO_BE_COMPLETED - TO_BE_COMPLETED
    output logic      ready_o
);

  // A139 design proposal; vocabulary: architecture/RTL-PIPELINE-PLANS.md.
  // svt-plan: begin lsu_bypass status=proposal target=10-adjusted-FO4
  // svt-plan: cone posted request, two pop sources and branch/cancel
  // marking share memory/count/pointer update; ready_o currently means empty.
  // svt-plan: reshape separate payload writes from per-entry live/kill
  // metadata; derive count/pointers directly from normalized accepted events.
  // svt-plan: boundary optional held head packet -> load/store destination;
  // include that packet in capacity and preserve the current posting protocol.
  // svt-plan: carry complete lsu_req, TID lifetime and sticky speculative
  // cancellation; a transient cancelled_mask cannot be the only remembered kill.
  // svt-plan: effect removes wide mem_n dependencies from occupancy and
  // exposes only a local validity mux on the common bypass path.
  // svt-plan: cost head storage if staged and possible LSU dispatch delay;
  // simultaneous pop_ld_i/pop_st_i semantics need normalization before retiming.
  // svt-plan: limit do not replace empty-only ready with ordinary FIFO
  // not-full semantics without changing the upstream producer's contract.
  // svt-plan: end
  // Re-pipelining contract (sv-timing A128; 32.3 adjusted FO4 on the
  // Nangate45 board): LSU bypass queue: push / pop next-state.
  // svt-pipe: require-contract
  // svt-pipe: protocol lsu valid=lsu_req_valid_i flush=flush_i
  // svt-pipe: no-cut on=mem_n
  // svt-pipe: cycle lsu q=mem_n d=ready_o hold=lsu_req_valid_i steps=1

  lsu_ctrl_t [1:0] mem_n, mem_q;
  logic read_pointer_n, read_pointer_q;
  logic write_pointer_n, write_pointer_q;
  logic [1:0] status_cnt_n, status_cnt_q;

  logic empty;
  assign empty   = (status_cnt_q == 0);
  assign ready_o = empty;

  always_comb begin
    automatic logic [1:0] status_cnt;
    automatic logic write_pointer;
    automatic logic read_pointer;

    status_cnt = status_cnt_q;
    write_pointer = write_pointer_q;
    read_pointer = read_pointer_q;

    mem_n = mem_q;
    // we've got a valid LSU request
    if (lsu_req_valid_i) begin
      mem_n[write_pointer_q] = lsu_req_i;
      if (lsu_req_i.is_speculative_load && resolved_branch_i.valid &&
          (!CVA6Cfg.OoOEn || !resolved_branch_i.is_mispredict)) begin
        if (resolved_branch_i.is_mispredict) begin
          // missprediction: mark speculative loads as misspredicted
          mem_n[write_pointer_q].is_speculative_load_miss = 1'b1;
        end else begin
          // correct prediction: the load is no longer speculative
          mem_n[write_pointer_q].is_speculative_load = 1'b0;
        end
      end
      write_pointer++;
      status_cnt++;
    end

    if (pop_ld_i) begin
      // invalidate the result
      mem_n[read_pointer_q].valid = 1'b0;
      read_pointer++;
      status_cnt--;
    end

    if (pop_st_i) begin
      // invalidate the result
      mem_n[read_pointer_q].valid = 1'b0;
      read_pointer++;
      status_cnt--;
    end

    if (pop_st_i && pop_ld_i) mem_n = '0;

    // T35: a cancelled STORE (AMOs included, fu == STORE) is marked the same
    // way. The mask names a tid only until the cancelled entry is
    // commit-dropped; a store held here behind a translation (PTW) or a full
    // store buffer outlives that window, and without the sticky mark the
    // store unit pushed it into the speculative queue under a tid whose slot
    // was already free (server1 Linux, cycle 76,935,847) or re-allocated.
    if (CVA6Cfg.OoOEn) begin
      for (int unsigned i = 0; i < 2; i++) begin
        if (mem_n[i].valid && (mem_n[i].fu == LOAD || mem_n[i].fu == STORE) &&
            (cancelled_mask_i[mem_n[i].trans_id] || !sb_live_i[mem_n[i].trans_id]))
          mem_n[i].is_speculative_load_miss = 1'b1;
      end
    end

    if (flush_i) begin
      status_cnt = '0;
      write_pointer = '0;
      read_pointer = '0;
      mem_n = '0;
    end
    // default assignments
    read_pointer_n  = read_pointer;
    write_pointer_n = write_pointer;
    status_cnt_n    = status_cnt;
  end

  // output assignment
  always_comb begin : output_assignments
    if (empty) begin
      lsu_ctrl_o = lsu_req_i;
    end else begin
      lsu_ctrl_o = mem_q[read_pointer_q];
    end
    if (CVA6Cfg.OoOEn && lsu_ctrl_o.valid && (lsu_ctrl_o.fu == LOAD || lsu_ctrl_o.fu == STORE) &&
        (cancelled_mask_i[lsu_ctrl_o.trans_id] || !sb_live_i[lsu_ctrl_o.trans_id]))
      lsu_ctrl_o.is_speculative_load_miss = 1'b1;
  end

  // registers
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (~rst_ni) begin
      mem_q           <= '0;
      status_cnt_q    <= '0;
      write_pointer_q <= '0;
      read_pointer_q  <= '0;
    end else begin
      mem_q           <= mem_n;
      status_cnt_q    <= status_cnt_n;
      write_pointer_q <= write_pointer_n;
      read_pointer_q  <= read_pointer_n;
    end
  end
endmodule

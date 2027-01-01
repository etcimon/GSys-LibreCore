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
// Author: Michael Schaffner <schaffner@iis.ee.ethz.ch>, ETH Zurich
// Date: 13.09.2018
// Description: DCache controller for read port


module wt_dcache_ctrl
  import g6lc_core_pkg::*;
  import wt_cache_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    // hyp8: DcacheHitExtra readout staging (accepted rank-5 cut) — the
    // FSM gains READ_WAIT/READ_V so the verdict runs on the pipelined
    // response (+2 registered under ==2, +1 combinational-on-T1 under ==1).
    parameter g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = g6lc_hyp_pkg::Hyp8,
    parameter DCACHE_CL_IDX_WIDTH = 0,
    parameter type dcache_req_i_t = logic,
    parameter type dcache_req_o_t = logic,
    parameter logic [G6LCCfg.MEM_TID_WIDTH-1:0] RdTxId = 1
) (
    input logic clk_i,  // Clock
    input logic rst_ni,  // Asynchronous reset active low
    input logic cache_en_i,
    // core request ports
    input dcache_req_i_t req_port_i,
    output dcache_req_o_t req_port_o,
    // interface to miss handler
    output logic miss_req_o,
    input logic miss_ack_i,
    output logic miss_we_o,  // unused (set to 0)
    output logic [G6LCCfg.XLEN-1:0] miss_wdata_o,  // unused (set to 0)
    output logic [G6LCCfg.DCACHE_USER_WIDTH-1:0] miss_wuser_o,  // unused (set to 0)
    output logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] miss_vld_bits_o,  // valid bits at the missed index
    output logic [G6LCCfg.PLEN-1:0] miss_paddr_o,
    output logic miss_nc_o,  // request to I/O space
    output logic [2:0] miss_size_o,  // 00: 1byte, 01: 2byte, 10: 4byte, 11: 8byte, 111: cacheline
    output logic [G6LCCfg.MEM_TID_WIDTH-1:0] miss_id_o,  // set to constant ID
    output logic [2:0] miss_prot_o,  // Storamic C1 access-origin AXI prot
    input logic miss_replay_i,  // request collided with pending miss - have to replay the request
    input  logic                            miss_rtrn_vld_i, // signals that the miss has been served, asserted in the same cycle as when the data returns from memory
    // used to detect readout mux collisions
    input logic wr_cl_vld_i,
    // cache memory interface
    output logic [G6LCCfg.DCACHE_TAG_WIDTH-1:0] rd_tag_o,  // tag in - comes one cycle later
    output logic [DCACHE_CL_IDX_WIDTH-1:0] rd_idx_o,
    output logic [G6LCCfg.DCACHE_OFFSET_WIDTH-1:0] rd_off_o,
    output logic rd_req_o,  // read the word at offset off_i[:3] in all ways
    output logic rd_tag_only_o,  // set to zero here
    input logic rd_ack_i,
    input logic [G6LCCfg.XLEN-1:0] rd_data_i,
    input logic [G6LCCfg.DCACHE_USER_WIDTH-1:0] rd_user_i,
    input logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] rd_vld_bits_i,
    input logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] rd_hit_oh_i,
    // Write-buffer/fixup holds the full XLEN word (see wt_dcache_mem).
    input logic wbuffer_fwd_hit_i,
    // debug: controller FSM state for hang dumps (sim observability only)
    output logic [3:0] dbg_st_o
);

  // controller FSM
  typedef enum logic [3:0] {
    IDLE,
    READ,
    READ_WAIT,   // hyp8: mem T1/T2 staging in flight
    READ_V,      // hyp8: verdict on the +2 registered response
    MISS_REQ,
    MISS_WAIT,
    MISS_RTRN_W,   // hyp8 DcacheHitExtra==2: refill word in mem T1/T2 pipe
    MISS_RTRN_V,   // hyp8 DcacheHitExtra==2: emit response on rd_data_q
    KILL_MISS,
    KILL_MISS_ACK,
    REPLAY_REQ,
    REPLAY_READ
  } state_e;
  state_e state_d, state_q;
  assign dbg_st_o = state_q;

  logic [G6LCCfg.DCACHE_TAG_WIDTH-1:0] address_tag_d, address_tag_q;
  logic [DCACHE_CL_IDX_WIDTH-1:0] address_idx_d, address_idx_q;
  logic [G6LCCfg.DCACHE_OFFSET_WIDTH-1:0] address_off_d, address_off_q;
  logic [G6LCCfg.DcacheIdWidth-1:0] id_d, id_q;
  logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] vld_data_d, vld_data_q;
  logic save_tag, rd_req_d, rd_req_q, rd_ack_d, rd_ack_q;
  logic [1:0] data_size_d, data_size_q;
  if (G6LCCfg.StoramicCheckpointEn) begin : gen_ctrl_prot
    logic [2:0] prot_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) prot_q <= '0;
      else if (req_port_o.data_gnt) prot_q <= req_port_i.data_prot;
    end
    assign miss_prot_o = config_pkg::is_inside_cacheable_regions(
        G6LCCfg, {{{64 - G6LCCfg.PLEN} {1'b0}}, miss_paddr_o}) ? 3'b000 : prot_q;
  end else begin : gen_no_ctrl_prot
    assign miss_prot_o = '0;
  end
  // hyp8: verdict-window bookkeeping for the +2 readout. wr_cl_seen_q is
  // sticky across the lookup window so a refill landing in any T stage
  // still forces the same REPLAY_REQ re-lookup the single-cycle version
  // forced for its own lookup cycle; rd_ok_q records that the lookup's
  // array read was accepted (the emit's !rd_ack_q replay criterion).
  logic wr_cl_seen_d, wr_cl_seen_q;
  logic rd_ok_d, rd_ok_q;

  ///////////////////////////////////////////////////////
  // misc
  ///////////////////////////////////////////////////////

  // map address to tag/idx/offset and save
  

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=wt_dcache_ctrl  region=4076  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: address_idx_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to address_idx_q
// order expect: address_off_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to address_off_q
// order expect: address_tag_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to address_tag_q
// order expect: data_size_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to data_size_q
// order expect: id_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to id_q
// order expect: rd_ack_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to rd_ack_q
// order expect: rd_req_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to rd_req_q
// order expect: state_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to state_q
// order expect: vld_data_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to vld_data_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     address_idx_q <= …; // sv-timing: cycle 1/1 on clk_i
//     address_off_q <= …; // sv-timing: cycle 1/1 on clk_i
//     address_tag_q <= …; // sv-timing: cycle 1/1 on clk_i
//     data_size_q <= …; // sv-timing: cycle 1/1 on clk_i
//     id_q <= …; // sv-timing: cycle 1/1 on clk_i
//     rd_ack_q <= …; // sv-timing: cycle 1/1 on clk_i
//     rd_req_q <= …; // sv-timing: cycle 1/1 on clk_i
//     state_q <= …; // sv-timing: cycle 1/1 on clk_i
//     vld_data_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node14207 c=3.50 slack=0.00 */
//     /* node14208 c=3.50 slack=0.00 */
//     /* node14209 c=3.50 slack=0.00 */
//     /* node14210 c=3.50 slack=0.00 */
//     /* node14211 c=3.50 slack=0.00 */
//     /* node14212 c=3.50 slack=0.00 */
//     /* node14213 c=3.50 slack=0.00 */
//     /* node14214 c=3.50 slack=0.00 */
//     /* node14215 c=3.50 slack=0.00 */
//     /* node14216 c=3.50 slack=0.00 */
//     /* node14217 c=3.50 slack=0.00 */
//     /* node14218 c=3.50 slack=0.00 */
//     /* node14219 c=3.50 slack=0.00 */
//     /* node14220 c=3.50 slack=0.00 */
//     /* node14221 c=3.50 slack=0.00 */
//     /* node14222 c=3.50 slack=0.00 */
//     /* node14223 c=3.50 slack=0.00 */
//     /* node14224 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
  // hyp8 DcacheHitExtra >= 1: the staged READ_WAIT/READ_V verdict (==1
  // reaches READ_V straight from READ). Valid bits at the missed index
  // arrive with the verdict, not with rd_req_q. The single-cycle READ arm
  // (DcacheHitExtra==0) stays in gen_fsm_hit0 and captures them at the
  // SRAM-rdata cycle via rd_req_q, exactly as the reference upstream
  // controller does.
  localparam bit DCACHE_HIT0 = (HypCfg.DcacheHitExtra == 0);
  if (!(HypCfg.DcacheHitExtra inside {0, 1, 2})) begin : gen_bad_hit_extra
    $error("wt_dcache_ctrl: HypCfg.DcacheHitExtra must be 0, 1 or 2");
  end
  assign vld_data_d = DCACHE_HIT0 ? ((rd_req_q) ? rd_vld_bits_i : vld_data_q)
                                  : ((state_q == READ_V) ? rd_vld_bits_i
                                                         : vld_data_q);
  assign save_tag = (state_q == READ) && !req_port_i.kill_req && req_port_i.tag_valid;
  for (genvar gt = 0; gt < (G6LCCfg.DCACHE_TAG_WIDTH + 7) / 8; gt++) begin : gen_tag_d
    localparam int unsigned LO = gt * 8;
    localparam int unsigned HI = ((LO + 7) < G6LCCfg.DCACHE_TAG_WIDTH) ? (LO + 7) : (G6LCCfg.DCACHE_TAG_WIDTH - 1);
    logic st_b;
    assign st_b = save_tag;
    assign address_tag_d[HI:LO] = st_b ? req_port_i.address_tag[HI:LO] : address_tag_q[HI:LO];
  end
  assign address_idx_d = (req_port_o.data_gnt) ? req_port_i.address_index[G6LCCfg.DCACHE_INDEX_WIDTH-1:G6LCCfg.DCACHE_OFFSET_WIDTH] : address_idx_q;
  assign address_off_d = (req_port_o.data_gnt) ? req_port_i.address_index[G6LCCfg.DCACHE_OFFSET_WIDTH-1:0]                  : address_off_q;
  assign id_d = (req_port_o.data_gnt) ? req_port_i.data_id : id_q;
  assign data_size_d = (req_port_o.data_gnt) ? req_port_i.data_size : data_size_q;
  assign rd_tag_o = address_tag_d;
  assign rd_idx_o = address_idx_d;
  assign rd_off_o = address_off_d;

  assign req_port_o.data_rdata = rd_data_i;

  assign req_port_o.data_ruser = rd_user_i;
  assign req_port_o.data_rid = id_q;

  // to miss unit
  assign miss_vld_bits_o = vld_data_q;
  assign miss_paddr_o = {address_tag_q, address_idx_q, address_off_q};
  assign miss_size_o = (miss_nc_o) ? {1'b0, data_size_q} : 3'b111;

  // noncacheable if request goes to I/O space, or if cache is disabled
  assign miss_nc_o = (~cache_en_i) | (~config_pkg::is_inside_cacheable_regions(
      G6LCCfg,
      {{{64-G6LCCfg.DCACHE_TAG_WIDTH-G6LCCfg.DCACHE_INDEX_WIDTH}{1'b0}}, address_tag_q, {G6LCCfg.DCACHE_INDEX_WIDTH{1'b0}}}
  ));


  assign miss_we_o = '0;
  assign miss_wdata_o = '0;
  assign miss_wuser_o = '0;
  assign miss_id_o = RdTxId;
  assign rd_req_d = rd_req_o;
  assign rd_ack_d = rd_ack_i;
  assign rd_tag_only_o = '0;

  ///////////////////////////////////////////////////////
  // main control logic
  ///////////////////////////////////////////////////////

  // DCACHE_HIT0 folds the generate at elaboration: the single-cycle READ
  // FSM is elaborated only for DcacheHitExtra==0, the staged-verdict FSM
  // only for ==2 -- neither arm is timed beside the other.
  if (DCACHE_HIT0) begin : gen_fsm_hit0
    // Reference arm (core/cache_subsystem/wt_dcache_ctrl.sv): the
    // single-cycle verdict — READ speculatively re-issues the read and
    // resolves hit/miss/replay on the current-cycle rd_* inputs.
    // r54: shared READ/REPLAY_READ arm predicates hoisted to wires —
    // same cone, single evaluation instead of per-use recompute.
    logic rd_hit_fwd, req_rd_ack, tagv_seen, replay_cond;
    assign rd_hit_fwd  = (|rd_hit_oh_i) || wbuffer_fwd_hit_i;
    assign req_rd_ack  = rd_ack_i && req_port_i.data_req;
    assign tagv_seen   = req_port_i.tag_valid | (state_q == REPLAY_READ);
    assign replay_cond = wr_cl_vld_i || !rd_ack_q;

    always_comb begin : p_fsm
      // default assignment
      state_d                = state_q;
      rd_req_o               = 1'b0;
      miss_req_o             = 1'b0;
      req_port_o.data_rvalid = 1'b0;
      req_port_o.data_gnt    = 1'b0;
      // the +2 bookkeeping flops are unused by this arm
      wr_cl_seen_d           = wr_cl_seen_q;
      rd_ok_d                = rd_ok_q;

      // interfaces
      unique case (state_q)
        //////////////////////////////////
        // wait for an incoming request
        IDLE: begin
          if (req_port_i.data_req) begin
            rd_req_o = 1'b1;
            // if read ack then ack the `req_port_o`, and goto `READ` state
            if (rd_ack_i) begin
              state_d = READ;
              req_port_o.data_gnt = 1'b1;
            end
          end
        end
        //////////////////////////////////
        // check whether we have a hit
        // in case the cache is disabled,
        // or in case the address is NC, we
        // reuse the miss mechanism to handle
        // the request
        READ, REPLAY_READ: begin
          // Only request the shared read port when a back-to-back demand load
          // is actually waiting; otherwise yield to PTW / wbuffer tag checks.
`ifdef G6LC_MUT_DCCTRL_IDLE_RD_STEAL
          rd_req_o = 1'b1;
`else
          rd_req_o = req_port_i.data_req;
`endif

          // kill -> go back to IDLE
          if (req_port_i.kill_req) begin
            state_d = IDLE;
            req_port_o.data_rvalid = 1'b1;
          end else if (tagv_seen) begin
            if (replay_cond) begin
              state_d = REPLAY_REQ;
              // we've got a hit
            end else if (rd_hit_fwd && cache_en_i) begin
              state_d = req_rd_ack ? READ : IDLE;
              req_port_o.data_rvalid = 1'b1;
              // we can handle another request
              req_port_o.data_gnt = req_rd_ack;
              // we've got a miss
            end else begin
              state_d = MISS_REQ;
            end
          end
        end
        //////////////////////////////////
        // issue request
        MISS_REQ: begin
          miss_req_o = 1'b1;

          if (req_port_i.kill_req) begin
            req_port_o.data_rvalid = 1'b1;
            if (miss_ack_i) begin
              state_d = KILL_MISS;
            end else begin
              state_d = KILL_MISS_ACK;
            end
          end else if (miss_replay_i) begin
            state_d = REPLAY_REQ;
          end else if (miss_ack_i) begin
            state_d = MISS_WAIT;
          end
        end
        //////////////////////////////////
        // wait until the memory transaction
        // returns.
        MISS_WAIT: begin
          if (req_port_i.kill_req) begin
            req_port_o.data_rvalid = 1'b1;
            if (miss_rtrn_vld_i) begin
              state_d = IDLE;
            end else begin
              state_d = KILL_MISS;
            end
          end else if (miss_rtrn_vld_i) begin
            state_d = IDLE;
            req_port_o.data_rvalid = 1'b1;
          end
        end
        //////////////////////////////////
        // replay read request
        REPLAY_REQ: begin
          rd_req_o = 1'b1;
          if (req_port_i.kill_req) begin
            req_port_o.data_rvalid = 1'b1;
            state_d = IDLE;
          end else if (rd_ack_i) begin
            state_d = REPLAY_READ;
          end
        end
        //////////////////////////////////
        KILL_MISS_ACK: begin
          miss_req_o = 1'b1;
          // in this case the miss handler did not issue
          // a transaction and we can safely go to idle
          if (miss_replay_i) begin
            state_d = IDLE;
          end else if (miss_ack_i) begin
            state_d = KILL_MISS;
          end
        end
        //////////////////////////////////
        // killed miss,
        // wait until miss unit responds and
        // go back to idle
        KILL_MISS: begin
          if (miss_rtrn_vld_i) begin
            state_d = IDLE;
          end
        end
        default: begin
          // we should never get here
          state_d = IDLE;
        end
      endcase  // state_q
    end
  end else begin : gen_fsm_hitp
    // r42-T item 16 classify: the item's transform — tag-compare verdict
    // staged through the mem pipe, miss/replay bookkeeping precomputed and
    // consumed as bits — is already realized here. rd_hit_oh_i and
    // wbuffer_fwd_hit_i arrive on the registered (==2, grant+3) or
    // combinational-on-T1 (==1, grant+2) mem response; mshr_rdrd_collision_q
    // in wt_dcache_missunit is the T1-registered collide bit consumed as
    // miss_replay_i in MISS_REQ; rv_sel is the narrow 2-bit preselect
    // (kill → replay → hit → miss). ==1 skips READ_WAIT and collapses the
    // MISS_RTRN_W/V refill pair to the single MISS_RTRN_V cycle. No rewrite
    // needed; the residual state_d depth is the enum-case floor itself.
    // 8-way hyp8 set. A reduction of the struct-width port does not fold.
    logic hit_any;
    logic [1:0] rv_sel;
    assign hit_any = |rd_hit_oh_i[7:0];
    // READ_V priority, narrow, so the state case is a unique mux rather than
    // a compound-guard chain: kill, replay, hit, else miss.
    always_comb begin
      if (req_port_i.kill_req) rv_sel = 2'd0;
      else if (wr_cl_seen_q || !rd_ok_q) rv_sel = 2'd1;
      else if ((hit_any || wbuffer_fwd_hit_i) && cache_en_i) rv_sel = 2'd2;
      else rv_sel = 2'd3;
    end

    // r54: shared READ/REPLAY_READ arm predicates hoisted to wires —
    // same cone, single evaluation instead of per-use recompute.
    logic rd_hit_fwd, req_rd_ack, tagv_seen, replay_cond;
    assign rd_hit_fwd  = (|rd_hit_oh_i) || wbuffer_fwd_hit_i;
    assign req_rd_ack  = rd_ack_i && req_port_i.data_req;
    assign tagv_seen   = req_port_i.tag_valid | (state_q == REPLAY_READ);
    assign replay_cond = wr_cl_vld_i || !rd_ack_q;

    // Offers precede arbitration. Keep the grant/replay inputs of p_fsm
    // out of the request decode so they cannot create a scheduling cycle.
    always_comb begin : p_offer
      rd_req_o = 1'b0;
      miss_req_o = 1'b0;
      unique case (state_q)
        IDLE: if (req_port_i.data_req) rd_req_o = 1'b1;
        READ_V:
`ifdef G6LC_MUT_DCCTRL_IDLE_RD_STEAL
          rd_req_o = 1'b1;
`else
          rd_req_o = req_port_i.data_req;
`endif
        MISS_RTRN_V: rd_req_o = req_port_i.data_req;
        REPLAY_REQ: rd_req_o = 1'b1;
        MISS_REQ, KILL_MISS_ACK: miss_req_o = 1'b1;
        default: ;
      endcase
    end

    always_comb begin : p_fsm
      // default assignment
      state_d                = state_q;
      req_port_o.data_rvalid = 1'b0;
      req_port_o.data_gnt    = 1'b0;
      wr_cl_seen_d           = wr_cl_seen_q;
      rd_ok_d                = rd_ok_q;

      // hyp8: the +2 lookup window opens on an accepted request and closes
      // at the verdict; a refill anywhere in the window replays the lookup.
      if (req_port_o.data_gnt || req_port_i.kill_req) begin
      wr_cl_seen_d = 1'b0;
    end else if (wr_cl_vld_i && (state_q inside {READ, READ_WAIT, REPLAY_READ})) begin
      wr_cl_seen_d = 1'b1;
    end

    // interfaces
    unique case (state_q)
      //////////////////////////////////
      // wait for an incoming request
      IDLE: begin
        if (req_port_i.data_req) begin
          // if read ack then ack the `req_port_o`, and goto `READ` state
          if (rd_ack_i) begin
            state_d = READ;
            req_port_o.data_gnt = 1'b1;
          end
        end
      end
      //////////////////////////////////
      // check whether we have a hit
      // in case the cache is disabled,
      // or in case the address is NC, we
      // reuse the miss mechanism to handle
      // the request
      READ, REPLAY_READ: begin
        // hyp8 DcacheHitExtra >= 1: the tag-presenting state only records
        // the lookup and steps toward the verdict; ==2 inserts READ_WAIT to
        // cover the two-stage mem response, ==1 goes straight to READ_V for
        // the single-stage combinational response. The single-cycle
        // re-issue arm lives in gen_fsm_hit0 (DcacheHitExtra == 0).
        if (req_port_i.kill_req) begin
          state_d = IDLE;
          req_port_o.data_rvalid = 1'b1;
        end else if (req_port_i.tag_valid | state_q == REPLAY_READ) begin
          rd_ok_d  = rd_ack_q;
          state_d  = (HypCfg.DcacheHitExtra == 1) ? READ_V : READ_WAIT;
        end
      end
      //////////////////////////////////
      // hyp8: one wait state (==2 only; ==1 reaches READ_V directly from
      // READ) — the mem T1 (tag compare) register captures during READ; this
      // cycle covers T2 (way/data merge).
      READ_WAIT: begin
        if (req_port_i.kill_req) begin
          state_d = IDLE;
          req_port_o.data_rvalid = 1'b1;
        end else begin
          state_d = READ_V;
        end
      end
      //////////////////////////////////
      // hyp8: verdict on the pipelined response — rd_hit_oh_i, rd_data_i,
      // wbuffer_fwd_hit_i arrive registered at grant+3 under ==2 and
      // combinationally on the T1 capture at grant+2 under ==1. Hit/miss/
      // replay criteria identical to the single-cycle READ evaluation.
      READ_V: begin
        unique case (rv_sel)
          2'd0: begin
            state_d = IDLE;
            req_port_o.data_rvalid = 1'b1;
          end
          2'd1: state_d = REPLAY_REQ;
          2'd2: begin
            state_d = IDLE;
            req_port_o.data_rvalid = 1'b1;
            if (rd_ack_i && req_port_i.data_req) begin
              state_d = READ;
              req_port_o.data_gnt = 1'b1;
            end
          end
          default: state_d = MISS_REQ;
        endcase
      end
      //////////////////////////////////
      // issue request
      MISS_REQ: begin
        if (req_port_i.kill_req) begin
          req_port_o.data_rvalid = 1'b1;
          if (miss_ack_i) begin
            state_d = KILL_MISS;
          end else begin
            state_d = KILL_MISS_ACK;
          end
        end else if (miss_replay_i) begin
          state_d = REPLAY_REQ;
        end else if (miss_ack_i) begin
          state_d = MISS_WAIT;
        end
      end
      //////////////////////////////////
      // wait until the memory transaction
      // returns.
      MISS_WAIT: begin
        if (req_port_i.kill_req) begin
          req_port_o.data_rvalid = 1'b1;
          if (miss_rtrn_vld_i) begin
            state_d = IDLE;
          end else begin
            state_d = KILL_MISS;
          end
        end else if (miss_rtrn_vld_i) begin
          if (HypCfg.DcacheHitExtra == 0) begin
            state_d = IDLE;
            req_port_o.data_rvalid = 1'b1;
          end else begin
            // hyp8 DcacheHitExtra>=1: the refill word rides the mem staging
            // (refill_vld_q/refill_word_q -> rd_data_c, then rd_data_q only
            // under ==2), so it reaches rd_data_i DcacheHitExtra cycles after
            // the miss_rtrn_vld_i edge. Emitting rvalid here would sample the
            // stale verdict-path data instead of the refill. ==1 collapses
            // the two staging states to the single MISS_RTRN_V cycle.
            state_d = (HypCfg.DcacheHitExtra == 1) ? MISS_RTRN_V : MISS_RTRN_W;
          end
        end
      end
      //////////////////////////////////
      // hyp8 DcacheHitExtra==2 only: first staging cycle after the refill
      // write; refill_vld_q presents the word on rd_data_c this cycle. ==1
      // reaches MISS_RTRN_V directly from MISS_WAIT (single-stage refill).
      MISS_RTRN_W: begin
        if (req_port_i.kill_req) begin
          state_d = IDLE;
          req_port_o.data_rvalid = 1'b1;
        end else begin
          state_d = MISS_RTRN_V;
        end
      end
      //////////////////////////////////
      // hyp8 DcacheHitExtra>=1: final staging cycle; rd_data_i now holds the
      // refill word (byte-merged with the wbuffer snapshot) — on the ==2
      // registered rd_data_q, on the ==1 combinational rd_data_c. ==1 enters
      // here straight from MISS_WAIT.
      MISS_RTRN_V: begin
        state_d = IDLE;
        req_port_o.data_rvalid = 1'b1;
        if (rd_ack_i && req_port_i.data_req) begin
          state_d = READ;
          req_port_o.data_gnt = 1'b1;
        end
      end
      //////////////////////////////////
      // replay read request
      REPLAY_REQ: begin
        if (req_port_i.kill_req) begin
          req_port_o.data_rvalid = 1'b1;
          state_d = IDLE;
        end else if (rd_ack_i) begin
          state_d = REPLAY_READ;
          // hyp8: the replayed lookup opens its own clean window
          wr_cl_seen_d = 1'b0;
        end
      end
      //////////////////////////////////
      KILL_MISS_ACK: begin
        // in this case the miss handler did not issue
        // a transaction and we can safely go to idle
        if (miss_replay_i) begin
          state_d = IDLE;
        end else if (miss_ack_i) begin
          state_d = KILL_MISS;
        end
      end
      //////////////////////////////////
      // killed miss,
      // wait until miss unit responds and
      // go back to idle
      KILL_MISS: begin
        if (miss_rtrn_vld_i) begin
          state_d = IDLE;
        end
      end
      default: begin
        // we should never get here
        state_d = IDLE;
      end
    endcase  // state_q
    end
  end

  // debug: log every miss-return pulse and whether the FSM consumed it.
  // A pulse landing outside {MISS_WAIT,KILL_MISS} is permanently lost -> hang.
  // Also name the pending miss (paddr/id) and flag a MISS_WAIT that never
  // sees its return — the return was lost upstream (missunit/adapter).
`ifdef G6LC_SIM_VERBOSE
  logic [15:0] mwait_c;
  always_ff @(posedge clk_i or negedge rst_ni) begin : dbg_rtrn
    if (!rst_ni) mwait_c <= '0;
    else if (state_q == MISS_WAIT) mwait_c <= mwait_c + 16'd1;
    else mwait_c <= '0;
    if (miss_rtrn_vld_i)
      $display("[rtrn] t=%0t st=%0d consumed=%b paddr=%h id=%0d",
               $time, int'(state_q),
               (state_q == MISS_WAIT) || (state_q == KILL_MISS),
               miss_paddr_o, id_q);
    if (state_q == MISS_WAIT && mwait_c == 16'h7fff)
      $display("[mwstall] t=%0t paddr=%h id=%0d rstl=%0d",
               $time, miss_paddr_o, id_q, mwait_c);
    else if (state_q == MISS_WAIT && (mwait_c & 16'hffff) == 16'hffff)
      $display("[mwstall+] t=%0t paddr=%h id=%0d n=%0d",
               $time, miss_paddr_o, id_q, mwait_c);
  end
`endif

  ///////////////////////////////////////////////////////
  // ff's
  ///////////////////////////////////////////////////////

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_regs
    if (!rst_ni) begin
      state_q       <= IDLE;
      address_tag_q <= '0;
      address_idx_q <= '0;
      address_off_q <= '0;
      id_q          <= '0;
      vld_data_q    <= '0;
      data_size_q   <= '0;
      rd_req_q      <= '0;
      rd_ack_q      <= '0;
      wr_cl_seen_q  <= 1'b0;
      rd_ok_q       <= 1'b0;
    end else begin
      state_q       <= state_d;
      address_tag_q <= address_tag_d;
      address_idx_q <= address_idx_d;
      address_off_q <= address_off_d;
      id_q          <= id_d;
      vld_data_q    <= vld_data_d;
      data_size_q   <= data_size_d;
      rd_req_q      <= rd_req_d;
      rd_ack_q      <= rd_ack_d;
      wr_cl_seen_q  <= wr_cl_seen_d;
      rd_ok_q       <= rd_ok_d;
    end
  end

  ///////////////////////////////////////////////////////
  // assertions
  ///////////////////////////////////////////////////////

  //pragma translate_off
`ifdef G6LC_HYP8_DCTRL_TRACE
  // Leaf debug: one line whenever the read-ctrl FSM moves or the port
  // handshake wiggles. Compiled only for HYP8_LEAF=dcache runs.
  int dtr_c = 0;
  always_ff @(posedge clk_i) begin : p_dtrace
    dtr_c <= dtr_c + 1;
    if (rst_ni && (state_d != state_q || req_port_i.data_req ||
                   req_port_i.tag_valid || req_port_o.data_rvalid))
      $display("  [rdc] c=%0d st=%0d->%0d req=%b gnt=%b tv=%b rvld=%b rdreq=%b rdack=%b rdackq=%b wrclv=%b mreq=%b mack=%b mrpl=%b mrtrn=%b hit=%b fwd=%b",
               dtr_c, state_q, state_d, req_port_i.data_req,
               req_port_o.data_gnt, req_port_i.tag_valid,
               req_port_o.data_rvalid, rd_req_o, rd_ack_i, rd_ack_q,
               wr_cl_vld_i, miss_req_o, miss_ack_i, miss_replay_i,
               miss_rtrn_vld_i, |rd_hit_oh_i, wbuffer_fwd_hit_i);
  end
`endif
`ifndef VERILATOR

  hot1 :
  assert property (@(posedge clk_i) disable iff (!rst_ni) (!rd_ack_i) |=> cache_en_i |-> $onehot0(
      rd_hit_oh_i
  ))
  else $fatal(1, "[l1 dcache ctrl] rd_hit_oh_i signal must be hot1");

  initial begin
    // assert wrong parameterizations
    assert (G6LCCfg.DCACHE_INDEX_WIDTH <= 12)
    else
      $fatal(1, "[l1 dcache ctrl] cache index width can be maximum 12bit since VM uses 4kB pages");
  end
`endif
  //pragma translate_on

  // G6LC-DBG dcache-source probe: one line per load-port response recording
  // WHERE the returned word came from, so the impossible-read forensics can
  // split stale-line-refill vs wbuffer/fixup-forward vs SRAM-hit delivery.
  //   S <time> <rid> <paddr> <state> <rdata> <srcflags>
  // srcflags = {wbuffer_fwd_hit_i, |rd_hit_oh_i, miss_rtrn_vld_i}.
`ifdef VERILATOR
  integer dcp_fd;
  // Opt-in like the other G6LC-DBG probes (see load_unit.sv): +G6LC_DBG_PROBES
  // or +G6LC_DBG_DC, else dcprobe_rvfi.txt is not opened (~4.2 GB/run).
  // ($fopen is a system task, not a ternary operand -- gate procedurally.)
  initial begin
    if ($test$plusargs("G6LC_DBG_PROBES") || $test$plusargs("G6LC_DBG_DC"))
      dcp_fd = $fopen("dcprobe_rvfi.txt", "w");
    else
      dcp_fd = -1;
  end
  always_ff @(posedge clk_i) begin : dcp_dump
    if (dcp_fd != -1 && req_port_o.data_rvalid) begin
      $fdisplay(dcp_fd, "S %0d %h %h %h %h %b", $time, id_q,
                {address_tag_q, address_idx_q, address_off_q},
                state_q, req_port_o.data_rdata,
                {wbuffer_fwd_hit_i, (|rd_hit_oh_i), miss_rtrn_vld_i});
    end
  end
`endif

endmodule  // wt_dcache_ctrl

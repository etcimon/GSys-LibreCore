// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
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
// File:   cache_ctrl.svh
// Author: Florian Zaruba <zarubaf@ethz.ch>
// Modified by: Etienne Cimon
// Date:   14.10.2017
//
// Copyright (C) 2017 ETH Zurich, University of Bologna
// All rights reserved.
//
// Description: Cache controller


module cache_ctrl
  import g6lc_core_pkg::*;
  import std_cache_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter type cache_line_t = logic,
    parameter type cl_be_t = logic,
    parameter type dcache_req_i_t = logic,
    parameter type dcache_req_o_t = logic
) (
    input logic clk_i,  // Clock
    input logic rst_ni,  // Asynchronous reset active low
    input logic flush_i,
    input logic bypass_i,  // enable cache
    output logic busy_o,
    // Core request ports
    input dcache_req_i_t req_port_i,
    output dcache_req_o_t req_port_o,
    // SRAM interface
    output logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] req_o,  // req is valid
    output logic [G6LCCfg.DCACHE_INDEX_WIDTH-1:0] addr_o,  // address into cache array
    input logic gnt_i,
    output cache_line_t data_o,
    output cl_be_t be_o,
    output logic [G6LCCfg.DCACHE_TAG_WIDTH-1:0] tag_o,  //valid one cycle later
    input cache_line_t [G6LCCfg.DCACHE_SET_ASSOC-1:0] data_i,
    output logic we_o,
    input logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] hit_way_i,
    // Miss handling
    output miss_req_t miss_req_o,
    // return
    input logic miss_gnt_i,
    input  logic                                 active_serving_i, // the miss unit is currently active for this unit, serving the miss
    input logic [63:0] critical_word_i,
    input logic critical_word_valid_i,
    // bypass ports
    input logic bypass_gnt_i,
    input logic bypass_valid_i,
    input logic [63:0] bypass_data_i,
    // check MSHR for aliasing
    output logic [55:0] mshr_addr_o,
    input logic mshr_addr_matches_i,
    input logic mshr_index_matches_i
);

  enum logic [3:0] {
    IDLE,               // 0
    WAIT_TAG,           // 1
    WAIT_TAG_BYPASSED,  // 2
    WAIT_GNT,           // 3
    WAIT_GNT_SAVED,     // 4
    STORE_REQ,          // 5
    WAIT_REFILL_VALID,  // 6
    WAIT_REFILL_GNT,    // 7
    WAIT_TAG_SAVED,     // 8
    WAIT_MSHR,          // 9
    WAIT_CRITICAL_WORD  // 10
  }
      state_d, state_q;

  typedef struct packed {
    logic [G6LCCfg.DCACHE_INDEX_WIDTH-1:0] index;
    logic [G6LCCfg.DCACHE_TAG_WIDTH-1:0]   tag;
    logic [G6LCCfg.DcacheIdWidth-1:0]      id;
    logic [(G6LCCfg.XLEN/8)-1:0]           be;
    logic [1:0]                            size;
    logic                                  we;
    logic [G6LCCfg.XLEN-1:0]               wdata;
    logic                                  bypass;
    logic                                  killed;
  } mem_req_t;

  logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] hit_way_d, hit_way_q;

  mem_req_t mem_req_d, mem_req_q;

  assign busy_o = (state_q != IDLE);
  assign tag_o  = mem_req_d.tag;

  localparam int unsigned EFF_XLEN   = (G6LCCfg.XLEN > 0) ? G6LCCfg.XLEN : 64;
  localparam int unsigned XLEN_BYTES = EFF_XLEN / 8;
  localparam int unsigned CL_WORDS   = (G6LCCfg.DCACHE_LINE_WIDTH >= EFF_XLEN) ? (G6LCCfg.DCACHE_LINE_WIDTH / EFF_XLEN) : 1;
  localparam int unsigned AXI_WORDS  = (G6LCCfg.AxiDataWidth >= EFF_XLEN) ? (G6LCCfg.AxiDataWidth / EFF_XLEN) : 1;
  localparam int unsigned CL_WIDX_W  = (CL_WORDS > 1) ? $clog2(CL_WORDS) : 1;
  localparam int unsigned AXI_WIDX_W = (AXI_WORDS > 1) ? $clog2(AXI_WORDS) : 1;
  localparam int unsigned CL_OFF_HI  = (CL_WORDS > 1) ? (G6LCCfg.DCACHE_OFFSET_WIDTH - 1) : $clog2(XLEN_BYTES);
  localparam int unsigned AXI_OFF_HI = (AXI_WORDS > 1) ? ($clog2(G6LCCfg.AxiDataWidth / 8) - 1) : $clog2(XLEN_BYTES);

  wire [CL_WIDX_W-1:0] cl_widx =
      (CL_WORDS > 1) ? mem_req_q.index[CL_OFF_HI:$clog2(XLEN_BYTES)] : '0;
  wire [AXI_WIDX_W-1:0] axi_widx =
      (AXI_WORDS > 1) ? mem_req_q.index[AXI_OFF_HI:$clog2(XLEN_BYTES)] : '0;

  logic [G6LCCfg.DCACHE_LINE_WIDTH-1:0] cl_i;
  for (genvar gb = 0; gb < G6LCCfg.DCACHE_LINE_WIDTH; gb++) begin : gen_way_or
    logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] way_bits;
    for (genvar gw = 0; gw < G6LCCfg.DCACHE_SET_ASSOC; gw++) begin : gen_w
      assign way_bits[gw] = hit_way_i[gw] & data_i[gw].data[gb];
    end
    assign cl_i[gb] = |way_bits;
  end

  wire [G6LCCfg.XLEN-1:0] cl_word_sel = cl_i[cl_widx * G6LCCfg.XLEN +: G6LCCfg.XLEN];
  wire [G6LCCfg.XLEN-1:0] crit_word_sel = critical_word_i[axi_widx * G6LCCfg.XLEN +: G6LCCfg.XLEN];
  wire [G6LCCfg.XLEN-1:0] byp_word_sel  = bypass_data_i[axi_widx * G6LCCfg.XLEN +: G6LCCfg.XLEN];

  wire in_wait_tag = (state_q == WAIT_TAG) || (state_q == WAIT_TAG_SAVED);
  wire wait_tag_ready = !req_port_i.kill_req &&
                        (req_port_i.tag_valid || (state_q == WAIT_TAG_SAVED) || mem_req_q.we);
  wire any_hit_way = |hit_way_i;
  wire is_cacheable_tag = config_pkg::is_inside_cacheable_regions(
      G6LCCfg, {{{64 - G6LCCfg.PLEN}{1'b0}}, tag_o, {G6LCCfg.DCACHE_INDEX_WIDTH{1'b0}}});
  wire mshr_conflict = (mshr_index_matches_i && mem_req_q.we) || mshr_addr_matches_i;

  logic take_new_req, save_new_tag, set_bypass_on_nc, clr_bypass_on_take, set_bypass_idle;
  logic req_all_ways, req_hit_ways;
  logic rdata_sel_hit, rdata_sel_crit, rdata_sel_byp;

  assign take_new_req =
      ((state_q == IDLE) && req_port_i.data_req && !flush_i) ||
      (in_wait_tag && wait_tag_ready && any_hit_way && req_port_i.data_req && !mem_req_q.we && !flush_i) ||
      ((state_q == WAIT_CRITICAL_WORD) && critical_word_valid_i && req_port_i.data_req && !flush_i);

  assign save_new_tag =
      ((state_q == WAIT_TAG) && wait_tag_ready) ||
      (((state_q == WAIT_GNT) || (state_q == WAIT_GNT_SAVED)) && req_port_i.tag_valid) ||
      ((state_q == WAIT_TAG_BYPASSED) && !req_port_i.kill_req && (req_port_i.tag_valid || mem_req_q.we));

  assign set_bypass_idle    = (state_q == IDLE) && req_port_i.data_req && !flush_i && bypass_i;
  assign clr_bypass_on_take =
      ((state_q == IDLE) && req_port_i.data_req && !flush_i && !bypass_i && gnt_i) ||
      (in_wait_tag && wait_tag_ready && any_hit_way && req_port_i.data_req && !mem_req_q.we && !flush_i) ||
      ((state_q == WAIT_CRITICAL_WORD) && critical_word_valid_i && req_port_i.data_req && !flush_i && gnt_i);
  assign set_bypass_on_nc   = in_wait_tag && wait_tag_ready && !is_cacheable_tag;

  assign mem_req_d.tag    = save_new_tag ? req_port_i.address_tag : mem_req_q.tag;
  assign mem_req_d.index  = take_new_req ? req_port_i.address_index : mem_req_q.index;
  assign mem_req_d.id     = take_new_req ? req_port_i.data_id       : mem_req_q.id;
  assign mem_req_d.be     = take_new_req ? req_port_i.data_be       : mem_req_q.be;
  assign mem_req_d.size   = take_new_req ? req_port_i.data_size     : mem_req_q.size;
  assign mem_req_d.we     = take_new_req ? req_port_i.data_we       : mem_req_q.we;
  assign mem_req_d.wdata  = take_new_req ? req_port_i.data_wdata    : mem_req_q.wdata;
  assign mem_req_d.killed = (take_new_req ? req_port_i.kill_req : mem_req_q.killed) | req_port_i.kill_req;
  assign mem_req_d.bypass = set_bypass_on_nc   ? 1'b1 :
                            set_bypass_idle    ? 1'b1 :
                            clr_bypass_on_take ? 1'b0 : mem_req_q.bypass;

  assign hit_way_d = (in_wait_tag && wait_tag_ready && any_hit_way && mem_req_q.we)
                     ? hit_way_i : hit_way_q;

  assign rdata_sel_hit  = in_wait_tag && wait_tag_ready && any_hit_way;
  assign rdata_sel_crit = (state_q == WAIT_CRITICAL_WORD) && critical_word_valid_i;
  assign rdata_sel_byp  = (state_q == WAIT_REFILL_VALID) && bypass_valid_i;

  for (genvar gkb = 0; gkb < XLEN_BYTES; gkb++) begin : gen_rdata_out
    logic sh, sc, sb;
    assign sh = rdata_sel_hit;
    assign sc = rdata_sel_crit;
    assign sb = rdata_sel_byp;
    assign req_port_o.data_rdata[8*gkb +: 8] =
        ({8{sh}} & cl_word_sel[8*gkb +: 8]) |
        ({8{sc}} & crit_word_sel[8*gkb +: 8]) |
        ({8{sb}} & byp_word_sel[8*gkb +: 8]);
  end
  assign req_port_o.data_rid   = mem_req_q.id;
  assign req_port_o.data_ruser = '0;

  wire store_req_go = (state_q == STORE_REQ) && !mshr_index_matches_i;
  assign we_o       = store_req_go;
  assign be_o.vldrty = store_req_go ? hit_way_q : '0;
  for (genvar gw = 0; gw < CL_WORDS; gw++) begin : gen_store_cl
    wire w_hit = store_req_go && (cl_widx == CL_WIDX_W'(gw));
    assign be_o.data[gw * XLEN_BYTES +: XLEN_BYTES]     = w_hit ? mem_req_q.be    : '0;
    assign data_o.data[gw * G6LCCfg.XLEN +: G6LCCfg.XLEN] = w_hit ? mem_req_q.wdata : '0;
  end
  assign data_o.tag   = store_req_go ? mem_req_d.tag : '0;
  assign data_o.dirty = store_req_go;
  assign data_o.valid = store_req_go;

  wire refill_gnt_st = (state_q == WAIT_REFILL_GNT);
  assign miss_req_o.valid  = refill_gnt_st;
  assign miss_req_o.bypass = refill_gnt_st ? mem_req_q.bypass : 1'b0;
  assign miss_req_o.addr   = refill_gnt_st ? {mem_req_q.tag, mem_req_q.index} : '0;
  assign miss_req_o.size   = refill_gnt_st ? mem_req_q.size : '0;
  assign miss_req_o.we     = refill_gnt_st ? mem_req_q.we   : 1'b0;
  for (genvar gw = 0; gw < AXI_WORDS; gw++) begin : gen_miss_w
    wire mw_hit = refill_gnt_st && (axi_widx == AXI_WIDX_W'(gw));
    assign miss_req_o.be[gw * XLEN_BYTES +: XLEN_BYTES]      = mw_hit ? mem_req_q.be    : '0;
    assign miss_req_o.wdata[gw * G6LCCfg.XLEN +: G6LCCfg.XLEN] = mw_hit ? mem_req_q.wdata : '0;
  end

  wire mshr_addr_saved = (state_q inside {STORE_REQ, WAIT_MSHR, WAIT_REFILL_GNT});
  wire mshr_addr_live  = in_wait_tag && wait_tag_ready;
  assign mshr_addr_o = mshr_addr_live  ? {tag_o, mem_req_q.index} :
                       mshr_addr_saved ? {mem_req_q.tag, mem_req_q.index} : '0;

  wire addr_use_saved = (in_wait_tag && !wait_tag_ready) ||
                        (state_q inside {WAIT_GNT, WAIT_GNT_SAVED}) ||
                        store_req_go ||
                        ((state_q == WAIT_MSHR) && !mshr_index_matches_i);
  assign addr_o = addr_use_saved ? mem_req_q.index : req_port_i.address_index;

  assign req_all_ways =
      ((state_q == IDLE) && req_port_i.data_req && !flush_i) ||
      (in_wait_tag && (wait_tag_ready ? (req_port_i.data_req && !flush_i) : 1'b1)) ||
      (state_q inside {WAIT_GNT, WAIT_GNT_SAVED}) ||
      ((state_q == WAIT_MSHR) && !mshr_index_matches_i) ||
      ((state_q == WAIT_CRITICAL_WORD) && req_port_i.data_req);
  assign req_hit_ways = store_req_go;

  for (genvar gw = 0; gw < G6LCCfg.DCACHE_SET_ASSOC; gw++) begin : gen_req_way
    assign req_o[gw] = req_all_ways | (req_hit_ways & hit_way_q[gw]);
  end

  // --------------
  // Cache FSM (narrow control only)
  // --------------
  always_comb begin : cache_ctrl_fsm
    state_d = state_q;
    req_port_o.data_gnt = 1'b0;
    req_port_o.data_rvalid = 1'b0;

    case (state_q)
      IDLE: begin
        if (req_port_i.data_req && !flush_i) begin
          if (bypass_i) begin
            state_d = WAIT_TAG_BYPASSED;
            req_port_o.data_gnt = ~req_port_i.data_we;
          end else if (gnt_i) begin
            state_d = WAIT_TAG;
            if (!req_port_i.data_we) req_port_o.data_gnt = 1'b1;
          end
        end
      end

      WAIT_TAG, WAIT_TAG_SAVED: begin
        if (wait_tag_ready) begin
          if (any_hit_way) begin
            if (!mem_req_q.we) begin
              req_port_o.data_rvalid = ~mem_req_q.killed;
              if (req_port_i.data_req && !flush_i) begin
                req_port_o.data_gnt = gnt_i;
                state_d = gnt_i ? WAIT_TAG : IDLE;
              end else begin
                state_d = IDLE;
              end
            end else begin
              state_d = STORE_REQ;
            end
          end else begin
            state_d = WAIT_REFILL_GNT;
          end
          if (mshr_conflict) begin
            state_d = WAIT_MSHR;
          end
          if (!is_cacheable_tag) begin
            state_d = WAIT_REFILL_GNT;
          end
        end else if (!gnt_i) begin
          state_d = WAIT_GNT;
        end
      end

      WAIT_GNT, WAIT_GNT_SAVED: begin
        if (req_port_i.tag_valid) begin
          state_d = WAIT_GNT_SAVED;
        end
        if (gnt_i) begin
          state_d = (state_d == WAIT_GNT) ? WAIT_TAG : WAIT_TAG_SAVED;
        end
      end

      STORE_REQ: begin
        if (!mshr_index_matches_i) begin
          if (gnt_i) begin
            req_port_o.data_gnt = 1'b1;
            state_d = IDLE;
          end
        end else begin
          state_d = WAIT_MSHR;
        end
      end

      WAIT_MSHR: begin
        if (!mshr_index_matches_i && gnt_i) state_d = WAIT_TAG_SAVED;
      end

      WAIT_TAG_BYPASSED: begin
        if (!req_port_i.kill_req && (req_port_i.tag_valid || mem_req_q.we)) begin
          state_d = WAIT_REFILL_GNT;
        end
      end

      WAIT_REFILL_GNT: begin
        if (bypass_gnt_i) begin
          if (mem_req_q.we) begin
            req_port_o.data_gnt = 1'b1;
            state_d = IDLE;
          end else begin
            state_d = WAIT_REFILL_VALID;
          end
        end
        if (miss_gnt_i && !mem_req_q.we) state_d = WAIT_CRITICAL_WORD;
        else if (miss_gnt_i) begin
          state_d = IDLE;
          req_port_o.data_gnt = 1'b1;
        end
        if (mshr_addr_matches_i && !active_serving_i) begin
          state_d = WAIT_MSHR;
        end
      end

      WAIT_CRITICAL_WORD: begin
        if (critical_word_valid_i) begin
          req_port_o.data_rvalid = ~mem_req_q.killed;
          if (req_port_i.data_req && !flush_i && gnt_i) begin
            state_d = WAIT_TAG;
            req_port_o.data_gnt = 1'b1;
          end else begin
            state_d = IDLE;
          end
        end
      end

      WAIT_REFILL_VALID: begin
        if (bypass_valid_i) begin
          req_port_o.data_rvalid = ~mem_req_q.killed;
          state_d = IDLE;
        end
      end

      default: ;
    endcase

    if (req_port_i.kill_req) begin
      req_port_o.data_rvalid = 1'b1;
      if (!(state_q inside {WAIT_REFILL_GNT, WAIT_REFILL_VALID, WAIT_CRITICAL_WORD})) begin
        state_d = IDLE;
      end
    end
  end

  // --------------
  // Registers
  // --------------
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (~rst_ni) begin
      state_q   <= IDLE;
      hit_way_q <= '0;
    end else begin
      state_q   <= state_d;
      hit_way_q <= hit_way_d;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (~rst_ni) begin
      mem_req_q <= '0;
    end else begin
      mem_req_q <= mem_req_d;
    end
  end

  //pragma translate_off
`ifndef VERILATOR
  initial begin
    assert (G6LCCfg.DCACHE_LINE_WIDTH == 128)
    else
      $error(
          "Cacheline width has to be 128 for the moment. But only small changes required in data select logic"
      );
  end
  // if the full MSHR address matches so should also match the partial one
  partial_full_mshr_match :
  assert property(@(posedge  clk_i) disable iff (~rst_ni) mshr_addr_matches_i -> mshr_index_matches_i)
  else $fatal(1, "partial mshr index doesn't match");
  // there should never be a valid answer when the MSHR matches and we are not being served
  no_valid_on_mshr_match :
  assert property(@(posedge  clk_i) disable iff (~rst_ni) (mshr_addr_matches_i && !active_serving_i)-> !req_port_o.data_rvalid || req_port_i.kill_req)
  else $fatal(1, "rvalid_o should not be set on MSHR match");
`endif
  //pragma translate_on
endmodule

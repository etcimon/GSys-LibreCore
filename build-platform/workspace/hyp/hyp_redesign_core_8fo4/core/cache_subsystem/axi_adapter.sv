// hyp8 provenance: ADAPTED (sv-timing emit at the 8-FO4 budget)
// SPDX-FileCopyrightText: machine-generated
/* Copyright 2018 ETH Zurich and University of Bologna.
 * Copyright and related rights are licensed under the Solderpad Hardware
 * License, Version 0.51 (the “License”); you may not use this file except in
 * compliance with the License.  You may obtain a copy of the License at
 * http://solderpad.org/licenses/SHL-0.51. Unless required by applicable law
 * or agreed to in writing, software, hardware and materials distributed under
 * this License is distributed on an “AS IS” BASIS, WITHOUT WARRANTIES OR
 * CONDITIONS OF ANY KIND, either express or implied. See the License for the
 * specific language governing permissions and limitations under the License.
 *
 * File:  axi_adapter.sv
 * Author: Florian Zaruba <zarubaf@iis.ee.ethz.ch>
 * Modified by: Etienne Cimon
 * Date:   1.8.2018
 *
 * Description: Manages communication with the AXI Bus
 */
//import std_cache_pkg::*;

module axi_adapter #(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter int unsigned DATA_WIDTH = 256,
    parameter logic        CRITICAL_WORD_FIRST   = 0, // the AXI subsystem needs to support wrapping reads for this feature
    parameter int unsigned CACHELINE_BYTE_OFFSET = 8,
    parameter type axi_req_t = logic,
    parameter type axi_rsp_t = logic
) (
    input logic clk_i,  // Clock
    input logic rst_ni, // Asynchronous reset active low

    input logic req_i,
    input g6lc_core_pkg::ad_req_t type_i,
    input g6lc_core_pkg::amo_t amo_i,
    output logic gnt_o,
    input logic [G6LCCfg.XLEN-1:0] addr_i,
    input logic we_i,
    input logic [(DATA_WIDTH/G6LCCfg.AxiDataWidth)-1:0][G6LCCfg.AxiDataWidth-1:0] wdata_i,
    input logic [(DATA_WIDTH/G6LCCfg.AxiDataWidth)-1:0][(G6LCCfg.AxiDataWidth/8)-1:0] be_i,
    input logic [1:0] size_i,
    input logic [G6LCCfg.AxiIdWidth-1:0] id_i,
    // read port
    output logic valid_o,
    output logic [(DATA_WIDTH/G6LCCfg.AxiDataWidth)-1:0][G6LCCfg.AxiDataWidth-1:0] rdata_o,
    output logic [G6LCCfg.AxiIdWidth-1:0] id_o,
    // critical word - read port
    output logic [G6LCCfg.AxiDataWidth-1:0] critical_word_o,
    output logic critical_word_valid_o,
    // AXI port
    output axi_req_t axi_req_o,
    input axi_rsp_t axi_resp_i
);
  localparam BURST_SIZE = (DATA_WIDTH / G6LCCfg.AxiDataWidth) - 1;
  localparam ADDR_INDEX = ($clog2(
      DATA_WIDTH / G6LCCfg.AxiDataWidth
  ) > 0) ? $clog2(
      DATA_WIDTH / G6LCCfg.AxiDataWidth
  ) : 1;
  localparam MAX_OUTSTANDING_AW = G6LCCfg.MaxOutstandingStores;
  localparam MAX_OUTSTANDING_AW_CNT_WIDTH = $clog2(
      MAX_OUTSTANDING_AW + 1
  ) > 0 ? $clog2(
      MAX_OUTSTANDING_AW + 1
  ) : 1;

  typedef logic [MAX_OUTSTANDING_AW_CNT_WIDTH-1:0] outstanding_aw_cnt_t;

  enum logic [3:0] {
    IDLE,
    WAIT_B_VALID,
    WAIT_AW_READY,
    WAIT_LAST_W_READY,
    WAIT_LAST_W_READY_AW_READY,
    WAIT_AW_READY_BURST,
    WAIT_R_VALID,
    WAIT_R_VALID_MULTIPLE,
    COMPLETE_READ,
    WAIT_AMO_R_VALID
  }
      state_q, state_d;

  // counter for AXI transfers
  logic [ADDR_INDEX-1:0] cnt_d, cnt_q;
  logic [(DATA_WIDTH/G6LCCfg.AxiDataWidth)-1:0][G6LCCfg.AxiDataWidth-1:0]
      cache_line_d, cache_line_q;
  // save the address for a read, as we allow for non-cacheline aligned accesses
  logic [(DATA_WIDTH/G6LCCfg.AxiDataWidth)-1:0] addr_offset_d, addr_offset_q;
  logic [G6LCCfg.AxiIdWidth-1:0] id_d, id_q;
  logic [ADDR_INDEX-1:0] index;
  // save the atomic operation and size
  g6lc_core_pkg::amo_t amo_d, amo_q;
  logic [1:0] size_d, size_q;
  // outstanding write transactions counter
  outstanding_aw_cnt_t outstanding_aw_cnt_q, outstanding_aw_cnt_d;
  logic any_outstanding_aw;

  assign any_outstanding_aw = outstanding_aw_cnt_q != '0;

  // hyp8: registered request assembly (svt-plan boundary). An incoming
  // request is captured whole — type/we/amo/addr/size/id plus every W
  // beat — into the pend record; the FSM and all AXI channel fields then
  // read only the slots. gnt_o marks the capture (the source may drop the
  // request the same cycle), the record frees on the internal consume
  // event `req_done` — the same channel-completion points the
  // combinational version granted on. AXI valid/ready is unchanged.
  localparam int unsigned NB = DATA_WIDTH / G6LCCfg.AxiDataWidth;
  logic                                              req_pend_q;
  logic                                              req_we_q;
  g6lc_core_pkg::ad_req_t                            req_type_q;
  g6lc_core_pkg::amo_t                               req_amo_q;
  logic [G6LCCfg.XLEN-1:0]                           req_addr_q;
  logic [NB-1:0][G6LCCfg.AxiDataWidth-1:0]           req_wdata_q;
  logic [NB-1:0][(G6LCCfg.AxiDataWidth/8)-1:0]       req_be_q;
  logic [1:0]                                        req_size_q;
  logic [G6LCCfg.AxiIdWidth-1:0]                     req_id_q;
  logic                                              req_take, req_done;

  wire wr_allow = !any_outstanding_aw ||
                  ((id_i == id_q) && (amo_i == g6lc_core_pkg::AMO_NONE));
  wire rd_allow = !any_outstanding_aw;
  assign req_take = req_i && (state_q == IDLE) && !req_pend_q &&
                    (we_i ? wr_allow : rd_allow);

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_req_pend_ctrl
    if (!rst_ni) begin
      req_pend_q <= 1'b0;
      req_we_q   <= 1'b0;
      req_type_q <= g6lc_core_pkg::SINGLE_REQ;
      req_amo_q  <= g6lc_core_pkg::AMO_NONE;
      req_addr_q <= '0;
      req_size_q <= '0;
      req_id_q   <= '0;
    end else begin
      if (req_done) req_pend_q <= 1'b0;
      if (req_take) begin
        req_pend_q <= 1'b1;
        req_we_q   <= we_i;
        req_type_q <= type_i;
        req_amo_q  <= amo_i;
        req_addr_q <= addr_i;
        req_size_q <= size_i;
        req_id_q   <= id_i;
      end
    end
  end

  for (genvar gw = 0; gw < NB; gw++) begin : gen_req_pend_w
    for (genvar gb = 0; gb < G6LCCfg.AxiDataWidth / 8; gb++) begin : gen_b
      logic take_b;
      assign take_b = req_take;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          req_wdata_q[gw][8*gb +: 8] <= '0;
          req_be_q[gw][gb]           <= 1'b0;
        end else if (take_b) begin
          req_wdata_q[gw][8*gb +: 8] <= wdata_i[gw][8*gb +: 8];
          req_be_q[gw][gb]           <= be_i[gw][gb];
        end
      end
    end
  end

  assign gnt_o = req_take;

  // Issue eligibility for a captured pending request in IDLE.
  wire idle_wr_can_issue = !any_outstanding_aw ||
                           ((req_id_q == id_q) && (req_amo_q == g6lc_core_pkg::AMO_NONE));
  wire idle_wr_go = (state_q == IDLE) && req_pend_q && req_we_q && idle_wr_can_issue;
  wire idle_rd_go = (state_q == IDLE) && req_pend_q && !req_we_q && !any_outstanding_aw;
  wire is_single_req = (req_type_q == g6lc_core_pkg::SINGLE_REQ);

  // Index computation for read/write burst beats.
  wire [ADDR_INDEX-1:0] burst_idx = BURST_SIZE[ADDR_INDEX-1:0] - cnt_q;
  assign index = CRITICAL_WORD_FIRST ? (addr_offset_q + burst_idx) : burst_idx;

  // AXI AW/AR/W channel payload fields (H-PT1: decoupled from control FSM).
  wire burst_aw_st = (idle_wr_go && !is_single_req) ||
                     (state_q == WAIT_LAST_W_READY_AW_READY) ||
                     (state_q == WAIT_AW_READY_BURST);
  assign axi_req_o.aw.addr   = req_addr_q;
  assign axi_req_o.aw.prot   = 3'b0;
  assign axi_req_o.aw.region = 4'b0;
  assign axi_req_o.aw.len    = burst_aw_st ? BURST_SIZE[7:0] : 8'b0;
  assign axi_req_o.aw.size   = {1'b0, req_size_q};
  assign axi_req_o.aw.burst  = axi_pkg::BURST_INCR;
  assign axi_req_o.aw.lock   = idle_wr_go && (req_amo_q == g6lc_core_pkg::AMO_SC);
  assign axi_req_o.aw.cache  = axi_pkg::CACHE_MODIFIABLE;
  assign axi_req_o.aw.qos    = 4'b0;
  assign axi_req_o.aw.id     = req_id_q;
  assign axi_req_o.aw.atop   = atop_from_amo(req_amo_q);
  assign axi_req_o.aw.user   = '0;

  always_comb begin
    axi_req_o.ar.addr = req_addr_q;
    if (!CRITICAL_WORD_FIRST && !is_single_req) begin
      axi_req_o.ar.addr[CACHELINE_BYTE_OFFSET-1:0] = '0;
    end
  end
  assign axi_req_o.ar.prot   = 3'b0;
  assign axi_req_o.ar.region = 4'b0;
  assign axi_req_o.ar.len    = (idle_rd_go && !is_single_req) ? BURST_SIZE[7:0] : 8'b0;
  assign axi_req_o.ar.size   = {1'b0, req_size_q};
  assign axi_req_o.ar.burst  = CRITICAL_WORD_FIRST ? axi_pkg::BURST_WRAP : axi_pkg::BURST_INCR;
  assign axi_req_o.ar.lock   = idle_rd_go && (req_amo_q == g6lc_core_pkg::AMO_LR);
  assign axi_req_o.ar.cache  = axi_pkg::CACHE_MODIFIABLE;
  assign axi_req_o.ar.qos    = 4'b0;
  assign axi_req_o.ar.id     = req_id_q;
  assign axi_req_o.ar.user   = '0;

  wire w_use_burst_idx = !is_single_req &&
                         ((state_q == WAIT_LAST_W_READY_AW_READY) || (state_q == WAIT_LAST_W_READY));
  wire [ADDR_INDEX-1:0] w_word_sel = w_use_burst_idx ? burst_idx : '0;
  assign axi_req_o.w.data = req_wdata_q[w_word_sel];
  assign axi_req_o.w.strb = req_be_q[w_word_sel];
  assign axi_req_o.w.last = (idle_wr_go && is_single_req) ||
                            ((state_q == WAIT_LAST_W_READY_AW_READY) && (cnt_q == '0)) ||
                            ((state_q == WAIT_LAST_W_READY) && (cnt_q == '0));
  assign axi_req_o.w.user = '0;

  // Read / AMO return muxes (byte-sliced outside FSM).
  wire amo_has_r = amo_returns_data(amo_q);
  wire b_fin_now = (state_q == WAIT_B_VALID) && axi_resp_i.b_valid && !any_outstanding_aw;
  wire rdata_sel_axi_r = (b_fin_now && amo_has_r && axi_resp_i.r_valid) ||
                         ((state_q == WAIT_AMO_R_VALID) && axi_resp_i.r_valid);
  wire rdata_sel_sc    = b_fin_now && !amo_has_r && (amo_q == g6lc_core_pkg::AMO_SC);
  wire [G6LCCfg.AxiDataWidth-1:0] sc_fail_word =
      G6LCCfg.AxiDataWidth'((size_q == 2'b10) ? ((64'b1 << 32) | 64'b1) : 64'b1);
  wire [G6LCCfg.AxiDataWidth-1:0] sc_word =
      (axi_resp_i.b.resp == axi_pkg::RESP_EXOKAY) ? '0 : sc_fail_word;

  for (genvar gw = 0; gw < NB; gw++) begin : gen_rdata_words
    for (genvar gb = 0; gb < G6LCCfg.AxiDataWidth / 8; gb++) begin : gen_b
      logic sr, ssc;
      assign sr  = rdata_sel_axi_r;
      assign ssc = rdata_sel_sc;
      if (gw == 0) begin : gen_w0
        assign rdata_o[0][8*gb +: 8] = sr  ? axi_resp_i.r.data[8*gb +: 8] :
                                       ssc ? sc_word[8*gb +: 8] :
                                             cache_line_q[0][8*gb +: 8];
      end else begin : gen_whi
        assign rdata_o[gw][8*gb +: 8] = (sr | ssc) ? 8'h0 : cache_line_q[gw][8*gb +: 8];
      end
    end
  end

  assign id_o = (state_q == WAIT_B_VALID)  ? axi_resp_i.b.id :
                (state_q == COMPLETE_READ) ? id_q : axi_resp_i.r.id;

  assign critical_word_o = axi_resp_i.r.data;
  wire in_r_wait = (state_q == WAIT_R_VALID_MULTIPLE) || (state_q == WAIT_R_VALID);
  assign critical_word_valid_o = in_r_wait && axi_resp_i.r_valid &&
      (CRITICAL_WORD_FIRST ? ((state_q == WAIT_R_VALID_MULTIPLE) && (cnt_q == BURST_SIZE[ADDR_INDEX-1:0]))
                           : (index == addr_offset_q));

  // Isolated cache_line_q per-word capture (eliminates dynamic LHS cache_line_d[index]).
  for (genvar gw = 0; gw < NB; gw++) begin : gen_cache_line_ff
    wire cl_we_w = in_r_wait && axi_resp_i.r_valid &&
                   ((state_q == WAIT_R_VALID_MULTIPLE) ? (index == ADDR_INDEX'(gw)) : (gw == 0));
    for (genvar gb = 0; gb < G6LCCfg.AxiDataWidth / 8; gb++) begin : gen_b
      logic we_b;
      assign we_b = cl_we_w;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (~rst_ni) cache_line_q[gw][8*gb +: 8] <= '0;
        else if (we_b) cache_line_q[gw][8*gb +: 8] <= axi_resp_i.r.data[8*gb +: 8];
      end
    end
  end

  // Isolated metadata registers (H-PT1).
  wire meta_wr_take = ((idle_wr_go && is_single_req) || (state_q == WAIT_AW_READY)) &&
                      axi_resp_i.aw_ready;
  wire meta_rd_id_take = in_r_wait && axi_resp_i.r_valid && axi_resp_i.r.last;
  assign id_d          = meta_rd_id_take ? axi_resp_i.r.id :
                         meta_wr_take    ? req_id_q        : id_q;
  assign amo_d         = meta_wr_take ? req_amo_q  : amo_q;
  assign size_d        = meta_wr_take ? req_size_q : size_q;
  assign addr_offset_d = (idle_rd_go && axi_resp_i.ar_ready) ? req_addr_q[ADDR_INDEX-1+3:3]
                                                             : addr_offset_q;

  // Decoded outstanding_aw_cnt delta (SelectIncrement A80: no serial +1 then -1).
  wire aw_cnt_inc = (state_q == WAIT_B_VALID) &&
                    !(axi_resp_i.b_valid && !any_outstanding_aw) &&
                    (amo_q == g6lc_core_pkg::AMO_NONE) &&
                    (outstanding_aw_cnt_q != outstanding_aw_cnt_t'(MAX_OUTSTANDING_AW));
  wire aw_cnt_dec = any_outstanding_aw && axi_resp_i.b_valid;
  wire outstanding_aw_cnt_t aw_cnt_p1 = outstanding_aw_cnt_q + 1'b1;
  wire outstanding_aw_cnt_t aw_cnt_m1 = outstanding_aw_cnt_q - 1'b1;
  always_comb begin
    unique case ({aw_cnt_inc, aw_cnt_dec})
      2'b10:   outstanding_aw_cnt_d = aw_cnt_p1;
      2'b01:   outstanding_aw_cnt_d = aw_cnt_m1;
      default: outstanding_aw_cnt_d = outstanding_aw_cnt_q;
    endcase
  end

  // Narrow control FSM.
  always_comb begin : axi_fsm
    axi_req_o.aw_valid = 1'b0;
    axi_req_o.ar_valid = 1'b0;
    axi_req_o.w_valid  = 1'b0;
    axi_req_o.b_ready  = 1'b0;
    axi_req_o.r_ready  = 1'b0;
    req_done           = 1'b0;
    valid_o            = 1'b0;
    state_d            = state_q;
    cnt_d              = cnt_q;

    case (state_q)
      IDLE: begin
        cnt_d = '0;
        if (idle_wr_go) begin
          axi_req_o.aw_valid = 1'b1;
          axi_req_o.w_valid  = 1'b1;
          if (is_single_req) begin
            req_done = axi_resp_i.aw_ready & axi_resp_i.w_ready;
            case ({axi_resp_i.aw_ready, axi_resp_i.w_ready})
              2'b11:   state_d = WAIT_B_VALID;
              2'b01:   state_d = WAIT_AW_READY;
              2'b10:   state_d = WAIT_LAST_W_READY;
              default: state_d = IDLE;
            endcase
          end else begin
            assert (req_amo_q == g6lc_core_pkg::AMO_NONE)
            else $fatal(1, "Bursts of atomic operations are not supported");
            cnt_d = axi_resp_i.w_ready ? (BURST_SIZE[ADDR_INDEX-1:0] - 1'b1)
                                       : BURST_SIZE[ADDR_INDEX-1:0];
            case ({axi_resp_i.aw_ready, axi_resp_i.w_ready})
              2'b11:   state_d = WAIT_LAST_W_READY;
              2'b01:   state_d = WAIT_LAST_W_READY_AW_READY;
              2'b10:   state_d = WAIT_LAST_W_READY;
              default: ;
            endcase
          end
        end else if (idle_rd_go) begin
          axi_req_o.ar_valid = 1'b1;
          req_done           = axi_resp_i.ar_ready;
          if (!is_single_req) begin
            assert (req_amo_q == g6lc_core_pkg::AMO_NONE)
            else $fatal(1, "Bursts of atomic operations are not supported");
            cnt_d = BURST_SIZE[ADDR_INDEX-1:0];
          end
          if (axi_resp_i.ar_ready) begin
            state_d = is_single_req ? WAIT_R_VALID : WAIT_R_VALID_MULTIPLE;
          end
        end
      end

      WAIT_AW_READY: begin
        axi_req_o.aw_valid = 1'b1;
        if (axi_resp_i.aw_ready) begin
          req_done = 1'b1;
          state_d  = WAIT_B_VALID;
        end
      end

      WAIT_LAST_W_READY_AW_READY: begin
        axi_req_o.w_valid  = 1'b1;
        axi_req_o.aw_valid = 1'b1;
        case ({axi_resp_i.aw_ready, axi_resp_i.w_ready})
          2'b01: begin
            if (cnt_q == '0) state_d = WAIT_AW_READY_BURST;
            else             cnt_d   = cnt_q - 1'b1;
          end
          2'b10: state_d = WAIT_LAST_W_READY;
          2'b11: begin
            if (cnt_q == '0) begin
              state_d  = WAIT_B_VALID;
              req_done = 1'b1;
            end else begin
              state_d = WAIT_LAST_W_READY;
              cnt_d   = cnt_q - 1'b1;
            end
          end
          default: ;
        endcase
      end

      WAIT_AW_READY_BURST: begin
        axi_req_o.aw_valid = 1'b1;
        if (axi_resp_i.aw_ready) begin
          state_d  = WAIT_B_VALID;
          req_done = 1'b1;
        end
      end

      WAIT_LAST_W_READY: begin
        axi_req_o.w_valid = 1'b1;
        if (cnt_q == '0) begin
          if (axi_resp_i.w_ready) begin
            state_d  = WAIT_B_VALID;
            req_done = 1'b1;
          end
        end else if (axi_resp_i.w_ready) begin
          cnt_d = cnt_q - 1'b1;
        end
      end

      WAIT_B_VALID: begin
        if (axi_resp_i.b_valid && !any_outstanding_aw) begin
          axi_req_o.b_ready = 1'b1;
          if (amo_has_r) begin
            if (axi_resp_i.r_valid) begin
              valid_o           = 1'b1;
              axi_req_o.r_ready = 1'b1;
              state_d           = IDLE;
            end else begin
              state_d = WAIT_AMO_R_VALID;
            end
          end else begin
            valid_o = 1'b1;
            state_d = IDLE;
          end
        end else if ((amo_q == g6lc_core_pkg::AMO_NONE) &&
                     (outstanding_aw_cnt_q != outstanding_aw_cnt_t'(MAX_OUTSTANDING_AW))) begin
          state_d = IDLE;
        end
      end

      WAIT_AMO_R_VALID: begin
        if (axi_resp_i.r_valid) begin
          axi_req_o.r_ready = 1'b1;
          state_d           = IDLE;
          valid_o           = 1'b1;
        end
      end

      WAIT_R_VALID_MULTIPLE, WAIT_R_VALID: begin
        axi_req_o.r_ready = 1'b1;
        if (axi_resp_i.r_valid) begin
          if (axi_resp_i.r.last) state_d = COMPLETE_READ;
          cnt_d = cnt_q - 1'b1;
        end
      end

      COMPLETE_READ: begin
        valid_o = 1'b1;
        state_d = IDLE;
      end

      default: state_d = IDLE;
    endcase

    if (any_outstanding_aw && axi_resp_i.b_valid) begin
      axi_req_o.b_ready = 1'b1;
      valid_o           = 1'b1;
    end
  end

  // ----------------
  // Registers
  // ----------------
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm_ff
    if (~rst_ni) begin
      state_q              <= IDLE;
      cnt_q                <= '0;
      outstanding_aw_cnt_q <= '0;
    end else begin
      state_q              <= state_d;
      cnt_q                <= cnt_d;
      outstanding_aw_cnt_q <= outstanding_aw_cnt_d;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_meta_ff
    if (~rst_ni) begin
      addr_offset_q <= '0;
      id_q          <= '0;
      amo_q         <= g6lc_core_pkg::AMO_NONE;
      size_q        <= '0;
    end else begin
      addr_offset_q <= addr_offset_d;
      id_q          <= id_d;
      amo_q         <= amo_d;
      size_q        <= size_d;
    end
  end

  function automatic axi_pkg::atop_t atop_from_amo(g6lc_core_pkg::amo_t amo);
    axi_pkg::atop_t result = 6'b000000;

    unique case (amo)
      g6lc_core_pkg::AMO_NONE: result = {axi_pkg::ATOP_NONE, 4'b0000};
      g6lc_core_pkg::AMO_SWAP: result = {axi_pkg::ATOP_ATOMICSWAP};
      g6lc_core_pkg::AMO_ADD:
      result = {axi_pkg::ATOP_ATOMICLOAD, axi_pkg::ATOP_LITTLE_END, axi_pkg::ATOP_ADD};
      g6lc_core_pkg::AMO_AND:
      result = {axi_pkg::ATOP_ATOMICLOAD, axi_pkg::ATOP_LITTLE_END, axi_pkg::ATOP_CLR};
      g6lc_core_pkg::AMO_OR:
      result = {axi_pkg::ATOP_ATOMICLOAD, axi_pkg::ATOP_LITTLE_END, axi_pkg::ATOP_SET};
      g6lc_core_pkg::AMO_XOR:
      result = {axi_pkg::ATOP_ATOMICLOAD, axi_pkg::ATOP_LITTLE_END, axi_pkg::ATOP_EOR};
      g6lc_core_pkg::AMO_MAX:
      result = {axi_pkg::ATOP_ATOMICLOAD, axi_pkg::ATOP_LITTLE_END, axi_pkg::ATOP_SMAX};
      g6lc_core_pkg::AMO_MAXU:
      result = {axi_pkg::ATOP_ATOMICLOAD, axi_pkg::ATOP_LITTLE_END, axi_pkg::ATOP_UMAX};
      g6lc_core_pkg::AMO_MIN:
      result = {axi_pkg::ATOP_ATOMICLOAD, axi_pkg::ATOP_LITTLE_END, axi_pkg::ATOP_SMIN};
      g6lc_core_pkg::AMO_MINU:
      result = {axi_pkg::ATOP_ATOMICLOAD, axi_pkg::ATOP_LITTLE_END, axi_pkg::ATOP_UMIN};
      // Zacas AMOCAS → AXI ATOMICCMP (compare||swap in W data; adapter packs)
      g6lc_core_pkg::AMO_CAS1: result = {axi_pkg::ATOP_ATOMICCMP};
      g6lc_core_pkg::AMO_CAS2: result = {axi_pkg::ATOP_NONE, 4'b0000};  // reserved
      default: result = 6'b000000;
    endcase

    return result;
  endfunction

  function automatic logic amo_returns_data(g6lc_core_pkg::amo_t amo);
    axi_pkg::atop_t atop = atop_from_amo(amo);
    logic           is_load = atop[5:4] == axi_pkg::ATOP_ATOMICLOAD;
    logic           is_swap_or_cmp = atop[5:4] == axi_pkg::ATOP_ATOMICSWAP[5:4];
    return is_load || is_swap_or_cmp;
  endfunction

endmodule

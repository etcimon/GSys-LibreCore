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
// Author: Florian Zaruba, ETH Zurich
// Date: 12.11.2017
// Description: Handles cache misses.

// --------------
// MISS Handler
// --------------

module miss_handler
  import g6lc_core_pkg::*;
  import std_cache_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg      = config_pkg::g6lc_cfg_empty,
    parameter int unsigned           NR_PORTS     = 4,
    parameter type                   axi_req_t    = logic,
    parameter type                   axi_rsp_t    = logic,
    parameter type                   cache_line_t = logic,
    parameter type                   cl_be_t      = logic
) (
    input logic clk_i,
    input logic rst_ni,
    input logic flush_i,  // flush request
    output logic flush_ack_o,  // acknowledge successful flush
    output logic miss_o,
    input logic busy_i,  // dcache is busy with something
    // Bypass or miss
    input logic [NR_PORTS-1:0][$bits(miss_req_t)-1:0] miss_req_i,
    // Bypass handling
    output logic [NR_PORTS-1:0] bypass_gnt_o,
    output logic [NR_PORTS-1:0] bypass_valid_o,
    output logic [NR_PORTS-1:0][63:0] bypass_data_o,

    // AXI port
    output axi_req_t axi_bypass_o,
    input  axi_rsp_t axi_bypass_i,

    // Miss handling (~> cacheline refill)
    output logic [NR_PORTS-1:0] miss_gnt_o,
    output logic [NR_PORTS-1:0] active_serving_o,

    output logic     [63:0] critical_word_o,
    output logic            critical_word_valid_o,
    output axi_req_t        axi_data_o,
    input  axi_rsp_t        axi_data_i,

    input logic [NR_PORTS-1:0][55:0] mshr_addr_i,
    output logic [NR_PORTS-1:0] mshr_addr_matches_o,
    output logic [NR_PORTS-1:0] mshr_index_matches_o,
    // AMO
    input amo_req_t amo_req_i,
    output amo_resp_t amo_resp_o,
    // Port to SRAMs, for refill and eviction
    output logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] req_o,
    output logic [G6LCCfg.DCACHE_INDEX_WIDTH-1:0] addr_o,  // address into cache array
    output cache_line_t data_o,
    output cl_be_t be_o,
    input cache_line_t [G6LCCfg.DCACHE_SET_ASSOC-1:0] data_i,
    output logic we_o
);

  // Three MSHR ports + AMO port
  parameter NR_BYPASS_PORTS = NR_PORTS + 1;

  // convert one hot to bin for -> needed for cache replacement
  function automatic logic [G6LCCfg.DCACHE_SET_ASSOC_WIDTH-1:0] one_hot_to_bin(
      input logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] in);
    for (int unsigned i = 0; i < G6LCCfg.DCACHE_SET_ASSOC; i++) begin
      if (in[i]) return i;
    end
  endfunction
  // get the first bit set, returns one hot value
  function automatic logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] get_victim_cl(
      input logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] valid_dirty);
    // one-hot return vector
    logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] oh = '0;
    for (int unsigned i = 0; i < G6LCCfg.DCACHE_SET_ASSOC; i++) begin
      if (valid_dirty[i]) begin
        oh[i] = 1'b1;
        return oh;
      end
    end
  endfunction

  // FSM states
  enum logic [3:0] {
    IDLE,                // 0
    FLUSHING,            // 1
    FLUSH,               // 2
    WB_CACHELINE_FLUSH,  // 3
    FLUSH_REQ_STATUS,    // 4
    WB_CACHELINE_MISS,   // 5
    WAIT_GNT_SRAM,       // 6
    MISS,                // 7
    REQ_CACHELINE,       // 8
    MISS_REPL,           // 9
    SAVE_CACHELINE,      // A
    INIT,                // B
    AMO_REQ,             // C
    AMO_WAIT_RESP        // D
  }
      state_d, state_q;

  // Registers
  mshr_t mshr_d, mshr_q;
  logic [G6LCCfg.DCACHE_INDEX_WIDTH-1:0] cnt_d, cnt_q;
  logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] evict_way_d, evict_way_q;
  // cache line to evict
  cache_line_t evict_cl_d, evict_cl_q;

  logic serve_amo_d, serve_amo_q;
  // Request from one FSM
  logic                [                          NR_PORTS-1:0]       miss_req_valid;
  logic                [                          NR_PORTS-1:0]       miss_req_bypass;
  logic                [                          NR_PORTS-1:0][63:0] miss_req_addr;
  logic                [                          NR_PORTS-1:0][63:0] miss_req_wdata;
  logic                [                          NR_PORTS-1:0]       miss_req_we;
  logic                [                          NR_PORTS-1:0][ 7:0] miss_req_be;
  logic                [                          NR_PORTS-1:0][ 1:0] miss_req_size;

  // Bypass AMO port
  bypass_req_t                                                        amo_bypass_req;
  bypass_rsp_t                                                        amo_bypass_rsp;

  // Bypass ports <-> Arbiter
  bypass_req_t         [                   NR_BYPASS_PORTS-1:0]       bypass_ports_req;
  bypass_rsp_t         [                   NR_BYPASS_PORTS-1:0]       bypass_ports_rsp;

  // Arbiter <-> Bypass AXI adapter
  bypass_req_t                                                        bypass_adapter_req;
  bypass_rsp_t                                                        bypass_adapter_rsp;

  // Cache Line Refill <-> AXI
  logic                                                               req_fsm_miss_valid;
  logic                [                                  63:0]       req_fsm_miss_addr;
  logic                [         G6LCCfg.DCACHE_LINE_WIDTH-1:0]       req_fsm_miss_wdata;
  logic                                                               req_fsm_miss_we;
  logic                [     (G6LCCfg.DCACHE_LINE_WIDTH/8)-1:0]       req_fsm_miss_be;
  g6lc_core_pkg::ad_req_t                                                req_fsm_miss_req;
  logic                [                                   1:0]       req_fsm_miss_size;

  logic                                                               gnt_miss_fsm;
  logic                                                               valid_miss_fsm;
  logic                [    (G6LCCfg.DCACHE_LINE_WIDTH/64)-1:0][63:0] data_miss_fsm;

  // Cache Management <-> LFSR
  logic                                                               lfsr_enable;
  logic                [          G6LCCfg.DCACHE_SET_ASSOC-1:0]       lfsr_oh;
  logic                [$clog2(G6LCCfg.DCACHE_SET_ASSOC-1)-1:0]       lfsr_bin;
  // AMOs
  g6lc_core_pkg::amo_t                                                   amo_op;
  logic                [                                  63:0]       amo_operand_b;

  // 32b request
  logic                [                                  31:0]       halfword;
  logic                [ $clog2(G6LCCfg.DCACHE_LINE_WIDTH)-1:0]       cl_offset;

  wire [31:0] amo_rsp_word32 = (amo_req_i.operand_a[2:0] == '0) ? amo_bypass_rsp.rdata[31:0]
                                                                : amo_bypass_rsp.rdata[63:32];
  wire [63:0] amo_rsp_sext32 = {{32{amo_rsp_word32[31]}}, amo_rsp_word32};
  wire [63:0] amo_rsp_formed = ((state_q == AMO_WAIT_RESP) && (amo_req_i.size == 2'b10))
                               ? amo_rsp_sext32 : amo_bypass_rsp.rdata;
  wire amo_rsp_fire = ((state_q == AMO_REQ) && amo_bypass_rsp.gnt && amo_bypass_rsp.valid) ||
                      ((state_q == AMO_WAIT_RESP) && amo_bypass_rsp.valid);
  for (genvar gb = 0; gb < 8; gb++) begin : gen_amo_res_out
    logic af;
    assign af = amo_rsp_fire;
    assign amo_resp_o.result[8*gb +: 8] = af ? amo_rsp_formed[8*gb +: 8] : 8'h0;
  end
  assign amo_resp_o.result_hi = '0;
  assign amo_resp_o.dual_we   = 1'b0;

  logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] evict_way_w, valid_way_w;
  for (genvar gw = 0; gw < G6LCCfg.DCACHE_SET_ASSOC; gw++) begin : gen_way_flags
    assign evict_way_w[gw] = data_i[gw].valid & data_i[gw].dirty;
    assign valid_way_w[gw] = data_i[gw].valid;
  end

  wire any_dirty_way = |evict_way_w;
  wire all_valid_way = &valid_way_w;
  wire flush_last_cnt =
      (cnt_q[G6LCCfg.DCACHE_INDEX_WIDTH-1:G6LCCfg.DCACHE_OFFSET_WIDTH] == G6LCCfg.DCACHE_NUM_WORDS - 1);
  wire [G6LCCfg.DCACHE_INDEX_WIDTH-1:0] cnt_next_line =
      cnt_q + (G6LCCfg.DCACHE_INDEX_WIDTH'(1) << G6LCCfg.DCACHE_OFFSET_WIDTH);

  logic [NR_PORTS-1:0] idle_refill_req, idle_refill_oh;
  for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_idle_refill
    assign idle_refill_req[gp] = miss_req_valid[gp] & ~miss_req_bypass[gp];
    if (gp == 0) begin : gen_r0
      assign idle_refill_oh[0] = idle_refill_req[0];
    end else begin : gen_rn
      assign idle_refill_oh[gp] = idle_refill_req[gp] & ~(|idle_refill_req[gp-1:0]);
    end
  end
  wire any_idle_refill = |idle_refill_req;

  // Isolate MSHR, evict-way, evict-cl, SRAM write data, AXI refill/AMO buses from state_d (H-PT1).
  always_comb begin : p_mshr_evict_next
    mshr_d      = mshr_q;
    evict_way_d = evict_way_q;
    evict_cl_d  = evict_cl_q;
    if ((state_q == IDLE) && any_idle_refill) begin
      for (int unsigned i = 0; i < NR_PORTS; i++) begin
        if (idle_refill_oh[i]) begin
          mshr_d.valid = 1'b1;
          mshr_d.we    = miss_req_we[i];
          mshr_d.id    = i;
          mshr_d.addr  = miss_req_addr[i][G6LCCfg.DCACHE_TAG_WIDTH+G6LCCfg.DCACHE_INDEX_WIDTH-1:0];
          mshr_d.wdata = miss_req_wdata[i];
          mshr_d.be    = miss_req_be[i];
        end
      end
    end else if ((state_q == SAVE_CACHELINE) && valid_miss_fsm) begin
      mshr_d.valid = 1'b0;
    end

    if (state_q == MISS_REPL) begin
      if (all_valid_way) begin
        evict_way_d = lfsr_oh;
        if (data_i[lfsr_bin].dirty) begin
          evict_cl_d.tag  = data_i[lfsr_bin].tag;
          evict_cl_d.data = data_i[lfsr_bin].data;
        end
      end else begin
        evict_way_d = get_victim_cl(~valid_way_w);
      end
    end else if ((state_q == FLUSHING) && any_dirty_way) begin
      evict_way_d = get_victim_cl(evict_way_w);
      evict_cl_d  = data_i[one_hot_to_bin(evict_way_w)];
    end
  end

  assign lfsr_enable = (state_q == MISS_REPL) && all_valid_way;
  assign miss_o      = (state_q == MISS);
  assign flush_ack_o = (state_q == FLUSHING) && !any_dirty_way && flush_last_cnt && !serve_amo_q;

  for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_miss_ctrl_out
    assign active_serving_o[gp] = mshr_q.valid & (mshr_q.id == gp[$bits(mshr_q.id)-1:0]);
    assign miss_gnt_o[gp]       = (state_q == REQ_CACHELINE) & gnt_miss_fsm &
                                  (mshr_q.id == gp[$bits(mshr_q.id)-1:0]);
  end

  wire in_wb_cl = (state_q == WB_CACHELINE_FLUSH) || (state_q == WB_CACHELINE_MISS);
  assign req_fsm_miss_valid = (state_q == REQ_CACHELINE) || in_wb_cl;
  assign req_fsm_miss_addr  = (state_q == REQ_CACHELINE) ? 64'(mshr_q.addr) :
                              in_wb_cl ? 64'({evict_cl_q.tag,
                                              cnt_q[G6LCCfg.DCACHE_INDEX_WIDTH-1:G6LCCfg.DCACHE_OFFSET_WIDTH],
                                              {{G6LCCfg.DCACHE_OFFSET_WIDTH}{1'b0}}}) : '0;
  assign req_fsm_miss_wdata = in_wb_cl ? evict_cl_q.data : '0;
  assign req_fsm_miss_we    = in_wb_cl;
  assign req_fsm_miss_be    = in_wb_cl ? '1 : '0;
  assign req_fsm_miss_req   = g6lc_core_pkg::CACHE_LINE_REQ;
  assign req_fsm_miss_size  = 2'b11;

  always_comb begin : p_amo_req_pack
    amo_bypass_req.req     = (state_q == AMO_REQ);
    amo_bypass_req.reqtype = g6lc_core_pkg::SINGLE_REQ;
    amo_bypass_req.amo     = (state_q == AMO_REQ) ? amo_req_i.amo_op : g6lc_core_pkg::AMO_NONE;
    amo_bypass_req.addr    = (state_q == AMO_REQ) ? amo_req_i.operand_a : '0;
    amo_bypass_req.we      = (state_q == AMO_REQ) && (amo_req_i.amo_op != AMO_LR);
    amo_bypass_req.size    = (state_q == AMO_REQ) ? amo_req_i.size : 2'b11;
    amo_bypass_req.id      = 4'b1000 | 4'(NR_PORTS);
    amo_operand_b          = (amo_req_i.amo_op == AMO_AND) ? ~amo_req_i.operand_b : amo_req_i.operand_b;
    amo_bypass_req.wdata   = '0;
    amo_bypass_req.be      = '0;
    if (state_q == AMO_REQ) begin
      amo_bypass_req.wdata = amo_operand_b;
      if (amo_req_i.size == 2'b11) begin
        amo_bypass_req.be = 8'b11111111;
      end else if (amo_req_i.operand_a[2:0] == '0) begin
        amo_bypass_req.be = 8'b00001111;
      end else begin
        amo_bypass_req.be    = 8'b11110000;
        amo_bypass_req.wdata = amo_operand_b[31:0] << 32;
      end
    end
  end

  always_comb begin : p_sram_ports
    req_o     = '0;
    addr_o    = '0;
    data_o    = '0;
    be_o      = '0;
    we_o      = 1'b0;
    cl_offset = mshr_q.addr[G6LCCfg.DCACHE_OFFSET_WIDTH-1:3] << 6;
    case (state_q)
      MISS: begin
        req_o  = '1;
        addr_o = mshr_q.addr[G6LCCfg.DCACHE_INDEX_WIDTH-1:0];
      end
      SAVE_CACHELINE: begin
        if (valid_miss_fsm) begin
          addr_o      = mshr_q.addr[G6LCCfg.DCACHE_INDEX_WIDTH-1:0];
          req_o       = evict_way_q;
          we_o        = 1'b1;
          be_o        = '1;
          be_o.vldrty = evict_way_q;
          data_o.tag  = mshr_q.addr[G6LCCfg.DCACHE_TAG_WIDTH+G6LCCfg.DCACHE_INDEX_WIDTH-1:G6LCCfg.DCACHE_INDEX_WIDTH];
          data_o.data = data_miss_fsm;
          data_o.valid = 1'b1;
          data_o.dirty = mshr_q.we;
          if (mshr_q.we) begin
            for (int i = 0; i < 8; i++) begin
              if (mshr_q.be[i]) data_o.data[(cl_offset+i*8)+:8] = mshr_q.wdata[i];
            end
          end
        end
      end
      WB_CACHELINE_FLUSH, WB_CACHELINE_MISS: begin
        if (gnt_miss_fsm) begin
          addr_o       = cnt_q;
          req_o        = 1'b1;
          we_o         = 1'b1;
          data_o.valid = INVALIDATE_ON_FLUSH ? 1'b0 : 1'b1;
          be_o.vldrty  = evict_way_q;
        end
      end
      FLUSH_REQ_STATUS: begin
        req_o  = '1;
        addr_o = cnt_q;
      end
      FLUSHING: begin
        if (!any_dirty_way) begin
          addr_o      = cnt_q;
          req_o       = 1'b1;
          be_o.vldrty = INVALIDATE_ON_FLUSH ? '1 : '0;
          we_o        = 1'b1;
        end
      end
      INIT: begin
        addr_o      = cnt_q;
        req_o       = 1'b1;
        we_o        = 1'b1;
        be_o.vldrty = '1;
      end
      default: ;
    endcase
  end

  assign amo_resp_o.ack = amo_rsp_fire;

  // ------------------------------
  // Cache Management (narrow control FSM)
  // ------------------------------
  always_comb begin : cache_management
    state_d     = state_q;
    cnt_d       = cnt_q;
    serve_amo_d = serve_amo_q;

    case (state_q)
      IDLE: begin
        if (any_idle_refill) begin
          state_d     = MISS;
          serve_amo_d = 1'b0;
        end else if (flush_i && !busy_i) begin
          state_d     = FLUSH_REQ_STATUS;
          cnt_d       = '0;
          if (amo_req_i.req) serve_amo_d = 1'b1;
        end else if (amo_req_i.req && !busy_i) begin
          state_d     = FLUSH_REQ_STATUS;
          serve_amo_d = 1'b1;
          cnt_d       = '0;
        end
      end

      MISS: state_d = MISS_REPL;

      MISS_REPL: begin
        if (all_valid_way && data_i[lfsr_bin].dirty) begin
          state_d = WB_CACHELINE_MISS;
          cnt_d   = mshr_q.addr[G6LCCfg.DCACHE_INDEX_WIDTH-1:0];
        end else begin
          state_d = REQ_CACHELINE;
        end
      end

      REQ_CACHELINE: begin
        if (gnt_miss_fsm) state_d = SAVE_CACHELINE;
      end

      SAVE_CACHELINE: begin
        if (valid_miss_fsm) state_d = IDLE;
      end

      WB_CACHELINE_FLUSH, WB_CACHELINE_MISS: begin
        if (gnt_miss_fsm) begin
          state_d = (state_q == WB_CACHELINE_MISS) ? MISS : FLUSH_REQ_STATUS;
        end
      end

      FLUSH_REQ_STATUS: state_d = FLUSHING;

      FLUSHING: begin
        if (any_dirty_way) begin
          state_d = WB_CACHELINE_FLUSH;
        end else begin
          cnt_d = cnt_next_line;
          if (flush_last_cnt) begin
            if (serve_amo_q) begin
              state_d     = AMO_REQ;
              serve_amo_d = 1'b0;
            end else begin
              state_d = IDLE;
            end
          end else begin
            state_d = FLUSH_REQ_STATUS;
          end
        end
      end

      INIT: begin
        cnt_d = cnt_next_line;
        if (flush_last_cnt) state_d = IDLE;
      end

      AMO_REQ: begin
        if (amo_bypass_rsp.gnt) begin
          state_d = amo_bypass_rsp.valid ? IDLE : AMO_WAIT_RESP;
        end
      end

      AMO_WAIT_RESP: begin
        if (amo_bypass_rsp.valid) state_d = IDLE;
      end

      default: ;
    endcase
  end

  // check MSHR for aliasing
  always_comb begin

    mshr_addr_matches_o  = 'b0;
    mshr_index_matches_o = 'b0;

    for (int i = 0; i < NR_PORTS; i++) begin
      // check mshr for potential matching of other units, exclude the unit currently being served
      if (mshr_q.valid && mshr_addr_i[i][55:G6LCCfg.DCACHE_OFFSET_WIDTH] == mshr_q.addr[55:G6LCCfg.DCACHE_OFFSET_WIDTH]) begin
        mshr_addr_matches_o[i] = 1'b1;
      end

      // same as previous, but checking only the index
      if (mshr_q.valid && mshr_addr_i[i][G6LCCfg.DCACHE_INDEX_WIDTH-1:G6LCCfg.DCACHE_OFFSET_WIDTH] == mshr_q.addr[G6LCCfg.DCACHE_INDEX_WIDTH-1:G6LCCfg.DCACHE_OFFSET_WIDTH]) begin
        mshr_index_matches_o[i] = 1'b1;
      end
    end
  end
  // --------------------
  // Sequential Process
  // --------------------
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (~rst_ni) begin
      state_q     <= INIT;
      cnt_q       <= '0;
      evict_way_q <= '0;
      serve_amo_q <= 1'b0;
    end else begin
      state_q     <= state_d;
      cnt_q       <= cnt_d;
      evict_way_q <= evict_way_d;
      serve_amo_q <= serve_amo_d;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (~rst_ni) begin
      mshr_q     <= '0;
      evict_cl_q <= '0;
    end else begin
      mshr_q     <= mshr_d;
      evict_cl_q <= evict_cl_d;
    end
  end

  //pragma translate_off
`ifndef VERILATOR
  // assert that cache only hits on one way
  assert property (@(posedge clk_i) $onehot0(evict_way_q))
  else $warning("Evict-way should be one-hot encoded");
`endif
  //pragma translate_on

  // ----------------------
  // Pack bypass ports
  // ----------------------
  for (genvar gid = 0; gid < NR_PORTS; gid++) begin : gen_pack_bypass
    assign bypass_ports_req[gid].req     = miss_req_valid[gid] & miss_req_bypass[gid];
    assign bypass_ports_req[gid].reqtype = g6lc_core_pkg::SINGLE_REQ;
    assign bypass_ports_req[gid].amo     = AMO_NONE;
    assign bypass_ports_req[gid].id      = 4'b1000 | 4'(gid);
    assign bypass_ports_req[gid].addr    = miss_req_addr[gid];
    assign bypass_ports_req[gid].wdata   = miss_req_wdata[gid];
    assign bypass_ports_req[gid].we      = miss_req_we[gid];
    assign bypass_ports_req[gid].be      = miss_req_be[gid];
    assign bypass_ports_req[gid].size    = miss_req_size[gid];

    assign bypass_gnt_o[gid]             = bypass_ports_rsp[gid].gnt;
    assign bypass_valid_o[gid]           = bypass_ports_rsp[gid].valid;
    assign bypass_data_o[gid]            = bypass_ports_rsp[gid].rdata;
  end
  // AMO port has lowest priority
  assign bypass_ports_req[NR_PORTS] = amo_bypass_req;
  assign amo_bypass_rsp             = bypass_ports_rsp[NR_PORTS];

  // ----------------------
  // Arbitrate bypass ports
  // ----------------------
  axi_adapter_arbiter #(
      .NR_PORTS           (NR_BYPASS_PORTS),
      .MAX_OUTSTANDING_REQ(G6LCCfg.MaxOutstandingStores),
      .req_t              (bypass_req_t),
      .rsp_t              (bypass_rsp_t)
  ) i_bypass_arbiter (
      .clk_i (clk_i),
      .rst_ni(rst_ni),
      // Master Side
      .req_i (bypass_ports_req),
      .rsp_o (bypass_ports_rsp),
      // Slave Side
      .req_o (bypass_adapter_req),
      .rsp_i (bypass_adapter_rsp)
  );

  // ----------------------
  // Bypass AXI Interface
  // ----------------------
  // Cast bypass_adapter_req.addr to axi_adapter port size
  logic [G6LCCfg.XLEN-1:0] bypass_addr;
  assign bypass_addr = bypass_adapter_req.addr;

  axi_adapter #(
      .G6LCCfg              (G6LCCfg),
      .DATA_WIDTH           (64),
      .CACHELINE_BYTE_OFFSET(G6LCCfg.DCACHE_OFFSET_WIDTH),
      .axi_req_t            (axi_req_t),
      .axi_rsp_t            (axi_rsp_t)
  ) i_bypass_axi_adapter (
      .clk_i(clk_i),
      .rst_ni(rst_ni),
      .req_i(bypass_adapter_req.req),
      .type_i(bypass_adapter_req.reqtype),
      .amo_i(bypass_adapter_req.amo),
      .id_i(({{G6LCCfg.AxiIdWidth - 4{1'b0}}, bypass_adapter_req.id})),
      .addr_i(bypass_addr),
      .wdata_i(bypass_adapter_req.wdata),
      .we_i(bypass_adapter_req.we),
      .be_i(bypass_adapter_req.be),
      .size_i(bypass_adapter_req.size),
      .gnt_o(bypass_adapter_rsp.gnt),
      .valid_o(bypass_adapter_rsp.valid),
      .rdata_o(bypass_adapter_rsp.rdata),
      .id_o(),  // not used, single outstanding request in arbiter
      .critical_word_o(),  // not used for single requests
      .critical_word_valid_o(),  // not used for single requests
      .axi_req_o(axi_bypass_o),
      .axi_resp_i(axi_bypass_i)
  );

  // ----------------------
  // Cache Line AXI Refill
  // ----------------------
  // Cast req_fsm_miss_addr to axi_adapter port size
  logic [G6LCCfg.XLEN-1:0] miss_addr;
  assign miss_addr = req_fsm_miss_addr;

  axi_adapter #(
      .G6LCCfg              (G6LCCfg),
      .DATA_WIDTH           (G6LCCfg.DCACHE_LINE_WIDTH),
      .CACHELINE_BYTE_OFFSET(G6LCCfg.DCACHE_OFFSET_WIDTH),
      .axi_req_t            (axi_req_t),
      .axi_rsp_t            (axi_rsp_t)
  ) i_miss_axi_adapter (
      .clk_i,
      .rst_ni,
      .req_i                (req_fsm_miss_valid),
      .type_i               (req_fsm_miss_req),
      .amo_i                (AMO_NONE),
      .gnt_o                (gnt_miss_fsm),
      .addr_i               (miss_addr),
      .we_i                 (req_fsm_miss_we),
      .wdata_i              (req_fsm_miss_wdata),
      .be_i                 (req_fsm_miss_be),
      .size_i               (req_fsm_miss_size),
      .id_i                 ({{G6LCCfg.AxiIdWidth - 4{1'b0}}, 4'b0111}),
      .valid_o              (valid_miss_fsm),
      .rdata_o              (data_miss_fsm),
      .id_o                 (),
      .critical_word_o      (critical_word_o),
      .critical_word_valid_o(critical_word_valid_o),
      .axi_req_o            (axi_data_o),
      .axi_resp_i           (axi_data_i)
  );

  // -----------------
  // Replacement LFSR
  // -----------------
  lfsr_8bit #(
      .WIDTH(G6LCCfg.DCACHE_SET_ASSOC)
  ) i_lfsr (
      .en_i          (lfsr_enable),
      .refill_way_oh (lfsr_oh),
      .refill_way_bin(lfsr_bin),
      .*
  );

  // -----------------
  // Struct Split
  // -----------------
  // Hack as system verilog support in modelsim seems to be buggy here
  always_comb begin
    automatic miss_req_t miss_req;

    for (int unsigned i = 0; i < NR_PORTS; i++) begin
      miss_req           = miss_req_t'(miss_req_i[i]);
      miss_req_valid[i]  = miss_req.valid;
      miss_req_bypass[i] = miss_req.bypass;
      miss_req_addr[i]   = miss_req.addr;
      miss_req_wdata[i]  = miss_req.wdata;
      miss_req_we[i]     = miss_req.we;
      miss_req_be[i]     = miss_req.be;
      miss_req_size[i]   = miss_req.size;
    end
  end
endmodule

// --------------
// AXI Arbiter
// --------------
//
// Description: Arbitrates access to AXI refill/bypass
//
module axi_adapter_arbiter #(
    parameter NR_PORTS = 4,
    parameter MAX_OUTSTANDING_REQ = 0,
    parameter type req_t = std_cache_pkg::bypass_req_t,
    parameter type rsp_t = std_cache_pkg::bypass_rsp_t
) (
    input  logic                clk_i,   // Clock
    input  logic                rst_ni,  // Asynchronous reset active low
    // Master ports
    input  req_t [NR_PORTS-1:0] req_i,
    output rsp_t [NR_PORTS-1:0] rsp_o,
    // Slave port
    output req_t                req_o,
    input  rsp_t                rsp_i
);

  localparam MAX_OUTSTANDING_CNT_WIDTH = $clog2(
      MAX_OUTSTANDING_REQ + 1
  ) > 0 ? $clog2(
      MAX_OUTSTANDING_REQ + 1
  ) : 1;

  typedef logic [MAX_OUTSTANDING_CNT_WIDTH-1:0] outstanding_cnt_t;

  enum logic {
    IDLE,
    SERVING
  }
      state_d, state_q;

  req_t req_d, req_q;
  logic [NR_PORTS-1:0] sel_d, sel_q;
  outstanding_cnt_t outstanding_cnt_d, outstanding_cnt_q;

  logic [NR_PORTS-1:0] req_flat, idle_first_oh, sel_q_oh;
  logic any_unselected_port_valid;

  for (genvar i = 0; i < NR_PORTS; i++) begin : gen_req_flat
    assign req_flat[i] = req_i[i].req;
    assign sel_q_oh[i] = (sel_q == i[$bits(sel_q)-1:0]);
    if (i == 0) begin : gen_f0
      assign idle_first_oh[0] = req_flat[0];
    end else begin : gen_fn
      assign idle_first_oh[i] = req_flat[i] & ~(|req_flat[i-1:0]);
    end
  end
  assign any_unselected_port_valid = |(req_flat & ~sel_q_oh);

  logic [$bits(sel_d)-1:0] idle_sel_idx;
  always_comb begin
    idle_sel_idx = sel_q;
    for (int unsigned i = 0; i < NR_PORTS; i++) begin
      if (idle_first_oh[i]) idle_sel_idx = i[$bits(sel_d)-1:0];
    end
  end

  req_t idle_pick_req, serv_pick_req;
  for (genvar gb = 0; gb < $bits(req_t); gb++) begin : gen_pick_bits
    logic [NR_PORTS-1:0] ib, sb;
    for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_p
      wire req_t rp = req_i[gp];
      assign ib[gp] = (|req_flat ? idle_first_oh[gp] : sel_q_oh[gp]) & rp[gb];
      assign sb[gp] = sel_q_oh[gp] & rp[gb];
    end
    assign idle_pick_req[gb] = |ib;
    assign serv_pick_req[gb] = |sb;
  end

  wire serv_reaccept = (state_q == SERVING) && !req_q.req && !any_unselected_port_valid &&
                       (outstanding_cnt_q != outstanding_cnt_t'(MAX_OUTSTANDING_REQ - 1)) &&
                       serv_pick_req.req;
  wire use_idle_req = (state_q == IDLE);
  for (genvar gc = 0; gc < ($bits(req_t) + 7) / 8; gc++) begin : gen_req_out
    localparam int unsigned LO = gc * 8;
    localparam int unsigned HI = ((LO + 7) < $bits(req_t)) ? (LO + 7) : ($bits(req_t) - 1);
    logic si, sr;
    assign si = use_idle_req;
    assign sr = serv_reaccept;
    assign req_o[HI:LO] = si ? idle_pick_req[HI:LO] :
                          sr ? serv_pick_req[HI:LO] : req_q[HI:LO];
  end

  always_comb begin
    req_d = req_o;
    if (req_o.req && rsp_i.gnt) req_d.req = 1'b0;
  end

  assign sel_d = (state_q == IDLE) ? idle_sel_idx : sel_q;

  wire cnt_inc = req_o.req && rsp_i.gnt;
  wire cnt_dec = (state_q == SERVING) && rsp_i.valid;
  wire outstanding_cnt_t cnt_plus1  = outstanding_cnt_q + 1'b1;
  wire outstanding_cnt_t cnt_minus1 = outstanding_cnt_q - 1'b1;
  always_comb begin
    unique case ({cnt_inc, cnt_dec})
      2'b10:   outstanding_cnt_d = cnt_plus1;
      2'b01:   outstanding_cnt_d = cnt_minus1;
      default: outstanding_cnt_d = outstanding_cnt_q;
    endcase
  end

  wire cnt_zero_after_dec = cnt_inc ? (outstanding_cnt_q == '0)
                                    : (outstanding_cnt_q == outstanding_cnt_t'(1));
  always_comb begin
    state_d = state_q;
    if (state_q == IDLE) begin
      if (|req_flat) state_d = SERVING;
    end else begin
      if (rsp_i.valid && cnt_zero_after_dec && (!req_o.req || rsp_i.gnt))
        state_d = IDLE;
    end
  end

  for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_rsp_ports
    assign rsp_o[gp].gnt = (state_q == IDLE)
        ? ((|req_flat ? idle_first_oh[gp] : sel_q_oh[gp]) & req_i[gp].req)
        : (serv_reaccept & sel_q_oh[gp]);
    assign rsp_o[gp].valid = (state_q == SERVING) & rsp_i.valid & sel_q_oh[gp];
    assign rsp_o[gp].rdata = sel_q_oh[gp] ? rsp_i.rdata : '0;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (~rst_ni) begin
      state_q           <= IDLE;
      sel_q             <= '0;
      outstanding_cnt_q <= '0;
    end else begin
      state_q           <= state_d;
      sel_q             <= sel_d;
      outstanding_cnt_q <= outstanding_cnt_d;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (~rst_ni) req_q <= '0;
    else         req_q <= req_d;
  end
  // ------------
  // Assertions
  // ------------

  //pragma translate_off
`ifndef VERILATOR
  // make sure that we eventually get an rvalid after we received a grant
  assert property (@(posedge clk_i) rsp_i.gnt |-> ##[1:$] rsp_i.valid)
  else begin
    $error("There was a grant without a rvalid");
    $stop();
  end
  // assert that there is no grant without a request or outstanding transactions
  assert property (@(negedge clk_i) rsp_i.gnt |-> req_o.req)
  else begin
    $error("There was a grant without a request.");
    $stop();
  end
  // assert that the address does not contain X when request is sent
  assert property (@(posedge clk_i) (req_o.req) |-> (!$isunknown(req_o.addr)))
  else begin
    $error("address contains X when request is set");
    $stop();
  end

`endif
  //pragma translate_on
endmodule

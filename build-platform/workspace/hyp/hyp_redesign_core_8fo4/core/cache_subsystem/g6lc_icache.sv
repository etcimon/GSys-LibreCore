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
// Modified by: Etienne Cimon
// Date: 15.08.2018
// Description: Instruction cache that is compatible with openpiton.
// U3: optional MRU way prediction for data-array chip-enable energy.
//
// Some notes:
//
// 1) refills always have the size of one cache line, except for accesses to the I/O region, which is mapped
//    to the top half of the physical address space (bit 39 = 1). the data width of the interface has the width
//    of one cache line, and hence the ifills can be transferred in a single cycle. note that the ifills must be
//    consumed unconditionally.
//
// 2) instruction fetches are always assumed to be aligned to 32bit (lower 2 bits are ignored)
//
// 3) NC accesses to I/O space are expected to return 32bit from memory.
//

// ---- Licensing provenance (see LICENSE, LICENSE.CERN-OHL-S, NOTICE) --------
// The original work of the copyright holders named above remains licensed
// under the license stated above, and that grant is unaffected.
// Modifications (c) 2026 Etienne Cimon: way prediction, RRIP replacement and coherent invalidation support.
// The upstream notice above is prose and declares no SPDX identifier, so the
// outbound offer is stated here as the file's single SPDX tag. See REUSE.toml.
// Etienne Cimon offers this file AS A WHOLE under:
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial


module g6lc_icache
  import g6lc_core_pkg::*;
  import wt_cache_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter type icache_areq_t = logic,
    parameter type icache_arsp_t = logic,
    parameter type icache_dreq_t = logic,
    parameter type icache_drsp_t = logic,
    parameter type icache_req_t = logic,
    parameter type icache_rtrn_t = logic,
    /// ID to be used for read transactions
    parameter logic [G6LCCfg.MEM_TID_WIDTH-1:0] RdTxId = '0
) (
    input logic clk_i,
    input logic rst_ni,
    /// reset value for the in-flight virtual fetch address
    input logic [G6LCCfg.VLEN-1:0] boot_addr_i,

    /// flush the icache, flush and kill have to be asserted together
    input  logic         flush_i,
    /// enable icache
    input  logic         en_i,
    /// to performance counter
    output logic         miss_o,
    // address translation requests
    input  icache_areq_t areq_i,
    output icache_arsp_t areq_o,
    // data requests
    input  icache_dreq_t dreq_i,
    output icache_drsp_t dreq_o,
    // refill port
    input  logic         mem_rtrn_vld_i,
    input  icache_rtrn_t mem_rtrn_i,
    output logic         mem_data_req_o,
    input  logic         mem_data_ack_i,
    output icache_req_t  mem_data_o
);

  // A139 design proposal; vocabulary: architecture/RTL-PIPELINE-PLANS.md.
  // svt-plan: begin g6lc_icache status=proposal target=10-adjusted-FO4
  // svt-plan: cone translated tag/hit selection feeds response, miss request
  // and next-state decisions; response token already identifies fetch ownership.
  // svt-plan: boundary bank tag/data read -> registered hit/miss descriptor
  // -> response or MSHR issue; precompute independent PMA/NC attributes.
  // svt-plan: carry token, VA/PA, tag/offset, selected data, exception,
  // cacheability and invalidation epoch through the same descriptor.
  // svt-plan: conflict kill stale responses and suppress refills invalidated
  // after lookup; a held miss cannot issue twice when memory is backpressured.
  // svt-plan: effect separates way compare from word selection and miss
  // arbitration; banking limits per-stage fanout instead of copying a global mux.
  // svt-plan: cost response/miss slots and fetch-hit latency; early fetch
  // prediction must cover the delay and reserve space for returning windows.
  // svt-plan: limit flush sweep, translation ownership and NC fetch behavior
  // stay synchronized; dreq ready is a capacity promise, not a delayed hint.
  // svt-plan: end
  // Re-pipelining contract (sv-timing A128; 52.5 adjusted FO4 on the
  // Nangate45 board): instruction cache: tag compare and fill FSM.
  // svt-pipe: require-contract
  // svt-pipe: protocol ic valid=en_i flush=flush_i
  // svt-pipe: no-cut on=cl_tag_q
  // svt-pipe: cycle ic q=cl_tag_q d=miss_o hold=en_i steps=1

  localparam ICACHE_OFFSET_WIDTH = $clog2(G6LCCfg.ICACHE_LINE_WIDTH / 8);
  localparam ICACHE_NUM_WORDS = 2 ** (G6LCCfg.ICACHE_INDEX_WIDTH - ICACHE_OFFSET_WIDTH);
  localparam ICACHE_CL_IDX_WIDTH = $clog2(ICACHE_NUM_WORDS);  // excluding byte offset

  // functions
  function automatic logic [G6LCCfg.ICACHE_SET_ASSOC-1:0] icache_way_bin2oh(
      input logic [G6LCCfg.ICACHE_SET_ASSOC_WIDTH-1:0] in);
    logic [G6LCCfg.ICACHE_SET_ASSOC-1:0] out;
    out     = '0;
    out[in] = 1'b1;
    return out;
  endfunction

  // signals
  logic cache_en_d, cache_en_q;  // cache is enabled
  logic [G6LCCfg.VLEN-1:0] vaddr_d, vaddr_q;
  logic paddr_is_nc;  // asserted if physical address is non-cacheable
  logic [G6LCCfg.ICACHE_SET_ASSOC-1:0] cl_hit;  // hit from tag compare
  logic cache_rden;  // triggers cache lookup
  logic cache_wren;  // triggers write to cacheline
  logic
      cmp_en_d,
      cmp_en_q;  // enable tag comparison in next cycle. used to cut long path due to NC signal.
  logic flush_d, flush_q;  // used to register and signal pending flushes

  // replacement strategy
  logic                                      update_lfsr;  // shift the LFSR
  logic [G6LCCfg.ICACHE_SET_ASSOC_WIDTH-1:0] inv_way;  // first non-valid encountered
  logic [G6LCCfg.ICACHE_SET_ASSOC_WIDTH-1:0] rnd_way;  // random index for replacement
  logic [G6LCCfg.ICACHE_SET_ASSOC_WIDTH-1:0] repl_way;  // way to replace
  logic [G6LCCfg.ICACHE_SET_ASSOC-1:0] repl_way_oh_d, repl_way_oh_q;  // way to replace (onehot)
  logic all_ways_valid;  // we need to switch repl strategy since all are valid

  // invalidations / flushing
  logic inv_en;  // incoming invalidations
  logic inv_d, inv_q;  // invalidation in progress
  logic flush_en, flush_done;  // used to flush cache entries
  logic [ICACHE_CL_IDX_WIDTH-1:0] flush_cnt_d, flush_cnt_q;  // used to flush cache entries

  // U3 way prediction (declared early: FSM + cl_req both use these)
  logic [G6LCCfg.ICACHE_SET_ASSOC-1:0] way_pred_oh;
  logic                                hit_data_read;
  logic                                force_all_ways_d, force_all_ways_q;
  logic [G6LCCfg.ICACHE_SET_ASSOC_WIDTH-1:0] way_pred_bin;
  logic [G6LCCfg.ICACHE_SET_ASSOC_WIDTH-1:0] hit_idx;

  // mem arrays
  logic                                cl_we;  // write enable to memory array
  logic [G6LCCfg.ICACHE_SET_ASSOC-1:0] cl_req;  // request to memory array
  logic [     ICACHE_CL_IDX_WIDTH-1:0] cl_index;  // this is a cache-line index, to memory array
  logic [ICACHE_OFFSET_WIDTH-1:0] cl_offset_d, cl_offset_q;  // offset in cache line
  logic [G6LCCfg.ICACHE_TAG_WIDTH-1:0] cl_tag_d, cl_tag_q;  // this is the cache tag
  logic [G6LCCfg.ICACHE_TAG_WIDTH-1:0]          cl_tag_rdata [G6LCCfg.ICACHE_SET_ASSOC-1:0]; // these are the tags coming from the tagmem
  logic [G6LCCfg.ICACHE_LINE_WIDTH-1:0]         cl_rdata     [G6LCCfg.ICACHE_SET_ASSOC-1:0]; // these are the cachelines coming from the cache
  logic [G6LCCfg.ICACHE_USER_LINE_WIDTH-1:0]    cl_ruser[G6LCCfg.ICACHE_SET_ASSOC-1:0]; // these are the cachelines coming from the user cache
  logic [G6LCCfg.ICACHE_SET_ASSOC-1:0][G6LCCfg.FETCH_WIDTH-1:0] cl_sel;  // selected word from each cacheline
  logic [G6LCCfg.ICACHE_SET_ASSOC-1:0][G6LCCfg.FETCH_USER_WIDTH-1:0] cl_user;  // selected word from each cacheline
  logic [G6LCCfg.ICACHE_SET_ASSOC-1:0] vld_req;  // bit enable for valid regs
  logic vld_we;  // valid bits write enable
  logic [G6LCCfg.ICACHE_SET_ASSOC-1:0] vld_wdata;  // valid bits to write
  logic [G6LCCfg.ICACHE_SET_ASSOC-1:0] vld_rdata;  // valid bits coming from valid regs
  logic [ICACHE_CL_IDX_WIDTH-1:0] vld_addr;  // valid bit

  // cpmtroller FSM
  typedef enum logic [2:0] {
    FLUSH,
    IDLE,
    READ,
    READ_V,    // hyp8: response presentation, +1 behind the token echo
    READ_LB,   // hyp8: 1-cycle same-line upper-half response presentation
    MISS,
    NC_HI_REQ, // hyp8: 2nd 64b single-beat read for 128b fetch from NC memory
    KILL_MISS
  } state_e;
  state_e state_d, state_q;

  localparam bit LB_EN = G6LCCfg.IcacheLineBufEn &&
                         (G6LCCfg.ICACHE_LINE_WIDTH == 128) &&
                         (G6LCCfg.FETCH_WIDTH == 64);
  localparam bit NC_128 = (G6LCCfg.FETCH_WIDTH == 128) &&
                          (G6LCCfg.AxiDataWidth == 64);
  logic                            lb_vld_d, lb_vld_q;
  logic [G6LCCfg.VLEN-1:0]         lb_va_d, lb_va_q;
  logic [G6LCCfg.FETCH_WIDTH-1:0]  lb_data_d, lb_data_q;
  logic [G6LCCfg.FETCH_USER_WIDTH-1:0] lb_user_d, lb_user_q;
  logic                            miss_hi_allow_d, miss_hi_allow_q;
  logic                            hi_allow, lb_req_hit;
  logic                            nc_hi_d, nc_hi_q;
  logic [63:0]                     nc_lo_d, nc_lo_q;

  // hyp8: icache response staging. The tag compare and way-hit select run
  // in READ against the SRAM outputs; the response record (selected data,
  // user word, fetch exception) registers at the verdict edge and READ_V
  // presents valid/data one cycle later, behind the same 2-bit token the
  // request echoed at accept — the frontend consumes the response only on
  // a matching token, so the added cycle cannot mispair streams.
  logic [G6LCCfg.FETCH_WIDTH-1:0]      rsp_data_d, rsp_data_q;
  logic [G6LCCfg.FETCH_USER_WIDTH-1:0] rsp_user_d, rsp_user_q;
  logic [$bits(dreq_o.ex)-1:0]         rsp_ex_d, rsp_ex_q;
  logic [G6LCCfg.FETCH_WIDTH-1:0]      dreq_data_sel;
  logic [G6LCCfg.FETCH_WIDTH-1:0]      dreq_data_slice;
  logic [G6LCCfg.FETCH_USER_WIDTH-1:0] dreq_user_sel;
  logic [G6LCCfg.FETCH_USER_WIDTH-1:0] dreq_user_miss;

  ///////////////////////////////////////////////////////
  // address -> cl_index mapping, interface plumbing
  ///////////////////////////////////////////////////////

  // extract tag from physical address, check if NC
  

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_icache  region=4326  makespan=4.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: token_q  ready_cycle=1  ready_fo4=4.500  OpenSTA: report_timing -from clk_i -to token_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     token_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node14885 c=3.50 slack=1.00 */
//     /* node14886 c=4.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_icache  region=4351  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: cache_en_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to cache_en_q
// order expect: cl_offset_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to cl_offset_q
// order expect: cl_tag_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to cl_tag_q
// order expect: cmp_en_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to cmp_en_q
// order expect: flush_cnt_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to flush_cnt_q
// order expect: flush_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to flush_q
// order expect: force_all_ways_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to force_all_ways_q
// order expect: inv_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to inv_q
// order expect: repl_way_oh_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to repl_way_oh_q
// order expect: state_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to state_q
// order expect: vaddr_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to vaddr_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     cache_en_q <= …; // sv-timing: cycle 1/1 on clk_i
//     cl_offset_q <= …; // sv-timing: cycle 1/1 on clk_i
//     cl_tag_q <= …; // sv-timing: cycle 1/1 on clk_i
//     cmp_en_q <= …; // sv-timing: cycle 1/1 on clk_i
//     flush_cnt_q <= …; // sv-timing: cycle 1/1 on clk_i
//     flush_q <= …; // sv-timing: cycle 1/1 on clk_i
//     force_all_ways_q <= …; // sv-timing: cycle 1/1 on clk_i
//     inv_q <= …; // sv-timing: cycle 1/1 on clk_i
//     repl_way_oh_q <= …; // sv-timing: cycle 1/1 on clk_i
//     state_q <= …; // sv-timing: cycle 1/1 on clk_i
//     vaddr_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node14966 c=3.50 slack=0.00 */
//     /* node14967 c=3.50 slack=0.00 */
//     /* node14968 c=3.50 slack=0.00 */
//     /* node14969 c=3.50 slack=0.00 */
//     /* node14970 c=3.50 slack=0.00 */
//     /* node14971 c=3.50 slack=0.00 */
//     /* node14972 c=3.50 slack=0.00 */
//     /* node14973 c=3.50 slack=0.00 */
//     /* node14974 c=3.50 slack=0.00 */
//     /* node14975 c=3.50 slack=0.00 */
//     /* node14976 c=3.50 slack=0.00 */
//     /* node14977 c=3.50 slack=0.00 */
//     /* node14978 c=3.50 slack=0.00 */
//     /* node14979 c=3.50 slack=0.00 */
//     /* node14980 c=3.50 slack=0.00 */
//     /* node14981 c=3.50 slack=0.00 */
//     /* node14982 c=3.50 slack=0.00 */
//     /* node14983 c=3.50 slack=0.00 */
//     /* node14984 c=3.50 slack=0.00 */
//     /* node14985 c=3.50 slack=0.00 */
//     /* node14986 c=3.50 slack=0.00 */
//     /* node14987 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
  // Inline wire region check (zero multi-assign hop chain!)
  wire [G6LCCfg.ICACHE_TAG_WIDTH-1:0] areq_tag_w =
      areq_i.fetch_paddr[G6LCCfg.ICACHE_TAG_WIDTH+G6LCCfg.ICACHE_INDEX_WIDTH-1:G6LCCfg.ICACHE_INDEX_WIDTH];
  assign cl_tag_d = areq_i.fetch_valid ? areq_tag_w : cl_tag_q;

  wire [63:0] ic_areq_pa64 = {{64 - G6LCCfg.PLEN{1'b0}}, areq_tag_w, {G6LCCfg.ICACHE_INDEX_WIDTH{1'b0}}};
  logic [config_pkg::NrMaxRules-1:0] ic_cach_rule_hit;
  for (genvar rk = 0; rk < config_pkg::NrMaxRules; rk++) begin : gen_ic_cach_rule
    if (rk < G6LCCfg.NrCachedRegionRules) begin : gen_active_rule
      localparam logic [63:0] R_BASE = G6LCCfg.CachedRegionAddrBase[rk];
      localparam logic [63:0] R_LEN  = G6LCCfg.CachedRegionLength[rk];
      localparam logic [64:0] R_END  = 65'(R_BASE) + 65'(R_LEN);
      localparam bit          R_POT  = (R_LEN != 64'd0) && ((R_LEN & (R_LEN - 64'd1)) == 64'd0) &&
                                       ((R_BASE & (R_LEN - 64'd1)) == 64'd0);
      if (R_POT) begin : gen_pot
        localparam logic [63:0] R_MASK = ~(R_LEN - 64'd1);
        wire [63:0] masked_pa = ic_areq_pa64 & R_MASK;
        assign ic_cach_rule_hit[rk] =
            ((masked_pa[15:0]  == R_BASE[15:0])  & (masked_pa[31:16] == R_BASE[31:16])) &
            ((masked_pa[47:32] == R_BASE[47:32]) & (masked_pa[63:48] == R_BASE[63:48]));
      end else begin : gen_gen
        wire ge0   = (ic_areq_pa64[15:0]  >= R_BASE[15:0]);
        wire gt1   = (ic_areq_pa64[31:16] >  R_BASE[31:16]);
        wire eq1   = (ic_areq_pa64[31:16] == R_BASE[31:16]);
        wire gt2   = (ic_areq_pa64[47:32] >  R_BASE[47:32]);
        wire eq2   = (ic_areq_pa64[47:32] == R_BASE[47:32]);
        wire gt3   = (ic_areq_pa64[63:48] >  R_BASE[63:48]);
        wire eq3   = (ic_areq_pa64[63:48] == R_BASE[63:48]);
        wire is_ge = (gt3 | (eq3 & gt2)) | ((eq3 & eq2) & (gt1 | (eq1 & ge0)));

        wire lt0   = (ic_areq_pa64[15:0]  <  R_END[15:0]);
        wire lt1   = (ic_areq_pa64[31:16] <  R_END[31:16]);
        wire e1    = (ic_areq_pa64[31:16] == R_END[31:16]);
        wire lt2   = (ic_areq_pa64[47:32] <  R_END[47:32]);
        wire e2    = (ic_areq_pa64[47:32] == R_END[47:32]);
        wire lt3   = ({1'b0, ic_areq_pa64[63:48]} <  R_END[64:48]);
        wire e3    = ({1'b0, ic_areq_pa64[63:48]} == R_END[64:48]);
        wire is_lt = (lt3 | (e3 & lt2)) | ((e3 & e2) & (lt1 | (e1 & lt0)));
        assign ic_cach_rule_hit[rk] = is_ge & is_lt;
      end
    end else begin : gen_unused_rule
      assign ic_cach_rule_hit[rk] = 1'b0;
    end
  end
  localparam bit IC_ZERO_IN_CACH =
      ((G6LCCfg.NrCachedRegionRules > 0) && (G6LCCfg.CachedRegionAddrBase[0] == 64'h0) && (G6LCCfg.CachedRegionLength[0] != 64'h0)) ||
      ((G6LCCfg.NrCachedRegionRules > 1) && (G6LCCfg.CachedRegionAddrBase[1] == 64'h0) && (G6LCCfg.CachedRegionLength[1] != 64'h0));
  localparam logic IC_RESET_TAG_NC = ~IC_ZERO_IN_CACH;
  wire areq_tag_nc = ~(|ic_cach_rule_hit);
  logic cl_tag_nc_q, cl_tag_nc_d;
  assign cl_tag_nc_d = areq_i.fetch_valid ? areq_tag_nc : cl_tag_nc_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_tag_nc_reg
    if (!rst_ni) cl_tag_nc_q <= IC_RESET_TAG_NC;
    else         cl_tag_nc_q <= cl_tag_nc_d;
  end
  wire paddr_q_is_nc = (~cache_en_q) | cl_tag_nc_q;
  assign paddr_is_nc = (~cache_en_q) | cl_tag_nc_d;

  // pass exception through
  // hyp8: in READ_V/READ_LB the exception rides the registered response record.
  assign dreq_o.ex = ((state_q == READ_V) || (state_q == READ_LB))
                     ? rsp_ex_q : areq_i.fetch_exception;

  // Same accept as dreq_o.ready: IDLE when not flushing or blocked on an
  // inval return, and READ_V/READ_LB when the stream is not killed. Named here so
  // the address mux does not wait on the FSM procedure. The port ready
  // is still that procedure, and it matches this expression.
  logic fetch_accept, read_v_accept;
  logic acc0, acc1, acc2, acc3;
  logic [63:0] vaddr_bits;
  logic idle_can_acc;
  assign idle_can_acc  = (state_q == IDLE) & ~(flush_q | flush_i) & ~(en_i & ~cache_en_q);
  assign read_v_accept = ((state_q == READ_V) | (state_q == READ_LB)) &
                         ~(dreq_i.kill_s1 | dreq_i.kill_s2);
  assign fetch_accept  = (idle_can_acc & ~mem_rtrn_vld_i) | read_v_accept;
  assign acc0 = fetch_accept & dreq_i.req;
  assign acc1 = fetch_accept & dreq_i.req;
  assign acc2 = fetch_accept & dreq_i.req;
  assign acc3 = fetch_accept & dreq_i.req;
  for (genvar b = 0; b < 64; b++) begin : gen_vaddr
    if (b < 16) begin : gen_b0
      assign vaddr_bits[b] = acc0 ? dreq_i.vaddr[b] : vaddr_q[b];
    end else if (b < 32) begin : gen_b1
      assign vaddr_bits[b] = acc1 ? dreq_i.vaddr[b] : vaddr_q[b];
    end else if (b < 48) begin : gen_b2
      assign vaddr_bits[b] = acc2 ? dreq_i.vaddr[b] : vaddr_q[b];
    end else begin : gen_b3
      assign vaddr_bits[b] = acc3 ? dreq_i.vaddr[b] : vaddr_q[b];
    end
  end
  assign vaddr_d = vaddr_bits;
  // pragma translate_off
  initial assert (G6LCCfg.VLEN == 64);
  // pragma translate_on
  // I4xi: use the latched request address (vaddr_q) for tag compare, MMU/PMP
  // request, and I$ response vaddr. vaddr_d is the next address before it has
  // been registered; using it for compare/ready created a Verilator
  // active-region convergence loop:
  //   vaddr_d -> cl_index -> cl_hit -> dreq_o.ready -> vaddr_d -> ...
  // This makes the I$ a two-cycle hit (request in IDLE, hit in READ).
  // With I4xj having cut cl_hit -> dreq_o.ready and pmp_data_if registering
  // the fetch translation alongside if_fetch_vaddr_q (1-cycle verdict),
  // presenting vaddr_d here launches the next request's MMU/PMP lookup in
  // READ_V alongside the SRAM index read (cl_index) so the verdict lands on
  // cycle 1 of READ (2-cycle streaming cadence instead of 3).
`ifdef G6LC_MUT_ICACHE_LATE_ATRANS
  assign areq_o.fetch_vaddr = (vaddr_q >> 3) << 3;
`else
  logic atrans_use_next;
  assign atrans_use_next = read_v_accept & dreq_i.req;
  assign areq_o.fetch_vaddr = atrans_use_next
      ? {dreq_i.vaddr[G6LCCfg.VLEN-1:3], 3'b000}
      : {vaddr_q[G6LCCfg.VLEN-1:3], 3'b000};
`endif

  // split virtual address into index and offset to address cache arrays
  //
  // I4xk: this MUST be vaddr_d, not vaddr_q. The array read (`cache_rden`) is
  // launched in IDLE, in the same cycle the request arrives, but `vaddr_d` only
  // becomes `vaddr_q` at the next edge -- so indexing with vaddr_q reads the
  // PREVIOUS request's line while READ then compares and returns it as the
  // current one. ICACHE_OFFSET_WIDTH is $clog2(128/8)=4 here, so bit 4 is the
  // line-index LSB and the resulting skew is exactly one cache line: the core is
  // handed the bytes from `addr - 0x10`. That is an I1/I2 violation (decode is a
  // function of bytes and address alone) and it made the machine execute
  // instructions offset from its own PC -- observed as `csrw mtvec` never
  // executing, so traps vectored to the reset vector instead of the handler.
  //
  // Using vaddr_d here does NOT reinstate the convergence loop that I4xi was
  // added to break. That loop was
  //     vaddr_d -> cl_index -> cl_hit -> dreq_o.ready -> vaddr_d
  // and I4xj already cut its `cl_hit -> ready` edge by removing `dreq_o.ready`
  // from the READ hit branch; in IDLE `dreq_o.ready` is an unconditional 1'b1
  // that does not depend on cl_hit. With that edge gone the index no longer
  // participates in any cycle, so the correct address can be used again.
  // `cl_offset_d` (the word-within-line select) already keys off `dreq_i.vaddr`,
  // i.e. the same arriving address, so index and offset are now consistent:
  // read in IDLE with the arriving address, compare and respond in READ with
  // that same address once latched.
  assign cl_index = vaddr_d[G6LCCfg.ICACHE_INDEX_WIDTH-1:ICACHE_OFFSET_WIDTH];


  // hyp8 fetch is 64 bits (align 3) and the line offset is 4 bits.
  // A shift by FETCH_ALIGN_BITS does not fold. Clear the low 3 bits.
  // pragma translate_off
  initial begin
    assert (G6LCCfg.FETCH_ALIGN_BITS == 3 || G6LCCfg.FETCH_ALIGN_BITS == 4);
    assert (ICACHE_OFFSET_WIDTH == 4);
    assert (G6LCCfg.NOCType == config_pkg::NOC_TYPE_AXI4_ATOP);
  end
  // pragma translate_on
  if (G6LCCfg.FETCH_WIDTH == 128) begin : gen_axi_offset_128
    assign cl_offset_d = '0;
    assign mem_data_o.paddr = (paddr_is_nc)
        ? {cl_tag_d, vaddr_q[G6LCCfg.ICACHE_INDEX_WIDTH-1:4], (vaddr_q[3] | nc_hi_q), 3'b0}
        : {cl_tag_d, vaddr_q[G6LCCfg.ICACHE_INDEX_WIDTH-1:ICACHE_OFFSET_WIDTH], {ICACHE_OFFSET_WIDTH{1'b0}}};
  end else begin : gen_axi_offset
    // if we generate a noncacheable access, the word will be at offset 0 or 4 in the cl coming from memory
    assign cl_offset_d = ( fetch_accept & dreq_i.req)      ? {dreq_i.vaddr[3], 3'b0} :
                         ( paddr_is_nc  & mem_data_req_o ) ? {{ICACHE_OFFSET_WIDTH-3{1'b0}}, cl_offset_q[2], 2'b0} : // needed since we transfer 32bit over a 64bit AXI bus in this case
        cl_offset_q;
    // request word address instead of cl address in case of NC access
    assign mem_data_o.paddr = (paddr_is_nc) ? {cl_tag_d, vaddr_q[G6LCCfg.ICACHE_INDEX_WIDTH-1:3], 3'b0} :                                         // align to 64bit
        {cl_tag_d, vaddr_q[G6LCCfg.ICACHE_INDEX_WIDTH-1:ICACHE_OFFSET_WIDTH], {ICACHE_OFFSET_WIDTH{1'b0}}}; // align to cl
  end
  if (1'b0) begin : gen_piton_offset
    // icache fills are either cachelines or 4byte fills, depending on whether they go to the Piton I/O space or not.
    // since the piton cache system replicates the data, we can always index the full CL
    assign cl_offset_d = (fetch_accept & dreq_i.req) ? {dreq_i.vaddr >> 2, 2'b0} : cl_offset_q;

    // request word address instead of cl address in case of NC access
    assign mem_data_o.paddr = (paddr_is_nc) ? {cl_tag_d, vaddr_q[G6LCCfg.ICACHE_INDEX_WIDTH-1:2], 2'b0} :                                         // align to 32bit
        {cl_tag_d, vaddr_q[G6LCCfg.ICACHE_INDEX_WIDTH-1:ICACHE_OFFSET_WIDTH], {ICACHE_OFFSET_WIDTH{1'b0}}}; // align to cl
  end


  assign mem_data_o.tid = RdTxId;

  assign mem_data_o.nc  = paddr_is_nc;
  // way that is being replaced
  assign mem_data_o.way = repl_way;
  // present the latched request address (vaddr_q) on the response interface.
  // vaddr_d is the next un-registered address; using it for the response
  // mis-associates data with an un-served request and feeds a combinational
  // loop through the branch-predictor same-window check.
  assign dreq_o.vaddr   = vaddr_q;

  // Echo the accepted request's ownership token on the response so the
  // frontend can distinguish a stale return from a same-address refetch.
  logic [1:0] token_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      token_q <= '0;
    end else if (fetch_accept & dreq_i.req) begin
      token_q <= dreq_i.token;
    end
  end
  assign dreq_o.token   = token_q;

  // invalidations take two cycles
  assign inv_d          = inv_en;

  ///////////////////////////////////////////////////////
  // main control logic
  ///////////////////////////////////////////////////////
  // Elaboration-specialized non-idempotent region check + chunked lb_va_q equality (<20 FO4)
  wire [63:0] ic_ni_pa64 = {{64 - G6LCCfg.PLEN{1'b0}}, areq_i.fetch_paddr[G6LCCfg.PLEN-1:1], 1'b0};
  logic [config_pkg::NrMaxRules-1:0] ic_ni_rule_hit;
  for (genvar rk = 0; rk < config_pkg::NrMaxRules; rk++) begin : gen_ic_ni_rule
    if (rk < G6LCCfg.NrNonIdempotentRules) begin : gen_active_ni
      localparam logic [63:0] R_BASE = G6LCCfg.NonIdempotentAddrBase[rk];
      localparam logic [63:0] R_LEN  = G6LCCfg.NonIdempotentLength[rk];
      localparam logic [64:0] R_END  = 65'(R_BASE) + 65'(R_LEN);
      localparam bit          R_POT  = (R_LEN != 64'd0) && ((R_LEN & (R_LEN - 64'd1)) == 64'd0) &&
                                       ((R_BASE & (R_LEN - 64'd1)) == 64'd0);
      if (R_POT) begin : gen_pot_ni
        localparam logic [63:0] R_MASK = ~(R_LEN - 64'd1);
        wire [63:0] mpa = ic_ni_pa64 & R_MASK;
        assign ic_ni_rule_hit[rk] =
            ((mpa[15:0]  == R_BASE[15:0])  & (mpa[31:16] == R_BASE[31:16])) &
            ((mpa[47:32] == R_BASE[47:32]) & (mpa[63:48] == R_BASE[63:48]));
      end else begin : gen_cmp_ni
        wire ge0 = (ic_ni_pa64[15:0]  >= R_BASE[15:0]);
        wire gt1 = (ic_ni_pa64[31:16] >  R_BASE[31:16]);
        wire eq1 = (ic_ni_pa64[31:16] == R_BASE[31:16]);
        wire gt2 = (ic_ni_pa64[47:32] >  R_BASE[47:32]);
        wire eq2 = (ic_ni_pa64[47:32] == R_BASE[47:32]);
        wire gt3 = (ic_ni_pa64[63:48] >  R_BASE[63:48]);
        wire eq3 = (ic_ni_pa64[63:48] == R_BASE[63:48]);
        wire is_ge = (gt3 | (eq3 & gt2)) | ((eq3 & eq2) & (gt1 | (eq1 & ge0)));

        wire lt0 = (ic_ni_pa64[15:0]  <  R_END[15:0]);
        wire lt1 = (ic_ni_pa64[31:16] <  R_END[31:16]);
        wire e1  = (ic_ni_pa64[31:16] == R_END[31:16]);
        wire lt2 = (ic_ni_pa64[47:32] <  R_END[47:32]);
        wire e2  = (ic_ni_pa64[47:32] == R_END[47:32]);
        wire lt3 = ({1'b0, ic_ni_pa64[63:48]} <  R_END[64:48]);
        wire e3  = ({1'b0, ic_ni_pa64[63:48]} == R_END[64:48]);
        wire is_lt = (lt3 | (e3 & lt2)) | ((e3 & e2) & (lt1 | (e1 & lt0)));
        assign ic_ni_rule_hit[rk] = is_ge & is_lt;
      end
    end else begin : gen_unused_ni
      assign ic_ni_rule_hit[rk] = 1'b0;
    end
  end
  logic addr_ni;
  assign addr_ni = |ic_ni_rule_hit;
  assign hi_allow = ~areq_i.fetch_paddr[0];
  logic flush_pend;
  assign flush_pend = flush_q | flush_i;
  wire [63:0] lb_va_req_p = 64'(dreq_i.vaddr[G6LCCfg.VLEN-1:3]);
  wire [63:0] lb_va_q_p   = 64'(lb_va_q[G6LCCfg.VLEN-1:3]);
  wire lb_va_eq = ((lb_va_req_p[15:0]  == lb_va_q_p[15:0])  & (lb_va_req_p[31:16] == lb_va_q_p[31:16])) &
                  ((lb_va_req_p[47:32] == lb_va_q_p[47:32]) & (lb_va_req_p[63:48] == lb_va_q_p[63:48]));
  assign inv_en     = mem_rtrn_vld_i & (mem_rtrn_i.rtype == ICACHE_INV_REQ);
  assign lb_req_hit = (LB_EN && lb_vld_q && cache_en_q) && !(flush_pend | inv_en | inv_q) && lb_va_eq;

  logic fetch_ok, hit_arm, read_miss_arm, nc_hi_req_arm;
  wire ni_spec_ok   = !G6LCCfg.NonIdemPotenceEn | ~dreq_i.spec | areq_i.fetch_exception.valid | ~addr_ni;
  assign fetch_ok   = areq_i.fetch_valid & ni_spec_ok;
  wire any_cl_hit   = |cl_hit;
  assign hit_arm    = ((any_cl_hit & cache_en_q) | areq_i.fetch_exception.valid) & ~inv_q;
  assign read_miss_arm = ((state_q == READ) & ~flush_pend & ~dreq_i.kill_s2 & ~inv_q) &
                         (fetch_ok & ~hit_arm);
  assign nc_hi_req_arm = NC_128 && (state_q == NC_HI_REQ) && !flush_pend &&
                         !dreq_i.kill_s1 && !inv_q;
  assign mem_data_req_o = read_miss_arm | nc_hi_req_arm;

  // Split p_fsm into independent wire/assign owners (<20 FO4 — H-PT1, zero hop inflation)
  wire is_st_flush   = (state_q == FLUSH);
  wire is_st_idle    = (state_q == IDLE);
  wire is_st_read    = (state_q == READ);
  wire is_st_read_v  = (state_q == READ_V);
  wire is_st_read_lb = (state_q == READ_LB);
  wire is_st_miss    = (state_q == MISS);
  wire is_st_nchi    = (state_q == NC_HI_REQ);
  wire is_st_kmiss   = (state_q == KILL_MISS);

  assign flush_en   = is_st_flush;
  assign cache_en_d = (is_st_flush & flush_done) ? en_i : (cache_en_q & en_i);

  wire idle_block    = flush_pend | (en_i & ~cache_en_q);
  wire rv_ready_ok   = (is_st_read_v | is_st_read_lb) & ~(dreq_i.kill_s1 | dreq_i.kill_s2);
  assign dreq_o.ready = (is_st_idle & ~idle_block & ~mem_rtrn_vld_i) | rv_ready_ok;

  wire read_way_reread = G6LCCfg.WayPredEn && (G6LCCfg.ICACHE_SET_ASSOC > 1) &&
                         any_cl_hit && !hit_data_read && !areq_i.fetch_exception.valid;
  wire read_hit_go     = is_st_read & ~flush_pend & fetch_ok & hit_arm;
  wire rv_next_req     = rv_ready_ok & dreq_i.req;

  assign force_all_ways_d = read_hit_go & read_way_reread;
  assign cache_rden = (is_st_idle & ~idle_block & ~mem_rtrn_vld_i & dreq_i.req) |
                      (is_st_read & (cache_en_q | (read_hit_go & read_way_reread))) |
                      (rv_next_req & ~lb_req_hit);
  // Compact late-select cones for miss_o, nc_lo_d, nc_hi_d, lb_*_d, and cl_req (<19 FO4!)
  assign cmp_en_d = ((is_st_idle | is_st_read_v | is_st_read_lb) & cache_en_q) |
                    (is_st_read & ((cache_en_q & ~read_miss_arm) |
                                   (read_hit_go & read_way_reread)));
  wire miss_ack_cand = (state_q == READ) & ~flush_pend & ~dreq_i.kill_s2 & ~inv_q &
                       mem_data_ack_i & areq_i.fetch_valid & ni_spec_ok & ~hit_arm;
  assign miss_o = (~cache_en_q | areq_tag_nc) ? 1'b0 : miss_ack_cand;

  wire ifill_ack     = mem_rtrn_vld_i & (mem_rtrn_i.rtype == ICACHE_IFILL_ACK);
  wire miss_nc_step1 = NC_128 & paddr_q_is_nc & ~vaddr_q[3] & miss_hi_allow_q & ~nc_hi_q;
  assign cache_wren  = ifill_ack & ~paddr_q_is_nc & ~flush_pend &
                       ((is_st_miss & ~miss_nc_step1) | is_st_kmiss);

  assign miss_hi_allow_d = (read_miss_arm & mem_data_ack_i) ? hi_allow : miss_hi_allow_q;

  // Lane-split nc_lo_d (4x16b) to eliminate 64-bit mux fanout penalty!
  wire nc_lo_cap = is_st_miss & ifill_ack & miss_nc_step1 & ~(dreq_i.kill_s1 | flush_pend);
  for (genvar gl = 0; gl < 4; gl++) begin : gen_nc_lo_lane
    wire cap_l = nc_lo_cap;
    assign nc_lo_d[16*gl +: 16] = cap_l ? mem_rtrn_i.data[16*gl +: 16] : nc_lo_q[16*gl +: 16];
  end

  wire nc_hi_clr_noack = ((is_st_miss | is_st_nchi) & (dreq_i.kill_s1 | flush_pend)) |
                         (is_st_kmiss & ifill_ack);
  wire nc_hi_non_read  = (is_st_miss & ifill_ack) ? nc_lo_cap :
                         (nc_hi_clr_noack ? 1'b0 : nc_hi_q);
  assign nc_hi_d = (read_miss_arm & mem_data_ack_i) ? 1'b0 : nc_hi_non_read;

  // Simplify lb_set_hit algebraically: hit_arm & ~fetch_ex.valid & ~paddr_is_nc
  // === any_cl_hit & cache_en_q & ~inv_q & ~fetch_ex.valid & ~areq_tag_nc!
  wire lb_hit_base = LB_EN & is_st_read & ~flush_pend & ~dreq_i.kill_s1 &
                     ~areq_i.fetch_exception.valid & cache_en_q & ~inv_q &
                     hi_allow & ~cl_offset_q[3] & ~read_way_reread;
  wire lb_set_hit  = lb_hit_base & any_cl_hit & fetch_ok & ~areq_tag_nc;
  wire lb_set_miss = LB_EN & is_st_miss & ifill_ack & ~miss_nc_step1 &
                     ~(dreq_i.kill_s1 | flush_pend) & ~paddr_q_is_nc & miss_hi_allow_q & ~cl_offset_q[3];
  wire lb_clr_all  = flush_pend | flush_en | inv_en | inv_q | ~cache_en_q | ~en_i | dreq_i.kill_s1 |
                     (ifill_ack & ~paddr_q_is_nc &
                      ((is_st_miss & ~miss_nc_step1 & ~(miss_hi_allow_q & ~cl_offset_q[3])) | is_st_kmiss));
  wire lb_consume  = ((is_st_idle & ~idle_block & ~mem_rtrn_vld_i & dreq_i.req) | rv_next_req) & lb_req_hit;

  assign lb_vld_d = ~lb_clr_all & (lb_set_hit | lb_set_miss | (lb_vld_q & ~lb_consume));
  logic [63:0] hit_hi64_or;
  wire [G6LCCfg.VLEN-1:0] lb_va_new = {vaddr_q[G6LCCfg.VLEN-1:4], 4'b1000};
  for (genvar gl = 0; gl < 4; gl++) begin : gen_lb_va_lane
    wire [15:0] va_miss_or_q = lb_set_miss ? lb_va_new[16*gl +: 16] : lb_va_q[16*gl +: 16];
    assign lb_va_d[16*gl +: 16] = lb_set_hit ? lb_va_new[16*gl +: 16] : va_miss_or_q;
  end
  for (genvar gl = 0; gl < (G6LCCfg.FETCH_WIDTH / 16); gl++) begin : gen_lb_data_lane
    // generate-if instead of a constant ternary: the out-of-range lanes are
    // never elaborated, so no SELRANGE dead-branch select (same net logic).
    wire [15:0] hit_sl, miss_sl;
    if (16*gl < 64) begin : gen_lane_in64
      assign hit_sl  = hit_hi64_or[16*gl +: 16];
      assign miss_sl = mem_rtrn_i.data[64 + 16*gl +: 16];
    end else begin : gen_lane_hi64
      assign hit_sl  = 16'h0;
      assign miss_sl = 16'h0;
    end
    wire [15:0] d_m_or_q = lb_set_miss ? miss_sl : lb_data_q[16*gl +: 16];
    assign lb_data_d[16*gl +: 16] = lb_set_hit ? hit_sl : d_m_or_q;
  end
  if (G6LCCfg.FETCH_USER_EN != 32'd0) begin : gen_lb_user_en
    assign lb_user_d = lb_set_hit  ? cl_ruser[hit_idx][64+:G6LCCfg.FETCH_USER_WIDTH] :
                       lb_set_miss ? mem_rtrn_i.user[64+:G6LCCfg.FETCH_USER_WIDTH] : lb_user_q;
  end else begin : gen_lb_user_off
    assign lb_user_d = '0;
  end

  always_comb begin : p_fsm
    unique case (state_q)
      FLUSH:    state_d = flush_done ? IDLE : FLUSH;
      IDLE:     state_d = idle_block ? FLUSH :
                          dreq_i.kill_s1 ? IDLE :
                          (!mem_rtrn_vld_i && dreq_i.req) ? (lb_req_hit ? READ_LB : READ) : IDLE;
      READ_V:   state_d = (!rv_ready_ok || !dreq_i.req) ? IDLE : (lb_req_hit ? READ_LB : READ);
      READ_LB:  state_d = (!rv_ready_ok || !dreq_i.req) ? IDLE : (lb_req_hit ? READ_LB : READ);
      READ:     state_d = fetch_ok ? (flush_pend ? IDLE :
                                      hit_arm ? (dreq_i.kill_s1 ? IDLE : (read_way_reread ? READ : READ_V)) :
                                      dreq_i.kill_s2 ? IDLE :
                                      (!inv_q && mem_data_ack_i) ? MISS : READ)
                                   : ((dreq_i.kill_s2 || flush_pend) ? IDLE : READ);
      MISS:     state_d = ifill_ack ? (miss_nc_step1 ? ((dreq_i.kill_s1 || flush_pend) ? IDLE : NC_HI_REQ) : IDLE)
                                    : ((dreq_i.kill_s1 || flush_pend) ? KILL_MISS : MISS);
      NC_HI_REQ: state_d = (dreq_i.kill_s1 || flush_pend) ? IDLE :
                           (!inv_q && mem_data_ack_i) ? MISS : NC_HI_REQ;
      KILL_MISS: state_d = ifill_ack ? IDLE : KILL_MISS;
      default:   state_d = FLUSH;
    endcase
  end
  assign flush_d = flush_pend & ~((state_q == FLUSH) & flush_done);

  assign areq_o.fetch_req = (state_q == READ) || (state_q == READ_V) ||
                            (state_q == READ_LB) || (state_q == NC_HI_REQ) ||
                            (NC_128 && (state_q == MISS) && paddr_q_is_nc);

  always_comb begin : p_response_valid
    dreq_o.valid = 1'b0;
    if ((state_q == READ_V) || (state_q == READ_LB)) begin
      dreq_o.valid = ~dreq_i.kill_s1;
    end else if (state_q == MISS) begin
      if (mem_rtrn_vld_i && mem_rtrn_i.rtype == ICACHE_IFILL_ACK &&
          !(NC_128 && paddr_q_is_nc && !vaddr_q[3] && miss_hi_allow_q && !nc_hi_q) &&
          !(dreq_i.kill_s1 || flush_pend))
        dreq_o.valid = 1'b1;
    end
  end

  ///////////////////////////////////////////////////////
  // valid bit invalidation and replacement strategy
  ///////////////////////////////////////////////////////

  // note: it cannot happen that we get an invalidation + a cl replacement
  // in the same cycle as these requests arrive via the same interface
  // flushes take precedence over invalidations (it is ok if we ignore
  // the inval since the cache is cleared anyway)

  assign flush_cnt_d = (flush_done) ? '0 : (flush_en) ? flush_cnt_q + 1 : flush_cnt_q;

  assign flush_done = (flush_cnt_q == (ICACHE_NUM_WORDS - 1));

  // invalidation/clearing address
  // flushing takes precedence over invals
  assign vld_addr = (flush_en)       ? flush_cnt_q        :
                    (inv_en)         ? mem_rtrn_i.inv.idx[G6LCCfg.ICACHE_INDEX_WIDTH-1:ICACHE_OFFSET_WIDTH] :
                                       cl_index;

  assign vld_req  = (flush_en || cache_rden)        ? '1                                    :
                    (mem_rtrn_i.inv.all && inv_en)  ? '1                                    :
                    (mem_rtrn_i.inv.vld && inv_en)  ? icache_way_bin2oh(
      mem_rtrn_i.inv.way
  ) : repl_way_oh_q;

  assign vld_wdata = (cache_wren) ? '1 : '0;

  assign vld_we = (cache_wren | inv_en | flush_en);
  // assign vld_req   = (vld_we | cache_rden);


  // chose random replacement if all are valid
  assign update_lfsr = cache_wren & all_ways_valid;
  assign repl_way = (all_ways_valid) ? rnd_way : inv_way;
  assign repl_way_oh_d = (cmp_en_q) ? icache_way_bin2oh(repl_way) : repl_way_oh_q;

  // enable signals for memory arrays
  // U3: when WayPredEn, only chip-enable the predicted data way on first look-up
  // (tags still all-ways via vld_req). A way mispredict forces a full re-read.
  //
  // Index the predictor with *registered* vaddr_q (cl_index_q), not combo
  // vaddr_d. Tags under compare and train targets belong to the latched
  // request. Using vaddr_d created a Verilator DIDNOTCONVERGE cycle:
  //   way_pred_oh(cl_index=vaddr_d) → match → dreq.ready → vaddr_d → …
  // On same-cycle hit+accept of a new fetch, fall back to full-way CE.
  logic [ICACHE_CL_IDX_WIDTH-1:0] cl_index_q;
  logic                           way_pred_use;
  assign cl_index_q = vaddr_q[G6LCCfg.ICACHE_INDEX_WIDTH-1:ICACHE_OFFSET_WIDTH];
  assign way_pred_use = G6LCCfg.WayPredEn && (G6LCCfg.ICACHE_SET_ASSOC > 1)
      && !force_all_ways_q && !(fetch_accept & dreq_i.req);

  if (G6LCCfg.WayPredEn && G6LCCfg.ICACHE_SET_ASSOC > 1) begin : gen_way_pred
    localparam int unsigned WP_ENTRIES =
        (G6LCCfg.WayPredEntries != 0) ? G6LCCfg.WayPredEntries : 128;
    logic [G6LCCfg.ICACHE_SET_ASSOC-1:0] read_ways_q;

    // The SRAM outputs belong to the preceding read, not the current hint.
    // In particular the overlap accept reads all ways, even on a hint alias.
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        read_ways_q <= '0;
      end else if (cache_rden) begin
        read_ways_q <= cl_req;
      end
    end
    assign hit_data_read = |(cl_hit & read_ways_q);

    g6lc_way_predictor #(
        .G6LCCfg    (G6LCCfg),
        .NR_WAYS    (G6LCCfg.ICACHE_SET_ASSOC),
        .NR_ENTRIES (WP_ENTRIES)
    ) i_way_pred (
        .clk_i,
        .rst_ni,
        .flush_i        (flush_i | flush_en),
        .lookup_i       (cache_rden),
        .index_i        ({{(32 - ICACHE_CL_IDX_WIDTH) {1'b0}}, cl_index_q}),
        .way_o          (way_pred_bin),
        .way_oh_o       (way_pred_oh),
        .valid_o        (),
        .update_i       (cmp_en_q && |cl_hit),
        .update_index_i ({{(32 - ICACHE_CL_IDX_WIDTH) {1'b0}}, cl_index_q}),
        .update_way_i   (hit_idx)
    );
  end else begin : gen_no_way_pred
    assign way_pred_oh  = '1;
    assign way_pred_bin = '0;
    assign hit_data_read = 1'b1;
  end

  wire [G6LCCfg.ICACHE_SET_ASSOC-1:0] rden_way_mask    = way_pred_use ? way_pred_oh : '1;
  wire [G6LCCfg.ICACHE_SET_ASSOC-1:0] non_rden_cl_req  = cache_wren   ? repl_way_oh_q : '0;
  assign cl_req = cache_rden ? rden_way_mask : non_rden_cl_req;
  assign cl_we  = cache_wren;


  // find invalid cache line
  g6lc_hyp_lzc #(
      .WIDTH(G6LCCfg.ICACHE_SET_ASSOC)
  ) i_lzc (
      .in_i   (~vld_rdata),
      .cnt_o  (inv_way),
      .empty_o(all_ways_valid)
  );

  // generate random cacheline index
  g6lc_hyp_lfsr #(
      .LfsrWidth(8),
      .OutWidth (G6LCCfg.ICACHE_SET_ASSOC_WIDTH)
  ) i_lfsr (
      .clk_i (clk_i),
      .rst_ni(rst_ni),
      .en_i  (update_lfsr),
      .out_o (rnd_way)
  );


  ///////////////////////////////////////////////////////
  // tag comparison, hit generation
  ///////////////////////////////////////////////////////

  logic [G6LCCfg.ICACHE_SET_ASSOC-1:0] hit_first_oh;
  logic [G6LCCfg.FETCH_WIDTH-1:0]      hit_sel_or;

  for (genvar i = 0; i < G6LCCfg.ICACHE_SET_ASSOC; i++) begin : gen_tag_cmpsel
    wire [63:0] rtag_p = 64'(cl_tag_rdata[i]);
    wire [63:0] atag_p = 64'(areq_tag_w);
    wire [63:0] qtag_p = 64'(cl_tag_q);
    wire eq_a = ((rtag_p[15:0]  == atag_p[15:0])  & (rtag_p[31:16] == atag_p[31:16])) &
                ((rtag_p[47:32] == atag_p[47:32]) & (rtag_p[63:48] == atag_p[63:48]));
    wire eq_q = ((rtag_p[15:0]  == qtag_p[15:0])  & (rtag_p[31:16] == qtag_p[31:16])) &
                ((rtag_p[47:32] == qtag_p[47:32]) & (rtag_p[63:48] == qtag_p[63:48]));
    assign cl_hit[i] = vld_rdata[i] & (areq_i.fetch_valid ? eq_a : eq_q);
    if (i == 0) begin : gen_hf0
      assign hit_first_oh[0] = cl_hit[0];
    end else begin : gen_hfn
      assign hit_first_oh[i] = cl_hit[i] & ~(|cl_hit[i-1:0]);
    end
    assign cl_sel[i] = cl_rdata[i][{cl_offset_q, 3'b0}+:G6LCCfg.FETCH_WIDTH];
    if (G6LCCfg.FETCH_USER_EN != 32'd0) begin : gen_cl_user
      assign cl_user[i] = cl_ruser[i][{cl_offset_q, 3'b0}+:G6LCCfg.FETCH_USER_WIDTH];
    end else begin : gen_cl_user_off
      assign cl_user[i] = '0;
    end
  end

  for (genvar b = 0; b < 64; b++) begin : gen_hit_hi64_or
    logic [G6LCCfg.ICACHE_SET_ASSOC-1:0] wb;
    for (genvar w = 0; w < G6LCCfg.ICACHE_SET_ASSOC; w++) begin : gen_w
      assign wb[w] = hit_first_oh[w] & cl_rdata[w][64 + b];
    end
    assign hit_hi64_or[b] = |wb;
  end
  for (genvar b = 0; b < G6LCCfg.FETCH_WIDTH; b++) begin : gen_hit_sel_or
    logic [G6LCCfg.ICACHE_SET_ASSOC-1:0] wb;
    for (genvar w = 0; w < G6LCCfg.ICACHE_SET_ASSOC; w++) begin : gen_w
      assign wb[w] = hit_first_oh[w] & cl_sel[w][b];
    end
    assign hit_sel_or[b] = |wb;
  end


  g6lc_hyp_lzc #(
      .WIDTH(G6LCCfg.ICACHE_SET_ASSOC)
  ) i_lzc_hit (
      .in_i   (cl_hit),
      .cnt_o  (hit_idx),
      .empty_o()
  );

  // G1iw: other 8-byte half [15:0]
  // compressed Branch on user[16:0]
  // for same-cycle recover. G1iv
  // stashed this — MINI-FAIL. Not a
  // stash. SMT+SS. I1: B has no sibling user.
`ifndef G6LC_FETCH_B
  logic [ICACHE_OFFSET_WIDTH-1:0] g1iw_off;
  logic [G6LCCfg.FETCH_WIDTH-1:0] g1iw_other;
  logic                            g1iw_br;
  assign g1iw_off = cl_offset_q ^
      {{(ICACHE_OFFSET_WIDTH - 4) {1'b0}}, 4'h8};
  assign g1iw_other = cmp_en_q
      ? cl_rdata[hit_idx][{g1iw_off, 3'b0}+:G6LCCfg.FETCH_WIDTH]
      : mem_rtrn_i.data[{g1iw_off, 3'b0}+:G6LCCfg.FETCH_WIDTH];
  assign g1iw_br = G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1 &&
      G6LCCfg.ICACHE_LINE_WIDTH >= 128 &&
      G6LCCfg.FETCH_WIDTH >= 64 &&
      G6LCCfg.FETCH_USER_WIDTH >= 17 &&
      (g1iw_other[1:0] == 2'b01) &&
      ((g1iw_other[15:13] == 3'b110) ||
       (g1iw_other[15:13] == 3'b111));
  // G1jj sibling-half [31:16] exact
  // c.jalr on user[33:17] — MINI-FAIL
  // lottery tohost 2 @200615. Do not
  // re-land (any sibling +2; yanks live
  // mid-line jalr).
  // G1jl: only the pair (sibling [15:0]
  // compressed Branch AND [31:16] exact
  // c.jalr). G1jk PC-matches present.
  // Not G1iv [15:0] stash. SMT+SS.
  logic g1jl_cjalr;
  assign g1jl_cjalr = g1iw_br &&
      G6LCCfg.FETCH_USER_WIDTH >= 34 &&
      (g1iw_other[31:28] == 4'b1001) &&
      (g1iw_other[22:18] == 5'd0) &&
      (g1iw_other[27:23] != 5'd0) &&
      (g1iw_other[17:16] == 2'b10);
`endif
  // G1ki sticky last sibling pair on
  // user[33] across vaddr change —
  // HOLD-FAIL no cookie @600000
  // [1000]=51b1c001 no BANR. Do not
  // re-land (sticky yanked success-
  // cave addi). Not G1iv. Not G1jj.
  // FETCH_USER_EN==0: the ifill-return user word is constant '0, so the
  // variable part-select on mem_rtrn_i.user is elaborated away entirely.
  if (G6LCCfg.FETCH_USER_EN != 32'd0) begin : gen_dreq_user_miss
    assign dreq_user_miss = mem_rtrn_i.user[{cl_offset_q, 3'b0}+:G6LCCfg.FETCH_USER_WIDTH];
  end else begin : gen_dreq_user_miss_off
    assign dreq_user_miss = '0;
  end
  // FETCH_WIDTH==128 takes gen_axi_offset_128 which ties cl_offset_d='0, so
  // cl_offset_q==0 and the variable part-select is the constant low word.
  if (G6LCCfg.FETCH_WIDTH == 128) begin : gen_dreq_data_slice
    assign dreq_data_slice = G6LCCfg.FETCH_WIDTH'(mem_rtrn_i.data);
  end else begin : gen_dreq_data_slice_var
    assign dreq_data_slice = mem_rtrn_i.data[{cl_offset_q, 3'b0}+:G6LCCfg.FETCH_WIDTH];
  end
  // Decouple dreq_o.data vs dreq_o.user into continuous muxes using paddr_q_is_nc (<20 FO4)
  wire [G6LCCfg.FETCH_WIDTH-1:0] dreq_nc_data =
      nc_hi_q    ? G6LCCfg.FETCH_WIDTH'({mem_rtrn_i.data[63:0], nc_lo_q}) :
      vaddr_q[3] ? G6LCCfg.FETCH_WIDTH'({mem_rtrn_i.data[63:0], 64'h0})   :
                   G6LCCfg.FETCH_WIDTH'({64'h0, mem_rtrn_i.data[63:0]});
  wire [G6LCCfg.FETCH_WIDTH-1:0] dreq_cach_data =
      ((G6LCCfg.FETCH_WIDTH == 128) && !miss_hi_allow_q && !vaddr_q[3])
          ? G6LCCfg.FETCH_WIDTH'(mem_rtrn_i.data[63:0])
          : dreq_data_slice;
  assign dreq_data_sel = (NC_128 && paddr_q_is_nc) ? dreq_nc_data : dreq_cach_data;

  always_comb begin
    dreq_user_sel = dreq_user_miss;
`ifndef G6LC_FETCH_B
    if (g1iw_br)
      dreq_user_sel[16:0] = {1'b1, g1iw_other[15:0]};
    if (g1jl_cjalr)
      dreq_user_sel[33:17] = {1'b1, g1iw_other[31:16]};
`endif
  end
  wire dreq_use_rsp_q = (state_q == READ_V) | (state_q == READ_LB);
  assign dreq_o.data = dreq_use_rsp_q ? rsp_data_q : dreq_data_sel;
  assign dreq_o.user = dreq_use_rsp_q ? rsp_user_q : dreq_user_sel;

  // Standalone hit/line-buffer response staging:
  // - READ_V is ONLY entered from READ (`cmp_en_q == 1` on hit, or fetch_exception),
  //   so READ never needs `dreq_data_sel`'s `paddr_is_nc`/`mem_rtrn_i.data` miss arm.
  // - READ_LB is ONLY entered from non-READ states (IDLE/READ_V/READ_LB), which
  //   capture `lb_data_q` / `lb_user_q` / `'0`.
  logic [G6LCCfg.FETCH_WIDTH-1:0]      hit_rsp_data_c;
  logic [G6LCCfg.FETCH_USER_WIDTH-1:0] hit_rsp_user_c;
  logic [G6LCCfg.FETCH_USER_WIDTH-1:0] hit_rsp_user_base;
  // FETCH_USER_EN==0: cl_user[hit_idx] collapses to '0; generate-gate so the
  // hit_idx index-mux cone is elaborated away instead of timed.
  if (G6LCCfg.FETCH_USER_EN != 32'd0) begin : gen_hit_rsp_user_base
    assign hit_rsp_user_base = cl_user[hit_idx];
  end else begin : gen_hit_rsp_user_base_off
    assign hit_rsp_user_base = '0;
  end
  wire rsp_zero_hi = (G6LCCfg.FETCH_WIDTH == 128) && !areq_i.fetch_exception.valid &&
                     !hi_allow && !vaddr_q[3];
  wire [G6LCCfg.FETCH_WIDTH-1:0] hit_rsp_masked = (G6LCCfg.FETCH_WIDTH == 128)
      ? {rsp_zero_hi ? 64'h0 : hit_sel_or[127:64], hit_sel_or[63:0]}
      : hit_sel_or;
  assign hit_rsp_data_c = cmp_en_q ? hit_rsp_masked : '0;
  // Split rsp_data_d / rsp_user_d / rsp_ex_d into independent owners (<17 FO4!)
  wire is_rsp_read = (state_q == READ);
  for (genvar gl = 0; gl < (G6LCCfg.FETCH_WIDTH / 16); gl++) begin : gen_rsp_data_lane
    wire rd_l = is_rsp_read;
    assign rsp_data_d[16*gl +: 16] = rd_l ? hit_rsp_data_c[16*gl +: 16] : lb_data_q[16*gl +: 16];
  end
  assign rsp_ex_d = is_rsp_read ? $bits(rsp_ex_d)'(areq_i.fetch_exception) : '0;
  always_comb begin : p_rsp_stage_sel
    hit_rsp_user_c = cmp_en_q ? hit_rsp_user_base : '0;
`ifndef G6LC_FETCH_B
    if (g1iw_br)    hit_rsp_user_c[16:0]  = {1'b1, g1iw_other[15:0]};
    if (g1jl_cjalr) hit_rsp_user_c[33:17] = {1'b1, g1iw_other[31:16]};
`endif
    rsp_user_d = is_rsp_read ? hit_rsp_user_c : lb_user_q;
  end

  ///////////////////////////////////////////////////////
  // memory arrays and regs
  ///////////////////////////////////////////////////////


  logic [G6LCCfg.ICACHE_TAG_WIDTH:0] cl_tag_valid_rdata[G6LCCfg.ICACHE_SET_ASSOC-1:0];

  for (genvar i = 0; i < G6LCCfg.ICACHE_SET_ASSOC; i++) begin : gen_sram
    // Tag RAM
    sram_cache #(
        // tag + valid bit
        .DATA_WIDTH (G6LCCfg.ICACHE_TAG_WIDTH + 1),
        .BYTE_ACCESS(0),
        .TECHNO_CUT (G6LCCfg.TechnoCut),
        .NUM_WORDS  (ICACHE_NUM_WORDS)
    ) tag_sram (
        .clk_i  (clk_i),
        .rst_ni (rst_ni),
        .req_i  (vld_req[i]),
        .we_i   (vld_we),
        .addr_i (vld_addr),
        // we can always use the saved tag here since it takes a
        // couple of cycle until we write to the cache upon a miss
        .wuser_i('0),
        .wdata_i({vld_wdata[i], cl_tag_q}),
        .be_i   ('1),
        .ruser_o(),
        .rdata_o(cl_tag_valid_rdata[i])
    );

    assign cl_tag_rdata[i] = cl_tag_valid_rdata[i][G6LCCfg.ICACHE_TAG_WIDTH-1:0];
    assign vld_rdata[i]    = cl_tag_valid_rdata[i][G6LCCfg.ICACHE_TAG_WIDTH];

    // Data RAM
    sram_cache #(
        .USER_WIDTH (G6LCCfg.ICACHE_USER_LINE_WIDTH),
        .DATA_WIDTH (G6LCCfg.ICACHE_LINE_WIDTH),
        .USER_EN    (G6LCCfg.FETCH_USER_EN),
        .BYTE_ACCESS(0),
        .TECHNO_CUT (G6LCCfg.TechnoCut),
        .NUM_WORDS  (ICACHE_NUM_WORDS)
    ) data_sram (
        .clk_i  (clk_i),
        .rst_ni (rst_ni),
        .req_i  (cl_req[i]),
        .we_i   (cl_we),
        .addr_i (cl_index),
        .wuser_i(mem_rtrn_i.user),
        .wdata_i(mem_rtrn_i.data),
        .be_i   ('1),
        .ruser_o(cl_ruser[i]),
        .rdata_o(cl_rdata[i])
    );
  end


  always_ff @(posedge clk_i or negedge rst_ni) begin : p_regs
    if (!rst_ni) begin
      cl_tag_q      <= '0;
      flush_cnt_q   <= '0;
      vaddr_q       <= boot_addr_i;
      cmp_en_q      <= '0;
      cache_en_q    <= '0;
      flush_q       <= '0;
      state_q       <= FLUSH;
      cl_offset_q   <= '0;
      repl_way_oh_q   <= '0;
      inv_q           <= '0;
      force_all_ways_q <= 1'b0;
      rsp_data_q       <= '0;
      rsp_user_q       <= '0;
      rsp_ex_q         <= '0;
      lb_vld_q         <= 1'b0;
      lb_va_q          <= '0;
      lb_data_q        <= '0;
      lb_user_q        <= '0;
      miss_hi_allow_q  <= 1'b0;
      nc_hi_q          <= 1'b0;
      nc_lo_q          <= '0;
    end else begin
      cl_tag_q        <= cl_tag_d;
      flush_cnt_q     <= flush_cnt_d;
      vaddr_q         <= vaddr_d;
      cmp_en_q        <= cmp_en_d;
      cache_en_q      <= cache_en_d;
      flush_q         <= flush_d;
      state_q         <= state_d;
      cl_offset_q     <= cl_offset_d;
      repl_way_oh_q   <= repl_way_oh_d;
      inv_q           <= inv_d;
      force_all_ways_q <= force_all_ways_d;
      rsp_data_q      <= rsp_data_d;
      rsp_user_q      <= rsp_user_d;
      rsp_ex_q        <= rsp_ex_d;
      lb_vld_q        <= lb_vld_d;
      lb_va_q         <= lb_va_d;
      lb_data_q       <= lb_data_d;
      lb_user_q       <= lb_user_d;
      miss_hi_allow_q <= miss_hi_allow_d;
      nc_hi_q         <= nc_hi_d;
      nc_lo_q         <= nc_lo_d;
    end
  end

  ///////////////////////////////////////////////////////
  // assertions
  ///////////////////////////////////////////////////////

  //pragma translate_off
  // rfix131a-04 (checked in every simulation, Verilator included): no
  // translation request is presented in the cycle after a kill. The kill
  // cycle of a trap is the last cycle of the old privilege / translation
  // context, so this is what keeps a fetch from being evaluated under a
  // context it was not issued in.
  logic kill_seen_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_kill_atrans_chk
    if (!rst_ni) begin
      kill_seen_q <= 1'b0;
    end else begin
      kill_seen_q <= dreq_i.kill_s1;
      if (kill_seen_q && areq_o.fetch_req)
        $error("[l1 icache] translation request presented behind a kill (state %0d, vaddr %h)",
               state_q, vaddr_q);
    end
  end
`ifndef VERILATOR
  repl_inval0 :
  assert property (
    @(posedge clk_i) disable iff (!rst_ni) cache_wren |-> !(mem_rtrn_i.inv.all | mem_rtrn_i.inv.vld))
  else $fatal(1, "[l1 icache] cannot replace cacheline and invalidate cacheline simultaneously");

  repl_inval1 :
  assert property (
    @(posedge clk_i) disable iff (!rst_ni) (mem_rtrn_i.inv.all | mem_rtrn_i.inv.vld) |-> !cache_wren)
  else $fatal(1, "[l1 icache] cannot replace cacheline and invalidate cacheline simultaneously");

  invalid_state :
  assert property (
    @(posedge clk_i) disable iff (!rst_ni) (state_q inside {FLUSH, IDLE, READ, READ_V, READ_LB, MISS, KILL_MISS}))
  else $fatal(1, "[l1 icache] fsm reached an invalid state");

  hot1 :
  assert property (
    @(posedge clk_i) disable iff (!rst_ni) (!inv_en) |-> cache_rden |=> cmp_en_q |-> $onehot0(
      cl_hit
  ))
  else $fatal(1, "[l1 icache] cl_hit signal must be hot1");

  // this is only used for verification!
  logic vld_mirror[ICACHE_NUM_WORDS-1:0][G6LCCfg.ICACHE_SET_ASSOC-1:0];
  logic [G6LCCfg.ICACHE_TAG_WIDTH-1:0] tag_mirror[ICACHE_NUM_WORDS-1:0][G6LCCfg.ICACHE_SET_ASSOC-1:0];
  logic [G6LCCfg.ICACHE_SET_ASSOC-1:0] tag_write_duplicate_test;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_mirror
    if (!rst_ni) begin
      vld_mirror <= '{default: '0};
      tag_mirror <= '{default: '0};
    end else begin
      for (int i = 0; i < G6LCCfg.ICACHE_SET_ASSOC; i++) begin
        if (vld_req[i] & vld_we) begin
          vld_mirror[vld_addr][i] <= vld_wdata[i];
          tag_mirror[vld_addr][i] <= cl_tag_q;
        end
      end
    end
  end

  for (genvar i = 0; i < G6LCCfg.ICACHE_SET_ASSOC; i++) begin : gen_tag_dupl
    assign tag_write_duplicate_test[i] = (tag_mirror[vld_addr][i] == cl_tag_q) & vld_mirror[vld_addr][i] & (|vld_wdata);
  end

  tag_write_duplicate :
  assert property (
    @(posedge clk_i) disable iff (!rst_ni) |vld_req |-> vld_we |-> !(|tag_write_duplicate_test))
  else $fatal(1, "[l1 icache] cannot allocate a CL that is already present in the cache");


  initial begin
    // assert wrong parameterizations
    assert (G6LCCfg.ICACHE_INDEX_WIDTH <= 12)
    else $fatal(1, "[l1 icache] cache index width can be maximum 12bit since VM uses 4kB pages");
  end
`endif

  // M3 bring-up probe (+icf_trace): state/handshake dump.
  // Sim-only; not part of the product logic. +trace_from/+trace_to bound
  // the cycle window (default 0..600, the original bring-up cap).
  logic icf_trace;
  int unsigned icf_lo, icf_hi;
  int unsigned icf_cyc = 0;
  initial begin
    icf_trace = $test$plusargs("icf_trace");
    icf_lo = 0;
    icf_hi = 600;
    void'($value$plusargs("trace_from=%d", icf_lo));
    void'($value$plusargs("trace_to=%d", icf_hi));
  end
  always_ff @(posedge clk_i) begin
    if (!rst_ni) begin
      icf_cyc = 0;
    end else begin
      icf_cyc++;
      if (icf_trace && icf_cyc >= icf_lo && icf_cyc <= icf_hi) begin
        $display("[icf] t=%0t st=%0d st_d=%0d en=%b cen=%b fcnt=%0d fdone=%b | req=%b rdy=%b vld=%b k1=%b k2=%b spec=%b | a_req=%b a_vld=%b a_ex=%b a_pa=%h | mreq=%b mack=%b mrtrn=%b rt=%0d | hit=%b nc=%b vaq=%h vad=%h",
          $time, state_q, state_d, en_i, cache_en_q, flush_cnt_q, flush_done,
          dreq_i.req, dreq_o.ready, dreq_o.valid, dreq_i.kill_s1, dreq_i.kill_s2, dreq_i.spec,
          areq_o.fetch_req, areq_i.fetch_valid, areq_i.fetch_exception.valid,
          areq_i.fetch_paddr,
          mem_data_req_o, mem_data_ack_i, mem_rtrn_vld_i, mem_rtrn_i.rtype,
          |cl_hit, paddr_is_nc, vaddr_q, vaddr_d);
      end
      // +ifill_trace (+icf_trace also enables): the fill-path request/
      // install records — hyp8-osbi-fe-diag-r1 proved a line whose pushed
      // bytes were pa-0x80012000's for a va-0x80013000 miss; these records
      // pin whether the wrong address left on the request side or the
      // wrong data returned.
      if (icf_trace && icf_cyc >= icf_lo && icf_cyc <= icf_hi) begin
        if (mem_data_req_o && mem_data_ack_i) begin
          $display("[ifill] t=%0t REQ paddr=%h tid=%0d nc=%b cltd=%h cltq=%h vaq=%h avld=%b apa=%h",
            $time, mem_data_o.paddr, mem_data_o.tid, mem_data_o.nc,
            cl_tag_d, cl_tag_q, vaddr_q, areq_i.fetch_valid, areq_i.fetch_paddr);
        end
        if (cache_wren) begin
          $display("[ifill] t=%0t INSTALL idx=%h tag=%h wayoh=%b rtid=%0d data=%h",
            $time, vld_addr, cl_tag_q, vld_req, mem_rtrn_i.tid,
            mem_rtrn_i.data[G6LCCfg.ICACHE_LINE_WIDTH-1:0]);
        end
      end
    end
  end

  // Fill request/return tag ledger: the tag the accepted miss request was
  // issued with must be the tag the returned line installs under. A return
  // answering a different request record (meta/ordering skew below, or a
  // second miss overwriting the record) trips here.
  logic [G6LCCfg.ICACHE_TAG_WIDTH-1:0] ifill_req_tag_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ifill_req_tag_q <= '0;
    end else if (mem_data_req_o && mem_data_ack_i) begin
      ifill_req_tag_q <= mem_data_o.paddr[
          G6LCCfg.ICACHE_TAG_WIDTH+G6LCCfg.ICACHE_INDEX_WIDTH-1:
          G6LCCfg.ICACHE_INDEX_WIDTH];
    end
  end

  ifill_tag_match :
  assert property (
    @(posedge clk_i) disable iff (!rst_ni)
    (cache_wren && (mem_rtrn_i.rtype == wt_cache_pkg::ICACHE_IFILL_ACK))
    |-> (cl_tag_q == ifill_req_tag_q))
  else $fatal(1, "[l1 icache] installed tag %h != request tag %h (ifill record mis-association)",
              cl_tag_q, ifill_req_tag_q);
  //pragma translate_on

endmodule  // g6lc_icache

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
// Description: Memory arrays, arbiter and tag comparison for WT dcache.
// Modified by: Etienne Cimon (opt-in visibility diagnostics).
//
//
// Notes: 1) all ports can trigger a readout of all ways, and the way where the tag hits is selected
//
//        2) only port0 can write full cache lines. higher ports are read only. also, port0 can only read the tag array,
//           and does not trigger a cache line readout.
//
//        3) the single word write port is a separate port without access to the tag memory.
//           these single word writes can interleave with read operations if they go to different
//           cacheline offsets, since each word offset is placed into a different SRAM bank.
//
//        4) Read ports with same priority are RR arbited. but high prio ports (rd_prio_i[port_nr] = '1b1) will stall
//           low prio ports (rd_prio_i[port_nr] = '1b0)


module wt_dcache_mem
  import g6lc_core_pkg::*;
  import wt_cache_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg             = config_pkg::g6lc_cfg_empty,
    // hyp8: hit-latency staging (DcacheHitExtra=2 — the accepted rank-5 cut).
    parameter g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg        = g6lc_hyp_pkg::Hyp8,
    parameter                        DCACHE_CL_IDX_WIDTH = 0,
    parameter type                   wbuffer_t           = logic,
    parameter int unsigned           NumPorts            = 3
) (
    input logic clk_i,
    input logic rst_ni,

    // ports
    input logic [NumPorts-1:0][G6LCCfg.DCACHE_TAG_WIDTH-1:0] rd_tag_i,  // tag in - comes one cycle later
    input logic [NumPorts-1:0][DCACHE_CL_IDX_WIDTH-1:0] rd_idx_i,
    input logic [NumPorts-1:0][G6LCCfg.DCACHE_OFFSET_WIDTH-1:0] rd_off_i,
    input logic [NumPorts-1:0] rd_req_i,  // read the word at offset off_i[:3] in all ways
    input  logic  [NumPorts-1:0]                              rd_tag_only_i,      // only do a tag/valid lookup, no access to data arrays
    input logic [NumPorts-1:0] rd_prio_i,  // 0: low prio, 1: high prio
    // Index + valid of the read port whose cacheline-fill word is being
    // written this cycle (missunit miss_rtrn_vld qualified to read ports).
    // Routes the refill response to that port's slot rather than the last
    // read grant, so a MISS_RTRN_V sample never reads a neighbour's word.
    input logic [$clog2(NumPorts)-1:0] rd_fill_port_i,
    input logic                        rd_fill_port_v_i,
    output logic [NumPorts-1:0] rd_ack_o,
    // Per-port registered read responses (piped arm). Each slot holds that
    // port's most recent completed lookup/fill result, so a controller
    // always samples its own response and is immune to a neighbour port's
    // interleaved grant -- the shared single-server readout could otherwise
    // hand one port's verdict/data to another controller's READ_V sample.
    output logic [NumPorts-1:0][G6LCCfg.DCACHE_SET_ASSOC-1:0] rd_vld_bits_o,
    output logic [NumPorts-1:0][G6LCCfg.DCACHE_SET_ASSOC-1:0] rd_hit_oh_o,
    output logic [NumPorts-1:0][G6LCCfg.XLEN-1:0] rd_data_o,
    output logic [NumPorts-1:0][G6LCCfg.DCACHE_USER_WIDTH-1:0] rd_user_o,

    // only available on port 0, uses address signals of port 0
    input logic                                      wr_cl_vld_i,
    input logic                                      wr_cl_nc_i,       // noncacheable access
    input logic [      G6LCCfg.DCACHE_SET_ASSOC-1:0] wr_cl_we_i,       // writes a full cacheline
    input logic [      G6LCCfg.DCACHE_TAG_WIDTH-1:0] wr_cl_tag_i,
    input logic [           DCACHE_CL_IDX_WIDTH-1:0] wr_cl_idx_i,
    input logic [   G6LCCfg.DCACHE_OFFSET_WIDTH-1:0] wr_cl_off_i,
    input logic [     G6LCCfg.DCACHE_LINE_WIDTH-1:0] wr_cl_data_i,
    input logic [G6LCCfg.DCACHE_USER_LINE_WIDTH-1:0] wr_cl_user_i,
    input logic [   G6LCCfg.DCACHE_LINE_WIDTH/8-1:0] wr_cl_data_be_i,
    input logic [      G6LCCfg.DCACHE_SET_ASSOC-1:0] wr_vld_bits_i,

    // separate port for single word write, no tag access
    input logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] wr_req_i,  // write a single word to offset off_i[:3]
    output logic wr_ack_o,
    input logic [DCACHE_CL_IDX_WIDTH-1:0] wr_idx_i,
    input logic [G6LCCfg.DCACHE_OFFSET_WIDTH-1:0] wr_off_i,
    input logic [G6LCCfg.XLEN-1:0] wr_data_i,
    input logic [G6LCCfg.DCACHE_USER_WIDTH-1:0] wr_user_i,
    input logic [(G6LCCfg.XLEN/8)-1:0] wr_data_be_i,

    // explicit line invalidation for SL-W fixup queue
    input logic inv_req_i,
    output logic inv_ack_o,
    input logic [DCACHE_CL_IDX_WIDTH-1:0] inv_idx_i,
    input logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] inv_way_oh_i,
    input logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] inv_vld_bits_i,

    // forwarded wbuffer
    // hyp8: widened by the in-flight pending-export entry (WtDcacheWbufDepth+1)
  // so a word committed to the drain stage stays forward-visible (T47).
  input wbuffer_t [G6LCCfg.WtDcacheWbufDepth+1:0] wbuffer_data_i,
    // SL-W fixup queue forwarding (newest-first; unused when fixup depth is 0)
    input wbuffer_t [G6LCCfg.WtDcacheFixupDepth:0] fixup_wbuffer_i,
    // Full XLEN word present in wbuffer/fixup: load can complete without a
    // miss refill (store still buffered, not yet a TX). Not a miss-unit mask.
    output logic [NumPorts-1:0] wbuffer_fwd_hit_o
);

  // A139 design proposal; vocabulary: architecture/RTL-PIPELINE-PLANS.md.
  // svt-plan: begin wt_dcache_mem status=proposal target=10-adjusted-FO4
  // svt-plan: cone production forwarding is per-byte first-match across
  // wbuffer_all; the single wbuffer_hit_idx read is only a mutation branch.
  // svt-plan: reshape for each byte form ordered {valid,data,user} leaves;
  // merge with associative left-valid priority, preserving lower-index wins.
  // svt-plan: boundary local byte winners/cache word -> final overlay;
  // latch payloads with masks, not a hit vector pointing at mutable entries.
  // svt-plan: carry request identity, PA, hit/miss/exception, byte winners,
  // cache/refill data and user bits, wr_cl_vld_i source class and coherence epoch.
  // svt-plan: conflict define snapshot visibility at accepted load lookup;
  // invalidate/replay an invalidated response and serialize older stores
  // that have not yet appeared in the forwarding snapshot.
  // svt-plan: effect serial O(WbufferAllDepth) byte selection becomes
  // O(log WbufferAllDepth) merge levels, optionally split across a register.
  // svt-plan: cost payload snapshot registers and +1 response cycle if cut;
  // delay wbuffer_fwd_hit_o, miss decision and load completion consistently.
  // svt-plan: limit rd_tag is not guaranteed in the request cycle; a free
  // earlier tag CAM or one new-entry bypass cannot cover all concurrent writers.
  // svt-plan: end
  // Re-pipelining contract (sv-timing A128; 47.2 adjusted FO4 on the
  // Nangate45 board): D$ data path: bank select and forward merge.
  // svt-pipe: require-contract
  // svt-pipe: protocol dm valid=rd_req_i
  // The merge drives rd_data_o; wbuffer_data_i is its input bundle.
  // svt-pipe: no-cut on=rd_data_o
  // svt-pipe: cycle dm q=rd_data_o d=rd_hit_oh_o hold=rd_req_i steps=1

  localparam DCACHE_NUM_BANKS = G6LCCfg.DCACHE_LINE_WIDTH / G6LCCfg.XLEN;
  localparam DCACHE_NUM_BANKS_WIDTH = $clog2(DCACHE_NUM_BANKS);

  // SL-W: combine normal wbuffer and fixup queue for readout forwarding.
  // For fixup depth 0 the upper slice is empty and the readout logic reduces
  // to the original wbuffer_data_i behaviour.
  // Pad to a power of two so lzc WIDTH == array length. A raw depth of 11
  // (Wbuf=8 + fixup-forward=3) gives $clog2=4, and Verilator indexes the
  // packed VlWide with that 4-bit cnt (0..15) — SIGSEGV on the testharness.
  localparam int unsigned FixupForwardDepth = G6LCCfg.WtDcacheFixupDepth + int'(G6LCCfg.WtDcacheFixupDepth > 0);
  // hyp8 r5: the export bundle carries WbufDepth+2 words -- the
  // W3-pending write record plus the fresh-accept record ride the top
  // slots so back-to-back accepted stores both stay forward-visible.
  localparam int unsigned WbufExportDepth   = G6LCCfg.WtDcacheWbufDepth + 2;
  localparam int unsigned WbufferAllRaw     = WbufExportDepth + FixupForwardDepth;
  localparam int unsigned WbufferAllDepth   = (WbufferAllRaw <= 1) ? 1 : (2 ** $clog2(WbufferAllRaw));

  wbuffer_t [WbufferAllDepth-1:0] wbuffer_all;

  for (genvar k = 0; k < WbufferAllDepth; k++) begin : gen_wbuffer_all
    if (k < WbufExportDepth) begin : gen_wbuf
      

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=wt_dcache_mem  region=4118  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: bank_idx_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to bank_idx_q
// order expect: bank_off_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to bank_off_q
// order expect: cmp_en_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to cmp_en_q
// order expect: vld_sel_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to vld_sel_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     bank_idx_q <= …; // sv-timing: cycle 1/1 on clk_i
//     bank_off_q <= …; // sv-timing: cycle 1/1 on clk_i
//     cmp_en_q <= …; // sv-timing: cycle 1/1 on clk_i
//     vld_sel_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node14288 c=3.50 slack=0.00 */
//     /* node14289 c=3.50 slack=0.00 */
//     /* node14290 c=3.50 slack=0.00 */
//     /* node14291 c=3.50 slack=0.00 */
//     /* node14292 c=3.50 slack=0.00 */
//     /* node14293 c=3.50 slack=0.00 */
//     /* node14294 c=3.50 slack=0.00 */
//     /* node14295 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
assign wbuffer_all[k] = wbuffer_data_i[k];
    end else if (k < WbufferAllRaw) begin : gen_fix
      assign wbuffer_all[k] = fixup_wbuffer_i[k-WbufExportDepth];
    end else begin : gen_pad
      assign wbuffer_all[k] = '0;
    end
  end

  // functions
  function automatic logic [DCACHE_NUM_BANKS-1:0] dcache_cl_bin2oh(
      input logic [DCACHE_NUM_BANKS_WIDTH-1:0] in);
    logic [DCACHE_NUM_BANKS-1:0] out;
    out     = '0;
    out[in] = 1'b1;
    return out;
  endfunction

  // number of bits needed to address AXI data. If AxiDataWidth equals G6LCCfg.XLEN this parameter
  // is not needed. Therefore, increment it by one to avoid reverse range select during elaboration.
  localparam AXI_OFFSET_WIDTH = G6LCCfg.AxiDataWidth == G6LCCfg.XLEN ? $clog2(
      G6LCCfg.AxiDataWidth / 8
  ) + 1 : $clog2(
      G6LCCfg.AxiDataWidth / 8
  );

  logic [DCACHE_NUM_BANKS-1:0]                                                     bank_req;
  logic [DCACHE_NUM_BANKS-1:0]                                                     bank_we;
  logic [DCACHE_NUM_BANKS-1:0][G6LCCfg.DCACHE_SET_ASSOC-1:0][(G6LCCfg.XLEN/8)-1:0] bank_be;
  logic [DCACHE_NUM_BANKS-1:0][     DCACHE_CL_IDX_WIDTH-1:0]                       bank_idx;
  logic [DCACHE_CL_IDX_WIDTH-1:0] bank_idx_d, bank_idx_q;
  logic [G6LCCfg.DCACHE_OFFSET_WIDTH-1:0] bank_off_d, bank_off_q;

  logic [DCACHE_NUM_BANKS-1:0][G6LCCfg.DCACHE_SET_ASSOC-1:0][G6LCCfg.XLEN-1:0] bank_wdata;  //
  logic [DCACHE_NUM_BANKS-1:0][G6LCCfg.DCACHE_SET_ASSOC-1:0][G6LCCfg.XLEN-1:0] bank_rdata;  //
  logic [G6LCCfg.DCACHE_SET_ASSOC-1:0][G6LCCfg.XLEN-1:0] rdata_cl;  // selected word from each cacheline
  logic [DCACHE_NUM_BANKS-1:0][G6LCCfg.DCACHE_SET_ASSOC-1:0][G6LCCfg.DCACHE_USER_WIDTH-1:0] bank_wuser;  //
  logic [DCACHE_NUM_BANKS-1:0][G6LCCfg.DCACHE_SET_ASSOC-1:0][G6LCCfg.DCACHE_USER_WIDTH-1:0] bank_ruser;  //
  logic [G6LCCfg.DCACHE_SET_ASSOC-1:0][G6LCCfg.DCACHE_USER_WIDTH-1:0]                      ruser_cl;          // selected word from each cacheline

  logic [G6LCCfg.DCACHE_TAG_WIDTH-1:0] rd_tag;
  logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] vld_req;  // bit enable for valid regs
  logic vld_we;  // valid bits write enable
  logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] vld_wdata;  // valid bits to write
  logic [G6LCCfg.DCACHE_SET_ASSOC-1:0][G6LCCfg.DCACHE_TAG_WIDTH-1:0]            tag_rdata;                    // these are the tags coming from the tagmem
  logic [DCACHE_CL_IDX_WIDTH-1:0] vld_addr;  // valid bit

  logic [$clog2(NumPorts)-1:0] vld_sel_d, vld_sel_q;

  logic [WbufferAllDepth-1:0] wbuffer_hit_oh;
  logic [(G6LCCfg.XLEN/8)-1:0] wbuffer_be;
  logic [G6LCCfg.XLEN-1:0] wbuffer_rdata, rdata;
  logic [G6LCCfg.DCACHE_USER_WIDTH-1:0] wbuffer_ruser, ruser;
  logic [G6LCCfg.PLEN-1:0] wbuffer_cmp_addr;

  // T1-domain forward readout: the byte-wise merge evaluated on the live
  // wbuffer_all export. wbuffer_be/wbuffer_rdata/wbuffer_ruser are the
  // readout's T2-domain aliases -- combinational on the single-cycle
  // read-ctrl arm, T1-registered on the DcacheHitExtra==2 arm so the
  // complete forward representation {byte-valid, data, user} crosses the
  // T1->T2 edge as a snapshot (r38; see gen_rsp_pipe below).
  logic [(G6LCCfg.XLEN/8)-1:0]          fwd_be_c;
  logic [G6LCCfg.XLEN-1:0]              fwd_data_c;
  logic [G6LCCfg.DCACHE_USER_WIDTH-1:0] fwd_user_c;

  logic cmp_en_d, cmp_en_q;
  logic rd_acked;
  logic wr_denied;
  logic [NumPorts-1:0] bank_collision, rd_req_masked, rd_req_prio;

  // hyp8: response-stage boundary (the accepted rank-5 D$ +2 cut,
  // HypCfg.DcacheHitExtra). Live mode (DcacheHitExtra==0) aliases the
  // combinational network exactly as before: tag compare at the SRAM
  // rdata cycle, way/data merge same cycle. Piped mode registers the
  // compare + lookup inputs at T1 (SRAM-rdata cycle), runs the way select
  // and forward merge at T2, and registers the response — hit/vld/data/user
  // and wbuffer_fwd_hit_o all leave +2 cycles after the accepted request.
  logic [G6LCCfg.DCACHE_SET_ASSOC-1:0]                   rd_hit_oh_c, rd_vld_bits_c;
  logic [G6LCCfg.XLEN-1:0]                               rd_data_c;
  logic [G6LCCfg.DCACHE_USER_WIDTH-1:0]                  rd_user_c;
  logic                                                  fwd_hit_c;
  logic [G6LCCfg.DCACHE_SET_ASSOC-1:0]                   hit_sel;
  logic [WbufferAllDepth-1:0]                            merge_hit;
  logic [WbufferAllDepth-1:0][(G6LCCfg.XLEN/8)-1:0]      merge_vld;
  // r58-D1: per-arm leaf source for the byte-lane tree — the piped arm
  // supplies the T1 snapshot, the live arm the wbuffer array directly.
  logic [WbufferAllDepth-1:0][G6LCCfg.XLEN-1:0]              wbuf_dat_src;
  logic [WbufferAllDepth-1:0][G6LCCfg.DCACHE_USER_WIDTH-1:0] wbuf_usr_src;
  logic [G6LCCfg.DCACHE_SET_ASSOC-1:0][G6LCCfg.XLEN-1:0] rdata_arr;
  logic [G6LCCfg.DCACHE_SET_ASSOC-1:0][G6LCCfg.DCACHE_USER_WIDTH-1:0] ruser_arr;
  logic                                                  rd_refill;
  logic [G6LCCfg.XLEN-1:0]                               rd_refill_word;
  logic [G6LCCfg.DCACHE_USER_WIDTH-1:0]                  rd_refill_user;

  ///////////////////////////////////////////////////////
  // arbiter
  ///////////////////////////////////////////////////////

  // Priority is highest for lowest read port index
  //
  // SRAM bank mapping:
  //
  // Bank 0                   Bank 2
  // [way0, w0] [way1, w0] .. [way0, w1] [way1, w1] ..

  // byte enable mapping
  for (genvar k = 0; k < DCACHE_NUM_BANKS; k++) begin : gen_bank
    for (genvar j = 0; j < G6LCCfg.DCACHE_SET_ASSOC; j++) begin : gen_bank_way
      assign bank_be[k][j]   = (wr_cl_we_i[j] & wr_cl_vld_i)  ? wr_cl_data_be_i[k*(G6LCCfg.XLEN/8) +: (G6LCCfg.XLEN/8)] :
                               (wr_req_i[j]   & wr_ack_o)     ? wr_data_be_i              :
                                                                '0;
      assign bank_wdata[k][j] = (wr_cl_we_i[j] & wr_cl_vld_i) ?  wr_cl_data_i[k*G6LCCfg.XLEN +: G6LCCfg.XLEN] :
                                                                 wr_data_i;
      assign bank_wuser[k][j] = (wr_cl_we_i[j] & wr_cl_vld_i) ?  wr_cl_user_i[k*G6LCCfg.DCACHE_USER_WIDTH +: G6LCCfg.DCACHE_USER_WIDTH] :
                                                                 wr_user_i;
    end
  end

  // Same-cycle deny-inval: drop valid on the hit way when wr_ack is
  // denied (load vs word-write same bank). Delayed-by-1 (nackinv-d1)
  // hung packed namelen (h0 cap @40000); keep this pairing.
  //
  // SL-W: explicit `inv_req` invalidates one way.  It has priority over the
  // existing `wr_denied` path so the full-queue fallback cannot be starved by
  // a colliding word write.
  // T43: the valid-bit DATA follows the same priority as vld_addr/vld_req --
  // the missunit's line write/invalidation (wr_cl_vld_i) first. With inv_req_i
  // ahead of it, an AMO/flush "invalidate all ways" (wr_cl_we=ff,
  // wr_vld_bits=0) that coincided with a pending, unacked fixup inv_req wrote
  // the fixup's `inv_vld_bits & ~way` (e.g. f7) into all eight ways at the
  // missunit's index with the missunit's tag: seven ways validated on one
  // line, the next load hit them all (hit=f7) and read the pre-AMO word (the
  // L3 boot's amoand after amoor on work->data, cycle 713,884,693).
`ifdef G6LC_MUT_VLD_WDATA_INV_PRIO
  assign vld_wdata     = inv_req_i  ? (inv_vld_bits_i & ~inv_way_oh_i) :   // review mutation: the pre-fix mux
                         wr_denied ? '0 :
                                     wr_vld_bits_i;
`else
  assign vld_wdata     = wr_cl_vld_i ? wr_vld_bits_i :
                         inv_req_i   ? (inv_vld_bits_i & ~inv_way_oh_i) :
                         wr_denied   ? '0 :
                                       wr_vld_bits_i;
`endif
  assign vld_addr      = (wr_cl_vld_i) ? wr_cl_idx_i :
                         (inv_req_i)  ? inv_idx_i :
                         (wr_denied)  ? wr_idx_i :
                                        rd_idx_i[vld_sel_d];
  assign rd_tag        = rd_tag_i[vld_sel_q];  //delayed by one cycle
  assign bank_off_d    = (wr_cl_vld_i) ? wr_cl_off_i : rd_off_i[vld_sel_d];
  assign bank_idx_d    = (wr_cl_vld_i) ? wr_cl_idx_i : rd_idx_i[vld_sel_d];
  assign vld_req       = (wr_cl_vld_i) ? wr_cl_we_i :
                         (inv_req_i)  ? inv_way_oh_i :
                         (wr_denied)  ? wr_req_i :
                         (rd_acked)   ? '1 : '0;


  // priority masking
  // disable low prio requests when any of the high prio reqs is present
  assign rd_req_prio   = rd_req_i & rd_prio_i;
  assign rd_req_masked = (|rd_req_prio) ? rd_req_prio : rd_req_i;

  // T48: a read is not acknowledged in a cycle the SL-W explicit invalidation
  // (inv_req_i) owns the valid-bit port. cmp_en_d below is cleared whenever
  // the valid bits are written, so an acknowledged lookup in that cycle came
  // back as hit=0 -- a false miss. A load's false miss only refilled a line
  // that was already resident (duplicate ways, `hit=22`); the write buffer's
  // tag check recorded `checked=1, hit_oh=0` for a present line, its ACK then
  // wrote nothing, and with the fixup queue full the word was dropped: the
  // L3 boot's trap-frame slot that read the previous value 8,850 cycles
  // later (PA 0x826d2b90, c=1,616,654,967: three checks hit=02, hit=02,
  // hit=00). The refill (wr_cl_vld_i) already held the port the same way.
  logic rd_port_busy;
  assign rd_port_busy = wr_cl_vld_i | inv_req_i;

  logic rd_req;
  // Vendor arbiter semantics: gnt_o is the gnt_i-qualified, same-cycle
  // service grant (capture=service), not the queued cell's capture pulse.
  // The read-side pipeline depends on it: rd_ack_o tells each ctrl its
  // SRAM access happened this cycle, and vld_sel_d/vld_req/bank_idx_q/
  // cmp_en_q snapshot the live port operands for the next-cycle compare.
  // The queued cell pulses gnt_o at queue capture while idx_o reflects a
  // deferred queue head, so a port-2 store tag-check could service
  // between a load's grant and verdict and feed it the wrong compare
  // (B_LB0/B_LB7 stale forward in tb_g6lc_hyp8_dcache).
  rr_arb_tree #(
      .NumIn    (NumPorts),
      .DataWidth(1)
  ) i_rr_arb_tree (
      .clk_i  (clk_i),
      .rst_ni (rst_ni),
      .flush_i('0),
      .rr_i   ('0),
      .req_i  (rd_req_masked),
      .gnt_o  (rd_ack_o),
      .data_i ('0),
`ifdef G6LC_MUT_RD_ACK_DURING_INV
      .gnt_i  (~wr_cl_vld_i),          // review mutation: the pre-fix grant
`else
      .gnt_i  (~rd_port_busy),
`endif
      .req_o  (rd_req),
      .data_o (),
      .idx_o  (vld_sel_d)
  );

`ifdef G6LC_MUT_RD_ACK_DURING_INV
  assign rd_acked = rd_req & ~wr_cl_vld_i;
`else
  assign rd_acked = rd_req & ~rd_port_busy;
`endif

  // r52-B2: decode the read/write bank one-hots independently. The
  // original accumulated `bank_req` (`|=`) and overwrote `bank_idx`,
  // which chained the write arm behind the read arm. A granted write
  // can never overlap the granted data-read bank — the grant condition
  // denies exactly that collision (`!(rd_ack && bank_collision)` when
  // the read touches data) — so `rd_bank_oh & wr_bank_oh` is always 0
  // and the OR-merge is identical. Per bank the read wins only its own
  // index slot, matching the original `bank_idx[rd_bank]=rd_idx`
  // overwrite; every other bank keeps the wr_idx_i default.
  logic                        refill_line;
  logic                        wr_wants, wr_grant_ok, wr_block;
  logic [DCACHE_NUM_BANKS-1:0] rd_bank_oh, wr_bank_oh;

  assign refill_line = wr_cl_vld_i & |wr_cl_we_i;

  for (genvar k = 0; k < NumPorts; k++) begin : gen_bank_collision
    assign bank_collision[k] =
        rd_off_i[k][G6LCCfg.DCACHE_OFFSET_WIDTH-1:G6LCCfg.XLEN_ALIGN_BYTES] ==
        wr_off_i[G6LCCfg.DCACHE_OFFSET_WIDTH-1:G6LCCfg.XLEN_ALIGN_BYTES];
  end

  assign rd_bank_oh =
      (rd_acked && !rd_tag_only_i[vld_sel_d] && !refill_line)
          ? dcache_cl_bin2oh(
                rd_off_i[vld_sel_d][G6LCCfg.DCACHE_OFFSET_WIDTH-1:G6LCCfg.XLEN_ALIGN_BYTES])
          : '0;
  assign wr_wants    = |wr_req_i;
  assign wr_grant_ok = wr_wants &&
      (rd_tag_only_i[vld_sel_d] ||
       !(rd_ack_o[vld_sel_d] && bank_collision[vld_sel_d]));
  assign wr_block    = wr_wants && !wr_grant_ok;
  assign wr_bank_oh  = (wr_grant_ok && !refill_line)
      ? dcache_cl_bin2oh(
            wr_off_i[G6LCCfg.DCACHE_OFFSET_WIDTH-1:G6LCCfg.XLEN_ALIGN_BYTES])
      : '0;

  // Cache-line refill has highest priority; a pending invalidation
  // waits until the line write completes. SL-W explicit invalidation
  // has priority over single-word writes (denied writes still set the
  // valid-write-enable, as before).
  assign bank_req  = refill_line ? '1 : (rd_bank_oh | wr_bank_oh);
  assign bank_we   = refill_line ? '1 : wr_bank_oh;
  assign vld_we    = wr_cl_vld_i | (!refill_line & (inv_req_i | wr_block));
  assign wr_denied = !refill_line & wr_block;
  assign inv_ack_o = !refill_line & inv_req_i;
  assign wr_ack_o  = !refill_line & wr_grant_ok;

  for (genvar b = 0; b < DCACHE_NUM_BANKS; b++) begin : gen_bank_idx
    assign bank_idx[b] = refill_line ? wr_cl_idx_i :
        (rd_bank_oh[b] ? rd_idx_i[vld_sel_d] : wr_idx_i);
  end

  //pragma translate_off
  // The grant predicate makes read/write same-bank overlap impossible;
  // if it ever held, the OR-merge would silently drop the read index.
  always_ff @(posedge clk_i) begin : p_rd_wr_bank_disjoint
    if (rst_ni) begin
      g6lc_rd_wr_bank_disjoint:
      assert ((rd_bank_oh & wr_bank_oh) == '0)
        else $error("wt_dcache_mem: granted read and write collide on a bank");
    end
  end
  //pragma translate_on

  ///////////////////////////////////////////////////////
  // tag comparison, hit generatio, readoud muxes
  ///////////////////////////////////////////////////////

  logic [G6LCCfg.DCACHE_OFFSET_WIDTH-G6LCCfg.XLEN_ALIGN_BYTES-1:0] wr_cl_off;
  logic [G6LCCfg.DCACHE_OFFSET_WIDTH-G6LCCfg.XLEN_ALIGN_BYTES-1:0] wr_cl_nc_off;
  logic [                   $clog2(WbufferAllDepth)-1:0] wbuffer_hit_idx;
  logic [                    $clog2(G6LCCfg.DCACHE_SET_ASSOC)-1:0] rd_hit_idx;

  // When ~vld_we holds, wr_cl_vld_i, inv_req_i and wr_denied are all 0,
  // so (|vld_req) & ~vld_we reduces identically to rd_acked & ~vld_we.
  assign cmp_en_d = rd_acked & ~vld_we;

  // word tag comparison in write buffer
  assign wbuffer_cmp_addr = (wr_cl_vld_i) ? {wr_cl_tag_i, wr_cl_idx_i, wr_cl_off_i} :
                                            {rd_tag, bank_idx_q, bank_off_q};
  // hit generation
  for (genvar i = 0; i < G6LCCfg.DCACHE_SET_ASSOC; i++) begin : gen_tag_cmpsel
    // tag comparison of ways >0
    assign rd_hit_oh_c[i] = (rd_tag == tag_rdata[i]) & rd_vld_bits_c[i] & cmp_en_q;
    // byte offset mux of ways >0
    assign rdata_cl[i] = bank_rdata[bank_off_q[G6LCCfg.DCACHE_OFFSET_WIDTH-1:G6LCCfg.XLEN_ALIGN_BYTES]][i];
    assign ruser_cl[i] = bank_ruser[bank_off_q[G6LCCfg.DCACHE_OFFSET_WIDTH-1:G6LCCfg.XLEN_ALIGN_BYTES]][i];
  end

  for (genvar k = 0; k < WbufferAllDepth; k++) begin : gen_wbuffer_hit
    assign wbuffer_hit_oh[k] = (|wbuffer_all[k].valid) & ({{G6LCCfg.XLEN_ALIGN_BYTES{1'b0}}, wbuffer_all[k].wtag} == (wbuffer_cmp_addr >> G6LCCfg.XLEN_ALIGN_BYTES));
  end

  g6lc_hyp_lzc #(
      .WIDTH(WbufferAllDepth)
  ) i_lzc_wbuffer_hit (
      .in_i   (merge_hit),
      .cnt_o  (wbuffer_hit_idx),
      .empty_o()
  );

  g6lc_hyp_lzc #(
      .WIDTH(G6LCCfg.DCACHE_SET_ASSOC)
  ) i_lzc_rd_hit (
      .in_i   (hit_sel),
      .cnt_o  (rd_hit_idx),
      .empty_o()
  );

  // SL-W: the hit index may point into the combined wbuffer_all (normal + fixup)
  // T46: with the fixup queue a word can be held by two entries at once -- the
  // store that was ACKed before its tag check sits in the fixup queue with its
  // array write pending while a younger store to the same word allocates a
  // fresh wbuffer entry. Forwarding from the single lowest-index hit (the
  // young wbuffer entry) took its bytes and left the rest to the array, which
  // did not have the older word yet: a `sd` then `sh` then `ld` on one stack
  // slot returned the `sh` bytes over the pre-`sd` contents (L3 boot, retire
  // 948,230,046). The readout now merges byte-wise across every matching
  // entry, lowest index first: the wbuffer entry (youngest; upstream keeps one
  // per word), then the fixup entries newest-first.
`ifdef G6LC_MUT_WBUF_FWD_ONE_HOT
  assign fwd_data_c = wbuffer_all[wbuffer_hit_idx].data;   // review mutation: the pre-fix single-entry forward
  assign fwd_user_c = wbuffer_all[wbuffer_hit_idx].user;
  assign fwd_be_c   = (|merge_hit) ? wbuffer_all[wbuffer_hit_idx].valid : '0;
`else
  // per byte lane: the lowest-index matching entry that holds the byte.
  // A140: the serial "first hit wins" scan over WbufferAllDepth entries is a
  // balanced tree of the same associative merge (left operand wins when
  // valid), so the depth is log2(WbufferAllDepth) select levels instead of
  // one priority chain per lane. Data and user travel in the leaf tuple, so
  // the user byte follows the same winning entry as the data byte. Measured
  // (A140, paired placement): worst arrival -26% for +31% of this module's
  // logic area; the prefix-one-hot AND-OR form measured -7% at -4.5% area and
  // is the area-neutral alternative recorded in the review.
  // r43-T T4 countercase: the flat AND-OR byte merge (valid under the
  // T47 one-holder-per-byte invariant, $onehot0 checked) re-measured
  // WORSE on this board — module rr 33.3 -> 35.0 FO4 as the merge feeds
  // rd_data_c -> the T1/T2 response registers; the balanced tree stays.
  typedef struct packed {
    logic       v;
    logic [7:0] d;
    logic [7:0] u;
  } fwd_leaf_t;
  localparam int unsigned FWD_LVL = (WbufferAllDepth <= 1) ? 0 : $clog2(WbufferAllDepth);
  localparam int unsigned FWD_USER_BYTES = (G6LCCfg.DCACHE_USER_WIDTH / 8 < G6LCCfg.XLEN / 8) ?
      G6LCCfg.DCACHE_USER_WIDTH / 8 : G6LCCfg.XLEN / 8;
  for (genvar k = 0; k < G6LCCfg.XLEN / 8; k++) begin : gen_fwd_lane
    fwd_leaf_t [WbufferAllDepth-1:0] node [0:FWD_LVL];
    for (genvar e = 0; e < WbufferAllDepth; e++) begin : gen_leaf
      assign node[0][e].v = merge_hit[e] & merge_vld[e][k];
      assign node[0][e].d = wbuf_dat_src[e][8*k+:8];
      if (k < FWD_USER_BYTES) begin : gen_user_leaf
        assign node[0][e].u = wbuf_usr_src[e][8*k+:8];
      end else begin : gen_no_user_leaf
        assign node[0][e].u = '0;
      end
    end
    for (genvar l = 1; l <= FWD_LVL; l++) begin : gen_level
      for (genvar n = 0; n < WbufferAllDepth; n++) begin : gen_node
        if (n < (WbufferAllDepth >> l)) begin : gen_merge
          assign node[l][n] = node[l-1][2*n].v ? node[l-1][2*n] : node[l-1][2*n+1];
        end else begin : gen_unused
          assign node[l][n] = '0;
        end
      end
    end
    assign fwd_be_c[k]         = node[FWD_LVL][0].v;
    assign fwd_data_c[8*k+:8]  = node[FWD_LVL][0].d;
    if (k < FWD_USER_BYTES) begin : gen_user_out
      assign fwd_user_c[8*k+:8] = node[FWD_LVL][0].u;
    end
  end
  if (G6LCCfg.DCACHE_USER_WIDTH > FWD_USER_BYTES * 8) begin : gen_user_tail
    assign fwd_user_c[G6LCCfg.DCACHE_USER_WIDTH-1:FWD_USER_BYTES*8] = '0;
  end
`endif
  // Complete-word forward: every byte of the XLEN readout is in the buffer.
  // A cache-miss load of that word must not issue a refill (stale DRAM) while
  // the store is still sitting in the wbuffer. Per-word miss-unit *masking* of
  // colliding loads was tried and reverted (starves FDT walks); completing the
  // load here does not hold miss-port arbitration. fwd_hit_c is assigned per
  // response arm below: the hit term is the T2-domain wbuffer hit vector
  // (registered on the piped arm, live on the single-cycle arm).

  if (G6LCCfg.NOCType == config_pkg::NOC_TYPE_AXI4_ATOP) begin : gen_axi_offset
    // In case of an uncached read, return the desired G6LCCfg.XLEN-bit segment of the most recent AXI read
    assign wr_cl_off     = (wr_cl_nc_i) ? (G6LCCfg.AxiDataWidth == G6LCCfg.XLEN) ? '0 :
                              {{G6LCCfg.DCACHE_OFFSET_WIDTH-AXI_OFFSET_WIDTH{1'b0}}, wr_cl_off_i[AXI_OFFSET_WIDTH-1:G6LCCfg.XLEN_ALIGN_BYTES]} :
                              wr_cl_off_i[G6LCCfg.DCACHE_OFFSET_WIDTH-1:G6LCCfg.XLEN_ALIGN_BYTES];
  end else begin : gen_piton_offset
    assign wr_cl_off = wr_cl_off_i[G6LCCfg.DCACHE_OFFSET_WIDTH-1:3];
  end

  always_comb begin
    if (rd_refill) begin
      rdata = rd_refill_word;
      ruser = rd_refill_user;
    end else begin
      rdata = rdata_arr[rd_hit_idx];
      ruser = ruser_arr[rd_hit_idx];
    end
  end

  // overlay bytes that hit in the write buffer
  for (genvar k = 0; k < (G6LCCfg.XLEN / 8); k++) begin : gen_rd_data
    assign rd_data_c[8*k+:8] = (wbuffer_be[k]) ? wbuffer_rdata[8*k+:8] : rdata[8*k+:8];
  end
  for (genvar k = 0; k < G6LCCfg.DCACHE_USER_WIDTH / 8; k++) begin : gen_rd_user
    assign rd_user_c[8*k+:8] = (wbuffer_be[k]) ? wbuffer_ruser[8*k+:8] : ruser[8*k+:8];
  end

  // hyp8: T1 tag-compare stage -> T2 way/data stage (DcacheHitExtra==2).
  // T1 captures the tag compare, the SRAM rdata word per way, the wbuffer
  // compare vector, the merged forward representation {byte-valid, data,
  // user}, and the refill-word select. T2 runs the hit select and byte
  // merge against those registers and registers the response, so
  // rd_hit_oh_o / rd_vld_bits_o / rd_data_o / rd_user_o /
  // wbuffer_fwd_hit_o arrive +2 cycles after the accepted request.
  //
  // r38: the forward payload crosses the T1->T2 edge inside the snapshot,
  // not as a live re-read. wbuffer_all is positional: the fixup queue's
  // export slots are a tail-relative view, and a fixup entry -- created
  // when a store is memory-ACKed before its tag check -- pops on the same
  // edge its deferred array write lands. A load whose T1 catch of the
  // entry was followed by that pop re-read the cleared slot at T2 and
  // overlaid the captured byte-valids with the drained payload, masking
  // the already-written array word (the OpenSBI libfdt store->load
  // livelock: an sw to a stack cell with the caller's lw ~36 cycles later
  // returning the pre-store value). The fix evaluates the merge tree on
  // the live T1 inputs and registers its result; T2 never reads
  // wbuffer_all.
  //
  // empty_o is deliberately unchanged: a fixup entry's bytes are already
  // in memory -- the memory write was acknowledged, which is exactly why
  // the record was deferred to the fixup queue -- so fence-level
  // visibility for other observers does not depend on the entry's
  // residency; the snapshot only covers the same-core RAW ordering the
  // wbuffer forward contract owns. Caveat: that guarantee is per-core --
  // another agent's visibility still derives from the acknowledged
  // memory write, not from this forward.
  if (HypCfg.DcacheHitExtra == 2) begin : gen_rsp_pipe
    logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] hit_t1_q, hit_t2_q;
    logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] vld_t1_q, vld_t2_q;
    logic [G6LCCfg.DCACHE_SET_ASSOC-1:0][G6LCCfg.XLEN-1:0] rdata_cl_q;
    logic [G6LCCfg.DCACHE_SET_ASSOC-1:0][G6LCCfg.DCACHE_USER_WIDTH-1:0] ruser_cl_q;
    logic [WbufferAllDepth-1:0]                       wbuf_hit_oh_q;
    logic [WbufferAllDepth-1:0][(G6LCCfg.XLEN/8)-1:0] wbuf_vld_q;
    // r58-D1: per-entry {data,user} snapshot so the byte-lane merge tree
    // runs at T2 on registers (never live wbuffer_all — r38 pop-race).
    logic [WbufferAllRaw-1:0][G6LCCfg.XLEN-1:0]               wbuf_data_arr_q;
    logic [WbufferAllRaw-1:0][G6LCCfg.DCACHE_USER_WIDTH-1:0]   wbuf_user_arr_q;
    logic                                             refill_vld_q;
    logic [G6LCCfg.XLEN-1:0]                          refill_word_q;
    logic [G6LCCfg.DCACHE_USER_WIDTH-1:0]             refill_user_q;
    logic [G6LCCfg.XLEN-1:0]                          rd_data_q;
    logic [G6LCCfg.DCACHE_USER_WIDTH-1:0]             rd_user_q;
    logic                                             fwd_hit_q;
    // G6LC-DBG: compared-request address snapshot for the memprobe. Captured
    // at T1 (same edge as hit_t1_q/rdata_cl_q) then re-registered at T2 so all
    // logged fields describe the SAME request that produced rd_data_q.
    logic [G6LCCfg.DCACHE_TAG_WIDTH-1:0]              ptag_t1_q, ptag_t2_q;
    logic [DCACHE_CL_IDX_WIDTH-1:0]                   pidx_t1_q, pidx_t2_q;
    logic [G6LCCfg.DCACHE_OFFSET_WIDTH-1:0]           poff_t1_q, poff_t2_q;

    // Per-port response attribution. psel_t1_q/pval_t1_q describe the granted
    // read port whose operands the T1 stage captured: vld_sel_q delayed one
    // stage names that port, and rd_acked delayed into this stage qualifies
    // it as a serviced grant (an inv/wr_cl-blocked grant produces no result).
    // pfill_t1_q/pfill_v_t1_q name the miss port a cacheline-fill word
    // belongs to, so a refill lands in that port's slot, not the last grant's.
    logic [$clog2(NumPorts)-1:0] psel_t1_q, pfill_t1_q;
    logic                        pval_t1_q, pfill_v_t1_q, rd_acked_q1;
    // Holding registers: each port's latest completed response. Written at
    // the same T2 edge as rd_data_q so presentation timing is unchanged, but
    // persistent per port so a controller can never sample a neighbour's
    // interleaved result.
    logic [NumPorts-1:0][G6LCCfg.DCACHE_SET_ASSOC-1:0] pp_hit_q,  pp_vld_q;
    logic [NumPorts-1:0][G6LCCfg.XLEN-1:0]             pp_data_q;
    logic [NumPorts-1:0][G6LCCfg.DCACHE_USER_WIDTH-1:0] pp_user_q;
    logic [NumPorts-1:0]                               pp_fwd_q;

    assign hit_sel         = hit_t1_q;
`ifdef G6LC_MUT_WBUF_FWD_LIVE_T2
    // Review mutation: the pre-fix T2 readout -- the hit one-hot and the
    // per-entry byte-valids are captured at T1 while the merge tree still
    // re-reads the positional payload live at T2.
    assign merge_hit       = wbuf_hit_oh_q;
    assign merge_vld       = wbuf_vld_q;
    for (genvar k = 0; k < WbufferAllDepth; k++) begin : gen_live_mut_src
      assign wbuf_dat_src[k] = wbuffer_all[k].data;
      assign wbuf_usr_src[k] = wbuffer_all[k].user;
    end
    assign wbuffer_be      = fwd_be_c;
    assign wbuffer_rdata   = fwd_data_c;
    assign wbuffer_ruser   = fwd_user_c;
`else
    // r58-D1: hit one-hot and byte-valids are the T1 snapshot; the tree
    // reads wbuf_data_arr_q/wbuf_user_arr_q (snapshot), so the whole
    // merge — not just its inputs — is T2-domain. wbuffer_*_o alias the
    // T2 combinational merge (rd_data_c merges them into the response).
    assign merge_hit       = wbuf_hit_oh_q;
    assign merge_vld       = wbuf_vld_q;
    for (genvar e = 0; e < WbufferAllDepth; e++) begin : gen_snap_src
      if (e < WbufferAllRaw) begin : gen_snap_real
        assign wbuf_dat_src[e] = wbuf_data_arr_q[e];
        assign wbuf_usr_src[e] = wbuf_user_arr_q[e];
      end else begin : gen_snap_pad
        assign wbuf_dat_src[e] = '0;
        assign wbuf_usr_src[e] = '0;
      end
    end
    assign wbuffer_be      = fwd_be_c;
    assign wbuffer_rdata   = fwd_data_c;
    assign wbuffer_ruser   = fwd_user_c;
`endif
    assign rdata_arr       = rdata_cl_q;
    assign ruser_arr       = ruser_cl_q;
    assign rd_refill       = refill_vld_q;
    assign rd_refill_word  = refill_word_q;
    assign rd_refill_user  = refill_user_q;
    assign fwd_hit_c       = (|wbuf_hit_oh_q) && (&wbuffer_be);

    for (genvar p = 0; p < NumPorts; p++) begin : gen_pp_rsp
      assign rd_hit_oh_o[p]       = pp_hit_q[p];
      assign rd_vld_bits_o[p]     = pp_vld_q[p];
      assign rd_data_o[p]         = pp_data_q[p];
      assign rd_user_o[p]         = pp_user_q[p];
      assign wbuffer_fwd_hit_o[p] = pp_fwd_q[p];
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rsp_t1
      if (!rst_ni) begin
        hit_t1_q       <= '0;
        vld_t1_q       <= '0;
        rdata_cl_q     <= '0;
        ruser_cl_q     <= '0;
        wbuf_hit_oh_q  <= '0;
        wbuf_vld_q     <= '0;
        wbuf_data_arr_q <= '0;
        wbuf_user_arr_q <= '0;
        refill_vld_q   <= 1'b0;
        refill_word_q  <= '0;
        refill_user_q  <= '0;
        ptag_t1_q      <= '0;
        pidx_t1_q      <= '0;
        poff_t1_q      <= '0;
        rd_acked_q1    <= 1'b0;
        psel_t1_q      <= '0;
        pval_t1_q      <= 1'b0;
        pfill_t1_q     <= '0;
        pfill_v_t1_q   <= 1'b0;
      end else begin
        hit_t1_q      <= rd_hit_oh_c;
        vld_t1_q      <= rd_vld_bits_c;
        rdata_cl_q    <= rdata_cl;
        ruser_cl_q    <= ruser_cl;
        ptag_t1_q     <= rd_tag;
        pidx_t1_q     <= bank_idx_q;
        poff_t1_q     <= bank_off_q;
        wbuf_hit_oh_q <= wbuffer_hit_oh;
        for (int k = 0; k < WbufferAllDepth; k++)
          wbuf_vld_q[k]      <= wbuffer_all[k].valid;
        for (int k = 0; k < WbufferAllRaw; k++) begin
          wbuf_data_arr_q[k] <= wbuffer_all[k].data;
          wbuf_user_arr_q[k] <= wbuffer_all[k].user;
        end
        refill_vld_q  <= wr_cl_vld_i;
        refill_word_q <= wr_cl_data_i[wr_cl_off*G6LCCfg.XLEN+:G6LCCfg.XLEN];
        refill_user_q <= wr_cl_user_i[wr_cl_off*G6LCCfg.DCACHE_USER_WIDTH+:G6LCCfg.DCACHE_USER_WIDTH];
        // Attribution for the T2 result this stage feeds: the port whose
        // operands are being captured (vld_sel_q) qualified by the serviced
        // grant one cycle earlier (rd_acked_q1 = rd_acked delayed), and the
        // miss port a simultaneous cacheline fill belongs to.
        rd_acked_q1    <= rd_acked;
        psel_t1_q      <= vld_sel_q;
        pval_t1_q      <= rd_acked_q1;
        pfill_t1_q     <= rd_fill_port_i;
        pfill_v_t1_q   <= rd_fill_port_v_i;
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rsp_t2
      if (!rst_ni) begin
        hit_t2_q  <= '0;
        vld_t2_q  <= '0;
        rd_data_q <= '0;
        rd_user_q <= '0;
        fwd_hit_q <= 1'b0;
        ptag_t2_q <= '0;
        pidx_t2_q <= '0;
        poff_t2_q <= '0;
        for (int p = 0; p < NumPorts; p++) begin
          pp_hit_q[p]  <= '0;
          pp_vld_q[p]  <= '0;
          pp_data_q[p] <= '0;
          pp_user_q[p] <= '0;
          pp_fwd_q[p]  <= 1'b0;
        end
      end else begin
        hit_t2_q  <= hit_t1_q;
        vld_t2_q  <= vld_t1_q;
        rd_data_q <= rd_data_c;
        rd_user_q <= rd_user_c;
        fwd_hit_q <= fwd_hit_c;
        ptag_t2_q <= ptag_t1_q;
        pidx_t2_q <= pidx_t1_q;
        poff_t2_q <= poff_t1_q;
        // Route this T2 result into the owning port's holding slot at the
        // same edge rd_data_q latches, so presentation timing is unchanged.
        // A serviced lookup's verdict+data belong to the granted port (psel);
        // when a cacheline fill is also in flight its word belongs to the
        // miss port (pfill) -- the lookup port keeps only its verdict because
        // the fill overrode rd_data_c and its ctrl replays on wr_cl_vld_i.
        for (int p = 0; p < NumPorts; p++) begin : gen_pp_cap
          if (pval_t1_q && (psel_t1_q == p)) begin
            pp_hit_q[p]  <= hit_t1_q;
            pp_vld_q[p]  <= vld_t1_q;
            pp_fwd_q[p]  <= fwd_hit_c;
            if (!refill_vld_q) begin
              pp_data_q[p] <= rd_data_c;
              pp_user_q[p] <= rd_user_c;
            end
          end
          if (refill_vld_q && pfill_v_t1_q && (pfill_t1_q == p)) begin
            pp_data_q[p] <= rd_data_c;
            pp_user_q[p] <= rd_user_c;
          end
        end
      end
    end

    // G6LC-DBG memprobe: one line per tag-HIT read response recording the
    // COMARED request address {ptag,pidx,poff}, the winning way one-hot
    // (hit_t2_q) and the returned word (rd_data_q). Join against the ctrl
    // dcprobe S-line paddr {address_tag_q,address_idx_q,address_off_q}: a
    // divergence at the corrupt response proves the tag-compare saw a
    // different request's tag than the address the LSU believes it read.
`ifdef VERILATOR
    integer memp_fd;
    // Opt-in like the other G6LC-DBG probes (see load_unit.sv): +G6LC_DBG_PROBES
    // or +G6LC_DBG_MEM, else memprobe_rvfi.txt is not opened (~10.9 GB/run).
    // ($fopen is a system task, not a ternary operand -- gate procedurally.)
    initial begin
      if ($test$plusargs("G6LC_DBG_PROBES") || $test$plusargs("G6LC_DBG_MEM"))
        memp_fd = $fopen("memprobe_rvfi.txt", "w");
      else
        memp_fd = -1;
    end
    always_ff @(posedge clk_i) begin : memp_dump
      if (memp_fd != -1 && (hit_t2_q != '0)) begin
        $fdisplay(memp_fd, "M %0d %h %h %h %h %h", $time,
                  ptag_t2_q, pidx_t2_q, poff_t2_q, hit_t2_q, rd_data_q);
      end
    end
`endif

    //pragma translate_off
    // r38 forward-snapshot equivalence: whenever every wbuffer_all slot
    // that contributed to the T1 capture is still present at T2 with an
    // unchanged byte-valid mask and payload, the registered forward word
    // must equal the live merge recomputed over the same hit set. A
    // snapshot divergence in the common (non-race) case is caught here;
    // the pop-between-stages race exempts itself by changing the slot.
    logic [WbufferAllDepth-1:0]                    fsnap_ok;
    logic [(G6LCCfg.XLEN/8)-1:0]                   fsnap_be;
    logic [G6LCCfg.XLEN-1:0]                       fsnap_dat;
    logic [G6LCCfg.DCACHE_USER_WIDTH-1:0]          fsnap_usr;
    logic                                          fsnap_chk, fsnap_err;
    // r58-D1: the reference merge now runs over the SAME T1 snapshot the
    // DUT tree reads (wbuf_*_arr_q/wbuf_vld_q/wbuf_hit_oh_q) — it checks
    // the tree's serial-vs-balanced form, not live-vs-registered (which
    // is now structurally impossible by construction).
    always_comb begin
      for (int e = 0; e < WbufferAllDepth; e++)
        fsnap_ok[e] = 1'b1;  // snapshot inputs — always self-consistent
      fsnap_be  = '0;
      fsnap_dat = '0;
      fsnap_usr = '0;
      for (int e = WbufferAllRaw - 1; e >= 0; e--)
        for (int k = 0; k < G6LCCfg.XLEN / 8; k++)
          if (wbuf_hit_oh_q[e] && wbuf_vld_q[e][k]) begin
            fsnap_be[k]       = 1'b1;
            fsnap_dat[8*k+:8] = wbuf_data_arr_q[e][8*k+:8];
            if (k < ((G6LCCfg.DCACHE_USER_WIDTH / 8 <
                      G6LCCfg.XLEN / 8) ? G6LCCfg.DCACHE_USER_WIDTH / 8
                                       : G6LCCfg.XLEN / 8))
              fsnap_usr[8*k+:8] = wbuf_user_arr_q[e][8*k+:8];
          end
      fsnap_err = (fsnap_be != fwd_be_c);
      for (int k = 0; k < G6LCCfg.XLEN / 8; k++)
        if (fsnap_be[k] && (fsnap_dat[8*k+:8] != fwd_data_c[8*k+:8]))
          fsnap_err = 1'b1;
      for (int k = 0; k < ((G6LCCfg.DCACHE_USER_WIDTH / 8 <
                            G6LCCfg.XLEN / 8) ?
                           G6LCCfg.DCACHE_USER_WIDTH / 8 :
                           G6LCCfg.XLEN / 8); k++)
        if (fsnap_be[k] && (fsnap_usr[8*k+:8] != fwd_user_c[8*k+:8]))
          fsnap_err = 1'b1;
    end
    assign fsnap_chk = |wbuf_hit_oh_q && &(~wbuf_hit_oh_q | fsnap_ok);
    int unsigned fwd_snap_n = 0;
    always_ff @(posedge clk_i) begin : p_fwd_snap_eq
      if (rst_ni && fsnap_chk) begin
        fwd_snap_n <= fwd_snap_n + 1;
`ifndef G6LC_MUT_WBUF_FWD_LIVE_T2
        g6lc_fwd_snap_eq: assert (!fsnap_err)
          else $error("wt_dcache_mem: fwd snapshot diverged from live merge");
`endif
      end
    end
    final begin
      if ($test$plusargs("equiv_report"))
        $display("[equiv] wt_dcache_mem fwd_snap: checked=%0d", fwd_snap_n);
    end
    //pragma translate_on
  end else if (HypCfg.DcacheHitExtra == 1) begin : gen_rsp_pipe1
    // hyp8: T1 tag-compare stage -> combinational broadcast response
    // (DcacheHitExtra==1). The T1 capture below is identical to gen_rsp_pipe
    // -- including the r38/r58-D1 wbuffer payload snapshot -- so the merge
    // tree still never reads live wbuffer_all. What is dropped is only the T2
    // register stage (hit_t2_q/vld_t2_q/rd_data_q/rd_user_q/fwd_hit_q and the
    // per-port pp_*_q holding registers): the T2-domain way/data merge is
    // evaluated combinationally on the T1 registers and broadcast to every
    // port in the same cycle, so rd_*_o leave at grant+2 instead of grant+3.
    //
    // Multi-port safety: the readout is a single-server pipe, so only one
    // lookup occupies the T1 registers at a time and the broadcast value is
    // stable for the whole presentation cycle. A controller samples rd_*_i[p]
    // only inside its own verdict window, which coincides exactly with the
    // cycle that port's grant reaches the T1 pipe (READ_V for a hit,
    // MISS_RTRN_V for a refill) -- never a neighbour's result. A concurrent
    // cacheline fill overrides rd_data_c for that cycle while the affected
    // lookup replays on wr_cl_vld_i, matching the ==0 single-cycle arm's
    // broadcast contract and ==2's arbitration. Broadcasting also keeps the
    // 64-bit per-port response mux off the timing path.
    logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] hit_t1_q;
    logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] vld_t1_q;
    logic [G6LCCfg.DCACHE_SET_ASSOC-1:0][G6LCCfg.XLEN-1:0] rdata_cl_q;
    logic [G6LCCfg.DCACHE_SET_ASSOC-1:0][G6LCCfg.DCACHE_USER_WIDTH-1:0] ruser_cl_q;
    logic [WbufferAllDepth-1:0]                       wbuf_hit_oh_q;
    logic [WbufferAllDepth-1:0][(G6LCCfg.XLEN/8)-1:0] wbuf_vld_q;
    // r58-D1: per-entry {data,user} snapshot so the byte-lane merge tree
    // runs on registers (never live wbuffer_all — r38 pop-race).
    logic [WbufferAllRaw-1:0][G6LCCfg.XLEN-1:0]               wbuf_data_arr_q;
    logic [WbufferAllRaw-1:0][G6LCCfg.DCACHE_USER_WIDTH-1:0]   wbuf_user_arr_q;
    logic                                             refill_vld_q;
    logic [G6LCCfg.XLEN-1:0]                          refill_word_q;
    logic [G6LCCfg.DCACHE_USER_WIDTH-1:0]             refill_user_q;
    // G6LC-DBG: compared-request address snapshot for the memprobe (T1 regs,
    // reported combinationally one stage earlier than the ==2 probe).
    logic [G6LCCfg.DCACHE_TAG_WIDTH-1:0]              ptag_t1_q;
    logic [DCACHE_CL_IDX_WIDTH-1:0]                   pidx_t1_q;
    logic [G6LCCfg.DCACHE_OFFSET_WIDTH-1:0]           poff_t1_q;

    assign hit_sel         = hit_t1_q;
`ifdef G6LC_MUT_WBUF_FWD_LIVE_T2
    // Review mutation: the pre-fix T2 readout -- the hit one-hot and the
    // per-entry byte-valids are captured at T1 while the merge tree still
    // re-reads the positional payload live at T2.
    assign merge_hit       = wbuf_hit_oh_q;
    assign merge_vld       = wbuf_vld_q;
    for (genvar k = 0; k < WbufferAllDepth; k++) begin : gen_live_mut_src1
      assign wbuf_dat_src[k] = wbuffer_all[k].data;
      assign wbuf_usr_src[k] = wbuffer_all[k].user;
    end
    assign wbuffer_be      = fwd_be_c;
    assign wbuffer_rdata   = fwd_data_c;
    assign wbuffer_ruser   = fwd_user_c;
`else
    // r58-D1: hit one-hot and byte-valids are the T1 snapshot; the tree
    // reads wbuf_data_arr_q/wbuf_user_arr_q (snapshot), so the whole
    // merge — not just its inputs — is T2-domain. wbuffer_*_o alias the
    // T2 combinational merge (rd_data_c merges them into the response).
    assign merge_hit       = wbuf_hit_oh_q;
    assign merge_vld       = wbuf_vld_q;
    for (genvar e = 0; e < WbufferAllDepth; e++) begin : gen_snap_src1
      if (e < WbufferAllRaw) begin : gen_snap_real1
        assign wbuf_dat_src[e] = wbuf_data_arr_q[e];
        assign wbuf_usr_src[e] = wbuf_user_arr_q[e];
      end else begin : gen_snap_pad1
        assign wbuf_dat_src[e] = '0;
        assign wbuf_usr_src[e] = '0;
      end
    end
    assign wbuffer_be      = fwd_be_c;
    assign wbuffer_rdata   = fwd_data_c;
    assign wbuffer_ruser   = fwd_user_c;
`endif
    assign rdata_arr       = rdata_cl_q;
    assign ruser_arr       = ruser_cl_q;
    assign rd_refill       = refill_vld_q;
    assign rd_refill_word  = refill_word_q;
    assign rd_refill_user  = refill_user_q;
    assign fwd_hit_c       = (|wbuf_hit_oh_q) && (&wbuffer_be);

    // Combinational broadcast response (DcacheHitExtra==1). Like the ==0
    // single-cycle arm every port sees the same readout, but here every
    // response field is built entirely on the T1 registers so it is stable
    // for the whole presentation cycle. Only the serviced port's ctrl is in
    // READ_V (hit) or MISS_RTRN_V (refill) on that cycle: the grant-to-
    // verdict latency is fixed at two cycles, so the T1 pipe always holds
    // exactly the result for the port now collecting it, and a concurrent
    // cacheline fill overrides rd_data_c while the affected lookup replays
    // on wr_cl_vld_i. Broadcasting keeps the 64-bit per-port response mux
    // off the timing path (the ==2 pp_*_q holding registers are unnecessary
    // at this latency).
    for (genvar p = 0; p < NumPorts; p++) begin : gen_pp_rsp_c
      assign rd_hit_oh_o[p]       = hit_t1_q;
      assign rd_vld_bits_o[p]     = vld_t1_q;
      assign rd_data_o[p]         = rd_data_c;
      assign rd_user_o[p]         = rd_user_c;
      assign wbuffer_fwd_hit_o[p] = fwd_hit_c;
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rsp_t1
      if (!rst_ni) begin
        hit_t1_q       <= '0;
        vld_t1_q       <= '0;
        rdata_cl_q     <= '0;
        ruser_cl_q     <= '0;
        wbuf_hit_oh_q  <= '0;
        wbuf_vld_q     <= '0;
        wbuf_data_arr_q <= '0;
        wbuf_user_arr_q <= '0;
        refill_vld_q   <= 1'b0;
        refill_word_q  <= '0;
        refill_user_q  <= '0;
        ptag_t1_q      <= '0;
        pidx_t1_q      <= '0;
        poff_t1_q      <= '0;
      end else begin
        hit_t1_q      <= rd_hit_oh_c;
        vld_t1_q      <= rd_vld_bits_c;
        rdata_cl_q    <= rdata_cl;
        ruser_cl_q    <= ruser_cl;
        ptag_t1_q     <= rd_tag;
        pidx_t1_q     <= bank_idx_q;
        poff_t1_q     <= bank_off_q;
        wbuf_hit_oh_q <= wbuffer_hit_oh;
        for (int k = 0; k < WbufferAllDepth; k++)
          wbuf_vld_q[k]      <= wbuffer_all[k].valid;
        for (int k = 0; k < WbufferAllRaw; k++) begin
          wbuf_data_arr_q[k] <= wbuffer_all[k].data;
          wbuf_user_arr_q[k] <= wbuffer_all[k].user;
        end
        refill_vld_q  <= wr_cl_vld_i;
        refill_word_q <= wr_cl_data_i[wr_cl_off*G6LCCfg.XLEN+:G6LCCfg.XLEN];
        refill_user_q <= wr_cl_user_i[wr_cl_off*G6LCCfg.DCACHE_USER_WIDTH+:G6LCCfg.DCACHE_USER_WIDTH];
      end
    end

    // G6LC-DBG memprobe: ==1 analogue of the ==2 dump -- the response is
    // combinational on the T1 capture, so fire whenever the presented T1
    // result is a hit and report the same fields one stage earlier.
`ifdef VERILATOR
    integer memp_fd;
    // Opt-in like the other G6LC-DBG probes (see load_unit.sv): +G6LC_DBG_PROBES
    // or +G6LC_DBG_MEM, else memprobe_rvfi.txt is not opened.
    initial begin
      if ($test$plusargs("G6LC_DBG_PROBES") || $test$plusargs("G6LC_DBG_MEM"))
        memp_fd = $fopen("memprobe_rvfi.txt", "w");
      else
        memp_fd = -1;
    end
    always_ff @(posedge clk_i) begin : memp_dump
      if (memp_fd != -1 && (hit_t1_q != '0)) begin
        $fdisplay(memp_fd, "M %0d %h %h %h %h %h", $time,
                  ptag_t1_q, pidx_t1_q, poff_t1_q, hit_t1_q, rd_data_c);
      end
    end
`endif

    //pragma translate_off
    // r38 forward-snapshot equivalence: whenever every wbuffer_all slot
    // that contributed to the T1 capture is still present at the response
    // cycle with an unchanged byte-valid mask and payload, the combinational
    // forward word must equal the serial merge recomputed over the same hit
    // set. Identical check to the ==2 arm (the merge runs on the same T1
    // snapshot registers).
    logic [WbufferAllDepth-1:0]                    fsnap_ok;
    logic [(G6LCCfg.XLEN/8)-1:0]                   fsnap_be;
    logic [G6LCCfg.XLEN-1:0]                       fsnap_dat;
    logic [G6LCCfg.DCACHE_USER_WIDTH-1:0]          fsnap_usr;
    logic                                          fsnap_chk, fsnap_err;
    always_comb begin
      for (int e = 0; e < WbufferAllDepth; e++)
        fsnap_ok[e] = 1'b1;  // snapshot inputs — always self-consistent
      fsnap_be  = '0;
      fsnap_dat = '0;
      fsnap_usr = '0;
      for (int e = WbufferAllRaw - 1; e >= 0; e--)
        for (int k = 0; k < G6LCCfg.XLEN / 8; k++)
          if (wbuf_hit_oh_q[e] && wbuf_vld_q[e][k]) begin
            fsnap_be[k]       = 1'b1;
            fsnap_dat[8*k+:8] = wbuf_data_arr_q[e][8*k+:8];
            if (k < ((G6LCCfg.DCACHE_USER_WIDTH / 8 <
                      G6LCCfg.XLEN / 8) ? G6LCCfg.DCACHE_USER_WIDTH / 8
                                       : G6LCCfg.XLEN / 8))
              fsnap_usr[8*k+:8] = wbuf_user_arr_q[e][8*k+:8];
          end
      fsnap_err = (fsnap_be != fwd_be_c);
      for (int k = 0; k < G6LCCfg.XLEN / 8; k++)
        if (fsnap_be[k] && (fsnap_dat[8*k+:8] != fwd_data_c[8*k+:8]))
          fsnap_err = 1'b1;
      for (int k = 0; k < ((G6LCCfg.DCACHE_USER_WIDTH / 8 <
                            G6LCCfg.XLEN / 8) ?
                           G6LCCfg.DCACHE_USER_WIDTH / 8 :
                           G6LCCfg.XLEN / 8); k++)
        if (fsnap_be[k] && (fsnap_usr[8*k+:8] != fwd_user_c[8*k+:8]))
          fsnap_err = 1'b1;
    end
    assign fsnap_chk = |wbuf_hit_oh_q && &(~wbuf_hit_oh_q | fsnap_ok);
    int unsigned fwd_snap_n = 0;
    always_ff @(posedge clk_i) begin : p_fwd_snap_eq
      if (rst_ni && fsnap_chk) begin
        fwd_snap_n <= fwd_snap_n + 1;
`ifndef G6LC_MUT_WBUF_FWD_LIVE_T2
        g6lc_fwd_snap_eq: assert (!fsnap_err)
          else $error("wt_dcache_mem: fwd snapshot diverged from live merge");
`endif
      end
    end
    final begin
      if ($test$plusargs("equiv_report"))
        $display("[equiv] wt_dcache_mem fwd_snap: checked=%0d", fwd_snap_n);
    end
    //pragma translate_on
  end else begin : gen_rsp_live
    assign hit_sel         = rd_hit_oh_c;
    assign merge_hit       = wbuffer_hit_oh;
    for (genvar k = 0; k < WbufferAllDepth; k++) begin : gen_merge_vld_live
      assign merge_vld[k] = wbuffer_all[k].valid;
      assign wbuf_dat_src[k] = wbuffer_all[k].data;
      assign wbuf_usr_src[k] = wbuffer_all[k].user;
    end
    assign rdata_arr       = rdata_cl;
    assign ruser_arr       = ruser_cl;
    assign rd_refill       = wr_cl_vld_i;
    assign rd_refill_word  = wr_cl_data_i[wr_cl_off*G6LCCfg.XLEN+:G6LCCfg.XLEN];
    assign rd_refill_user  = wr_cl_user_i[wr_cl_off*G6LCCfg.DCACHE_USER_WIDTH+:G6LCCfg.DCACHE_USER_WIDTH];
    assign wbuffer_be      = fwd_be_c;
    assign wbuffer_rdata   = fwd_data_c;
    assign wbuffer_ruser   = fwd_user_c;
    assign fwd_hit_c       = (|wbuffer_hit_oh) && (&wbuffer_be);

    // Single-cycle arm keeps the shared broadcast on every port: with no
    // registered response there is no holding register to attribute a result
    // to, matching the pre-per-port behaviour exactly.
    for (genvar p = 0; p < NumPorts; p++) begin : gen_pp_rsp_live
      assign rd_hit_oh_o[p]       = rd_hit_oh_c;
      assign rd_vld_bits_o[p]     = rd_vld_bits_c;
      assign rd_data_o[p]         = rd_data_c;
      assign rd_user_o[p]         = rd_user_c;
      assign wbuffer_fwd_hit_o[p] = fwd_hit_c;
    end
  end

  ///////////////////////////////////////////////////////
  // memory arrays and regs
  ///////////////////////////////////////////////////////

  logic [G6LCCfg.DCACHE_TAG_WIDTH:0] vld_tag_rdata[G6LCCfg.DCACHE_SET_ASSOC-1:0];

  for (genvar k = 0; k < DCACHE_NUM_BANKS; k++) begin : gen_data_banks
    // Data RAM
    sram_cache #(
        .USER_WIDTH (G6LCCfg.DCACHE_SET_ASSOC * G6LCCfg.DCACHE_USER_WIDTH),
        .DATA_WIDTH (G6LCCfg.DCACHE_SET_ASSOC * G6LCCfg.XLEN),
        .USER_EN    (G6LCCfg.DATA_USER_EN),
        .BYTE_ACCESS(1),
        .TECHNO_CUT (G6LCCfg.TechnoCut),
        .NUM_WORDS  (G6LCCfg.DCACHE_NUM_WORDS)
    ) i_data_sram (
        .clk_i  (clk_i),
        .rst_ni (rst_ni),
        .req_i  (bank_req[k]),
        .we_i   (bank_we[k]),
        .addr_i (bank_idx[k]),
        .wuser_i(bank_wuser[k]),
        .wdata_i(bank_wdata[k]),
        .be_i   (bank_be[k]),
        .ruser_o(bank_ruser[k]),
        .rdata_o(bank_rdata[k])
    );
  end

  for (genvar i = 0; i < G6LCCfg.DCACHE_SET_ASSOC; i++) begin : gen_tag_srams

    assign tag_rdata[i]     = vld_tag_rdata[i][G6LCCfg.DCACHE_TAG_WIDTH-1:0];
    assign rd_vld_bits_c[i] = vld_tag_rdata[i][G6LCCfg.DCACHE_TAG_WIDTH];

    // Tag RAM
    sram_cache #(
        // tag + valid bit
        .DATA_WIDTH (G6LCCfg.DCACHE_TAG_WIDTH + 1),
        .BYTE_ACCESS(0),
        .TECHNO_CUT (G6LCCfg.TechnoCut),
        .NUM_WORDS  (G6LCCfg.DCACHE_NUM_WORDS)
    ) i_tag_sram (
        .clk_i  (clk_i),
        .rst_ni (rst_ni),
        .req_i  (vld_req[i]),
        .we_i   (vld_we),
        .addr_i (vld_addr),
        .wuser_i('0),
        .wdata_i({vld_wdata[i], wr_cl_tag_i}),
        .be_i   ('1),
        .ruser_o(),
        .rdata_o(vld_tag_rdata[i])
    );
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_regs
    if (!rst_ni) begin
      bank_idx_q <= '0;
      bank_off_q <= '0;
      vld_sel_q  <= '0;
      cmp_en_q   <= '0;
    end else begin
      bank_idx_q <= bank_idx_d;
      bank_off_q <= bank_off_d;
      vld_sel_q  <= vld_sel_d;
      cmp_en_q   <= cmp_en_d;
    end
  end

  ///////////////////////////////////////////////////////
  // assertions
  ///////////////////////////////////////////////////////

  //pragma translate_off
  bit smt_mem_trace, smt_mem_watch;
  logic [G6LCCfg.PLEN-1:0] smt_mem_address;
  int unsigned smt_mem_cycle = 0;
  int unsigned smt_mem_lo = 0, smt_mem_hi = 32'hffffffff;  // r100: +trace_from/+trace_to
  initial begin
    smt_mem_watch = $value$plusargs("smt_mem_watch=%h", smt_mem_address);
    smt_mem_trace = $test$plusargs("smt_flow_trace") || smt_mem_watch;
    void'($value$plusargs("trace_from=%d", smt_mem_lo));
    void'($value$plusargs("trace_to=%d", smt_mem_hi));
  end
  always @(posedge clk_i) begin
    if (!rst_ni) smt_mem_cycle = 0;
    else if (smt_mem_trace) begin
      smt_mem_cycle++;
      if (smt_mem_cycle >= smt_mem_lo && smt_mem_cycle <= smt_mem_hi) begin
      if ((cmp_en_q || wr_cl_vld_i) && (!smt_mem_watch ||
          (wbuffer_cmp_addr >> G6LCCfg.XLEN_ALIGN_BYTES) == (smt_mem_address >> G6LCCfg.XLEN_ALIGN_BYTES)))
        $display("[smt-flow] wt_lookup cycle=%0d port=%0d pa=%h hit=%h raw=%h forward=%h be=%h result=%h refill=%b",
                 smt_mem_cycle, vld_sel_q, wbuffer_cmp_addr, rd_hit_oh_o, rdata,
                 wbuffer_hit_oh, wbuffer_be, rd_data_o, wr_cl_vld_i);
      if ((|wr_req_i) && (!smt_mem_watch || {wr_idx_i, wr_off_i} == smt_mem_address[G6LCCfg.DCACHE_INDEX_WIDTH-1:0]))
        $display("[smt-flow] wt_word cycle=%0d idx=%h off=%h ways=%h ack=%b data=%h be=%h denied=%b",
                 smt_mem_cycle, wr_idx_i, wr_off_i, wr_req_i, wr_ack_o,
                 wr_data_i, wr_data_be_i, wr_denied);
      if ((inv_req_i || wr_denied) && (!smt_mem_watch ||
          vld_addr == smt_mem_address[G6LCCfg.DCACHE_INDEX_WIDTH-1:G6LCCfg.DCACHE_OFFSET_WIDTH]))
        $display("[smt-flow] wt_inval cycle=%0d idx=%h ways=%h valid=%h explicit=%b ack=%b",
                 smt_mem_cycle, vld_addr, vld_req, vld_wdata, inv_req_i, inv_ack_o);
      end
    end
  end

  // r-casdiag: read-port stall detector. A port ctrl holds rd_req_i high in
  // IDLE/READ_WAIT until the arbiter grants (rd_ack_o). When a request is
  // pending but NO port is granted for many consecutive cycles, the blocker
  // is rd_port_busy = wr_cl_vld_i | inv_req_i (missunit line-install vs
  // wbuffer fixup invalidation). Dump the breakdown to name the stuck side.
  int unsigned rd_stall_c = 0;
  always @(posedge clk_i) begin
    if (!rst_ni) rd_stall_c = 0;
    else if (smt_mem_trace) begin
      if ((|rd_req_i) && !(|rd_ack_o)) rd_stall_c++;
      else rd_stall_c = 0;
      if ((rd_stall_c == 200) || ((rd_stall_c > 200) && ((rd_stall_c % 500) == 0))) begin
        $display("[dcache-stall] cyc=%0d n=%0d req=%b ack=%b masked=%b prio=%b portbusy=%b wrclvld=%b invreq=%b refill=%b wrclwe=%b wrreq=%b wrack=%b wrdenied=%b invack=%b",
                 smt_mem_cycle, rd_stall_c, rd_req_i, rd_ack_o, rd_req_masked,
                 rd_req_prio, rd_port_busy, wr_cl_vld_i, inv_req_i, refill_line,
                 wr_cl_we_i, wr_req_i, wr_ack_o, wr_denied, inv_ack_o);
        $fflush;
      end
    end
  end

  // T43 invariant: a missunit line write / invalidation writes its own valid
  // bits (at most one way set -- the refilled way), never another path's.
  missunit_vld_write_own_bits :
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      (wr_cl_vld_i && |wr_cl_we_i) |-> (vld_wdata == wr_vld_bits_i && $onehot0(vld_wdata)))
  else $error("[l1 dcache] missunit line write at idx %h would validate ways %h (own bits %h, inv_req=%b)",
              wr_cl_idx_i, vld_wdata, wr_vld_bits_i, inv_req_i);
`ifndef VERILATOR
  initial begin
    cach_line_width_axi :
    assert (G6LCCfg.DCACHE_LINE_WIDTH >= G6LCCfg.AxiDataWidth)
    else $fatal(1, "[l1 dcache] cache line size needs to be greater or equal AXI data width");
  end

  initial begin
    axi_xlen :
    assert (G6LCCfg.AxiDataWidth >= G6LCCfg.XLEN)
    else $fatal(1, "[l1 dcache] AXI data width needs to be greater or equal G6LCCfg.XLEN");
  end

  initial begin
    cach_line_width_xlen :
    assert (G6LCCfg.DCACHE_LINE_WIDTH > G6LCCfg.XLEN)
    else $fatal(1, "[l1 dcache] cache_line_size needs to be greater than G6LCCfg.XLEN");
  end

  // hyp8: the hit is registered DcacheHitExtra cycles deeper than the
  // SRAM-rdata cycle (accepted request +1 live, +DcacheHitExtra piped).
  hit_hot1 :
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      (&vld_req && !vld_we) |-> ##(1 + HypCfg.DcacheHitExtra) $onehot0(
      rd_hit_oh_o
  ))
  else $fatal(1, "[l1 dcache] rd_hit_oh_o signal must be hot1");

  word_write_hot1 :
  assert property (@(posedge clk_i) disable iff (!rst_ni) wr_ack_o |-> $onehot0(wr_req_i))
  else $fatal(1, "[l1 dcache] wr_req_i signal must be hot1");

  wbuffer_hit_hot1 :
  assert property (@(posedge clk_i) disable iff (!rst_ni) &vld_req |-> !vld_we |=> $onehot0(
      wbuffer_hit_oh
  ))
  else $fatal(1, "[l1 dcache] wbuffer_hit_oh signal must be hot1");

  // this is only used for verification!
  logic vld_mirror[G6LCCfg.DCACHE_NUM_WORDS-1:0][G6LCCfg.DCACHE_SET_ASSOC-1:0];
  logic [G6LCCfg.DCACHE_TAG_WIDTH-1:0] tag_mirror[G6LCCfg.DCACHE_NUM_WORDS-1:0][G6LCCfg.DCACHE_SET_ASSOC-1:0];
  logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] tag_write_duplicate_test;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_mirror
    if (!rst_ni) begin
      vld_mirror <= '{default: '0};
      tag_mirror <= '{default: '0};
    end else begin
      for (int i = 0; i < G6LCCfg.DCACHE_SET_ASSOC; i++) begin
        if (vld_req[i] & vld_we) begin
          vld_mirror[vld_addr][i] <= vld_wdata[i];
          tag_mirror[vld_addr][i] <= wr_cl_tag_i;
        end
      end
    end
  end

  for (genvar i = 0; i < G6LCCfg.DCACHE_SET_ASSOC; i++) begin : gen_tag_dubl_test
    assign tag_write_duplicate_test[i] = (tag_mirror[vld_addr][i] == wr_cl_tag_i) & vld_mirror[vld_addr][i] & (|vld_wdata);
  end

  tag_write_duplicate :
  assert property (
    @(posedge clk_i) disable iff (!rst_ni) |vld_req |-> vld_we |-> !(|tag_write_duplicate_test))
  else $fatal(1, "[l1 dcache] cannot allocate a CL that is already present in the cache");

`endif
  //pragma translate_on

endmodule  // wt_dcache_mem

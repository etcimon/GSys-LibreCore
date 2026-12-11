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
// Date: 13.09.2018
// Description: Write-Through Data cache that is compatible with openpiton.


module wt_dcache
  import g6lc_core_pkg::*;
  import wt_cache_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    // hyp8: response staging — DcacheHitExtra=2 (mem T1/T2, ctrl READ_WAIT/
    // READ_V) and WbufPipelined (wbuffer W1/W2 + registered data_gnt). The
    // registered boundary on the shared response mux is realized by the
    // wt_dcache_mem T2 output registers: rd_data/rd_hit_oh/rd_vld_bits/
    // wbuffer_fwd_hit leave the array block as registers, so the fan-out to
    // the NumPorts controllers carries no combinational response path.
    parameter g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = g6lc_hyp_pkg::Hyp8,
    parameter type dcache_req_i_t = logic,
    parameter type dcache_req_o_t = logic,
    parameter type dcache_req_t = logic,
    parameter type dcache_rtrn_t = logic,
    parameter int unsigned NumPorts = 4,  // number of miss ports
    // ID to be used for read and AMO transactions.
    // note that the write buffer uses all IDs up to DCACHE_MAX_TX-1 for write transactions
    parameter logic [G6LCCfg.MEM_TID_WIDTH-1:0] RdAmoTxId = 1
) (
    input logic clk_i,  // Clock
    input logic rst_ni, // Asynchronous reset active low

    // Cache management
    input logic enable_i,  // from CSR
    input logic flush_i,  // high until acknowledged
    output logic flush_ack_o,  // send a single cycle acknowledge signal when the cache is flushed
    output logic miss_o,  // we missed on a ld/st
    output logic wbuffer_empty_o,
    output logic wbuffer_not_ni_o,
    // CMO sideband (T9a eWT): Zicbom store-port commands are issued on this
    // dedicated channel once the write buffer has drained — they never enter
    // the write buffer as data writes. cmo_op_o encodes 0=inval, 1=clean,
    // 2=flush. cmo_done_i pulses once when the hierarchy completed the op.
    output logic                    cmo_valid_o,
    output logic [1:0]              cmo_op_o,
    output logic [G6LCCfg.PLEN-1:0] cmo_addr_o,
    input  logic                    cmo_ready_i,
    input  logic                    cmo_done_i,

    // AMO interface
    input  amo_req_t  amo_req_i,
    output amo_resp_t amo_resp_o,
    input  logic      mbe_i,

    // Request ports
    input  dcache_req_i_t [NumPorts-1:0] req_ports_i,
    output dcache_req_o_t [NumPorts-1:0] req_ports_o,

    output logic [NumPorts-1:0][G6LCCfg.DCACHE_SET_ASSOC-1:0] miss_vld_bits_o,

    // SL-W PMU events
    output logic pm_void_ack_o,
    output logic pm_fixup_write_o,
    output logic pm_fixup_inval_o,
    output logic pm_fixup_full_o,

    input  logic         mem_rtrn_vld_i,
    input  dcache_rtrn_t mem_rtrn_i,
    output logic         mem_data_req_o,
    input  logic         mem_data_ack_i,
    output dcache_req_t  mem_data_o,

    // debug: per-port controller FSM state (hang dumps, sim observability)
    output logic [NumPorts-1:0][3:0] dbg_ctrl_st_o
);

  localparam DCACHE_CL_IDX_WIDTH = $clog2(G6LCCfg.DCACHE_NUM_WORDS);

  localparam type wbuffer_t = struct packed {
    logic [G6LCCfg.DCACHE_TAG_WIDTH+(G6LCCfg.DCACHE_INDEX_WIDTH-G6LCCfg.XLEN_ALIGN_BYTES)-1:0] wtag;
    logic [G6LCCfg.XLEN-1:0] data;
    logic [G6LCCfg.DCACHE_USER_WIDTH-1:0] user;
    logic [(G6LCCfg.XLEN/8)-1:0] dirty;  // byte is dirty
    logic [(G6LCCfg.XLEN/8)-1:0] valid;  // byte is valid
    logic [(G6LCCfg.XLEN/8)-1:0] txblock;  // byte is part of transaction in-flight
    logic checked;  // if cache state of this word has been checked
    logic [G6LCCfg.DCACHE_SET_ASSOC-1:0] hit_oh;  // valid way in the cache
  };

  // miss unit <-> read controllers
  logic                                                                           cache_en;

  // miss unit <-> memory
  logic                                                                           wr_cl_vld;
  logic                                                                           wr_cl_nc;
  logic     [      G6LCCfg.DCACHE_SET_ASSOC-1:0]                                  wr_cl_we;
  logic     [      G6LCCfg.DCACHE_TAG_WIDTH-1:0]                                  wr_cl_tag;
  logic     [           DCACHE_CL_IDX_WIDTH-1:0]                                  wr_cl_idx;
  logic     [   G6LCCfg.DCACHE_OFFSET_WIDTH-1:0]                                  wr_cl_off;
  logic     [     G6LCCfg.DCACHE_LINE_WIDTH-1:0]                                  wr_cl_data;
  logic     [G6LCCfg.DCACHE_USER_LINE_WIDTH-1:0]                                  wr_cl_user;
  logic     [   G6LCCfg.DCACHE_LINE_WIDTH/8-1:0]                                  wr_cl_data_be;
  logic     [      G6LCCfg.DCACHE_SET_ASSOC-1:0]                                  wr_vld_bits;
  logic                                                                           wr_cl_inv;
  // In-flight MSHR refill for the wbuffer fixup tag-miss contract
  logic                                                                           mshr_vld;
  logic     [           DCACHE_CL_IDX_WIDTH-1:0]                                  mshr_cl_idx;
  logic     [      G6LCCfg.DCACHE_SET_ASSOC-1:0]                                  wr_req;
  logic                                                                           wr_ack;
  logic     [           DCACHE_CL_IDX_WIDTH-1:0]                                  wr_idx;
  logic     [   G6LCCfg.DCACHE_OFFSET_WIDTH-1:0]                                  wr_off;
  logic     [                  G6LCCfg.XLEN-1:0]                                  wr_data;
  logic     [              (G6LCCfg.XLEN/8)-1:0]                                  wr_data_be;
  logic     [     G6LCCfg.DCACHE_USER_WIDTH-1:0]                                  wr_user;

  // SL-W explicit line invalidation
  logic                                                                           inv_req;
  logic                                                                           inv_ack;
  logic     [           DCACHE_CL_IDX_WIDTH-1:0]                                  inv_idx;
  logic     [      G6LCCfg.DCACHE_SET_ASSOC-1:0]                                  inv_way_oh;
  logic     [      G6LCCfg.DCACHE_SET_ASSOC-1:0]                                  inv_vld_bits;
  // SL-W PMU events
  logic                                                                           pm_void_ack;
  logic                                                                           pm_fixup_write;
  logic                                                                           pm_fixup_inval;
  logic                                                                           pm_fixup_full;

  // miss unit <-> controllers/wbuffer
  logic     [                      NumPorts-1:0]                                  miss_req;
  logic     [                      NumPorts-1:0]                                  miss_ack;
  logic     [                      NumPorts-1:0]                                  miss_nc;
  logic     [                      NumPorts-1:0]                                  miss_we;
  logic     [                      NumPorts-1:0][               G6LCCfg.XLEN-1:0] miss_wdata;
  logic     [                      NumPorts-1:0][  G6LCCfg.DCACHE_USER_WIDTH-1:0] miss_wuser;
  logic     [                      NumPorts-1:0][               G6LCCfg.PLEN-1:0] miss_paddr;
  logic     [                      NumPorts-1:0][                            2:0] miss_size;
  logic     [                      NumPorts-1:0][      G6LCCfg.MEM_TID_WIDTH-1:0] miss_id;
  logic     [                      NumPorts-1:0][                            2:0] miss_prot;
  logic     [                      NumPorts-1:0]                                  miss_replay;
  logic     [                      NumPorts-1:0]                                  miss_rtrn_vld;
  logic     [         G6LCCfg.MEM_TID_WIDTH-1:0]                                  miss_rtrn_id;

  // memory <-> read controllers/miss unit
  logic     [                      NumPorts-1:0]                                  rd_prio;
  logic     [                      NumPorts-1:0]                                  rd_tag_only;
  logic     [                      NumPorts-1:0]                                  rd_req;
  logic     [                      NumPorts-1:0]                                  rd_ack;
  logic     [                      NumPorts-1:0][   G6LCCfg.DCACHE_TAG_WIDTH-1:0] rd_tag;
  logic     [                      NumPorts-1:0][        DCACHE_CL_IDX_WIDTH-1:0] rd_idx;
  logic     [                      NumPorts-1:0][G6LCCfg.DCACHE_OFFSET_WIDTH-1:0] rd_off;
  logic     [                  G6LCCfg.XLEN-1:0]                                  rd_data;
  logic     [     G6LCCfg.DCACHE_USER_WIDTH-1:0]                                  rd_user;
  logic     [      G6LCCfg.DCACHE_SET_ASSOC-1:0]                                  rd_vld_bits;
  logic     [      G6LCCfg.DCACHE_SET_ASSOC-1:0]                                  rd_hit_oh;

  // miss unit <-> wbuffer
  logic     [         G6LCCfg.DCACHE_MAX_TX-1:0][               G6LCCfg.PLEN-1:0] tx_paddr;
  logic     [         G6LCCfg.DCACHE_MAX_TX-1:0]                                  tx_vld;
  logic                                                                           wbuffer_fwd_hit;

  // wbuffer <-> memory
  // hyp8: export bundle carries WbufDepth+1 words (in-flight pending record).
  // hyp8 r5: 2 pending-export slots (W3-pending record + fresh accept).
  wbuffer_t [     G6LCCfg.WtDcacheWbufDepth+1:0]                                wbuffer_data;
  wbuffer_t [                         G6LCCfg.WtDcacheFixupDepth:0]               fixup_wbuffer;


  ///////////////////////////////////////////////////////
  // miss handling unit
  ///////////////////////////////////////////////////////

  wt_dcache_missunit #(
      .G6LCCfg(G6LCCfg),
      .DCACHE_CL_IDX_WIDTH(DCACHE_CL_IDX_WIDTH),
      .dcache_req_t(dcache_req_t),
      .dcache_rtrn_t(dcache_rtrn_t),
      .AmoTxId(RdAmoTxId),
      .NumPorts(NumPorts)
  ) i_wt_dcache_missunit (
      .clk_i          (clk_i),
      .rst_ni         (rst_ni),
      .enable_i       (enable_i),
      .flush_i        (flush_i),
      .flush_ack_o    (flush_ack_o),
      .miss_o         (miss_o),
      .wbuffer_empty_i(wbuffer_empty_o),
      .cache_en_o     (cache_en),
      // amo interface
      .amo_req_i      (amo_req_i),
      .amo_resp_o     (amo_resp_o),
      .mbe_i          (mbe_i),
      // miss handling interface
      .miss_req_i     (miss_req),
      .miss_ack_o     (miss_ack),
      .miss_nc_i      (miss_nc),
      .miss_we_i      (miss_we),
      .miss_wdata_i   (miss_wdata),
      .miss_wuser_i   (miss_wuser),
      .miss_paddr_i   (miss_paddr),
      .miss_vld_bits_i(miss_vld_bits_o),
      .miss_size_i    (miss_size),
      .miss_id_i      (miss_id),
      .miss_prot_i    (miss_prot),
      .miss_replay_o  (miss_replay),
      .miss_rtrn_vld_o(miss_rtrn_vld),
      .miss_rtrn_id_o (miss_rtrn_id),
      // from writebuffer
      .tx_paddr_i     (tx_paddr),
      .tx_vld_i       (tx_vld),
      // cache memory interface
      .wr_cl_vld_o    (wr_cl_vld),
      .wr_cl_nc_o     (wr_cl_nc),
      .wr_cl_we_o     (wr_cl_we),
      .wr_cl_tag_o    (wr_cl_tag),
      .wr_cl_idx_o    (wr_cl_idx),
      .wr_cl_off_o    (wr_cl_off),
      .wr_cl_data_o   (wr_cl_data),
      .wr_cl_user_o   (wr_cl_user),
      .wr_cl_data_be_o(wr_cl_data_be),
      .wr_vld_bits_o  (wr_vld_bits),
      // MSHR occupancy export for the wbuffer fixup tag-miss contract
      .mshr_vld_o     (mshr_vld),
      .mshr_cl_idx_o  (mshr_cl_idx),
      // memory interface
      .mem_rtrn_vld_i (mem_rtrn_vld_i),
      .mem_rtrn_i     (mem_rtrn_i),
      .mem_data_req_o (mem_data_req_o),
      .mem_data_ack_i (mem_data_ack_i),
      .mem_data_o     (mem_data_o)
  );

  ///////////////////////////////////////////////////////
  // read controllers (LD unit and PTW/MMU)
  ///////////////////////////////////////////////////////

  // 0 is used by MMU or implicit read by zcmt, 1 by READ access requests
  for (genvar k = 0; k < NumPorts - 1; k++) begin : gen_rd_ports
    // set these to high prio ports
    // Page walks and demand loads block the pipeline while they are pending,
    // so they outrank the write path; without this the store stream can starve
    // a PTW and stall fetch behind it.
    if ((k == 0 && (G6LCCfg.MmuPresent || G6LCCfg.RVZCMT )) || (k == 1) || (k == 2 && G6LCCfg.EnableAccelerator)) begin
      

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=wt_dcache  region=4307  makespan=4.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: cmo_addr_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to cmo_addr_q
// order expect: cmo_fsm_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to cmo_fsm_q
// order expect: cmo_op_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to cmo_op_q
// order expect: cmo_rvalid_q  ready_cycle=1  ready_fo4=4.500  OpenSTA: report_timing -from clk_i -to cmo_rvalid_q
// order expect: zero_rvalid_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to zero_rvalid_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     cmo_addr_q <= …; // sv-timing: cycle 1/1 on clk_i
//     cmo_fsm_q <= …; // sv-timing: cycle 1/1 on clk_i
//     cmo_op_q <= …; // sv-timing: cycle 1/1 on clk_i
//     cmo_rvalid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     zero_rvalid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node14857 c=3.50 slack=1.00 */
//     /* node14858 c=3.50 slack=1.00 */
//     /* node14859 c=3.50 slack=1.00 */
//     /* node14860 c=3.50 slack=1.00 */
//     /* node14861 c=3.50 slack=1.00 */
//     /* node14862 c=3.50 slack=1.00 */
//     /* node14863 c=3.50 slack=1.00 */
//     /* node14864 c=3.50 slack=1.00 */
//     /* node14865 c=4.50 slack=0.00 */
//     /* node14866 c=3.50 slack=1.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
assign rd_prio[k] = 1'b1;
      wt_dcache_ctrl #(
          .G6LCCfg(G6LCCfg),
          .HypCfg(HypCfg),
          .DCACHE_CL_IDX_WIDTH(DCACHE_CL_IDX_WIDTH),
          .dcache_req_i_t(dcache_req_i_t),
          .dcache_req_o_t(dcache_req_o_t),
          .RdTxId(RdAmoTxId)
      ) i_wt_dcache_ctrl (
          .clk_i          (clk_i),
          .rst_ni         (rst_ni),
          .cache_en_i     (cache_en),
          // reqs from core
          .req_port_i     (req_ports_i[k]),
          .req_port_o     (req_ports_o[k]),
          // miss interface
          .miss_req_o     (miss_req[k]),
          .miss_ack_i     (miss_ack[k]),
          .miss_we_o      (miss_we[k]),
          .miss_wdata_o   (miss_wdata[k]),
          .miss_wuser_o   (miss_wuser[k]),
          .miss_vld_bits_o(miss_vld_bits_o[k]),
          .miss_paddr_o   (miss_paddr[k]),
          .miss_nc_o      (miss_nc[k]),
          .miss_size_o    (miss_size[k]),
          .miss_id_o      (miss_id[k]),
          .miss_prot_o    (miss_prot[k]),
          .miss_replay_i  (miss_replay[k]),
          .miss_rtrn_vld_i(miss_rtrn_vld[k]),
          // used to detect readout mux collisions
          .wr_cl_vld_i    (wr_cl_vld),
          // cache mem interface
          .rd_tag_o       (rd_tag[k]),
          .rd_idx_o       (rd_idx[k]),
          .rd_off_o       (rd_off[k]),
          .rd_req_o       (rd_req[k]),
          .rd_tag_only_o  (rd_tag_only[k]),
          .rd_ack_i       (rd_ack[k]),
          .rd_data_i      (rd_data),
          .rd_user_i      (rd_user),
          .rd_vld_bits_i  (rd_vld_bits),
          .rd_hit_oh_i    (rd_hit_oh),
          .wbuffer_fwd_hit_i(wbuffer_fwd_hit),
          .dbg_st_o       (dbg_ctrl_st_o[k])
      );
    end else begin
      assign rd_prio[k] = 1'b0;
      assign req_ports_o[k] = '0;
      assign miss_req[k] = 1'b0;
      assign miss_we[k] = 1'b0;
      assign miss_wdata[k] = {{G6LCCfg.XLEN} {1'b0}};
      assign miss_wuser[k] = {{G6LCCfg.DCACHE_USER_WIDTH} {1'b0}};
      assign miss_vld_bits_o[k] = {{G6LCCfg.DCACHE_SET_ASSOC} {1'b0}};
      assign miss_paddr[k] = {{G6LCCfg.PLEN} {1'b0}};
      assign miss_nc[k] = 1'b0;
      assign miss_size[k] = 3'b0;
      assign miss_id[k] = {{G6LCCfg.MEM_TID_WIDTH} {1'b0}};
      assign miss_prot[k] = 3'b000;
      assign rd_tag[k] = {{G6LCCfg.DCACHE_TAG_WIDTH} {1'b0}};
      assign rd_idx[k] = {{DCACHE_CL_IDX_WIDTH} {1'b0}};
      assign rd_off[k] = {{G6LCCfg.DCACHE_OFFSET_WIDTH} {1'b0}};
      assign rd_req[k] = 1'b0;
      assign rd_tag_only[k] = 1'b0;
      assign dbg_ctrl_st_o[k] = '0;
    end
  end

  ///////////////////////////////////////////////////////
  // store unit controller
  ///////////////////////////////////////////////////////

  // set read port to low priority
  assign rd_prio[NumPorts-1] = 1'b0;
  // store port is served by the wbuffer (no wt_dcache_ctrl) — tie off debug state
  assign dbg_ctrl_st_o[NumPorts-1] = '0;

  // A cacheline write with way enables but no valid bits is an invalidation
  // (external/self/CAS invalidation or flush); a refill installs vld_bits.
  assign wr_cl_inv = (|wr_cl_we) & ~(|wr_vld_bits);

  ///////////////////////////////////////////////////////
  // CBO sideband interception (T9a eWT)
  ///////////////////////////////////////////////////////
  // A Zicbom store-port request (cbo_op in {INVAL, CLEAN, FLUSH}) is a
  // cache-block operation, not a data write: the tracker below grants it,
  // captures the physical address, drains the write buffer (uniform for all
  // three ops — this keeps a CBO ordered behind the hart's own in-flight
  // stores), and issues the command once on the cmo_* sideband. The store
  // buffer's commit-queue entry then retires on a single data_rvalid pulse.
  // cbo.zero stays an ordinary store: the store buffer drains its single
  // commit entry as CBOZ_BEATS line-width stores, each tagged CBO_ZERO, and
  // each beat gets one rvalid pulse so the entry retires after the last
  // beat.
  // Timing impact: a cbo_op compare on the store port's grant mux plus a
  // 4-state FSM on registered fields; no path into tag lookup or the read
  // ports.
  dcache_req_i_t wbuf_port_req;
  dcache_req_o_t wbuf_port_rsp;

  if (G6LCCfg.RVZiCbom || G6LCCfg.RVZiCboz) begin : gen_cmo
    typedef enum logic [1:0] {
      CMO_S_IDLE,
      CMO_S_DRAIN,
      CMO_S_ISSUE,
      CMO_S_WAIT
    } cmo_fsm_e;

    cmo_fsm_e cmo_fsm_q, cmo_fsm_d;
    logic [G6LCCfg.PLEN-1:0] cmo_addr_q, cmo_addr_d;
    logic [1:0] cmo_op_q, cmo_op_d;
    logic cmo_rvalid_q;
    logic zero_rvalid_q;

    wire cmo_req = G6LCCfg.RVZiCbom && req_ports_i[NumPorts-1].data_req &&
                   (req_ports_i[NumPorts-1].cbo_op == g6lc_core_pkg::CBO_INVAL ||
                    req_ports_i[NumPorts-1].cbo_op == g6lc_core_pkg::CBO_CLEAN ||
                    req_ports_i[NumPorts-1].cbo_op == g6lc_core_pkg::CBO_FLUSH);
    wire zero_req = G6LCCfg.RVZiCboz && req_ports_i[NumPorts-1].data_req &&
                    req_ports_i[NumPorts-1].cbo_op == g6lc_core_pkg::CBO_ZERO;
    // A CMO request is granted as soon as the tracker is free; the buffer
    // drain below restores ordering relative to the hart's earlier stores.
    wire cmo_gnt = cmo_req && (cmo_fsm_q == CMO_S_IDLE);

    always_comb begin
      wbuf_port_req = req_ports_i[NumPorts-1];
      wbuf_port_req.data_req = req_ports_i[NumPorts-1].data_req && !cmo_req;
      wbuf_port_req.data_we = req_ports_i[NumPorts-1].data_we && !cmo_req;
      req_ports_o[NumPorts-1] = wbuf_port_rsp;
      req_ports_o[NumPorts-1].data_gnt = cmo_req ? cmo_gnt : wbuf_port_rsp.data_gnt;
      req_ports_o[NumPorts-1].data_rvalid = wbuf_port_rsp.data_rvalid |
                                            cmo_rvalid_q | zero_rvalid_q;
    end

    always_comb begin
      cmo_fsm_d   = cmo_fsm_q;
      cmo_addr_d  = cmo_addr_q;
      cmo_op_d    = cmo_op_q;
      cmo_valid_o = 1'b0;
      cmo_op_o    = cmo_op_q;
      cmo_addr_o  = cmo_addr_q;
      unique case (cmo_fsm_q)
        CMO_S_IDLE: if (cmo_gnt) begin
          cmo_addr_d = G6LCCfg.PLEN'({req_ports_i[NumPorts-1].address_tag,
                                     req_ports_i[NumPorts-1].address_index});
          cmo_op_d = (req_ports_i[NumPorts-1].cbo_op == g6lc_core_pkg::CBO_INVAL) ? 2'd0 :
                     (req_ports_i[NumPorts-1].cbo_op == g6lc_core_pkg::CBO_CLEAN) ? 2'd1 : 2'd2;
          cmo_fsm_d  = CMO_S_DRAIN;
        end
        CMO_S_DRAIN: if (wbuffer_empty_o) cmo_fsm_d = CMO_S_ISSUE;
        CMO_S_ISSUE: begin
          cmo_valid_o = 1'b1;
          if (cmo_ready_i) cmo_fsm_d = CMO_S_WAIT;
        end
        CMO_S_WAIT: if (cmo_done_i) cmo_fsm_d = CMO_S_IDLE;
        default: cmo_fsm_d = CMO_S_IDLE;
      endcase
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_cmo
      if (!rst_ni) begin
        cmo_fsm_q     <= CMO_S_IDLE;
        cmo_addr_q    <= '0;
        cmo_op_q      <= '0;
        cmo_rvalid_q  <= 1'b0;
        zero_rvalid_q <= 1'b0;
      end else begin
        cmo_fsm_q     <= cmo_fsm_d;
        cmo_addr_q    <= cmo_addr_d;
        cmo_op_q      <= cmo_op_d;
        cmo_rvalid_q  <= (cmo_fsm_q == CMO_S_WAIT) && cmo_done_i;
        zero_rvalid_q <= zero_req && wbuf_port_rsp.data_gnt;
      end
    end
  end else begin : gen_no_cmo
    logic unused_cmo;
    assign wbuf_port_req           = req_ports_i[NumPorts-1];
    assign req_ports_o[NumPorts-1] = wbuf_port_rsp;
    assign cmo_valid_o             = 1'b0;
    assign cmo_op_o                = '0;
    assign cmo_addr_o              = '0;
    assign unused_cmo              = cmo_ready_i | cmo_done_i;
  end

  wt_dcache_wbuffer #(
      .G6LCCfg(G6LCCfg),
      .HypCfg(HypCfg),
      .DCACHE_CL_IDX_WIDTH(DCACHE_CL_IDX_WIDTH),
      .dcache_req_i_t(dcache_req_i_t),
      .dcache_req_o_t(dcache_req_o_t),
      .wbuffer_t(wbuffer_t)
  ) i_wt_dcache_wbuffer (
      .clk_i          (clk_i),
      .rst_ni         (rst_ni),
      .empty_o        (wbuffer_empty_o),
      .not_ni_o       (wbuffer_not_ni_o),
      // TODO: fix this
      .cache_en_i     (cache_en),
      // .cache_en_i      ( '0                  ),
      // request ports from core (store unit) — the CBO tracker above
      // interposes on this port; cache-block ops never reach the buffer
      .req_port_i     (wbuf_port_req),
      .req_port_o     (wbuf_port_rsp),
      // miss unit interface
      .miss_req_o     (miss_req[NumPorts-1]),
      .miss_ack_i     (miss_ack[NumPorts-1]),
      .miss_we_o      (miss_we[NumPorts-1]),
      .miss_wdata_o   (miss_wdata[NumPorts-1]),
      .miss_wuser_o   (miss_wuser[NumPorts-1]),
      .miss_vld_bits_o(miss_vld_bits_o[NumPorts-1]),
      .miss_paddr_o   (miss_paddr[NumPorts-1]),
      .miss_nc_o      (miss_nc[NumPorts-1]),
      .miss_size_o    (miss_size[NumPorts-1]),
      .miss_id_o      (miss_id[NumPorts-1]),
      .miss_prot_o    (miss_prot[NumPorts-1]),
      .miss_rtrn_vld_i(miss_rtrn_vld[NumPorts-1]),
      .miss_rtrn_id_i (miss_rtrn_id),
      // cache read interface
      .rd_tag_o       (rd_tag[NumPorts-1]),
      .rd_idx_o       (rd_idx[NumPorts-1]),
      .rd_off_o       (rd_off[NumPorts-1]),
      .rd_req_o       (rd_req[NumPorts-1]),
      .rd_tag_only_o  (rd_tag_only[NumPorts-1]),
      .rd_ack_i       (rd_ack[NumPorts-1]),
      .rd_data_i      (rd_data),
      .rd_vld_bits_i  (rd_vld_bits),
      .rd_hit_oh_i    (rd_hit_oh),
      // incoming invalidations/cache refills
      .wr_cl_vld_i    (wr_cl_vld),
      .wr_cl_idx_i    (wr_cl_idx),
      .wr_cl_inv_i    (wr_cl_inv),
      .wr_cl_tag_i    (wr_cl_tag),
      .wr_cl_we_i     (wr_cl_we),
      // in-flight refill (fixup tag-miss wait/drop contract)
      .mshr_vld_i     (mshr_vld),
      .mshr_cl_idx_i  (mshr_cl_idx),
      // single word write interface
      .wr_req_o       (wr_req),
      .wr_ack_i       (wr_ack),
      .wr_idx_o       (wr_idx),
      .wr_off_o       (wr_off),
      .wr_data_o      (wr_data),
      .wr_user_o      (wr_user),
      .wr_data_be_o   (wr_data_be),
      // SL-W explicit invalidation
      .inv_req_o      (inv_req),
      .inv_ack_i      (inv_ack),
      .inv_idx_o      (inv_idx),
      .inv_way_oh_o   (inv_way_oh),
      .inv_vld_bits_o (inv_vld_bits),
      // SL-W PMU events
      .pm_void_ack_o    (pm_void_ack),
      .pm_fixup_write_o (pm_fixup_write),
      .pm_fixup_inval_o (pm_fixup_inval),
      .pm_fixup_full_o  (pm_fixup_full),
      // write buffer forwarding
      .wbuffer_data_o (wbuffer_data),
      .fixup_wbuffer_o(fixup_wbuffer),
      .tx_paddr_o     (tx_paddr),
      .tx_vld_o       (tx_vld)
  );

  ///////////////////////////////////////////////////////
  // memory arrays, arbitration and tag comparison
  ///////////////////////////////////////////////////////

  wt_dcache_mem #(
      .G6LCCfg(G6LCCfg),
      .HypCfg(HypCfg),
      .DCACHE_CL_IDX_WIDTH(DCACHE_CL_IDX_WIDTH),
      .wbuffer_t(wbuffer_t),
      .NumPorts(NumPorts)
  ) i_wt_dcache_mem (
      .clk_i          (clk_i),
      .rst_ni         (rst_ni),
      // read ports
      .rd_prio_i      (rd_prio),
      .rd_tag_i       (rd_tag),
      .rd_idx_i       (rd_idx),
      .rd_off_i       (rd_off),
      .rd_req_i       (rd_req),
      .rd_tag_only_i  (rd_tag_only),
      .rd_ack_o       (rd_ack),
      .rd_vld_bits_o  (rd_vld_bits),
      .rd_hit_oh_o    (rd_hit_oh),
      .rd_data_o      (rd_data),
      .rd_user_o      (rd_user),
      // cacheline write port
      .wr_cl_vld_i    (wr_cl_vld),
      .wr_cl_nc_i     (wr_cl_nc),
      .wr_cl_we_i     (wr_cl_we),
      .wr_cl_tag_i    (wr_cl_tag),
      .wr_cl_idx_i    (wr_cl_idx),
      .wr_cl_off_i    (wr_cl_off),
      .wr_cl_data_i   (wr_cl_data),
      .wr_cl_user_i   (wr_cl_user),
      .wr_cl_data_be_i(wr_cl_data_be),
      .wr_vld_bits_i  (wr_vld_bits),
      // single word write port
      .wr_req_i       (wr_req),
      .wr_ack_o       (wr_ack),
      .wr_idx_i       (wr_idx),
      .wr_off_i       (wr_off),
      .wr_data_i      (wr_data),
      .wr_user_i      (wr_user),
      .wr_data_be_i   (wr_data_be),
      // SL-W explicit invalidation
      .inv_req_i      (inv_req),
      .inv_ack_o      (inv_ack),
      .inv_idx_i      (inv_idx),
      .inv_way_oh_i   (inv_way_oh),
      .inv_vld_bits_i (inv_vld_bits),
      // write buffer forwarding
      .wbuffer_data_i (wbuffer_data),
      .fixup_wbuffer_i(fixup_wbuffer),
      .wbuffer_fwd_hit_o(wbuffer_fwd_hit)
  );

  // SL-W PMU event pass-through
  assign pm_void_ack_o    = pm_void_ack;
  assign pm_fixup_write_o = pm_fixup_write;
  assign pm_fixup_inval_o = pm_fixup_inval;
  assign pm_fixup_full_o  = pm_fixup_full;

  ///////////////////////////////////////////////////////
  // assertions
  ///////////////////////////////////////////////////////

  // check for concurrency issues


  //pragma translate_off
`ifndef VERILATOR
  flush :
  assert property (
    @(posedge clk_i) disable iff (!rst_ni) flush_i |-> flush_ack_o |-> wbuffer_empty_o)
  else $fatal(1, "[l1 dcache] flushed cache implies flushed wbuffer");

  initial begin
    // assert wrong parameterizations
    assert (G6LCCfg.DCACHE_INDEX_WIDTH <= 12)
    else $fatal(1, "[l1 dcache] cache index width can be maximum 12bit since VM uses 4kB pages");
  end
`endif
  //pragma translate_on

endmodule  // wt_dcache

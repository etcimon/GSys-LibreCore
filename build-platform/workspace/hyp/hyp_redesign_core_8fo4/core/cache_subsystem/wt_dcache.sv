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
    // Internal miss/read port count: NumPorts plus one appended slot when the
    // load stream is split across two controllers (WtDcacheLoadPorts==2).
    parameter int unsigned DCACHE_PORTS = NumPorts + ((G6LCCfg.WtDcacheLoadPorts == 2) ? 1 : 0),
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

    // debug: per-port controller FSM state (hang dumps, sim observability).
    // DCACHE_PORTS-wide so the second load controller is visible too.
    output logic [DCACHE_PORTS-1:0][3:0] dbg_ctrl_st_o
);

  localparam DCACHE_CL_IDX_WIDTH = $clog2(G6LCCfg.DCACHE_NUM_WORDS);
  // Outstanding read-fill MSHR entries; mirrors wt_dcache_missunit's MshrDepth
  // resolution (0/1 -> single legacy read TX).
  localparam int unsigned DCACHE_MSHR_DEPTH = (G6LCCfg.WtDcacheMshrDepth <= 1) ? 1
                                                                            : G6LCCfg.WtDcacheMshrDepth;
  // WtDcacheLoadPorts==2 splits the single load stream (req_ports_i[1]) across
  // two wt_dcache_ctrl instances so two load misses can be outstanding at
  // once. The extra controller occupies an appended miss/read port slot; the
  // external request/response interface is unchanged. 1 keeps the legacy
  // single-controller load port (bit-identical).
  localparam bit DCACHE_DUAL_LD = (G6LCCfg.WtDcacheLoadPorts == 2);
  // Slot map required by wt_dcache_missunit: read ports occupy the low
  // indices 0..DCACHE_PORTS-2 and the single write-buffer port sits at the
  // highest index DCACHE_PORTS-1 (its store_pending/LZC convention).  With
  // WtDcacheLoadPorts==2 the second load controller therefore takes the read
  // slot DCACHE_PORTS-2 and the wbuffer shifts up to DCACHE_PORTS-1; with
  // ==1 both collapse onto the legacy NumPorts-1 store slot (bit-identical).
  localparam int unsigned LD_PORT_B = DCACHE_PORTS - 2;
  localparam int unsigned STORE_PORT = DCACHE_PORTS - 1;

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
  // In-flight MSHR refill for the wbuffer fixup tag-miss contract — one
  // (valid,index) pair per outstanding read-fill entry.
  logic     [DCACHE_MSHR_DEPTH-1:0]                                          mshr_vld;
  logic     [DCACHE_MSHR_DEPTH-1:0][DCACHE_CL_IDX_WIDTH-1:0]                  mshr_cl_idx;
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

  // miss unit <-> controllers/wbuffer.  Sized DCACHE_PORTS so the second
  // load controller (WtDcacheLoadPorts==2) gets its own miss/read slot.
  logic     [                  DCACHE_PORTS-1:0]                                  miss_req;
  logic     [                  DCACHE_PORTS-1:0]                                  miss_ack;
  logic     [                  DCACHE_PORTS-1:0]                                  miss_nc;
  logic     [                  DCACHE_PORTS-1:0]                                  miss_we;
  logic     [                  DCACHE_PORTS-1:0][               G6LCCfg.XLEN-1:0] miss_wdata;
  logic     [                  DCACHE_PORTS-1:0][  G6LCCfg.DCACHE_USER_WIDTH-1:0] miss_wuser;
  logic     [                  DCACHE_PORTS-1:0][               G6LCCfg.PLEN-1:0] miss_paddr;
  logic     [                  DCACHE_PORTS-1:0][                            2:0] miss_size;
  logic     [                  DCACHE_PORTS-1:0][      G6LCCfg.MEM_TID_WIDTH-1:0] miss_id;
  logic     [                  DCACHE_PORTS-1:0][                            2:0] miss_prot;
  logic     [                  DCACHE_PORTS-1:0]                                  miss_replay;
  logic     [                  DCACHE_PORTS-1:0]                                  miss_rtrn_vld;
  logic     [         G6LCCfg.MEM_TID_WIDTH-1:0]                                  miss_rtrn_id;
  // per-controller valid-bits at the missed index (feeds the miss unit);
  // exported to the PMU on the narrower miss_vld_bits_o port below.
  logic     [                  DCACHE_PORTS-1:0][G6LCCfg.DCACHE_SET_ASSOC-1:0] miss_vld_bits;

  // memory <-> read controllers/miss unit
  logic     [                  DCACHE_PORTS-1:0]                                  rd_prio;
  logic     [                  DCACHE_PORTS-1:0]                                  rd_tag_only;
  logic     [                  DCACHE_PORTS-1:0]                                  rd_req;
  logic     [                  DCACHE_PORTS-1:0]                                  rd_ack;
  logic     [                  DCACHE_PORTS-1:0][   G6LCCfg.DCACHE_TAG_WIDTH-1:0] rd_tag;
  logic     [                  DCACHE_PORTS-1:0][        DCACHE_CL_IDX_WIDTH-1:0] rd_idx;
  logic     [                  DCACHE_PORTS-1:0][G6LCCfg.DCACHE_OFFSET_WIDTH-1:0] rd_off;
  // Per-port registered read responses from wt_dcache_mem: index k is the
  // response belonging to read port k, so each controller/wbuffer samples
  // only its own lookup or fill result.
  logic     [                  DCACHE_PORTS-1:0][   G6LCCfg.XLEN-1:0]      rd_data;
  logic     [                  DCACHE_PORTS-1:0][G6LCCfg.DCACHE_USER_WIDTH-1:0] rd_user;
  logic     [                  DCACHE_PORTS-1:0][ G6LCCfg.DCACHE_SET_ASSOC-1:0] rd_vld_bits;
  logic     [                  DCACHE_PORTS-1:0][ G6LCCfg.DCACHE_SET_ASSOC-1:0] rd_hit_oh;

  // miss unit <-> wbuffer
  logic     [         G6LCCfg.DCACHE_MAX_TX-1:0][               G6LCCfg.PLEN-1:0] tx_paddr;
  logic     [         G6LCCfg.DCACHE_MAX_TX-1:0]                                  tx_vld;
  logic     [                  DCACHE_PORTS-1:0]                                  wbuffer_fwd_hit;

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
      .NumPorts(DCACHE_PORTS),
      .MshrDepth(DCACHE_MSHR_DEPTH)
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
      .miss_vld_bits_i(miss_vld_bits),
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

  // Per-read-port request/response cross-connect.  Port 1 carries the load
  // stream; with WtDcacheLoadPorts==2 it is split across two controllers
  // (index 0 = the port-1 ctrl, index 1 = the appended ctrl) by the splitter
  // below, so its req_port_i/o are driven from splitter wires rather than
  // req_ports_i[1]/req_ports_o[1] directly.  All other read ports pass
  // straight through.
  dcache_req_i_t rdp_req_i [NumPorts-1:0];
  dcache_req_o_t rdp_req_o [NumPorts-1:0];
  // [0] = port-1 load ctrl (ctrlA), [1] = appended load ctrl (ctrlB)
  dcache_req_i_t ld_req_i [1:0];
  dcache_req_o_t ld_req_o [1:0];
  dcache_req_o_t ld_rsp_o;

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
          .req_port_i     (rdp_req_i[k]),
          .req_port_o     (rdp_req_o[k]),
          // miss interface
          .miss_req_o     (miss_req[k]),
          .miss_ack_i     (miss_ack[k]),
          .miss_we_o      (miss_we[k]),
          .miss_wdata_o   (miss_wdata[k]),
          .miss_wuser_o   (miss_wuser[k]),
          .miss_vld_bits_o(miss_vld_bits[k]),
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
          .rd_data_i      (rd_data[k]),
          .rd_user_i      (rd_user[k]),
          .rd_vld_bits_i  (rd_vld_bits[k]),
          .rd_hit_oh_i    (rd_hit_oh[k]),
          .wbuffer_fwd_hit_i(wbuffer_fwd_hit[k]),
          .dbg_st_o       (dbg_ctrl_st_o[k])
      );
    end else begin
      assign rd_prio[k] = 1'b0;
      assign rdp_req_o[k] = '0;
      assign miss_req[k] = 1'b0;
      assign miss_we[k] = 1'b0;
      assign miss_wdata[k] = {{G6LCCfg.XLEN} {1'b0}};
      assign miss_wuser[k] = {{G6LCCfg.DCACHE_USER_WIDTH} {1'b0}};
      assign miss_vld_bits[k] = {{G6LCCfg.DCACHE_SET_ASSOC} {1'b0}};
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
  // load-port request/response cross-connect + optional split
  ///////////////////////////////////////////////////////

  // Every read controller's req_port_i comes from rdp_req_i[k] and its
  // req_port_o lands on rdp_req_o[k]; port 1 (the load stream) is the only
  // one whose endpoints are steered by the splitter.
  for (genvar k = 0; k < NumPorts - 1; k++) begin : gen_rd_xbar
    assign rdp_req_i[k]   = (k == 1) ? ld_req_i[0] : req_ports_i[k];
    assign req_ports_o[k] = (k == 1) ? ld_rsp_o    : rdp_req_o[k];
  end
  // ctrlA (the port-1 controller) response feeds splitter index 0
  assign ld_req_o[0] = rdp_req_o[1];

  if (DCACHE_DUAL_LD) begin : gen_ld_split
    // Second load controller on the appended miss/read slot.  It is a
    // bit-identical wt_dcache_ctrl; the splitter below decides which of the
    // two owns the live req_ports_i[1] stream.
    assign rd_prio[LD_PORT_B] = 1'b1;

    wt_dcache_ctrl #(
        .G6LCCfg(G6LCCfg),
        .HypCfg(HypCfg),
        .DCACHE_CL_IDX_WIDTH(DCACHE_CL_IDX_WIDTH),
        .dcache_req_i_t(dcache_req_i_t),
        .dcache_req_o_t(dcache_req_o_t),
        .RdTxId(RdAmoTxId)
    ) i_wt_dcache_ctrl_b (
        .clk_i          (clk_i),
        .rst_ni         (rst_ni),
        .cache_en_i     (cache_en),
        .req_port_i     (ld_req_i[1]),
        .req_port_o     (ld_req_o[1]),
        .miss_req_o     (miss_req[LD_PORT_B]),
        .miss_ack_i     (miss_ack[LD_PORT_B]),
        .miss_we_o      (miss_we[LD_PORT_B]),
        .miss_wdata_o   (miss_wdata[LD_PORT_B]),
        .miss_wuser_o   (miss_wuser[LD_PORT_B]),
        .miss_vld_bits_o(miss_vld_bits[LD_PORT_B]),
        .miss_paddr_o   (miss_paddr[LD_PORT_B]),
        .miss_nc_o      (miss_nc[LD_PORT_B]),
        .miss_size_o    (miss_size[LD_PORT_B]),
        .miss_id_o      (miss_id[LD_PORT_B]),
        .miss_prot_o    (miss_prot[LD_PORT_B]),
        .miss_replay_i  (miss_replay[LD_PORT_B]),
        .miss_rtrn_vld_i(miss_rtrn_vld[LD_PORT_B]),
        .wr_cl_vld_i    (wr_cl_vld),
        .rd_tag_o       (rd_tag[LD_PORT_B]),
        .rd_idx_o       (rd_idx[LD_PORT_B]),
        .rd_off_o       (rd_off[LD_PORT_B]),
        .rd_req_o       (rd_req[LD_PORT_B]),
        .rd_tag_only_o  (rd_tag_only[LD_PORT_B]),
        .rd_ack_i       (rd_ack[LD_PORT_B]),
        .rd_data_i      (rd_data[LD_PORT_B]),
        .rd_user_i      (rd_user[LD_PORT_B]),
        .rd_vld_bits_i  (rd_vld_bits[LD_PORT_B]),
        .rd_hit_oh_i    (rd_hit_oh[LD_PORT_B]),
        .wbuffer_fwd_hit_i(wbuffer_fwd_hit[LD_PORT_B]),
        .dbg_st_o       (dbg_ctrl_st_o[LD_PORT_B])
    );

    // ------------------------------------------------------------------
    // Load-stream splitter.
    //
    // load_unit presents requests serially on req_ports_i[1] (it holds
    // data_req until data_gnt, then advances).  The splitter hands the live
    // stream to ONE free controller at a time and keeps it until that
    // controller has captured the translated tag (left the READ state) —
    // the only window in which req_port_i.address_tag/tag_valid are needed.
    // It is then parked (data_req=0) while it drains the hit/miss, freeing
    // the stream for the other controller.  Up to two load misses are then
    // outstanding, which is what the multi-entry MSHR is for.
    //
    // kill_req is a single unqualified bit aimed at ldbuf_last_id_q (the
    // most recent grant).  It is routed to whichever controller still holds
    // that data_id; dead loads are also covered by the load_unit tombstone
    // path, so an ambiguous kill degrades to a natural drain, never a wrong
    // kill of a live request.
    // ------------------------------------------------------------------

    // offer / handshake tracking
    logic        ld_feed_v_q;   // live feed assigned, awaiting commit
    logic        ld_feed_q;     // feed target: 0=ctrlA(port1), 1=ctrlB(append)
    logic        ld_gnt_q;      // fed ctrl has granted this offer
    logic        ld_busy_q [1:0];              // ctrl holds a committed request
    logic [G6LCCfg.DcacheIdWidth-1:0] ld_out_id_q [1:0];  // its data_id
    logic        ld_rr_q;                      // offer round-robin
    logic        ld_head_v_q;                  // a grant has occurred
    logic        ld_head_q;                    // ctrl of most recent grant
    logic [G6LCCfg.DcacheIdWidth-1:0] ld_head_id_q;

    // per-controller pending responses (order-free; load_unit demuxes by rid)
    logic        ld_rp_v_q [1:0];
    logic [G6LCCfg.DcacheIdWidth-1:0] ld_rp_rid_q [1:0];
    logic [G6LCCfg.XLEN-1:0] ld_rp_rdata_q [1:0];
    logic [G6LCCfg.DCACHE_USER_WIDTH-1:0] ld_rp_ruser_q [1:0];

    // per-controller FSM state + fed controller's state.  wt_dcache_ctrl::state_e
    // has IDLE=0, READ=1; once granted, leaving READ (or presenting tag_valid /
    // a same-cycle kill/rvalid) means the tag phase is finished.
    wire  [3:0] ld_ctrl_st [1:0];
    assign ld_ctrl_st[0] = dbg_ctrl_st_o[1];
    assign ld_ctrl_st[1] = dbg_ctrl_st_o[LD_PORT_B];
    wire  [3:0] ld_dbg = ld_ctrl_st[ld_feed_q];
    wire        ld_committed = ld_gnt_q &&
                               ((ld_dbg != 4'd1) || req_ports_i[1].tag_valid ||
                                ld_req_o[ld_feed_q].data_rvalid);

    // a controller can take a new request only while IDLE, holding no
    // committed request, and with its pending response slot drained
    wire ld_free [1:0];
    assign ld_free[0] = !ld_busy_q[0] && !ld_rp_v_q[0] && (ld_ctrl_st[0] == 4'd0);
    assign ld_free[1] = !ld_busy_q[1] && !ld_rp_v_q[1] && (ld_ctrl_st[1] == 4'd0);
    // presentable request: data_req up, tag not yet driven (WAIT_GNT/IDLE
    // window).  req_port_o.data_id is ldbuf_free_index — a *reused* load-buffer
    // slot index, not a unique per-load id — so it must NOT be used to detect a
    // "new" request: consecutive loads can legally present the same free_index
    // after a slot is recycled, and comparing against the last grant starves
    // offers.  feed_v_q (one-shot until commit) + busy_q (ctrl occupied) already
    // prevent double-offering; a granted load's slot stays occupied so its
    // data_req is never re-presented.
    wire ld_new_req = req_ports_i[1].data_req && !req_ports_i[1].tag_valid;
    wire ld_pick = (ld_free[0] & ld_free[1]) ? ld_rr_q : (ld_free[1] ? 1'b1 : 1'b0);
    wire ld_can_offer = !ld_feed_v_q && ld_new_req && (ld_free[0] | ld_free[1]);
    // Zero-cycle offer: present the live stream to the picked controller
    // combinationally on the offer cycle itself (ld_feed_v_q still 0), so a
    // same-cycle data_gnt is captured instead of burning the offer cycle.
    wire ld_active_v = ld_feed_v_q || ld_can_offer;
    wire ld_active_q = ld_feed_v_q ? ld_feed_q : ld_pick;

    // routed kill: only the controller still holding the head data_id sees it.
    // Qualified with ld_head_q so [0] and [1] are mutually exclusive.
    wire ld_kill [1:0];
    wire ld_kill_rv [1:0];
    for (genvar kk = 0; kk < 2; kk++) begin : gen_ld_kill
      assign ld_kill[kk] = req_ports_i[1].kill_req && ld_busy_q[kk] && ld_head_v_q &&
                           (ld_head_q == 1'(kk)) && (ld_out_id_q[kk] == ld_head_id_q);
      assign ld_kill_rv[kk] = ld_kill[kk] && ld_req_o[kk].data_rvalid;
    end
    wire ld_kill_any = ld_kill_rv[0] | ld_kill_rv[1];
    // Zero-cycle response pass-through: when no kill is in flight and both
    // pending-response slots are empty, a fresh data_rvalid drives ld_rsp_o
    // combinationally instead of parking one cycle in ld_rp_v_q.
    wire ld_rp_empty = !ld_kill_any && !ld_rp_v_q[0] && !ld_rp_v_q[1];
    wire ld_byp0 = ld_rp_empty && ld_req_o[0].data_rvalid && !ld_kill[0];
    wire ld_byp1 = ld_rp_empty && !ld_byp0 && ld_req_o[1].data_rvalid && !ld_kill[1];

    // per-controller request drive: live stream to the feed target (data_req
    // masked once granted so READ/READ_V cannot re-grant behind the splitter),
    // parked (data_req=0, kill routed) to the other
    always_comb begin
      for (int kk = 0; kk < 2; kk++) begin
        if (ld_active_v && (ld_active_q == 1'(kk))) begin
          ld_req_i[kk]          = req_ports_i[1];
          ld_req_i[kk].data_req = req_ports_i[1].data_req && !(ld_feed_v_q && ld_gnt_q);
        end else begin
          ld_req_i[kk] = '0;
        end
        ld_req_i[kk].kill_req = ld_kill[kk];
      end
    end

    // merged load-port response: grant is the fed controller's (only it can
    // see data_req). A killed request's dummy data_rvalid bypasses ld_rp_v_q
    // in the same cycle so load_unit's rkill_q / ex_pub observe data_rvalid
    // while kill_req is high; normal completions drain one per cycle.
    wire ld_sel_k0  = ld_kill_rv[0];
    wire ld_sel_k1  = !ld_kill_rv[0] && ld_kill_rv[1];
    wire ld_sel_rp0 = !ld_kill_any && ld_rp_v_q[0];
    wire ld_sel_rp1 = !ld_kill_any && !ld_rp_v_q[0] && ld_rp_v_q[1];
    wire ld_sel_b0  = ld_byp0;
    wire ld_sel_b1  = ld_byp1;
    wire ld_take_o0 = ld_sel_k0 | ld_sel_b0;
    wire ld_take_o1 = ld_sel_k1 | ld_sel_b1;

    assign ld_rsp_o.data_gnt    = ld_req_o[0].data_gnt | ld_req_o[1].data_gnt;
    assign ld_rsp_o.data_rvalid = ld_kill_any | ld_rp_v_q[0] | ld_rp_v_q[1] | ld_byp0 | ld_byp1;
    assign ld_rsp_o.data_rid    = ({$bits(ld_rsp_o.data_rid){ld_take_o0}} & ld_req_o[0].data_rid) |
                                  ({$bits(ld_rsp_o.data_rid){ld_take_o1}} & ld_req_o[1].data_rid) |
                                  ({$bits(ld_rsp_o.data_rid){ld_sel_rp0}} & ld_rp_rid_q[0]) |
                                  ({$bits(ld_rsp_o.data_rid){ld_sel_rp1}} & ld_rp_rid_q[1]);
    assign ld_rsp_o.data_ruser  = ({$bits(ld_rsp_o.data_ruser){ld_take_o0}} & ld_req_o[0].data_ruser) |
                                  ({$bits(ld_rsp_o.data_ruser){ld_take_o1}} & ld_req_o[1].data_ruser) |
                                  ({$bits(ld_rsp_o.data_ruser){ld_sel_rp0}} & ld_rp_ruser_q[0]) |
                                  ({$bits(ld_rsp_o.data_ruser){ld_sel_rp1}} & ld_rp_ruser_q[1]);
    for (genvar gb = 0; gb < G6LCCfg.XLEN / 8; gb++) begin : gen_ld_rsp_byte
      logic s_o0, s_o1, s_r0, s_r1;
      assign s_o0 = ld_take_o0;
      assign s_o1 = ld_take_o1;
      assign s_r0 = ld_sel_rp0;
      assign s_r1 = ld_sel_rp1;
      assign ld_rsp_o.data_rdata[8*gb +: 8] =
          ({8{s_o0}} & ld_req_o[0].data_rdata[8*gb +: 8]) |
          ({8{s_o1}} & ld_req_o[1].data_rdata[8*gb +: 8]) |
          ({8{s_r0}} & ld_rp_rdata_q[0][8*gb +: 8]) |
          ({8{s_r1}} & ld_rp_rdata_q[1][8*gb +: 8]);
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        ld_feed_v_q  <= 1'b0;
        ld_feed_q    <= 1'b0;
        ld_gnt_q     <= 1'b0;
        ld_rr_q      <= 1'b0;
        ld_head_v_q  <= 1'b0;
        ld_head_q    <= 1'b0;
        ld_head_id_q <= '0;
        for (int kk = 0; kk < 2; kk++) begin
          ld_busy_q[kk]     <= 1'b0;
          ld_out_id_q[kk]   <= '0;
          ld_rp_v_q[kk]     <= 1'b0;
          ld_rp_rid_q[kk]   <= '0;
          ld_rp_rdata_q[kk] <= '0;
          ld_rp_ruser_q[kk] <= '0;
        end
      end else begin
        // defaults: hold
        ld_feed_v_q  <= ld_feed_v_q;
        ld_feed_q    <= ld_feed_q;
        ld_gnt_q     <= ld_gnt_q;
        ld_rr_q      <= ld_rr_q;
        ld_head_v_q  <= ld_head_v_q;
        ld_head_q    <= ld_head_q;
        ld_head_id_q <= ld_head_id_q;
        for (int kk = 0; kk < 2; kk++) begin
          ld_busy_q[kk]   <= ld_busy_q[kk];
          ld_out_id_q[kk] <= ld_out_id_q[kk];
          ld_rp_v_q[kk]   <= ld_rp_v_q[kk];
        end

        // drain the pending response being presented this cycle (held when a
        // same-cycle kill response preempted ld_rsp_o)
        if (!ld_kill_any) begin
          if (ld_rp_v_q[0])      ld_rp_v_q[0] <= 1'b0;
          else if (ld_rp_v_q[1]) ld_rp_v_q[1] <= 1'b0;
        end

        // responses: free the ctrl; capture non-killed completions into the
        // per-ctrl pending slot (killed dummy responses already bypassed
        // combinatorially onto ld_rsp_o this cycle)
        for (int kk = 0; kk < 2; kk++) begin
          if (ld_req_o[kk].data_rvalid) begin
            ld_busy_q[kk] <= 1'b0;
            if (ld_head_v_q && (ld_head_q == 1'(kk))) begin
              ld_head_v_q <= 1'b0;
            end
            if (!ld_kill[kk] && !((kk == 0) ? ld_byp0 : ld_byp1)) begin
              ld_rp_v_q[kk]     <= 1'b1;
              ld_rp_rid_q[kk]   <= ld_req_o[kk].data_rid;
              ld_rp_rdata_q[kk] <= ld_req_o[kk].data_rdata;
              ld_rp_ruser_q[kk] <= ld_req_o[kk].data_ruser;
            end
          end
        end

        // start a feed on a presentable request when a ctrl is free
        if (ld_can_offer) begin
          ld_feed_v_q <= 1'b1;
          ld_feed_q   <= ld_pick;
          ld_rr_q     <= ~ld_rr_q;
          // Zero-cycle offer: the picked ctrl already sees data_req
          // combinationally this cycle (ld_active_q == ld_pick), so a
          // same-cycle grant is recorded immediately rather than next cycle.
          if (ld_req_o[ld_pick].data_gnt) begin
            ld_gnt_q             <= 1'b1;
            ld_busy_q[ld_pick]   <= 1'b1;
            ld_out_id_q[ld_pick] <= req_ports_i[1].data_id;
            ld_head_v_q          <= 1'b1;
            ld_head_q            <= ld_pick;
            ld_head_id_q         <= req_ports_i[1].data_id;
          end else begin
            ld_gnt_q <= 1'b0;
          end
        // release the feed once the ctrl is committed (tag captured / killed)
        // or the request was withdrawn before grant
        end else if (ld_feed_v_q &&
                     (ld_committed ||
                      (!ld_gnt_q && !ld_req_o[ld_feed_q].data_gnt &&
                       (!req_ports_i[1].data_req || req_ports_i[1].kill_req)))) begin
          ld_feed_v_q <= 1'b0;
          ld_gnt_q    <= 1'b0;
        end

        // fed controller granted: mark busy, record id, update kill head
        // (placed after response handling so a simultaneous return on the
        // other ctrl does not clear the newly-installed ld_head_v_q)
        if (ld_feed_v_q && !ld_gnt_q && ld_req_o[ld_feed_q].data_gnt) begin
          ld_gnt_q              <= 1'b1;
          ld_busy_q[ld_feed_q]  <= 1'b1;
          ld_out_id_q[ld_feed_q]<= req_ports_i[1].data_id;
          ld_head_v_q           <= 1'b1;
          ld_head_q             <= ld_feed_q;
          ld_head_id_q          <= req_ports_i[1].data_id;
        end
      end
    end
  end else begin : gen_ld_single
    // WtDcacheLoadPorts==1: bit-identical single load controller.
    assign ld_req_i[0] = req_ports_i[1];
    assign ld_req_i[1] = '0;
    assign ld_req_o[1] = '0;
    assign ld_rsp_o    = ld_req_o[0];
  end

  ///////////////////////////////////////////////////////
  // store unit controller
  ///////////////////////////////////////////////////////

  // set store read port to low priority (internal write-port slot)
  assign rd_prio[STORE_PORT] = 1'b0;
  // store port is served by the wbuffer (no wt_dcache_ctrl) — tie off debug state
  assign dbg_ctrl_st_o[STORE_PORT] = '0;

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

    dcache_req_o_t wbuf_port_rsp_cmo;
    always_comb begin
      wbuf_port_req = req_ports_i[NumPorts-1];
      wbuf_port_req.data_req = req_ports_i[NumPorts-1].data_req && !cmo_req;
      wbuf_port_req.data_we = req_ports_i[NumPorts-1].data_we && !cmo_req;
      wbuf_port_rsp_cmo = wbuf_port_rsp;
      wbuf_port_rsp_cmo.data_gnt = cmo_req ? cmo_gnt : wbuf_port_rsp.data_gnt;
      wbuf_port_rsp_cmo.data_rvalid = wbuf_port_rsp.data_rvalid |
                                      cmo_rvalid_q | zero_rvalid_q;
    end
    assign req_ports_o[NumPorts-1] = wbuf_port_rsp_cmo;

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
      // miss unit interface — internal write-port slot (STORE_PORT, the
      // highest index per wt_dcache_missunit's read/write convention)
      .miss_req_o     (miss_req[STORE_PORT]),
      .miss_ack_i     (miss_ack[STORE_PORT]),
      .miss_we_o      (miss_we[STORE_PORT]),
      .miss_wdata_o   (miss_wdata[STORE_PORT]),
      .miss_wuser_o   (miss_wuser[STORE_PORT]),
      .miss_vld_bits_o(miss_vld_bits[STORE_PORT]),
      .miss_paddr_o   (miss_paddr[STORE_PORT]),
      .miss_nc_o      (miss_nc[STORE_PORT]),
      .miss_size_o    (miss_size[STORE_PORT]),
      .miss_id_o      (miss_id[STORE_PORT]),
      .miss_prot_o    (miss_prot[STORE_PORT]),
      .miss_rtrn_vld_i(miss_rtrn_vld[STORE_PORT]),
      .miss_rtrn_id_i (miss_rtrn_id),
      // cache read interface
      .rd_tag_o       (rd_tag[STORE_PORT]),
      .rd_idx_o       (rd_idx[STORE_PORT]),
      .rd_off_o       (rd_off[STORE_PORT]),
      .rd_req_o       (rd_req[STORE_PORT]),
      .rd_tag_only_o  (rd_tag_only[STORE_PORT]),
      .rd_ack_i       (rd_ack[STORE_PORT]),
      .rd_data_i      (rd_data[STORE_PORT]),
      .rd_vld_bits_i  (rd_vld_bits[STORE_PORT]),
      .rd_hit_oh_i    (rd_hit_oh[STORE_PORT]),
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

  // Port of the read fill currently being written back. miss_rtrn_vld is
  // per-port and the MSHR returns one fill per cycle, so the read-port bits
  // are one-hot; the lowest set bit wins for determinism. STORE_PORT (the
  // write-buffer slot) is masked out: store fills do not feed a load's
  // MISS_RTRN_V readback, so they must not claim a response slot.
  logic [$clog2(DCACHE_PORTS)-1:0] rd_fill_port;
  logic                          rd_fill_port_v;
  logic [DCACHE_PORTS-1:0]       rd_fill_mask;
  assign rd_fill_mask = {1'b0, {(DCACHE_PORTS-1){1'b1}}};
  always_comb begin
    rd_fill_port_v = |(miss_rtrn_vld & rd_fill_mask);
    rd_fill_port  = '0;
    for (int p = DCACHE_PORTS-1; p >= 0; p--)
      if (miss_rtrn_vld[p] && rd_fill_mask[p])
        rd_fill_port = $bits(rd_fill_port)'(p);
  end

  wt_dcache_mem #(
      .G6LCCfg(G6LCCfg),
      .HypCfg(HypCfg),
      .DCACHE_CL_IDX_WIDTH(DCACHE_CL_IDX_WIDTH),
      .wbuffer_t(wbuffer_t),
      .NumPorts(DCACHE_PORTS)
  ) i_wt_dcache_mem (
      .clk_i          (clk_i),
      .rst_ni         (rst_ni),
      // read ports
      .rd_prio_i      (rd_prio),
      .rd_fill_port_i (rd_fill_port),
      .rd_fill_port_v_i(rd_fill_port_v),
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

  // Export the per-port valid-bits on the legacy NumPorts-wide PMU port.  The
  // internal slot map differs from the external one: read ports keep their
  // index, the store port moves to STORE_PORT, and with a second load
  // controller the two load slots fold into the load index so the PMU still
  // sees a single load-port way-miss vector.
  always_comb begin
    for (int unsigned k = 0; k < NumPorts - 1; k++) begin
      miss_vld_bits_o[k] = miss_vld_bits[k];
    end
    miss_vld_bits_o[NumPorts-1] = miss_vld_bits[STORE_PORT];
    if (DCACHE_DUAL_LD) begin
      miss_vld_bits_o[1] = miss_vld_bits[1] | miss_vld_bits[LD_PORT_B];
    end
  end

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

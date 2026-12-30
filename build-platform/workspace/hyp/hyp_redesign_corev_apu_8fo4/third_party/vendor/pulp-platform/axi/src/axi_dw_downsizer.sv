// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2020 ETH Zurich and University of Bologna.
// Copyright and related rights are licensed under the Solderpad Hardware
// License, Version 0.51 (the "License"); you may not use this file except in
// compliance with the License.  You may obtain a copy of the License at
// http://solderpad.org/licenses/SHL-0.51. Unless required by applicable law
// or agreed to in writing, software, hardware and materials distributed under
// this License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.
//
// Authors:
// - Matheus Cavalcante <matheusd@iis.ee.ethz.ch>

// Description:
// Data width downsize conversion.
// Connects a wide master to a narrower slave.

// NOTE: The downsizer does not support WRAP bursts, and will answer with SLVERR
// upon receiving a burst of such type.  The downsizer does support FIXED
// bursts, but only if they consist of a single beat; it will answer with SLVERR
// on multi-beat FIXED bursts.
module axi_dw_downsizer #(
    parameter int unsigned AxiMaxReads         = 1    , // Number of outstanding reads
    parameter int unsigned AxiSlvPortDataWidth = 8    , // Data width of the slv port
    parameter int unsigned AxiMstPortDataWidth = 8    , // Data width of the mst port
    parameter int unsigned AxiAddrWidth        = 1    , // Address width
    parameter int unsigned AxiIdWidth          = 1    , // ID width
    parameter type aw_chan_t                   = logic, // AW Channel Type
    parameter type mst_w_chan_t                = logic, //  W Channel Type for mst port
    parameter type slv_w_chan_t                = logic, //  W Channel Type for slv port
    parameter type b_chan_t                    = logic, //  B Channel Type
    parameter type ar_chan_t                   = logic, // AR Channel Type
    parameter type mst_r_chan_t                = logic, //  R Channel Type for mst port
    parameter type slv_r_chan_t                = logic, //  R Channel Type for slv port
    parameter type axi_mst_req_t               = logic, // AXI Request Type for mst ports
    parameter type axi_mst_resp_t              = logic, // AXI Response Type for mst ports
    parameter type axi_slv_req_t               = logic, // AXI Request Type for slv ports
    parameter type axi_slv_resp_t              = logic  // AXI Response Type for slv ports
  ) (
    input  logic          clk_i,
    input  logic          rst_ni,
    // Slave interface
    input  axi_slv_req_t  slv_req_i,
    output axi_slv_resp_t slv_resp_o,
    // Master interface
    output axi_mst_req_t  mst_req_o,
    input  axi_mst_resp_t mst_resp_i
  );

  /*****************
   *  DEFINITIONS  *
   *****************/
  import axi_pkg::aligned_addr;
  import axi_pkg::modifiable  ;

  import cf_math_pkg::idx_width;

  // Type used to index which adapter is handling each outstanding transaction.
  localparam TranIdWidth = AxiMaxReads > 1 ? $clog2(AxiMaxReads) : 1;
  typedef logic [TranIdWidth-1:0] tran_id_t;

  // Data width
  localparam AxiSlvPortStrbWidth = AxiSlvPortDataWidth / 8;
  localparam AxiMstPortStrbWidth = AxiMstPortDataWidth / 8;

  localparam AxiSlvPortMaxSize = $clog2(AxiSlvPortStrbWidth);
  localparam AxiMstPortMaxSize = $clog2(AxiMstPortStrbWidth);

  localparam SlvPortByteMask = AxiSlvPortStrbWidth - 1;
  localparam MstPortByteMask = AxiMstPortStrbWidth - 1;

  // Byte-grouped data words
  typedef logic [AxiMstPortStrbWidth-1:0][7:0] mst_data_t;
  typedef logic [AxiSlvPortStrbWidth-1:0][7:0] slv_data_t;

  // Address width
  typedef logic [AxiAddrWidth-1:0] addr_t;

  // ID width
  typedef logic [AxiIdWidth-1:0] id_t;

  // Length of burst after upsizing
  typedef logic [$clog2(AxiSlvPortStrbWidth/AxiMstPortStrbWidth) + 7:0] burst_len_t;

  // Internal AXI bus
  axi_mst_req_t  mst_req;
  axi_mst_resp_t mst_resp;

  /**************
   *  ARBITERS  *
   **************/

  // R

  slv_r_chan_t [AxiMaxReads-1:0] slv_r_tran;
  logic        [AxiMaxReads-1:0] slv_r_valid_tran;
  logic        [AxiMaxReads-1:0] slv_r_ready_tran;

  rr_arb_tree #(
    .NumIn    (AxiMaxReads ),
    .DataType (slv_r_chan_t),
    .AxiVldRdy(1'b1        ),
    .ExtPrio  (1'b0        ),
    .LockIn   (1'b1        )
  ) i_slv_r_arb (
    .clk_i  (clk_i             ),
    .rst_ni (rst_ni            ),
    .flush_i(1'b0              ),
    .rr_i   ('0                ),
    .req_i  (slv_r_valid_tran  ),
    .gnt_o  (slv_r_ready_tran  ),
    .data_i (slv_r_tran        ),
    .gnt_i  (slv_req_i.r_ready ),
    .req_o  (slv_resp_o.r_valid),
    .data_o (slv_resp_o.r      ),
    .idx_o  (/* Unused */      )
  );

  logic [AxiMaxReads-1:0] mst_r_ready_tran;
  

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=axi_dw_downsizer  region=7255  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: r_req_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to r_req_q
// order expect: r_state_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to r_state_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     r_req_q <= …; // sv-timing: cycle 1/1 on clk_i
//     r_state_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node25886 c=3.50 slack=0.00 */
//     /* node25887 c=3.50 slack=0.00 */
//     /* node25888 c=3.50 slack=0.00 */
//     /* node25889 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=axi_dw_downsizer  region=7257  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: w_req_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to w_req_q
// order expect: w_state_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to w_state_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     w_req_q <= …; // sv-timing: cycle 1/1 on clk_i
//     w_state_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node25962 c=3.50 slack=0.00 */
//     /* node25963 c=3.50 slack=0.00 */
//     /* node25964 c=3.50 slack=0.00 */
//     /* node25965 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// sv-timing: origin <src>/vendor/pulp-platform/axi/src/axi_dw_downsizer.sv:831:15 edit=660
  // relocation t1_balance_bundle; balance_mux credit path 7256 node 25948 exclusive residual 110.8->55.4 (latency-neutral) extras=0
// sv-timing: origin <src>/vendor/pulp-platform/axi/src/axi_dw_downsizer.sv:831:15 edit=666
  // relocation t1_balance_bundle; balance_mux credit path 17588 node 25948 exclusive residual 110.8->55.4 (latency-neutral) extras=0
  // END sv-timing auto-correct (balance_mux rewrite)
assign mst_req.r_ready = |mst_r_ready_tran;

  // AR

  id_t                    arb_slv_ar_id;
  logic                   arb_slv_ar_req;
  logic                   arb_slv_ar_gnt;
  logic [AxiMaxReads-1:0] arb_slv_ar_gnt_tran;
  // Multiplex AR slave between AR and AW for the injection of atomic operations with an R response.
  logic                   inject_aw_into_ar;
  logic                   inject_aw_into_ar_req;
  logic                   inject_aw_into_ar_gnt;

  assign arb_slv_ar_gnt = |arb_slv_ar_gnt_tran;

  rr_arb_tree #(
    .NumIn     (2         ),
    .DataWidth (AxiIdWidth),
    .ExtPrio   (1'b0      ),
    .AxiVldRdy (1'b1      ),
    .LockIn    (1'b0      )
  ) i_slv_ar_arb (
    .clk_i   (clk_i                                       ),
    .rst_ni  (rst_ni                                      ),
    .flush_i (1'b0                                        ),
    .rr_i    ('0                                          ),
    .req_i   ({inject_aw_into_ar_req, slv_req_i.ar_valid} ),
    .gnt_o   ({inject_aw_into_ar_gnt, slv_resp_o.ar_ready}),
    .data_i  ({slv_req_i.aw.id, slv_req_i.ar.id}          ),
    .req_o   (arb_slv_ar_req                              ),
    .gnt_i   (arb_slv_ar_gnt                              ),
    .data_o  (arb_slv_ar_id                               ),
    .idx_o   (inject_aw_into_ar                           )
  );

  ar_chan_t [AxiMaxReads-1:0] mst_ar_tran;
  id_t      [AxiMaxReads-1:0] mst_ar_id;
  logic     [AxiMaxReads-1:0] mst_ar_valid_tran;
  logic     [AxiMaxReads-1:0] mst_ar_ready_tran;
  tran_id_t                   mst_req_idx;

  rr_arb_tree #(
    .NumIn    (AxiMaxReads),
    .DataType (ar_chan_t  ),
    .AxiVldRdy(1'b1       ),
    .ExtPrio  (1'b0       ),
    .LockIn   (1'b1       )
  ) i_mst_ar_arb (
    .clk_i  (clk_i            ),
    .rst_ni (rst_ni           ),
    .flush_i(1'b0             ),
    .rr_i   ('0               ),
    .req_i  (mst_ar_valid_tran),
    .gnt_o  (mst_ar_ready_tran),
    .data_i (mst_ar_tran      ),
    .gnt_i  (mst_resp.ar_ready),
    .req_o  (mst_req.ar_valid ),
    .data_o (mst_req.ar       ),
    .idx_o  (mst_req_idx      )
  );

  /*****************
   *  ERROR SLAVE  *
   *****************/

  axi_mst_req_t  axi_err_req;
  axi_mst_resp_t axi_err_resp;

  axi_err_slv #(
    .AxiIdWidth(AxiIdWidth          ),
    .Resp      (axi_pkg::RESP_SLVERR),
    .req_t     (axi_mst_req_t       ),
    .resp_t    (axi_mst_resp_t      )
  ) i_axi_err_slv (
    .clk_i     (clk_i       ),
    .rst_ni    (rst_ni      ),
    .test_i    (1'b0        ),
    .slv_req_i (axi_err_req ),
    .slv_resp_o(axi_err_resp)
  );

  /***********
   *  DEMUX  *
   ***********/

  // Requests can be sent either to the error slave,
  // or to the DWC's master port.

  logic [AxiMaxReads-1:0] mst_req_ar_err;
  logic                   mst_req_aw_err;

  axi_demux #(
    .AxiIdWidth (AxiIdWidth    ),
    .AxiLookBits(AxiIdWidth    ),
    .aw_chan_t  (aw_chan_t     ),
    .w_chan_t   (mst_w_chan_t  ),
    .b_chan_t   (b_chan_t      ),
    .ar_chan_t  (ar_chan_t     ),
    .r_chan_t   (mst_r_chan_t  ),
    .req_t      (axi_mst_req_t ),
    .resp_t     (axi_mst_resp_t),
    .NoMstPorts (2             ),
    .MaxTrans   (AxiMaxReads   ),
    .SpillAw    (1'b1          ) // Required to break dependency between AW and W channels
  ) i_axi_demux (
    .clk_i          (clk_i                      ),
    .rst_ni         (rst_ni                     ),
    .test_i         (1'b0                       ),
    .mst_reqs_o     ({axi_err_req, mst_req_o}   ),
    .mst_resps_i    ({axi_err_resp, mst_resp_i} ),
    .slv_ar_select_i(mst_req_ar_err[mst_req_idx]),
    .slv_aw_select_i(mst_req_aw_err             ),
    .slv_req_i      (mst_req                    ),
    .slv_resp_o     (mst_resp                   )
  );

  /**********
   *  READ  *
   **********/

  typedef enum logic [2:0] {
    R_IDLE         ,
    R_INJECT_AW    ,
    R_PASSTHROUGH  ,
    R_INCR_DOWNSIZE,
    R_SPLIT_INCR_DOWNSIZE
  } r_state_e;

  typedef struct packed {
    ar_chan_t ar                ;
    logic ar_valid              ;
    logic ar_throw_error        ;
    slv_r_chan_t r              ;
    logic r_valid               ;
    burst_len_t burst_len       ;
    axi_pkg::size_t orig_ar_size;
    logic injected_aw           ;
  } r_req_t;

  // Write-related type, but w_req_q is referenced from Read logic
  typedef struct packed {
    aw_chan_t aw                  ;
    logic aw_valid                ;
    logic aw_throw_error          ;
    burst_len_t burst_len         ;
    axi_pkg::len_t orig_aw_len    ;
    axi_pkg::burst_t orig_aw_burst;
    axi_pkg::resp_t burst_resp    ;
    axi_pkg::size_t orig_aw_size  ;
  } w_req_t;

  w_req_t   w_req_d, w_req_q;

  // Decide which downsizer will handle the incoming AXI transaction
  logic     [AxiMaxReads-1:0] idle_read_downsizer;
  tran_id_t                   idx_ar_downsizer;

  // Find an idle downsizer to handle this transaction
  tran_id_t idx_idle_downsizer;
  lzc #(
    .WIDTH(AxiMaxReads)
  ) i_idle_lzc (
    .in_i   (idle_read_downsizer),
    .cnt_o  (idx_idle_downsizer ),
    .empty_o(/* Unused */       )
  );

  // Is there already another downsizer handling a transaction with the same id
  logic     [AxiMaxReads-1:0] id_clash_downsizer;
  tran_id_t                   idx_id_clash_downsizer;
  for (genvar t = 0; t < AxiMaxReads; t++) begin: gen_id_clash
    assign id_clash_downsizer[t] = arb_slv_ar_id == mst_ar_id[t] && !idle_read_downsizer[t];
  end

  onehot_to_bin #(
    .ONEHOT_WIDTH(AxiMaxReads)
  ) i_id_clash_onehot_to_bin (
    .onehot(id_clash_downsizer    ),
    .bin   (idx_id_clash_downsizer)
  );

  // Choose an idle downsizer, unless there is an id clash
  assign idx_ar_downsizer = (|id_clash_downsizer) ? idx_id_clash_downsizer : idx_idle_downsizer;

  // This ID queue is used to resolve which downsizer is handling
  // each outstanding read transaction.

  logic     [AxiMaxReads-1:0] idqueue_push;
  logic     [AxiMaxReads-1:0] idqueue_pop;
  tran_id_t                   idqueue_id;
  logic                       idqueue_valid;

  id_queue #(
    .ID_WIDTH(AxiIdWidth ),
    .CAPACITY(AxiMaxReads),
    .data_t  (tran_id_t  )
  ) i_read_id_queue (
    .clk_i           (clk_i           ),
    .rst_ni          (rst_ni          ),
    .inp_id_i        (arb_slv_ar_id   ),
    .inp_data_i      (idx_ar_downsizer),
    .inp_req_i       (|idqueue_push   ),
    .inp_gnt_o       (/* Unused  */   ),
    .oup_id_i        (mst_resp.r.id   ),
    .oup_pop_i       (|idqueue_pop    ),
    .oup_req_i       (1'b1            ),
    .oup_data_o      (idqueue_id      ),
    .oup_data_valid_o(idqueue_valid   ),
    .oup_gnt_o       (/* Unused  */   ),
    .exists_data_i   ('0              ),
    .exists_mask_i   ('0              ),
    .exists_req_i    ('0              ),
    .exists_o        (/* Unused  */   ),
    .exists_gnt_o    (/* Unused  */   )
  );

  // Open-wired downsize descriptor generator (decomposes align_adj, raw_blen,
  // ar_len, ar_size, and burst mode into independent < 8-FO4 continuous wires
  // instead of a monolithic struct-returning function).
  typedef struct packed {
    burst_len_t      burst_len;
    axi_pkg::len_t   ar_len;
    axi_pkg::size_t  ar_size;
    axi_pkg::burst_t ar_burst;
    logic            do_downsize;
    logic            do_split;
    logic            throw_err;
  } ds_init_t;

  ds_init_t slv_ar_ds, inj_ar_ds, slv_aw_ds;
  for (genvar gd = 0; gd < 3; gd++) begin : gen_ds_init
    addr_t           in_addr;
    axi_pkg::size_t  in_sz;
    axi_pkg::len_t   in_len;
    axi_pkg::burst_t in_burst;
    if (gd == 0) begin : gen_slv_ar
      assign in_addr  = slv_req_i.ar.addr;
      assign in_sz    = slv_req_i.ar.size;
      assign in_len   = slv_req_i.ar.len;
      assign in_burst = slv_req_i.ar.burst;
    end else if (gd == 1) begin : gen_inj_ar
      assign in_addr  = w_req_q.aw.addr;
      assign in_sz    = w_req_q.orig_aw_size;
      assign in_len   = w_req_q.orig_aw_len;
      assign in_burst = w_req_q.orig_aw_burst;
    end else begin : gen_slv_aw
      assign in_addr  = slv_req_i.aw.addr;
      assign in_sz    = slv_req_i.aw.size;
      assign in_len   = slv_req_i.aw.len;
      assign in_burst = slv_req_i.aw.burst;
    end

    wire needs_conv = (unsigned'(in_sz) > AxiMstPortMaxSize);
    wire [7:0] a_low8 = 8'(in_addr >> AxiMstPortMaxSize);

    logic [7:0] align_adj8, adj_mask8;
    burst_len_t shifted_blen;
    always_comb begin
      align_adj8   = 8'd0;
      adj_mask8    = 8'd0;
      shifted_blen = burst_len_t'(in_len);
      unique case (in_sz)
        3'd0: if (0 > AxiMstPortMaxSize) begin
          localparam int SH = (0 > AxiMstPortMaxSize) ? (0 - AxiMstPortMaxSize) : 0;
          localparam logic [7:0] M = (8'd1 << SH) - 8'd1;
          align_adj8   = a_low8 & M;
          adj_mask8    = M;
          shifted_blen = (burst_len_t'(in_len) << SH) | burst_len_t'(M);
        end
        3'd1: if (1 > AxiMstPortMaxSize) begin
          localparam int SH = (1 > AxiMstPortMaxSize) ? (1 - AxiMstPortMaxSize) : 0;
          localparam logic [7:0] M = (8'd1 << SH) - 8'd1;
          align_adj8   = a_low8 & M;
          adj_mask8    = M;
          shifted_blen = (burst_len_t'(in_len) << SH) | burst_len_t'(M);
        end
        3'd2: if (2 > AxiMstPortMaxSize) begin
          localparam int SH = (2 > AxiMstPortMaxSize) ? (2 - AxiMstPortMaxSize) : 0;
          localparam logic [7:0] M = (8'd1 << SH) - 8'd1;
          align_adj8   = a_low8 & M;
          adj_mask8    = M;
          shifted_blen = (burst_len_t'(in_len) << SH) | burst_len_t'(M);
        end
        3'd3: if (3 > AxiMstPortMaxSize) begin
          localparam int SH = (3 > AxiMstPortMaxSize) ? (3 - AxiMstPortMaxSize) : 0;
          localparam logic [7:0] M = (8'd1 << SH) - 8'd1;
          align_adj8   = a_low8 & M;
          adj_mask8    = M;
          shifted_blen = (burst_len_t'(in_len) << SH) | burst_len_t'(M);
        end
        3'd4: if (4 > AxiMstPortMaxSize) begin
          localparam int SH = (4 > AxiMstPortMaxSize) ? (4 - AxiMstPortMaxSize) : 0;
          localparam logic [7:0] M = (8'd1 << SH) - 8'd1;
          align_adj8   = a_low8 & M;
          adj_mask8    = M;
          shifted_blen = (burst_len_t'(in_len) << SH) | burst_len_t'(M);
        end
        3'd5: if (5 > AxiMstPortMaxSize) begin
          localparam int SH = (5 > AxiMstPortMaxSize) ? (5 - AxiMstPortMaxSize) : 0;
          localparam logic [7:0] M = (8'd1 << SH) - 8'd1;
          align_adj8   = a_low8 & M;
          adj_mask8    = M;
          shifted_blen = (burst_len_t'(in_len) << SH) | burst_len_t'(M);
        end
        3'd6: if (6 > AxiMstPortMaxSize) begin
          localparam int SH = (6 > AxiMstPortMaxSize) ? (6 - AxiMstPortMaxSize) : 0;
          localparam logic [7:0] M = (8'd1 << SH) - 8'd1;
          align_adj8   = a_low8 & M;
          adj_mask8    = M;
          shifted_blen = (burst_len_t'(in_len) << SH) | burst_len_t'(M);
        end
        default: if (7 > AxiMstPortMaxSize) begin
          localparam int SH = (7 > AxiMstPortMaxSize) ? (7 - AxiMstPortMaxSize) : 0;
          localparam logic [7:0] M = (8'd1 << SH) - 8'd1;
          align_adj8   = a_low8 & M;
          adj_mask8    = M;
          shifted_blen = (burst_len_t'(in_len) << SH) | burst_len_t'(M);
        end
      endcase
    end

    wire burst_len_t raw_blen   = shifted_blen - burst_len_t'(align_adj8);
    wire [7:0]       fixed_len8 = adj_mask8 & (~a_low8);
    wire             is_incr    = (in_burst == axi_pkg::BURST_INCR);
    wire             is_fixed   = (in_burst == axi_pkg::BURST_FIXED);
    wire             is_wrap    = (in_burst == axi_pkg::BURST_WRAP);
    wire             len_zero   = (in_len == '0);
    wire             gt_255     = ($bits(burst_len_t) > 8) ? (|raw_blen[$bits(burst_len_t)-1:8]) : 1'b0;
    wire [7:0]       split_len8 = ~align_adj8; // 8'd255 - align_adj8 === ~align_adj8!

    ds_init_t out_ds;
    assign out_ds.burst_len   = is_incr               ? raw_blen :
                                (is_fixed & len_zero) ? burst_len_t'(fixed_len8) :
                                                        burst_len_t'(in_len);
    assign out_ds.do_downsize = needs_conv && (is_incr || (is_fixed && len_zero));
    assign out_ds.do_split    = is_incr && needs_conv && gt_255;
    assign out_ds.ar_size     = out_ds.do_downsize ? axi_pkg::size_t'(AxiMstPortMaxSize) : in_sz;
    assign out_ds.ar_burst    = (is_fixed && len_zero && needs_conv) ? axi_pkg::BURST_INCR : in_burst;
    assign out_ds.ar_len      = (is_incr && needs_conv) ? (gt_255 ? split_len8 : raw_blen[7:0]) :
                                (is_fixed && len_zero && needs_conv) ? fixed_len8 : in_len;
    assign out_ds.throw_err   = is_wrap || (is_fixed && !len_zero);

    if (gd == 0) begin : gen_o0 assign slv_ar_ds = out_ds; end
    else if (gd == 1) begin : gen_o1 assign inj_ar_ds = out_ds; end
    else begin : gen_o2 assign slv_aw_ds = out_ds; end
  end

  function automatic addr_t ds_next_incr_addr(input addr_t addr, input axi_pkg::size_t sz);
    unique case (sz)
      3'd0: return addr + addr_t'(1);
      3'd1: return {addr[AxiAddrWidth-1:1], 1'b0} + addr_t'(2);
      3'd2: return {addr[AxiAddrWidth-1:2], 2'b0} + addr_t'(4);
      3'd3: return {addr[AxiAddrWidth-1:3], 3'b0} + addr_t'(8);
      3'd4: return {addr[AxiAddrWidth-1:4], 4'b0} + addr_t'(16);
      3'd5: return {addr[AxiAddrWidth-1:5], 5'b0} + addr_t'(32);
      3'd6: return {addr[AxiAddrWidth-1:6], 6'b0} + addr_t'(64);
      default: return {addr[AxiAddrWidth-1:7], 7'b0} + addr_t'(128);
    endcase
  endfunction

  function automatic logic ds_orig_word_cross(input addr_t a_next, input addr_t a_cur, input axi_pkg::size_t sz);
    unique case (sz)
      3'd0: return (a_next != a_cur);
      3'd1: return (AxiAddrWidth <= 1) ? 1'b0 : (a_next[AxiAddrWidth-1:1] != a_cur[AxiAddrWidth-1:1]);
      3'd2: return (AxiAddrWidth <= 2) ? 1'b0 : (a_next[AxiAddrWidth-1:2] != a_cur[AxiAddrWidth-1:2]);
      3'd3: return (AxiAddrWidth <= 3) ? 1'b0 : (a_next[AxiAddrWidth-1:3] != a_cur[AxiAddrWidth-1:3]);
      3'd4: return (AxiAddrWidth <= 4) ? 1'b0 : (a_next[AxiAddrWidth-1:4] != a_cur[AxiAddrWidth-1:4]);
      3'd5: return (AxiAddrWidth <= 5) ? 1'b0 : (a_next[AxiAddrWidth-1:5] != a_cur[AxiAddrWidth-1:5]);
      3'd6: return (AxiAddrWidth <= 6) ? 1'b0 : (a_next[AxiAddrWidth-1:6] != a_cur[AxiAddrWidth-1:6]);
      default: return (AxiAddrWidth <= 7) ? 1'b0 : (a_next[AxiAddrWidth-1:7] != a_cur[AxiAddrWidth-1:7]);
    endcase
  endfunction

  for (genvar t = 0; unsigned'(t) < AxiMaxReads; t++) begin: gen_read_downsizer
    r_state_e r_state_d, r_state_q;
    r_req_t r_req_d    , r_req_q  ;

    assign idle_read_downsizer[t] = (r_state_q == R_IDLE) || (r_state_q == R_INJECT_AW);

    assign mst_ar_tran[t]       = r_req_q.ar;
    assign mst_ar_id[t]         = r_req_q.ar.id;
    assign mst_ar_valid_tran[t] = r_req_q.ar_valid;
    assign mst_req_ar_err[t]    = r_req_q.ar_throw_error;
    assign slv_r_tran[t]        = r_req_q.r;
    assign slv_r_valid_tran[t]  = r_req_q.r_valid;

    wire r_idle_take = (r_state_q == R_IDLE) && arb_slv_ar_req && (idx_ar_downsizer == tran_id_t'(t));
    wire r_in_data   = (r_state_q == R_PASSTHROUGH) || (r_state_q == R_INCR_DOWNSIZE) ||
                       (r_state_q == R_SPLIT_INCR_DOWNSIZE);
    wire r_slv_hs    = r_in_data && r_req_q.r_valid && slv_r_ready_tran[t];
    wire r_turn_open = r_in_data && !r_req_q.ar_valid && (idqueue_id == tran_id_t'(t)) &&
                       idqueue_valid && (!r_req_q.r_valid || slv_r_ready_tran[t]);
    wire r_mst_hs    = r_turn_open && mst_resp.r_valid;

    assign arb_slv_ar_gnt_tran[t] = r_idle_take;
    assign idqueue_push[t]        = r_idle_take;
    assign mst_r_ready_tran[t]    = r_turn_open;
    assign idqueue_pop[t]         = r_mst_hs && (r_req_q.burst_len == '0);

    wire addr_t r_next_addr = (r_req_q.ar.burst == axi_pkg::BURST_INCR)
                              ? ds_next_incr_addr(r_req_q.ar.addr, r_req_q.ar.size)
                              : r_req_q.ar.addr;
    wire r_orig_cross = ds_orig_word_cross(r_next_addr, r_req_q.ar.addr, r_req_q.orig_ar_size);
    wire burst_len_t r_blen_m1 = r_req_q.burst_len - 1'b1;

    wire addr_t r_mst_port_offset = (AxiMstPortStrbWidth == 1) ? '0 : addr_t'(r_req_q.ar.addr[idx_width(AxiMstPortStrbWidth)-1:0]);
    wire addr_t r_slv_port_offset = (AxiSlvPortStrbWidth == 1) ? '0 : addr_t'(r_req_q.ar.addr[idx_width(AxiSlvPortStrbWidth)-1:0]);
    slv_data_t r_data;
    always_comb begin
      r_data = r_slv_hs ? '0 : r_req_q.r.data;
      if (r_mst_hs) begin
        for (int b = 0; b < AxiSlvPortStrbWidth; b++) begin
          if ((b >= r_slv_port_offset) &&
              (b - r_slv_port_offset < (1 << r_req_q.orig_ar_size)) &&
              (b + r_mst_port_offset - r_slv_port_offset < AxiMstPortStrbWidth)) begin
            r_data[b] = mst_resp.r.data[8*(b + r_mst_port_offset - r_slv_port_offset) +: 8];
          end
        end
      end
    end

    always_comb begin
      r_state_d = r_state_q;
      case (r_state_q)
        R_IDLE: begin
          if (r_idle_take) begin
            r_state_d = inject_aw_into_ar     ? R_INJECT_AW :
                        slv_ar_ds.do_split    ? R_SPLIT_INCR_DOWNSIZE :
                        slv_ar_ds.do_downsize ? R_INCR_DOWNSIZE : R_PASSTHROUGH;
          end
        end
        R_INJECT_AW: begin
          r_state_d = inj_ar_ds.do_split    ? R_SPLIT_INCR_DOWNSIZE :
                      inj_ar_ds.do_downsize ? R_INCR_DOWNSIZE : R_PASSTHROUGH;
        end
        R_PASSTHROUGH, R_INCR_DOWNSIZE, R_SPLIT_INCR_DOWNSIZE: begin
          if (r_slv_hs && (r_req_q.burst_len == '1)) r_state_d = R_IDLE;
        end
        default: r_state_d = R_IDLE;
      endcase
    end

    always_comb begin
      r_req_d = r_req_q;
      if (r_req_q.ar_valid && mst_ar_ready_tran[t]) begin
        r_req_d.ar_valid       = 1'b0;
        r_req_d.ar_throw_error = 1'b0;
      end
      case (r_state_q)
        R_IDLE: begin
          r_req_d.ar = '0;
          r_req_d.r  = '0;
          if (r_idle_take && !inject_aw_into_ar) begin
            r_req_d.ar             = slv_req_i.ar;
            r_req_d.ar.len         = slv_ar_ds.ar_len;
            r_req_d.ar.size        = slv_ar_ds.ar_size;
            r_req_d.ar.burst       = slv_ar_ds.ar_burst;
            r_req_d.ar_valid       = 1'b1;
            r_req_d.ar_throw_error = slv_ar_ds.throw_err;
            r_req_d.burst_len      = slv_ar_ds.burst_len;
            r_req_d.orig_ar_size   = slv_req_i.ar.size;
            r_req_d.injected_aw    = 1'b0;
          end
        end
        R_INJECT_AW: begin
          r_req_d.ar.id          = w_req_q.aw.id;
          r_req_d.ar.addr        = w_req_q.aw.addr;
          r_req_d.ar.size        = inj_ar_ds.ar_size;
          r_req_d.ar.burst       = inj_ar_ds.ar_burst;
          r_req_d.ar.len         = inj_ar_ds.ar_len;
          r_req_d.ar.lock        = w_req_q.aw.lock;
          r_req_d.ar.cache       = w_req_q.aw.cache;
          r_req_d.ar.prot        = w_req_q.aw.prot;
          r_req_d.ar.qos         = w_req_q.aw.qos;
          r_req_d.ar.region      = w_req_q.aw.region;
          r_req_d.ar.user        = w_req_q.aw.user;
          r_req_d.ar_valid       = 1'b0;
          r_req_d.ar_throw_error = inj_ar_ds.throw_err;
          r_req_d.burst_len      = inj_ar_ds.burst_len;
          r_req_d.orig_ar_size   = w_req_q.orig_aw_size;
          r_req_d.injected_aw    = 1'b1;
        end
        R_PASSTHROUGH, R_INCR_DOWNSIZE, R_SPLIT_INCR_DOWNSIZE: begin
          if (r_slv_hs) begin
            r_req_d.r       = '0;
            r_req_d.r_valid = 1'b0;
          end
          if (r_mst_hs) begin
            r_req_d.burst_len = r_blen_m1;
            r_req_d.ar.len    = r_req_q.ar.len - 1'b1;
            r_req_d.r.data    = r_data;
            r_req_d.r.last    = (r_req_q.burst_len == '0);
            r_req_d.r.id      = mst_resp.r.id;
            r_req_d.r.user    = mst_resp.r.user;
            r_req_d.r.resp    = axi_pkg::resp_precedence(r_slv_hs ? axi_pkg::RESP_OKAY : r_req_q.r.resp, mst_resp.r.resp);
            r_req_d.ar.addr   = r_next_addr;
            if ((r_state_q == R_PASSTHROUGH) || (r_req_q.burst_len == '0) || r_orig_cross) begin
              r_req_d.r_valid = 1'b1;
            end
            if ((r_state_q == R_SPLIT_INCR_DOWNSIZE) && (r_req_q.ar.len == '0) && (r_req_q.burst_len != '0)) begin
              r_req_d.ar_valid = !r_req_q.injected_aw;
              r_req_d.ar.len   = (r_blen_m1 <= burst_len_t'(255)) ? axi_pkg::len_t'(r_blen_m1) : 8'd255;
            end
          end
        end
        default: ;
      endcase
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) r_state_q <= R_IDLE;
      else         r_state_q <= r_state_d;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) r_req_q <= '0;
      else         r_req_q <= r_req_d;
    end
  end : gen_read_downsizer

  /***********
   *  WRITE  *
   ***********/
  typedef enum logic [1:0] {
    W_IDLE         ,
    W_PASSTHROUGH  ,
    W_INCR_DOWNSIZE,
    W_SPLIT_INCR_DOWNSIZE
  } w_state_e;

  w_state_e w_state_d, w_state_q;

  // This FIFO holds the number of bursts generated by each write transactions handled by this downsizer.
  // This is used to forward only the correct B beats to the slave.
  logic forward_b_beat_i;
  logic forward_b_beat_o;
  logic forward_b_beat_push;
  logic forward_b_beat_pop;
  logic forward_b_beat_full;

  fifo_v3 #(
    .DATA_WIDTH  (1          ),
    .DEPTH       (AxiMaxReads),
    .FALL_THROUGH(1'b1       )
  ) i_forward_b_beats_queue (
    .clk_i     (clk_i               ),
    .rst_ni    (rst_ni              ),
    .flush_i   (1'b0                ),
    .testmode_i(1'b0                ),
    .data_i    (forward_b_beat_i    ),
    .push_i    (forward_b_beat_push ),
    .full_o    (forward_b_beat_full ),
    .data_o    (forward_b_beat_o    ),
    .pop_i     (forward_b_beat_pop  ),
    .empty_o   (/* Unused */        ),
    .usage_o   (/* Unused */        )
  );

  // Separate channel signals avoid false struct-whole dependency on mst_req.r_ready!
  wire w_in_active   = (w_state_q == W_PASSTHROUGH) || (w_state_q == W_INCR_DOWNSIZE) ||
                       (w_state_q == W_SPLIT_INCR_DOWNSIZE);
  wire mst_w_valid_w = w_in_active && !w_req_q.aw_valid && slv_req_i.w_valid;
  wire w_mst_hs      = mst_w_valid_w && mst_resp.w_ready;
  wire w_fin_now     = w_mst_hs && (w_req_q.burst_len == '0) && !forward_b_beat_full;
  wire w_enter_idle  = (w_state_q == W_IDLE) || w_fin_now;

  assign mst_req.aw          = w_req_q.aw;
  assign mst_req.aw_valid    = w_req_q.aw_valid;
  assign mst_req_aw_err      = w_req_q.aw_throw_error;
  assign mst_req.w_valid     = mst_w_valid_w;

  wire axi_pkg::resp_t merged_b_resp = mst_resp.b_valid
      ? axi_pkg::resp_precedence(w_req_q.burst_resp, mst_resp.b.resp)
      : w_req_q.burst_resp;
  always_comb begin
    slv_resp_o.b      = mst_resp.b;
    slv_resp_o.b.resp = merged_b_resp;
  end
  assign slv_resp_o.b_valid  = forward_b_beat_o ? mst_resp.b_valid : 1'b0;
  assign mst_req.b_ready     = forward_b_beat_o ? slv_req_i.b_ready : 1'b1;
  assign forward_b_beat_pop  = forward_b_beat_o ? (slv_req_i.b_ready && mst_resp.b_valid)
                                                : mst_resp.b_valid;

  wire addr_t w_mst_port_offset = (AxiMstPortStrbWidth == 1) ? '0 : addr_t'(w_req_q.aw.addr[idx_width(AxiMstPortStrbWidth)-1:0]);
  wire addr_t w_slv_port_offset = (AxiSlvPortStrbWidth == 1) ? '0 : addr_t'(w_req_q.aw.addr[idx_width(AxiSlvPortStrbWidth)-1:0]);
  mst_data_t w_data;
  logic [AxiMstPortStrbWidth-1:0] w_strb_out;
  always_comb begin
    w_data     = '0;
    w_strb_out = '0;
    if (mst_w_valid_w) begin
      for (int b = 0; b < AxiSlvPortStrbWidth; b++) begin
        if ((b >= w_slv_port_offset) &&
            (b - w_slv_port_offset < (1 << w_req_q.orig_aw_size)) &&
            (b + w_mst_port_offset - w_slv_port_offset < AxiMstPortStrbWidth)) begin
          w_data[b + w_mst_port_offset - w_slv_port_offset]     = slv_req_i.w.data[8*b +: 8];
          w_strb_out[b + w_mst_port_offset - w_slv_port_offset] = slv_req_i.w.strb[b];
        end
      end
    end
  end
  always_comb begin
    mst_req.w      = '0;
    if (mst_w_valid_w) begin
      mst_req.w.last = (w_req_q.aw.len == '0);
      mst_req.w.user = slv_req_i.w.user;
      mst_req.w.data = w_data;
      mst_req.w.strb = w_strb_out;
    end
  end

  wire addr_t w_next_addr = (w_req_q.aw.burst == axi_pkg::BURST_INCR)
                            ? ds_next_incr_addr(w_req_q.aw.addr, w_req_q.aw.size)
                            : w_req_q.aw.addr;
  wire w_orig_cross = ds_orig_word_cross(w_next_addr, w_req_q.aw.addr, w_req_q.orig_aw_size);
  wire burst_len_t w_blen_m1 = w_req_q.burst_len - 1'b1;

  assign slv_resp_o.w_ready = w_mst_hs &&
      ((w_state_q == W_PASSTHROUGH) || (w_req_q.burst_len == '0) || w_orig_cross);

  wire w_split_next_burst = w_mst_hs && (w_state_q == W_SPLIT_INCR_DOWNSIZE) &&
                            (w_req_q.aw.len == '0) && (w_req_q.burst_len != '0) &&
                            !forward_b_beat_full;
  assign forward_b_beat_push = w_fin_now || w_split_next_burst;
  assign forward_b_beat_i    = w_fin_now;

  wire w_can_accept_aw = w_enter_idle && !forward_b_beat_full;
  wire slv_aw_atop_r   = slv_req_i.aw_valid && slv_req_i.aw.atop[5];
  assign inject_aw_into_ar_req = w_can_accept_aw && slv_aw_atop_r;
  assign slv_resp_o.aw_ready   = w_can_accept_aw ? (slv_aw_atop_r ? inject_aw_into_ar_gnt : 1'b1) : 1'b0;
  wire w_aw_accept             = w_can_accept_aw && slv_req_i.aw_valid && slv_resp_o.aw_ready;

  always_comb begin
    w_state_d = w_enter_idle ? W_IDLE : w_state_q;
    if (w_aw_accept) begin
      w_state_d = slv_aw_ds.do_split    ? W_SPLIT_INCR_DOWNSIZE :
                  slv_aw_ds.do_downsize ? W_INCR_DOWNSIZE : W_PASSTHROUGH;
    end
  end

  always_comb begin
    w_req_d            = w_req_q;
    w_req_d.burst_resp = merged_b_resp;
    if (w_req_q.aw_valid && mst_resp.aw_ready) begin
      w_req_d.aw_valid       = 1'b0;
      w_req_d.aw_throw_error = 1'b0;
    end
    if (w_mst_hs) begin
      w_req_d.burst_len = w_blen_m1;
      w_req_d.aw.len    = w_req_q.aw.len - 1'b1;
      w_req_d.aw.addr   = w_next_addr;
      if (w_split_next_burst) begin
        w_req_d.aw_valid = 1'b1;
        w_req_d.aw.len   = (w_blen_m1 <= burst_len_t'(255)) ? axi_pkg::len_t'(w_blen_m1) : 8'd255;
      end
    end
    if (w_enter_idle) begin
      w_req_d.aw             = '0;
      w_req_d.aw_valid       = 1'b0;
      w_req_d.aw_throw_error = 1'b0;
      w_req_d.burst_resp     = axi_pkg::RESP_OKAY;
      if (w_aw_accept) begin
        w_req_d.aw             = slv_req_i.aw;
        w_req_d.aw.len         = slv_aw_ds.ar_len;
        w_req_d.aw.size        = slv_aw_ds.ar_size;
        w_req_d.aw.burst       = slv_aw_ds.ar_burst;
        w_req_d.aw_valid       = 1'b1;
        w_req_d.aw_throw_error = slv_aw_ds.throw_err;
        w_req_d.burst_len      = slv_aw_ds.burst_len;
        w_req_d.orig_aw_len    = slv_req_i.aw.len;
        w_req_d.orig_aw_size   = slv_req_i.aw.size;
        w_req_d.orig_aw_burst  = slv_req_i.aw.burst;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) w_state_q <= W_IDLE;
    else         w_state_q <= w_state_d;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) w_req_q <= '0;
    else         w_req_q <= w_req_d;
  end

endmodule : axi_dw_downsizer

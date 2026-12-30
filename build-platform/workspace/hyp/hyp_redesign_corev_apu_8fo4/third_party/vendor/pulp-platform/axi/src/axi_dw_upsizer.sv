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
// Data width upsize conversion.
// Connects a narrow master to a wider slave.

// NOTE: The upsizer does not support WRAP bursts, and will answer with SLVERR
// upon receiving a burst of such type.

module axi_dw_upsizer #(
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
  import axi_pkg::beat_addr   ;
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

  // Byte-grouped data words
  typedef logic [AxiMstPortStrbWidth-1:0][7:0] mst_data_t;
  typedef logic [AxiSlvPortStrbWidth-1:0][7:0] slv_data_t;

  // Address width
  typedef logic [AxiAddrWidth-1:0] addr_t;

  // ID width
  typedef logic [AxiIdWidth-1:0] id_t;

  // Length of burst after upsizing
  typedef logic [$clog2(AxiMstPortStrbWidth/AxiSlvPortStrbWidth) + 7:0] burst_len_t;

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
// module=axi_dw_upsizer  region=7266  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: r_req_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to r_req_q
// order expect: r_state_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to r_state_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     r_req_q <= …; // sv-timing: cycle 1/1 on clk_i
//     r_state_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node26036 c=3.50 slack=0.00 */
//     /* node26037 c=3.50 slack=0.00 */
//     /* node26038 c=3.50 slack=0.00 */
//     /* node26039 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=axi_dw_upsizer  region=7268  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: w_req_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to w_req_q
// order expect: w_state_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to w_state_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     w_req_q <= …; // sv-timing: cycle 1/1 on clk_i
//     w_state_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node26092 c=3.50 slack=0.00 */
//     /* node26093 c=3.50 slack=0.00 */
//     /* node26094 c=3.50 slack=0.00 */
//     /* node26095 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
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
    .clk_i  (clk_i                                       ),
    .rst_ni (rst_ni                                      ),
    .flush_i(1'b0                                        ),
    .rr_i   ('0                                          ),
    .req_i  ({inject_aw_into_ar_req, slv_req_i.ar_valid} ),
    .gnt_o  ({inject_aw_into_ar_gnt, slv_resp_o.ar_ready}),
    .data_i ({slv_req_i.aw.id, slv_req_i.ar.id}          ),
    .req_o  (arb_slv_ar_req                              ),
    .gnt_i  (arb_slv_ar_gnt                              ),
    .data_o (arb_slv_ar_id                               ),
    .idx_o  (inject_aw_into_ar                           )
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

  typedef enum logic [1:0] {
    R_IDLE       ,
    R_INJECT_AW  ,
    R_PASSTHROUGH,
    R_INCR_UPSIZE
  } r_state_e;

  // Write-related type, but w_req_q is referenced from Read logic
  typedef struct packed {
    aw_chan_t aw                ;
    logic aw_valid              ;
    logic aw_throw_error        ;
    mst_w_chan_t w              ;
    logic w_valid               ;
    axi_pkg::len_t burst_len    ;
    axi_pkg::size_t orig_aw_size;
  } w_req_t;

  w_req_t   w_req_d, w_req_q;

  // Decide which upsizer will handle the incoming AXI transaction
  logic     [AxiMaxReads-1:0] idle_read_upsizer;
  tran_id_t                   idx_ar_upsizer ;

  // Find an idle upsizer to handle this transaction
  tran_id_t idx_idle_upsizer;
  lzc #(
    .WIDTH(AxiMaxReads)
  ) i_idle_lzc (
    .in_i   (idle_read_upsizer),
    .cnt_o  (idx_idle_upsizer ),
    .empty_o(/* Unused */     )
  );

  // Is there already another upsizer handling a transaction with the same id
  logic     [AxiMaxReads-1:0] id_clash_upsizer;
  tran_id_t                   idx_id_clash_upsizer ;
  for (genvar t = 0; t < AxiMaxReads; t++) begin: gen_id_clash
    assign id_clash_upsizer[t] = arb_slv_ar_id == mst_ar_id[t] && !idle_read_upsizer[t];
  end

  onehot_to_bin #(
    .ONEHOT_WIDTH(AxiMaxReads)
  ) i_id_clash_onehot_to_bin (
    .onehot(id_clash_upsizer    ),
    .bin   (idx_id_clash_upsizer)
  );

  // Choose an idle upsizer, unless there is an id clash
  assign idx_ar_upsizer = (|id_clash_upsizer) ? idx_id_clash_upsizer : idx_idle_upsizer;

  // This logic is used to resolve which upsizer is handling
  // each outstanding read transaction

  logic     r_upsizer_valid;
  tran_id_t idx_r_upsizer;

  logic [AxiMaxReads-1:0] rid_upsizer_match;

  // Is there a upsizer handling this transaction?
  assign r_upsizer_valid = |rid_upsizer_match;

  for (genvar t = 0; t < AxiMaxReads; t++) begin: gen_rid_match
    assign rid_upsizer_match[t] = (mst_resp.r.id == mst_ar_id[t]) && !idle_read_upsizer[t];
  end

  onehot_to_bin #(
    .ONEHOT_WIDTH(AxiMaxReads)
  ) i_rid_upsizer_lzc (
    .onehot(rid_upsizer_match),
    .bin   (idx_r_upsizer    )
  );

  typedef struct packed {
    ar_chan_t ar                ;
    logic ar_valid              ;
    logic ar_throw_error        ;
    axi_pkg::len_t burst_len    ;
    axi_pkg::size_t orig_ar_size;
  } r_req_t;

  // Helper: upsized INCR burst length ((end_addr - start_addr) >> AxiMstPortMaxSize)
  // using constant-shift case over 3-bit size (eliminates variable barrel shift).
  function automatic axi_pkg::len_t upsize_incr_len(
      input addr_t addr,
      input axi_pkg::size_t sz,
      input axi_pkg::len_t len
  );
    addr_t aligned_in, span_bytes;
    unique case (sz)
      3'd0: begin aligned_in = addr;                         span_bytes = addr_t'(len); end
      3'd1: begin aligned_in = {addr[AxiAddrWidth-1:1], 1'b0}; span_bytes = addr_t'(len) << 1; end
      3'd2: begin aligned_in = {addr[AxiAddrWidth-1:2], 2'b0}; span_bytes = addr_t'(len) << 2; end
      3'd3: begin aligned_in = {addr[AxiAddrWidth-1:3], 3'b0}; span_bytes = addr_t'(len) << 3; end
      3'd4: begin aligned_in = {addr[AxiAddrWidth-1:4], 4'b0}; span_bytes = addr_t'(len) << 4; end
      3'd5: begin aligned_in = {addr[AxiAddrWidth-1:5], 5'b0}; span_bytes = addr_t'(len) << 5; end
      3'd6: begin aligned_in = {addr[AxiAddrWidth-1:6], 6'b0}; span_bytes = addr_t'(len) << 6; end
      default: begin aligned_in = {addr[AxiAddrWidth-1:7], 7'b0}; span_bytes = addr_t'(len) << 7; end
    endcase
    if (AxiMstPortMaxSize == 0) begin
      return axi_pkg::len_t'((aligned_in + span_bytes) - addr);
    end else begin
      automatic addr_t end_a = aligned_in + span_bytes;
      return axi_pkg::len_t'(end_a[AxiAddrWidth-1:AxiMstPortMaxSize] -
                             addr[AxiAddrWidth-1:AxiMstPortMaxSize]);
    end
  endfunction

  function automatic addr_t next_incr_addr(input addr_t addr, input axi_pkg::size_t sz);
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

  // Precompute incoming AR & injected-AW upsize descriptors outside idx_ar_upsizer (PushSelect A122).
  wire slv_ar_do_upsize = (slv_req_i.ar.burst == axi_pkg::BURST_INCR) &&
                          modifiable(slv_req_i.ar.cache) && (slv_req_i.ar.len != '0);
  wire axi_pkg::len_t slv_ar_up_len = upsize_incr_len(slv_req_i.ar.addr, slv_req_i.ar.size, slv_req_i.ar.len);
  wire slv_ar_wrap_err = (slv_req_i.ar.burst == axi_pkg::BURST_WRAP) && (slv_req_i.ar.len != '0);

  wire inj_ar_do_upsize = (w_req_q.aw.burst == axi_pkg::BURST_INCR) &&
                          modifiable(w_req_q.aw.cache) && (w_req_q.burst_len != '0);
  wire axi_pkg::len_t inj_ar_up_len = upsize_incr_len(w_req_q.aw.addr, w_req_q.orig_aw_size, w_req_q.burst_len);
  wire inj_ar_wrap_err = (w_req_q.aw.burst == axi_pkg::BURST_WRAP) && (w_req_q.burst_len != '0);

  for (genvar t = 0; unsigned'(t) < AxiMaxReads; t++) begin: gen_read_upsizer
    r_state_e r_state_d, r_state_q;
    r_req_t r_req_d    , r_req_q  ;

    assign idle_read_upsizer[t] = (r_state_q == R_IDLE) || (r_state_q == R_INJECT_AW);

    assign mst_ar_tran[t]       = r_req_q.ar;
    assign mst_ar_id[t]         = r_req_q.ar.id;
    assign mst_ar_valid_tran[t] = r_req_q.ar_valid;
    assign mst_req_ar_err[t]    = r_req_q.ar_throw_error;

    wire r_idle_take = (r_state_q == R_IDLE) && arb_slv_ar_req && (idx_ar_upsizer == tran_id_t'(t));
    wire r_in_data   = (r_state_q == R_PASSTHROUGH) || (r_state_q == R_INCR_UPSIZE);
    wire r_beat_hit  = r_in_data && !r_req_q.ar_valid && mst_resp.r_valid &&
                       (idx_r_upsizer == tran_id_t'(t)) && r_upsizer_valid;
    wire r_slv_hs    = r_beat_hit && slv_r_ready_tran[t];
    wire addr_t r_next_addr = (r_req_q.ar.burst == axi_pkg::BURST_INCR)
                              ? next_incr_addr(r_req_q.ar.addr, r_req_q.orig_ar_size)
                              : r_req_q.ar.addr;
    wire r_word_cross = (AxiMstPortMaxSize == 0) ? 1'b1 :
                        (r_next_addr[AxiAddrWidth-1:AxiMstPortMaxSize] !=
                         r_req_q.ar.addr[AxiAddrWidth-1:AxiMstPortMaxSize]);

    assign arb_slv_ar_gnt_tran[t] = r_idle_take;
    assign slv_r_valid_tran[t]    = r_beat_hit;
    assign mst_r_ready_tran[t]    = r_slv_hs &&
        ((r_state_q == R_PASSTHROUGH) || (r_req_q.burst_len == '0) || r_word_cross);

    localparam int unsigned RMstOffW = (AxiMstPortStrbWidth > 1) ? idx_width(AxiMstPortStrbWidth) : 1;
    localparam int unsigned RSlvOffW = (AxiSlvPortStrbWidth > 1) ? idx_width(AxiSlvPortStrbWidth) : 1;
    wire [RMstOffW:0] r_mst_off = (AxiMstPortStrbWidth == 1) ? '0 : {1'b0, r_req_q.ar.addr[RMstOffW-1:0]};
    wire [RSlvOffW:0] r_slv_off = (AxiSlvPortStrbWidth == 1) ? '0 : {1'b0, r_req_q.ar.addr[RSlvOffW-1:0]};
    slv_data_t r_data;
    always_comb begin
      r_data = '0;
      if (r_beat_hit) begin
        for (int unsigned b = 0; b < AxiMstPortStrbWidth; b++) begin
          if ((b >= r_mst_off) &&
              ((b - r_mst_off) < (1 << r_req_q.orig_ar_size)) &&
              ((b + r_slv_off - r_mst_off) < AxiSlvPortStrbWidth)) begin
            r_data[b + r_slv_off - r_mst_off] = mst_resp.r.data[8*b +: 8];
          end
        end
      end
    end

    always_comb begin
      slv_r_tran[t]      = '0;
      slv_r_tran[t].id   = mst_resp.r.id;
      slv_r_tran[t].resp = mst_resp.r.resp;
      slv_r_tran[t].user = mst_resp.r.user;
      slv_r_tran[t].last = r_beat_hit && mst_resp.r.last && (r_req_q.burst_len == '0);
      slv_r_tran[t].data = r_data;
    end

    // Narrow R-channel state FSM.
    always_comb begin
      r_state_d = r_state_q;
      case (r_state_q)
        R_IDLE: begin
          if (r_idle_take) begin
            r_state_d = inject_aw_into_ar ? R_INJECT_AW :
                        slv_ar_do_upsize  ? R_INCR_UPSIZE : R_PASSTHROUGH;
          end
        end
        R_INJECT_AW: begin
          r_state_d = inj_ar_do_upsize ? R_INCR_UPSIZE : R_PASSTHROUGH;
        end
        R_PASSTHROUGH, R_INCR_UPSIZE: begin
          if (r_slv_hs && (r_req_q.burst_len == '0)) r_state_d = R_IDLE;
        end
      endcase
    end

    // Isolated r_req_d descriptor update.
    always_comb begin
      r_req_d = r_req_q;
      if (r_req_q.ar_valid && mst_ar_ready_tran[t]) begin
        r_req_d.ar_valid       = 1'b0;
        r_req_d.ar_throw_error = 1'b0;
      end
      case (r_state_q)
        R_IDLE: begin
          r_req_d.ar = '0;
          if (r_idle_take && !inject_aw_into_ar) begin
            r_req_d.ar             = slv_req_i.ar;
            r_req_d.ar.len         = slv_ar_do_upsize ? slv_ar_up_len : slv_req_i.ar.len;
            r_req_d.ar.size        = slv_ar_do_upsize ? axi_pkg::size_t'(AxiMstPortMaxSize) : slv_req_i.ar.size;
            r_req_d.ar_valid       = 1'b1;
            r_req_d.ar_throw_error = slv_ar_wrap_err;
            r_req_d.burst_len      = slv_req_i.ar.len;
            r_req_d.orig_ar_size   = slv_req_i.ar.size;
          end
        end
        R_INJECT_AW: begin
          r_req_d.ar.id          = w_req_q.aw.id;
          r_req_d.ar.addr        = w_req_q.aw.addr;
          r_req_d.ar.size        = inj_ar_do_upsize ? axi_pkg::size_t'(AxiMstPortMaxSize) : w_req_q.orig_aw_size;
          r_req_d.ar.burst       = w_req_q.aw.burst;
          r_req_d.ar.len         = inj_ar_do_upsize ? inj_ar_up_len : w_req_q.burst_len;
          r_req_d.ar.lock        = w_req_q.aw.lock;
          r_req_d.ar.cache       = w_req_q.aw.cache;
          r_req_d.ar.prot        = w_req_q.aw.prot;
          r_req_d.ar.qos         = w_req_q.aw.qos;
          r_req_d.ar.region      = w_req_q.aw.region;
          r_req_d.ar.user        = w_req_q.aw.user;
          r_req_d.ar_valid       = 1'b0;
          r_req_d.ar_throw_error = inj_ar_wrap_err;
          r_req_d.burst_len      = w_req_q.burst_len;
          r_req_d.orig_ar_size   = w_req_q.orig_aw_size;
        end
        R_PASSTHROUGH, R_INCR_UPSIZE: begin
          if (r_slv_hs) begin
            r_req_d.burst_len = r_req_q.burst_len - 1'b1;
            r_req_d.ar.addr   = r_next_addr;
          end
        end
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
  end : gen_read_upsizer

  /***********
   *  WRITE  *
   ***********/

  typedef enum logic [1:0] {
    W_IDLE       ,
    W_PASSTHROUGH,
    W_INCR_UPSIZE
  } w_state_e;

  w_state_e w_state_d, w_state_q;

  // Precompute incoming AW upsize fields directly off slv_req_i.aw (PushSelect A122).
  wire slv_aw_do_upsize = (slv_req_i.aw.burst == axi_pkg::BURST_INCR) &&
                          modifiable(slv_req_i.aw.cache) && (slv_req_i.aw.len != '0);
  wire axi_pkg::len_t slv_aw_up_len = upsize_incr_len(slv_req_i.aw.addr, slv_req_i.aw.size, slv_req_i.aw.len);
  wire slv_aw_wrap_err = (slv_req_i.aw.burst == axi_pkg::BURST_WRAP) && (slv_req_i.aw.len != '0);

  // Direct flopped channel drives avoid false read-back dependency on mst_req.*.
  assign mst_req.aw          = w_req_q.aw;
  assign mst_req.aw_valid    = w_req_q.aw_valid;
  assign mst_req_aw_err      = w_req_q.aw_throw_error;
  assign mst_req.w           = w_req_q.w;
  assign mst_req.w_valid     = w_req_q.w_valid;
  assign slv_resp_o.b        = mst_resp.b;
  assign slv_resp_o.b_valid  = mst_resp.b_valid;
  assign mst_req.b_ready     = slv_req_i.b_ready;

  wire w_in_active   = (w_state_q == W_PASSTHROUGH) || (w_state_q == W_INCR_UPSIZE);
  wire w_mst_hs      = w_in_active && w_req_q.w_valid && mst_resp.w_ready;
  wire w_fin_now     = w_mst_hs && (w_req_q.burst_len == '1);
  wire w_enter_idle  = (w_state_q == W_IDLE) || w_fin_now;

  wire slv_aw_atop_r = slv_req_i.aw_valid && slv_req_i.aw.atop[5];
  assign inject_aw_into_ar_req = w_enter_idle && slv_aw_atop_r;
  assign slv_resp_o.aw_ready   = w_enter_idle ? (slv_aw_atop_r ? inject_aw_into_ar_gnt : 1'b1) : 1'b0;
  wire w_aw_accept             = w_enter_idle && slv_req_i.aw_valid && slv_resp_o.aw_ready;

  wire w_can_take_slv = w_in_active && !w_req_q.aw_valid && !w_fin_now &&
                        (~w_req_q.w_valid || mst_resp.w_ready);
  assign slv_resp_o.w_ready = w_can_take_slv;
  wire w_slv_hs = slv_req_i.w_valid && w_can_take_slv;

  wire addr_t w_next_addr = (w_req_q.aw.burst == axi_pkg::BURST_INCR)
                            ? next_incr_addr(w_req_q.aw.addr, w_req_q.orig_aw_size)
                            : w_req_q.aw.addr;
  wire w_word_cross = (AxiMstPortMaxSize == 0) ? 1'b1 :
                      (w_next_addr[AxiAddrWidth-1:AxiMstPortMaxSize] !=
                       w_req_q.aw.addr[AxiAddrWidth-1:AxiMstPortMaxSize]);

  localparam int unsigned WMstOffW = (AxiMstPortStrbWidth > 1) ? idx_width(AxiMstPortStrbWidth) : 1;
  localparam int unsigned WSlvOffW = (AxiSlvPortStrbWidth > 1) ? idx_width(AxiSlvPortStrbWidth) : 1;
  wire [WMstOffW:0] w_mst_off = (AxiMstPortStrbWidth == 1) ? '0 : {1'b0, w_req_q.aw.addr[WMstOffW-1:0]};
  wire [WSlvOffW:0] w_slv_off = (AxiSlvPortStrbWidth == 1) ? '0 : {1'b0, w_req_q.aw.addr[WSlvOffW-1:0]};
  mst_data_t w_data;
  logic [AxiMstPortStrbWidth-1:0] w_strb_ser;
  for (genvar gb = 0; gb < AxiMstPortStrbWidth; gb++) begin : gen_w_lanes
    wire lane_in_range = (gb >= w_mst_off) &&
                         ((gb - w_mst_off) < (1 << w_req_q.orig_aw_size)) &&
                         ((gb + w_slv_off - w_mst_off) < AxiSlvPortStrbWidth);
    wire [WSlvOffW-1:0] slv_lane = WSlvOffW'(gb + w_slv_off - w_mst_off);
    wire [7:0] base_byte = w_mst_hs ? 8'h00 : w_req_q.w.data[gb];
    wire       base_strb = w_mst_hs ? 1'b0  : w_req_q.w.strb[gb];
    assign w_data[gb]     = (w_slv_hs && lane_in_range) ? slv_req_i.w.data[8*slv_lane +: 8] : base_byte;
    assign w_strb_ser[gb] = (w_slv_hs && lane_in_range) ? slv_req_i.w.strb[slv_lane]        : base_strb;
  end

  always_comb begin
    w_state_d = w_enter_idle ? W_IDLE : w_state_q;
    if (w_aw_accept) begin
      w_state_d = slv_aw_do_upsize ? W_INCR_UPSIZE : W_PASSTHROUGH;
    end
  end

  always_comb begin
    w_req_d = w_req_q;
    if (w_req_q.aw_valid && mst_resp.aw_ready) begin
      w_req_d.aw_valid       = 1'b0;
      w_req_d.aw_throw_error = 1'b0;
    end
    if (w_in_active) begin
      if (w_mst_hs) begin
        w_req_d.w       = '0;
        w_req_d.w_valid = 1'b0;
      end
      if (w_slv_hs) begin
        w_req_d.burst_len = w_req_q.burst_len - 1'b1;
        w_req_d.w.data    = w_data;
        w_req_d.w.strb    = w_strb_ser;
        w_req_d.w.last    = (w_req_q.burst_len == '0);
        w_req_d.w.user    = slv_req_i.w.user;
        w_req_d.aw.addr   = w_next_addr;
        if ((w_state_q == W_PASSTHROUGH) || (w_req_q.burst_len == '0) || w_word_cross) begin
          w_req_d.w_valid = 1'b1;
        end
      end
    end
    if (w_enter_idle) begin
      w_req_d.aw             = '0;
      w_req_d.aw_valid       = 1'b0;
      w_req_d.aw_throw_error = 1'b0;
      w_req_d.w              = '0;
      w_req_d.w_valid        = 1'b0;
      if (w_aw_accept) begin
        w_req_d.aw             = slv_req_i.aw;
        w_req_d.aw.len         = slv_aw_do_upsize ? slv_aw_up_len : slv_req_i.aw.len;
        w_req_d.aw.size        = slv_aw_do_upsize ? axi_pkg::size_t'(AxiMstPortMaxSize) : slv_req_i.aw.size;
        w_req_d.aw_valid       = 1'b1;
        w_req_d.aw_throw_error = slv_aw_wrap_err;
        w_req_d.burst_len      = slv_req_i.aw.len;
        w_req_d.orig_aw_size   = slv_req_i.aw.size;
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

endmodule : axi_dw_upsizer

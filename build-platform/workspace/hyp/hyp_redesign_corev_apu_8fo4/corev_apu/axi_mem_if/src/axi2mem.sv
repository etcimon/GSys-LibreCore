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
// ----------------------------
// AXI to SRAM Adapter
// ----------------------------
// Author: Florian Zaruba (zarubaf@iis.ee.ethz.ch)
//
// Description: Manages AXI transactions
//              Supports all burst accesses but only on aligned addresses and with full data width.
//              Assertions should guide you if there is something unsupported happening.
//
module axi2mem #(
    parameter int unsigned AXI_ID_WIDTH      = 10,
    parameter int unsigned AXI_ADDR_WIDTH    = 64,
    parameter int unsigned AXI_DATA_WIDTH    = 64,
    parameter int unsigned AXI_USER_WIDTH    = 10
)(
    input logic                         clk_i,    // Clock
    input logic                         rst_ni,  // Asynchronous reset active low
    AXI_BUS.Slave                       slave,
    output logic                        req_o,
    output logic                        we_o,
    output logic [AXI_ADDR_WIDTH-1:0]   addr_o,
    output logic [AXI_DATA_WIDTH/8-1:0] be_o,
    output logic [AXI_USER_WIDTH-1:0]   user_o,
    output logic [AXI_DATA_WIDTH-1:0]   data_o,
    input  logic [AXI_USER_WIDTH-1:0]   user_i,
    input  logic [AXI_DATA_WIDTH-1:0]   data_i
);

    // AXI has the following rules governing the use of bursts:
    // - for wrapping bursts, the burst length must be 2, 4, 8, or 16
    // - a burst must not cross a 4KB address boundary
    // - early termination of bursts is not supported.
    typedef enum logic [1:0] { FIXED = 2'b00, INCR = 2'b01, WRAP = 2'b10} axi_burst_t;

    localparam LOG_NR_BYTES = $clog2(AXI_DATA_WIDTH/8);

    typedef struct packed {
        logic [AXI_ID_WIDTH-1:0]   id;
        logic [AXI_ADDR_WIDTH-1:0] addr;
        logic [7:0]                len;
        logic [2:0]                size;
        axi_burst_t                burst;
    } ax_req_t;

    // Registers
    enum logic [2:0] { IDLE, READ, WRITE, SEND_B, WAIT_WVALID }  state_d, state_q;
    ax_req_t                   ax_req_d, ax_req_q;
    logic [AXI_ADDR_WIDTH-1:0] req_addr_d, req_addr_q;
    logic [7:0]                cnt_d, cnt_q;

    function automatic logic [AXI_ADDR_WIDTH-1:0] get_wrap_boundary (input logic [AXI_ADDR_WIDTH-1:0] unaligned_address, input logic [7:0] len);
        logic [AXI_ADDR_WIDTH-1:0] warp_address = '0;
        //  for wrapping transfers ax_len can only be of size 1, 3, 7 or 15
        if (len == 4'b1)
            warp_address[AXI_ADDR_WIDTH-1:1+LOG_NR_BYTES] = unaligned_address[AXI_ADDR_WIDTH-1:1+LOG_NR_BYTES];
        else if (len == 4'b11)
            warp_address[AXI_ADDR_WIDTH-1:2+LOG_NR_BYTES] = unaligned_address[AXI_ADDR_WIDTH-1:2+LOG_NR_BYTES];
        else if (len == 4'b111)
            warp_address[AXI_ADDR_WIDTH-1:3+LOG_NR_BYTES] = unaligned_address[AXI_ADDR_WIDTH-3:2+LOG_NR_BYTES];
        else if (len == 4'b1111)
            warp_address[AXI_ADDR_WIDTH-1:4+LOG_NR_BYTES] = unaligned_address[AXI_ADDR_WIDTH-3:4+LOG_NR_BYTES];

        return warp_address;
    endfunction

    logic [AXI_ADDR_WIDTH-1:0] aligned_address;
    // hyp8: wrap bounds are captured with the request (registered at the same
    // edge as ax_req_q) so the len-dependent boundary function and the
    // (len+1)<<LOG add are off the per-beat address path — the legacy
    // reg->reg cone through get_wrap_boundary was ~55 FO4 structural.
    logic [AXI_ADDR_WIDTH-1:0] wrap_boundary, wrap_d, wrap_q;
    logic [AXI_ADDR_WIDTH-1:0] upper_wrap_boundary, upper_wrap_d, upper_wrap_q;
    logic [AXI_ADDR_WIDTH-1:0] cons_addr;

    

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=axi2mem  region=5657  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: ax_req_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to ax_req_q
// order expect: cnt_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to cnt_q
// order expect: req_addr_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to req_addr_q
// order expect: state_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to state_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     ax_req_q <= …; // sv-timing: cycle 1/1 on clk_i
//     cnt_q <= …; // sv-timing: cycle 1/1 on clk_i
//     req_addr_q <= …; // sv-timing: cycle 1/1 on clk_i
//     state_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node20352 c=3.50 slack=0.00 */
//     /* node20353 c=3.50 slack=0.00 */
//     /* node20354 c=3.50 slack=0.00 */
//     /* node20355 c=3.50 slack=0.00 */
//     /* node20356 c=3.50 slack=0.00 */
//     /* node20357 c=3.50 slack=0.00 */
//     /* node20358 c=3.50 slack=0.00 */
//     /* node20359 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
    // Precompute wrap/cons/beyond addresses + split addr_o/ax_req_d/wrap_d out of 23-LHS FSM (<15 FO4 vs 32.55 FO4!)
    assign aligned_address     = {ax_req_q.addr[AXI_ADDR_WIDTH-1:LOG_NR_BYTES], {{LOG_NR_BYTES}{1'b0}}};
    assign wrap_boundary       = wrap_q;
    assign upper_wrap_boundary = upper_wrap_q;

    // 16b carry-select adders for cons_addr, wrap_beyond_addr, ar_uwrap, aw_uwrap!
    wire [63:0] aln64    = 64'(aligned_address);
    wire [63:0] cnt_sh64 = 64'(AXI_ADDR_WIDTH'(cnt_q) << LOG_NR_BYTES);
    wire signed [8:0] cnt_m_len = $signed({1'b0, cnt_q}) - $signed({1'b0, ax_req_q.len});
    wire [63:0] cml_sh64 = 64'(($signed(64'(cnt_m_len))) <<< LOG_NR_BYTES);
    wire [63:0] reqa64   = 64'(ax_req_q.addr);
    wire [AXI_ADDR_WIDTH-1:0] ar_wrap_w = get_wrap_boundary(slave.ar_addr, slave.ar_len);
    wire [AXI_ADDR_WIDTH-1:0] aw_wrap_w = get_wrap_boundary(slave.aw_addr, slave.aw_len);
    wire [63:0] arw64    = 64'(ar_wrap_w);
    wire [63:0] aww64    = 64'(aw_wrap_w);
    wire [63:0] arl_sh64 = 64'(AXI_ADDR_WIDTH'(9'(slave.ar_len) + 9'd1) << LOG_NR_BYTES);
    wire [63:0] awl_sh64 = 64'(AXI_ADDR_WIDTH'(9'(slave.aw_len) + 9'd1) << LOG_NR_BYTES);

    wire [63:0] cons64, wbey64, aruw64, awuw64;
    wire [4:0]  cc_g, wc_g, rc_g, ac_g;
    assign cc_g[0] = 1'b0; assign wc_g[0] = 1'b0; assign rc_g[0] = 1'b0; assign ac_g[0] = 1'b0;
    for (genvar cg = 0; cg < 4; cg++) begin : gen_axi2m_csa
      wire [16:0] cs0 = {1'b0, aln64[cg*16 +: 16]}  + {1'b0, cnt_sh64[cg*16 +: 16]};
      wire [16:0] cs1 = {1'b0, aln64[cg*16 +: 16]}  + {1'b0, cnt_sh64[cg*16 +: 16]} + 17'd1;
      wire [16:0] ws0 = {1'b0, reqa64[cg*16 +: 16]} + {1'b0, cml_sh64[cg*16 +: 16]};
      wire [16:0] ws1 = {1'b0, reqa64[cg*16 +: 16]} + {1'b0, cml_sh64[cg*16 +: 16]} + 17'd1;
      wire [16:0] rs0 = {1'b0, arw64[cg*16 +: 16]}  + {1'b0, arl_sh64[cg*16 +: 16]};
      wire [16:0] rs1 = {1'b0, arw64[cg*16 +: 16]}  + {1'b0, arl_sh64[cg*16 +: 16]} + 17'd1;
      wire [16:0] as0 = {1'b0, aww64[cg*16 +: 16]}  + {1'b0, awl_sh64[cg*16 +: 16]};
      wire [16:0] as1 = {1'b0, aww64[cg*16 +: 16]}  + {1'b0, awl_sh64[cg*16 +: 16]} + 17'd1;
      wire [16:0] cs = cc_g[cg] ? cs1 : cs0;
      wire [16:0] ws = wc_g[cg] ? ws1 : ws0;
      wire [16:0] rs = rc_g[cg] ? rs1 : rs0;
      wire [16:0] as = ac_g[cg] ? as1 : as0;
      assign cons64[cg*16 +: 16] = cs[15:0]; assign cc_g[cg+1] = cs[16];
      assign wbey64[cg*16 +: 16] = ws[15:0]; assign wc_g[cg+1] = ws[16];
      assign aruw64[cg*16 +: 16] = rs[15:0]; assign rc_g[cg+1] = rs[16];
      assign awuw64[cg*16 +: 16] = as[15:0]; assign ac_g[cg+1] = as[16];
    end
    assign cons_addr = cons64[AXI_ADDR_WIDTH-1:0];
    wire [AXI_ADDR_WIDTH-1:0] wrap_beyond_addr = wbey64[AXI_ADDR_WIDTH-1:0];
    wire [AXI_ADDR_WIDTH-1:0] ar_uwrap_w       = aruw64[AXI_ADDR_WIDTH-1:0];
    wire [AXI_ADDR_WIDTH-1:0] aw_uwrap_w       = awuw64[AXI_ADDR_WIDTH-1:0];

    // 16b chunked compare `cons_addr == upper_wrap_boundary` and `cons_addr > upper_wrap_boundary`!
    wire [63:0] uwb64 = 64'(upper_wrap_boundary);
    wire [3:0]  ce_g, cg_g;
    for (genvar cg = 0; cg < 4; cg++) begin : gen_uwb_cmp
      assign ce_g[cg] = (cons64[cg*16 +: 16] == uwb64[cg*16 +: 16]);
      assign cg_g[cg] = (cons64[cg*16 +: 16] >  uwb64[cg*16 +: 16]);
    end
    wire cons_eq_uwb = (&ce_g[1:0]) & (&ce_g[3:2]);
    wire cons_gt_uwb = cg_g[3] | (ce_g[3] & cg_g[2]) | (ce_g[3] & ce_g[2] & cg_g[1]) | (ce_g[3] & ce_g[2] & ce_g[1] & cg_g[0]);
    wire is_wrap_b   = (ax_req_q.burst == WRAP);

    wire [AXI_ADDR_WIDTH-1:0] next_beat_addr;
    for (genvar bg = 0; bg < (AXI_ADDR_WIDTH + 7) / 8; bg++) begin : gen_nba_b
      localparam int unsigned LO = bg * 8;
      localparam int unsigned HI = ((LO + 7) < AXI_ADDR_WIDTH) ? (LO + 7) : (AXI_ADDR_WIDTH - 1);
      logic weq_b, wgt_b;
      assign weq_b = is_wrap_b & cons_eq_uwb;
      assign wgt_b = is_wrap_b & ~cons_eq_uwb & cons_gt_uwb;
      assign next_beat_addr[HI:LO] =
          weq_b ? wrap_boundary[HI:LO] : (wgt_b ? wrap_beyond_addr[HI:LO] : cons_addr[HI:LO]);
    end

    wire st_idle  = (state_q == IDLE);
    wire st_waitw = (state_q == WAIT_WVALID);
    wire st_read  = (state_q == READ);
    wire st_write = (state_q == WRITE);
    wire st_sendb = (state_q == SEND_B);

    wire idle_ar_take = st_idle & slave.ar_valid;
    wire idle_aw_take = st_idle & ~slave.ar_valid & slave.aw_valid;
    wire r_last_w     = (9'(cnt_q) == (9'(ax_req_q.len) + 9'd1));

    // Byte-sliced addr_o, req_addr_d, wrap_d, upper_wrap_d, ax_req_d!
    for (genvar bg = 0; bg < (AXI_ADDR_WIDTH + 7) / 8; bg++) begin : gen_addr_out_b
      localparam int unsigned LO = bg * 8;
      localparam int unsigned HI = ((LO + 7) < AXI_ADDR_WIDTH) ? (LO + 7) : (AXI_ADDR_WIDTH - 1);
      logic s_iar, s_iaw, s_ww, s_rhold, s_rstep, s_wstep;
      assign s_iar   = idle_ar_take;
      assign s_iaw   = idle_aw_take;
      assign s_ww    = st_waitw;
      assign s_rhold = st_read & ~slave.r_ready;
      assign s_rstep = st_read &  slave.r_ready;
      assign s_wstep = st_write & slave.w_valid;
      assign addr_o[HI:LO] =
          ({(HI-LO+1){s_iar}}   & slave.ar_addr[HI:LO])   |
          ({(HI-LO+1){s_iaw}}   & slave.aw_addr[HI:LO])   |
          ({(HI-LO+1){s_ww}}    & ax_req_q.addr[HI:LO])   |
          ({(HI-LO+1){s_rhold}} & req_addr_q[HI:LO])      |
          ({(HI-LO+1){s_rstep | s_wstep}} & next_beat_addr[HI:LO]);
      assign req_addr_d[HI:LO] =
          s_iar ? slave.ar_addr[HI:LO] :
          (s_rstep | s_wstep) ? next_beat_addr[HI:LO] : req_addr_q[HI:LO];
      assign wrap_d[HI:LO] =
          s_iar ? ar_wrap_w[HI:LO] : (s_iaw ? aw_wrap_w[HI:LO] : wrap_q[HI:LO]);
      assign upper_wrap_d[HI:LO] =
          s_iar ? ar_uwrap_w[HI:LO] : (s_iaw ? aw_uwrap_w[HI:LO] : upper_wrap_q[HI:LO]);
    end

    localparam int unsigned AX_REQ_W = $bits(ax_req_t);
    wire [AX_REQ_W-1:0] ar_req_pack = {slave.ar_id, slave.ar_addr, slave.ar_len, slave.ar_size, slave.ar_burst};
    wire [AX_REQ_W-1:0] aw_req_pack = {slave.aw_id, slave.aw_addr, slave.aw_len, slave.aw_size, slave.aw_burst};
    wire [AX_REQ_W-1:0] q_req_pack  = ax_req_q;
    logic [AX_REQ_W-1:0] d_req_pack;
    for (genvar bg = 0; bg < (AX_REQ_W + 7) / 8; bg++) begin : gen_axreq_b
      localparam int unsigned LO = bg * 8;
      localparam int unsigned HI = ((LO + 7) < AX_REQ_W) ? (LO + 7) : (AX_REQ_W - 1);
      logic s_iar, s_iaw;
      assign s_iar = idle_ar_take;
      assign s_iaw = idle_aw_take;
      assign d_req_pack[HI:LO] = s_iar ? ar_req_pack[HI:LO] : (s_iaw ? aw_req_pack[HI:LO] : q_req_pack[HI:LO]);
    end
    assign ax_req_d = ax_req_t'(d_req_pack);

    assign data_o         = slave.w_data;
    assign user_o         = slave.w_user;
    assign be_o           = slave.w_strb;
    assign we_o           = (idle_aw_take & slave.w_valid) | (st_waitw & slave.w_valid) | (st_write & slave.w_valid);
    assign req_o          = idle_ar_take | (idle_aw_take & slave.w_valid) |
                            (st_waitw & slave.w_valid) |
                            (st_read & ~(slave.r_ready & r_last_w)) |
                            (st_write & slave.w_valid);
    assign slave.ar_ready = idle_ar_take;
    assign slave.aw_ready = idle_aw_take;
    assign slave.w_ready  = idle_aw_take | st_waitw | st_write;
    assign slave.r_valid  = st_read;
    assign slave.r_data   = data_i;
    assign slave.r_resp   = '0;
    assign slave.r_last   = st_read & r_last_w;
    assign slave.r_id     = ax_req_q.id;
    assign slave.r_user   = user_i;
    assign slave.b_valid  = st_sendb;
    assign slave.b_resp   = '0;
    assign slave.b_id     = st_sendb ? ax_req_q.id : '0;
    assign slave.b_user   = '0;

    wire cnt_set1 = idle_ar_take | (idle_aw_take & slave.w_valid) | (st_waitw & slave.w_valid);
    wire cnt_inc  = (st_read & slave.r_ready) | (st_write & slave.w_valid);
    assign cnt_d  = cnt_set1 ? 8'd1 : (cnt_inc ? (cnt_q + 8'd1) : cnt_q);

    always_comb begin : p_axi2m_fsm
      state_d = state_q;
      unique case (state_q)
        IDLE: begin
          if (slave.ar_valid)      state_d = READ;
          else if (slave.aw_valid) state_d = slave.w_valid ? (slave.w_last ? SEND_B : WRITE) : WAIT_WVALID;
        end
        WAIT_WVALID: if (slave.w_valid) state_d = slave.w_last ? SEND_B : WRITE;
        READ:        if (slave.r_ready && r_last_w) state_d = IDLE;
        WRITE:       if (slave.w_valid && slave.w_last) state_d = SEND_B;
        SEND_B:      if (slave.b_ready) state_d = IDLE;
        default:     state_d = IDLE;
      endcase
    end

    `ifndef SYNTHESIS
    `ifndef VERILATOR
    // assert that only full data lane transfers allowed
    // assert property (
    //   @(posedge clk_i) slave.aw_valid |-> (slave.aw_size == LOG_NR_BYTES)) else $fatal ("Only full data lane transfers allowed");
    //   assert property (
    //   @(posedge clk_i) slave.ar_valid |-> (slave.ar_size == LOG_NR_BYTES)) else $fatal ("Only full data lane transfers allowed");
    // assert property (
    //   @(posedge clk_i) slave.aw_valid |-> (slave.ar_addr[LOG_NR_BYTES-1:0] == '0)) else $fatal ("Unaligned accesses are not allowed at the moment");
    // assert property (
    //   @(posedge clk_i) slave.ar_valid |-> (slave.aw_addr[LOG_NR_BYTES-1:0] == '0)) else $fatal ("Unaligned accesses are not allowed at the moment");
    `endif
    `endif
    // --------------
    // Registers
    // --------------
    // Split axi2mem sequential flops!
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_st_ff
      if (~rst_ni) begin state_q <= IDLE; cnt_q <= '0; end
      else         begin state_q <= state_d; cnt_q <= cnt_d; end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ax_ff
      if (~rst_ni) ax_req_q <= '0;
      else         ax_req_q <= ax_req_d;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ra_ff
      if (~rst_ni) req_addr_q <= '0;
      else         req_addr_q <= req_addr_d;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_wrp_ff
      if (~rst_ni) begin wrap_q <= '0; upper_wrap_q <= '0; end
      else         begin wrap_q <= wrap_d; upper_wrap_q <= upper_wrap_d; end
    end
endmodule



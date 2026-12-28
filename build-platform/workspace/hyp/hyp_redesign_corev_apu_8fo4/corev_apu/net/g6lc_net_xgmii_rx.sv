// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Lane-aware XGMII receive adapter for the first-party wide wire stream.
// START is accepted in lane 0 or lane 4 of the 64-bit two-column XGMII
// representation, converted back to the first preamble octet, and TERMINATE
// becomes end-of-frame. The lane-sequential wire byte stream is realigned into
// per-frame 64-bit beats before crossing into the system clock domain. A full
// assembled beat is withheld until either another data octet proves that it is
// not final or TERMINATE marks it as the final beat. A shallow xgmii-clock
// beat ring absorbs the transient two-beat alignment case at a frame boundary;
// XGMII has no receive backpressure, so persistent downstream overflow remains
// sticky protocol-visible loss.

module g6lc_net_xgmii_rx #(
  parameter integer LogDepth = 7
) (
  input  logic        xgmii_clk_i,
  input  logic        xgmii_rst_ni,
  input  logic [63:0] xgmii_rxd_i,
  input  logic [7:0]  xgmii_rxc_i,

  input  logic        sys_clk_i,
  input  logic        sys_rst_ni,
  output logic        m_valid_o,
  input  logic        m_ready_i,
  output logic [63:0] m_data_o,
  output logic [3:0]  m_len_o,
  output logic        m_sof_o,
  output logic        m_eof_o,
  output logic        overflow_o,
  output logic        protocol_error_o,
  output logic [LogDepth:0] level_o
);

  localparam logic [7:0] XGMII_IDLE  = 8'h07;
  localparam logic [7:0] XGMII_START = 8'hfb;
  localparam logic [7:0] XGMII_TERM  = 8'hfd;
  localparam logic [7:0] XGMII_ERROR = 8'hfe;

  localparam integer RingLogDepth = 4;
  localparam integer RingDepth = 1 << RingLogDepth;

  logic [69:0] ring_mem [0:RingDepth-1];
  logic [RingLogDepth-1:0] ring_wptr_q, ring_rptr_q;
  logic [RingLogDepth:0] ring_count_q;

  logic [69:0] fifo_src_data;
  logic fifo_src_valid, fifo_src_ready;
  logic [69:0] fifo_dst_data;

  assign fifo_src_valid = (ring_count_q != '0);
  assign fifo_src_data = ring_mem[ring_rptr_q];
  wire ring_pop = fifo_src_valid && fifo_src_ready;

  g6lc_net_async_fifo #(
    .Width(70), .LogDepth(LogDepth), .SyncStages(2)
  ) i_fifo (
    .src_clk_i(xgmii_clk_i), .src_rst_ni(xgmii_rst_ni),
    .src_data_i(fifo_src_data), .src_valid_i(fifo_src_valid), .src_ready_o(fifo_src_ready),
    .dst_clk_i(sys_clk_i), .dst_rst_ni(sys_rst_ni),
    .dst_data_o(fifo_dst_data), .dst_valid_o(m_valid_o),
    .dst_ready_i(m_ready_i), .dst_level_o(level_o), .src_level_o()
  );

  assign m_data_o = fifo_dst_data[63:0];
  assign m_len_o  = fifo_dst_data[67:64];
  assign m_sof_o  = fifo_dst_data[68];
  assign m_eof_o  = fifo_dst_data[69];

  task automatic append_frame_byte(
    input  logic [7:0]  bytev,
    inout  logic [63:0] asm_data,
    inout  logic [3:0]  asm_count,
    inout  logic        asm_sof,
    inout  logic [1:0]  prod_count,
    inout  logic [69:0] prod0,
    inout  logic [69:0] prod1
  );
    begin
      if (asm_count == 4'd8) begin
        if (prod_count == 2'd0) prod0 = {1'b0, asm_sof, 4'd8, asm_data};
        else                    prod1 = {1'b0, asm_sof, 4'd8, asm_data};
        prod_count = prod_count + 2'd1;
        asm_count = 4'd0;
        asm_sof = 1'b0;
        asm_data = 64'h0;
      end
      asm_data[asm_count*8 +: 8] = bytev;
      asm_count = asm_count + 4'd1;
    end
  endtask

  task automatic flush_frame_eof(
    inout  logic [63:0] asm_data,
    inout  logic [3:0]  asm_count,
    inout  logic        asm_sof,
    inout  logic [1:0]  prod_count,
    inout  logic [69:0] prod0,
    inout  logic [69:0] prod1
  );
    begin
      if (asm_count != 4'd0) begin
        if (prod_count == 2'd0) prod0 = {1'b1, asm_sof, asm_count, asm_data};
        else                    prod1 = {1'b1, asm_sof, asm_count, asm_data};
        prod_count = prod_count + 2'd1;
      end
      asm_count = 4'd0;
      asm_sof = 1'b0;
      asm_data = 64'h0;
    end
  endtask

  logic in_frame_q;
  logic [63:0] asm_data_q;
  logic [3:0] asm_count_q;
  logic asm_sof_q;
  logic overflow_q, protocol_error_q;

  logic in_frame_v;
  logic [63:0] asm_data_v;
  logic [3:0] asm_count_v;
  logic asm_sof_v;
  logic [1:0] prod_count_v;
  logic [69:0] prod0_v, prod1_v;
  logic proto_set_v;

  // Stage 0 (purely input-dependent pre-decode + 3-level f3 transducer registered on xgmii_clk_i: <13 FO4!)
  wire [7:0] ls_in, lt_in, le_in, li_in, lo_in;
  for (genvar gl = 0; gl < 8; gl++) begin : gen_xgmii_in_dec
    wire [7:0] bv = xgmii_rxd_i[gl*8 +: 8];
    wire       rc = xgmii_rxc_i[gl];
    assign ls_in[gl] = rc && (bv == XGMII_START);
    assign lt_in[gl] = rc && (bv == XGMII_TERM);
    assign le_in[gl] = rc && (bv == XGMII_ERROR);
    assign li_in[gl] = rc && (bv == XGMII_IDLE);
    assign lo_in[gl] = rc && (bv != XGMII_START) && (bv != XGMII_TERM) && (bv != XGMII_ERROR) && (bv != XGMII_IDLE);
  end
  wire [7:0] f0_0 = ls_in;
  wire [7:0] f0_1 = ~lt_in;
  wire [7:0] f1_0, f1_1, f2_0, f2_1, f3_0_in, f3_1_in;
  for (genvar gl = 0; gl < 8; gl++) begin : gen_f1
    if (gl == 0) begin : g0 assign f1_0[0] = f0_0[0]; assign f1_1[0] = f0_1[0]; end
    else begin : gn
      assign f1_0[gl] = f0_0[gl-1] ? f0_1[gl] : f0_0[gl];
      assign f1_1[gl] = f0_1[gl-1] ? f0_1[gl] : f0_0[gl];
    end
  end
  for (genvar gl = 0; gl < 8; gl++) begin : gen_f2
    if (gl < 2) begin : g0 assign f2_0[gl] = f1_0[gl]; assign f2_1[gl] = f1_1[gl]; end
    else begin : gn
      assign f2_0[gl] = f1_0[gl-2] ? f1_1[gl] : f1_0[gl];
      assign f2_1[gl] = f1_1[gl-2] ? f1_1[gl] : f1_0[gl];
    end
  end
  for (genvar gl = 0; gl < 8; gl++) begin : gen_f3
    if (gl < 4) begin : g0 assign f3_0_in[gl] = f2_0[gl]; assign f3_1_in[gl] = f2_1[gl]; end
    else begin : gn
      assign f3_0_in[gl] = f2_0[gl-4] ? f2_1[gl] : f2_0[gl];
      assign f3_1_in[gl] = f2_1[gl-4] ? f2_1[gl] : f2_0[gl];
    end
  end

  logic [63:0] rxd_in_q;
  logic [7:0]  rxc_in_q, lane_is_start, lane_is_term, lane_is_err, lane_is_idle, lane_is_other_ctl, f3_0, f3_1;
  always_ff @(posedge xgmii_clk_i or negedge xgmii_rst_ni) begin : p_s0_cls_ff
    if (!xgmii_rst_ni) begin
      rxc_in_q          <= 8'hFF;
      lane_is_start     <= 8'h00;
      lane_is_term      <= 8'h00;
      lane_is_err       <= 8'h00;
      lane_is_idle      <= 8'hFF;
      lane_is_other_ctl <= 8'h00;
      f3_0              <= 8'h00;
      f3_1              <= 8'hFF;
    end else begin
      rxc_in_q          <= xgmii_rxc_i;
      lane_is_start     <= ls_in;
      lane_is_term      <= lt_in;
      lane_is_err       <= le_in;
      lane_is_idle      <= li_in;
      lane_is_other_ctl <= lo_in;
      f3_0              <= f3_0_in;
      f3_1              <= f3_1_in;
    end
  end
  for (genvar gl = 0; gl < 8; gl++) begin : gen_xgmii_in_d
    always_ff @(posedge xgmii_clk_i or negedge xgmii_rst_ni) begin : p_d_ff
      if (!xgmii_rst_ni) rxd_in_q[gl*8 +: 8] <= XGMII_IDLE;
      else               rxd_in_q[gl*8 +: 8] <= xgmii_rxd_i[gl*8 +: 8];
    end
  end

  wire [8:0] inf_st;
  logic [1:0] inf_q_buf;
  assign inf_q_buf[0] = in_frame_q;
  assign inf_q_buf[1] = in_frame_q;
  assign inf_st[0] = inf_q_buf[0];
  for (genvar gl = 0; gl < 8; gl++) begin : gen_inf_st
    assign inf_st[gl+1] = inf_q_buf[gl / 4] ? f3_1[gl] : f3_0[gl];
  end

  // Step 2: per-lane events directly from (inf_st[gl], lane_is_*) + 2-level fanout buffers!
  wire [7:0] start_ok_l, term_ok_l, do_app_l, clr_l, proto_l;
  logic [7:0][7:0] app_byte_l;
  for (genvar gl = 0; gl < 8; gl++) begin : gen_lane_ev
    wire inf_g = inf_st[gl];
    assign start_ok_l[gl] = lane_is_start[gl] & ~inf_g;
    assign term_ok_l[gl]  = lane_is_term[gl]  &  inf_g;
    assign clr_l[gl]      = start_ok_l[gl] | term_ok_l[gl];
    wire in_data_or_err   = inf_g & ~lane_is_start[gl] & ~lane_is_term[gl] & ~lane_is_idle[gl];
    assign do_app_l[gl]   = start_ok_l[gl] | in_data_or_err;
    assign app_byte_l[gl] = start_ok_l[gl] ? 8'h55 :
                            ((lane_is_err[gl] | lane_is_other_ctl[gl]) ? 8'h00 : rxd_in_q[gl*8 +: 8]);
    assign proto_l[gl]    = (lane_is_start[gl] & (((gl != 0) && (gl != 4)) | inf_g)) |
                            (lane_is_term[gl]  & ~inf_g) |
                            lane_is_err[gl] |
                            (lane_is_idle[gl]  &  inf_g) |
                            lane_is_other_ctl[gl] |
                            (~rxc_in_q[gl]     & ~inf_g);
  end
  assign proto_set_v = |proto_l;

  // <=4-load fanout copies of do_app_l, clr_l, start_ok_l, asm_count_q across boundaries 1..8!
  logic [3:0][7:0] dapp_c, clr_c, sok_c;
  logic [2:0][3:0] acnt_c;
  for (genvar gc = 0; gc < 4; gc++) begin : gen_ev_buf
    assign dapp_c[gc] = do_app_l;
    assign clr_c[gc]  = clr_l;
    assign sok_c[gc]  = start_ok_l;
  end
  for (genvar gc = 0; gc < 3; gc++) begin : gen_ac_buf
    assign acnt_c[gc] = asm_count_q;
  end

  // Step 3+4: per-boundary genvar scope (avoids 2D packed cnt_st/data_st vector merging!) + byte-buffered emit0_oh/emit1_oh!
  wire [7:0] do_eof_l, full_before_app_l;
  wire [7:0] emit_l;
  logic [7:0][69:0] emit_pay_l;

  for (genvar gl = 0; gl <= 8; gl++) begin : gen_bnd
    logic [3:0] cnt_b;
    logic       sof_b;
    if (gl == 0) begin : gen_b0
      assign cnt_b = acnt_c[0];
      assign sof_b = asm_sof_q;
    end else begin : gen_bn
      localparam integer CI = (gl - 1) / 3;
      wire [7:0] cl_v = clr_c[CI];
      wire [7:0] da_v = dapp_c[CI];
      wire [7:0] so_v = sok_c[CI];
      wire any_clr = |cl_v[gl-1:0];
      wire [gl-1:0] last_clr_oh;
      wire [gl-1:0][3:0] clr_cnt_k;
      for (genvar k = 0; k < gl; k++) begin : gen_k
        if (k == gl - 1) begin : gk_top assign last_clr_oh[k] = cl_v[k]; end
        else             begin : gk_lo  assign last_clr_oh[k] = cl_v[k] & ~(|cl_v[gl-1:k+1]); end
        wire [7:0] tail_bits;
        for (genvar m = 0; m < 8; m++) begin : gen_tm
          if (m == 0)            begin : gm0 assign tail_bits[0] = so_v[k]; end
          else if ((k + m) < gl) begin : gmn assign tail_bits[m] = da_v[k + m]; end
          else                   begin : gmp assign tail_bits[m] = 1'b0; end
        end
        wire [1:0] p0 = {1'b0, tail_bits[0]} + {1'b0, tail_bits[1]};
        wire [1:0] p1 = {1'b0, tail_bits[2]} + {1'b0, tail_bits[3]};
        wire [1:0] p2 = {1'b0, tail_bits[4]} + {1'b0, tail_bits[5]};
        wire [1:0] p3 = {1'b0, tail_bits[6]} + {1'b0, tail_bits[7]};
        wire [2:0] pa = {1'b0, p0} + {1'b0, p1};
        wire [2:0] pb = {1'b0, p2} + {1'b0, p3};
        assign clr_cnt_k[k] = {1'b0, pa} + {1'b0, pb};
      end
      wire [3:0] clr_cnt_sel;
      for (genvar cb = 0; cb < 4; cb++) begin : gen_ccb
        wire [gl-1:0] col;
        for (genvar k = 0; k < gl; k++) begin : gk assign col[k] = last_clr_oh[k] & clr_cnt_k[k][cb]; end
        assign clr_cnt_sel[cb] = |col;
      end
      wire clr_sof_sel = |(last_clr_oh & so_v[gl-1:0]);

      wire [7:0] nc_bits;
      for (genvar m = 0; m < 8; m++) begin : gen_ncm
        if (m < gl) begin : gin assign nc_bits[m] = da_v[m]; end
        else        begin : gpd assign nc_bits[m] = 1'b0; end
      end
      wire [1:0] q0 = {1'b0, nc_bits[0]} + {1'b0, nc_bits[1]};
      wire [1:0] q1 = {1'b0, nc_bits[2]} + {1'b0, nc_bits[3]};
      wire [1:0] q2 = {1'b0, nc_bits[4]} + {1'b0, nc_bits[5]};
      wire [1:0] q3 = {1'b0, nc_bits[6]} + {1'b0, nc_bits[7]};
      wire [2:0] qa = {1'b0, q0} + {1'b0, q1};
      wire [2:0] qb = {1'b0, q2} + {1'b0, q3};
      wire [3:0] nc_pop = {1'b0, qa} + {1'b0, qb};
      wire [4:0] nc_sum = {1'b0, acnt_c[CI]} + {1'b0, nc_pop};
      wire       nc_gt8 = (nc_sum > 5'd8);
      wire [4:0] nc_sub = nc_sum - 5'd8;
      assign cnt_b = any_clr ? clr_cnt_sel : (nc_gt8 ? nc_sub[3:0] : nc_sum[3:0]);
      assign sof_b = any_clr ? clr_sof_sel : (~nc_gt8 & asm_sof_q);
    end

    if (gl < 8) begin : gen_lane_use
      assign do_eof_l[gl]          = term_ok_l[gl] & (cnt_b != 4'd0);
      assign full_before_app_l[gl] = do_app_l[gl] & ~start_ok_l[gl] & (cnt_b == 4'd8);
    end else begin : gen_final_cnt
      // Register Stage-1 count/sof right here to avoid any top-level vector hop!
      assign asm_count_v = cnt_b;
      assign asm_sof_v   = sof_b;
    end
  end
  assign in_frame_v = inf_st[8];

  wire [7:0] wipe_before_l, wipe_after_l;
  wire [7:0][2:0] write_jb_l;
  for (genvar gl = 0; gl < 8; gl++) begin : gen_wpos
    assign wipe_before_l[gl] = start_ok_l[gl] | full_before_app_l[gl];
    assign wipe_after_l[gl]  = term_ok_l[gl];
    assign write_jb_l[gl]    = wipe_before_l[gl] ? 3'd0 : gen_bnd[gl].cnt_b[2:0];
  end

  for (genvar gl = 0; gl <= 8; gl++) begin : gen_data_bnd
    wire [63:0] d_b;
    if (gl == 0) begin : gen_d0
      assign d_b = asm_data_q;
    end else begin : gen_dn
      wire any_wipe = (|wipe_before_l[gl-1:0]) | (|wipe_after_l[gl-1:0]);
      for (genvar jb = 0; jb < 8; jb++) begin : gen_jb
        wire [gl-1:0] wr_surv_k;
        for (genvar k = 0; k < gl; k++) begin : gen_k
          wire wr_here  = do_app_l[k] & (write_jb_l[k] == 3'(jb));
          wire later_wb = (k == gl - 1) ? 1'b0 : (|wipe_before_l[gl-1:k+1]);
          wire later_wa = |wipe_after_l[gl-1:k];
          assign wr_surv_k[k] = wr_here & ~later_wb & ~later_wa;
        end
        wire [7:0] new_byte;
        for (genvar bb = 0; bb < 8; bb++) begin : gen_bb
          wire [gl-1:0] bcol;
          for (genvar k = 0; k < gl; k++) begin : gk assign bcol[k] = wr_surv_k[k] & app_byte_l[k][bb]; end
          assign new_byte[bb] = |bcol;
        end
        wire keep_old = ~any_wipe & ~(|wr_surv_k);
        assign d_b[jb*8 +: 8] = keep_old ? asm_data_q[jb*8 +: 8] : new_byte;
      end
    end
    if (gl < 8) begin : gen_epay
      assign emit_l[gl]     = full_before_app_l[gl] | do_eof_l[gl];
      assign emit_pay_l[gl] = do_eof_l[gl] ? {1'b1, gen_bnd[gl].sof_b, gen_bnd[gl].cnt_b, d_b}
                                           : {1'b0, gen_bnd[gl].sof_b, 4'd8,              d_b};
    end else begin : gen_fdat
      for (genvar jb = 0; jb < 8; jb++) begin : gen_ad_ff
        always_ff @(posedge xgmii_clk_i or negedge xgmii_rst_ni) begin : p_adb
          if (!xgmii_rst_ni) asm_data_q[jb*8 +: 8] <= 8'h00;
          else               asm_data_q[jb*8 +: 8] <= d_b[jb*8 +: 8];
        end
      end
      assign asm_data_v = d_b;
    end
  end

  // Pipeline stage between XGMII byte assembler and ring_mem enqueue (zero backpressure protocol; <16 FO4!)
  logic [7:0]       emit_l_q;
  logic [7:0][69:0] emit_pay_q;
  always_ff @(posedge xgmii_clk_i or negedge xgmii_rst_ni) begin : p_emit_s2_v
    if (!xgmii_rst_ni) emit_l_q <= '0;
    else               emit_l_q <= emit_l;
  end
  for (genvar gl = 0; gl < 8; gl++) begin : gen_emit_s2_p
    always_ff @(posedge xgmii_clk_i or negedge xgmii_rst_ni) begin : p_ep_ff
      if (!xgmii_rst_ni) emit_pay_q[gl] <= '0;
      else               emit_pay_q[gl] <= emit_pay_l[gl];
    end
  end

  wire [7:0] emit0_oh, emit1_oh;
  for (genvar gl = 0; gl < 8; gl++) begin : gen_emit_oh
    if (gl == 0) begin : gen_0
      assign emit0_oh[0] = emit_l_q[0];
      assign emit1_oh[0] = 1'b0;
    end else begin : gen_n
      assign emit0_oh[gl] = emit_l_q[gl] & ~(|emit_l_q[gl-1:0]);
      wire [gl-1:0] one_prev;
      for (genvar q = 0; q < gl; q++) begin : gen_q
        assign one_prev[q] = (emit_l_q[gl-1:0] == (gl'(1) << q));
      end
      assign emit1_oh[gl] = emit_l_q[gl] & (|one_prev);
    end
  end
  assign prod_count_v = (|emit1_oh) ? 2'd2 : ((|emit0_oh) ? 2'd1 : 2'd0);
  for (genvar bg = 0; bg < 9; bg++) begin : gen_prod_bg
    localparam integer LO = bg * 8;
    localparam integer HI = ((LO + 7) < 70) ? (LO + 7) : 69;
    logic [7:0] e0_g, e1_g;
    assign e0_g = emit0_oh;
    assign e1_g = emit1_oh;
    for (genvar b = LO; b <= HI; b++) begin : gen_b
      wire [7:0] c0, c1;
      for (genvar gl = 0; gl < 8; gl++) begin : gen_g
        assign c0[gl] = e0_g[gl] & emit_pay_q[gl][b];
        assign c1[gl] = e1_g[gl] & emit_pay_q[gl][b];
      end
      assign prod0_v[b] = |c0;
      assign prod1_v[b] = |c1;
    end
  end

  logic [RingLogDepth:0] ring_space_v;
  logic [1:0] ring_write_count_v;
  logic overflow_set_v;

  always_comb begin
    ring_space_v = (RingLogDepth+1)'(RingDepth) - ring_count_q + {{RingLogDepth{1'b0}}, ring_pop};
    if (ring_space_v == '0) begin
      ring_write_count_v = 2'd0;
    end else if (ring_space_v == {{RingLogDepth{1'b0}}, 1'b1}) begin
      ring_write_count_v = (prod_count_v == 2'd0) ? 2'd0 : 2'd1;
    end else begin
      ring_write_count_v = prod_count_v;
    end
    overflow_set_v = (32'(prod_count_v) > 32'(ring_space_v));
  end

  assign overflow_o = overflow_q;
  assign protocol_error_o = protocol_error_q;

  function automatic logic [RingLogDepth-1:0] ring_ptr_add(input logic [RingLogDepth-1:0] ptr, input integer value);
    return ptr + RingLogDepth'(value);
  endfunction

  // Buffered ring_write_count_v + split ring pointers!
  logic [3:0][1:0] rwc_grp;
  for (genvar rg = 0; rg < 4; rg++) begin : gen_rwc_g
    assign rwc_grp[rg] = ring_write_count_v;
  end
  wire [RingLogDepth-1:0] wptr_p1 = ring_wptr_q + RingLogDepth'(1);
  for (genvar ri = 0; ri < RingDepth; ri++) begin : gen_ring_mem_ff
    wire wr0 = (rwc_grp[ri / 8] != 2'd0) && (ring_wptr_q == RingLogDepth'(ri));
    wire wr1 = (rwc_grp[ri / 8] == 2'd2) && (wptr_p1     == RingLogDepth'(ri));
    for (genvar bg = 0; bg < 9; bg++) begin : gen_rb
      localparam integer LO = bg * 8;
      localparam integer HI = ((LO + 7) < 70) ? (LO + 7) : 69;
      logic w0_b, w1_b;
      assign w0_b = wr0;
      assign w1_b = wr1;
      always_ff @(posedge xgmii_clk_i) begin : p_rm_ff
        if (w0_b)      ring_mem[ri][HI:LO] <= prod0_v[HI:LO];
        else if (w1_b) ring_mem[ri][HI:LO] <= prod1_v[HI:LO];
      end
    end
  end
  always_ff @(posedge xgmii_clk_i or negedge xgmii_rst_ni) begin : p_rwptr_ff
    if (!xgmii_rst_ni) begin
      ring_wptr_q <= '0;
      ring_rptr_q <= '0;
    end else begin
      ring_wptr_q <= ring_wptr_q + RingLogDepth'(rwc_grp[2]);
      if (ring_pop) ring_rptr_q <= ring_rptr_q + RingLogDepth'(1);
    end
  end
  wire [RingLogDepth:0] rc_base = ring_pop ? (ring_count_q - {{RingLogDepth{1'b0}}, 1'b1}) : ring_count_q;
  always_ff @(posedge xgmii_clk_i or negedge xgmii_rst_ni) begin : p_rcnt_ff
    if (!xgmii_rst_ni) ring_count_q <= '0;
    else               ring_count_q <= rc_base + (RingLogDepth+1)'(rwc_grp[3]);
  end
  always_ff @(posedge xgmii_clk_i or negedge xgmii_rst_ni) begin : p_asm_inf_ff
    if (!xgmii_rst_ni) begin in_frame_q <= 1'b0; asm_count_q <= '0; asm_sof_q <= 1'b0; end
    else               begin in_frame_q <= in_frame_v; asm_count_q <= asm_count_v; asm_sof_q <= asm_sof_v; end
  end
  always_ff @(posedge xgmii_clk_i or negedge xgmii_rst_ni) begin : p_asm_err_ff
    if (!xgmii_rst_ni) begin
      overflow_q       <= 1'b0;
      protocol_error_q <= 1'b0;
    end else begin
      if (overflow_set_v) overflow_q       <= 1'b1;
      if (proto_set_v)    protocol_error_q <= 1'b1;
    end
  end

endmodule

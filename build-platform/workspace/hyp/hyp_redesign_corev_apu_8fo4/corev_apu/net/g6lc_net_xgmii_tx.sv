// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// 2-stage Plan -> Emit parallel dual-column XGMII transmit adapter
// (ALGORITHMS-EXPERTS H-RL1 / A118 / A120):
//   - IEEE 802.3 Invariant 1: any col0 EOF forces c0_gap >= 6 (col1 in GAP),
//     so both columns share one parallel 4-entry (ifg_lut, dic_lut) off dic_q.
//   - IEEE 802.3 Invariant 2: col1 only reads eof_win/pack_count_q when c0_cons
//     is 0 (col0 was GAP->0) or 4 (col0 was DATA4/START4), never 1/2/3 (which
//     always force c0_gap >= 6 -> GAP). Thus col1's active-continuation (offset
//     +4) and start (offset +0) candidates compute in 100% parallel with col0
//     off registered flops, joined by a single shallow late select.
//   - Stage 1 (Emit) reads pack_data_mem off registered pointers into registered
//     xgmii_txd_q / xgmii_txc_q (16B pack headroom).

module g6lc_net_xgmii_tx #(
  parameter integer LogDepth = 7,
  parameter integer WatermarkBeats = 2
) (
  input  logic        sys_clk_i,
  input  logic        sys_rst_ni,
  input  logic        s_valid_i,
  output logic        s_ready_o,
  input  logic [63:0] s_data_i,
  input  logic [3:0]  s_len_i,
  input  logic        s_sof_i,
  input  logic        s_eof_i,

  input  logic        xgmii_clk_i,
  input  logic        xgmii_rst_ni,
  output logic [63:0] xgmii_txd_o,
  output logic [7:0]  xgmii_txc_o,
  output logic        underflow_o,
  output logic        protocol_error_o,
  output logic [LogDepth:0] level_o
);

  localparam logic [7:0] XGMII_IDLE  = 8'h07;
  localparam logic [7:0] XGMII_START = 8'hfb;
  localparam logic [7:0] XGMII_TERM  = 8'hfd;
  localparam logic [7:0] XGMII_ERROR = 8'hfe;

  localparam logic [3:0] M_IDLE     = 4'd0;
  localparam logic [3:0] M_TERM0    = 4'd1;
  localparam logic [3:0] M_DATA4    = 4'd2;
  localparam logic [3:0] M_EOF0     = 4'd3;
  localparam logic [3:0] M_EOF1     = 4'd4;
  localparam logic [3:0] M_EOF2     = 4'd5;
  localparam logic [3:0] M_ERR0     = 4'd6;
  localparam logic [3:0] M_ERR1     = 4'd7;
  localparam logic [3:0] M_ERR2     = 4'd8;
  localparam logic [3:0] M_ERR3     = 4'd9;
  localparam logic [3:0] M_START4   = 4'd10;
  localparam logic [3:0] M_ST_EOF0  = 4'd11;
  localparam logic [3:0] M_ST_EOF1  = 4'd12;
  localparam logic [3:0] M_ST_EOF2  = 4'd13;

  logic [69:0] fifo_dst_data;
  logic fifo_dst_valid, fifo_dst_ready;

  g6lc_net_async_fifo #(
    .Width(70), .LogDepth(LogDepth), .SyncStages(2)
  ) i_fifo (
    .src_clk_i(sys_clk_i), .src_rst_ni(sys_rst_ni),
    .src_data_i({s_eof_i, s_sof_i, s_len_i, s_data_i}),
    .src_valid_i(s_valid_i), .src_ready_o(s_ready_o),
    .dst_clk_i(xgmii_clk_i), .dst_rst_ni(xgmii_rst_ni),
    .dst_data_o(fifo_dst_data), .dst_valid_o(fifo_dst_valid),
    .dst_ready_i(fifo_dst_ready), .dst_level_o(level_o), .src_level_o()
  );

  wire [63:0] beat_data = fifo_dst_data[63:0];
  wire [3:0]  beat_len  = fifo_dst_data[67:64];
  wire        beat_sof  = fifo_dst_data[68];
  wire        beat_eof  = fifo_dst_data[69];
  wire        fifo_pop  = fifo_dst_valid && fifo_dst_ready;

  localparam integer PackDepth = 32;
  localparam integer StartWatermarkBytes = WatermarkBeats * 8;
  logic [7:0] pack_data_mem [0:PackDepth-1];
  logic pack_eof_mem [0:PackDepth-1];
  logic [4:0] pack_wr_ptr_q, pack_rd_ptr_q;
  logic [5:0] pack_count_q;

  logic tx_active_q, term_pending_q;
  logic [1:0] frame_mod_q, dic_q;
  logic [3:0] gap_left_q;
  logic underflow_q, protocol_error_q, in_frame_q;

  assign fifo_dst_ready = (pack_count_q <= 6'(PackDepth-16));
  assign underflow_o = underflow_q;
  assign protocol_error_o = protocol_error_q;

  // ---- Shared parallel 4-entry DIC LUT off registered dic_q ----
  wire [3:0] ifg_lut [0:3];
  wire [1:0] dic_lut [0:3];
  assign ifg_lut[0] = 4'd12;
  assign ifg_lut[1] = (dic_q == 2'd3) ? 4'd15 : 4'd11;
  assign ifg_lut[2] = (dic_q >= 2'd2) ? 4'd14 : 4'd10;
  assign ifg_lut[3] = (dic_q == 2'd0) ? 4'd9  : 4'd13;

  assign dic_lut[0] = dic_q;
  assign dic_lut[1] = (dic_q == 2'd3) ? 2'd0 : (dic_q + 2'd1);
  assign dic_lut[2] = (dic_q >= 2'd2) ? (dic_q - 2'd2) : (dic_q + 2'd2);
  assign dic_lut[3] = (dic_q == 2'd0) ? 2'd3 : (dic_q - 2'd1);

  // ---- Stage 0 (Plan): 8-bit parallel EOF window off low-fanout pointer copies ----
  logic [4:0] rd_ptr_lo, rd_ptr_hi;
  assign rd_ptr_lo = pack_rd_ptr_q;
  assign rd_ptr_hi = pack_rd_ptr_q;
  wire [7:0] eof_win = {
    pack_eof_mem[rd_ptr_hi + 5'd7], pack_eof_mem[rd_ptr_hi + 5'd6],
    pack_eof_mem[rd_ptr_hi + 5'd5], pack_eof_mem[rd_ptr_hi + 5'd4],
    pack_eof_mem[rd_ptr_lo + 5'd3], pack_eof_mem[rd_ptr_lo + 5'd2],
    pack_eof_mem[rd_ptr_lo + 5'd1], pack_eof_mem[rd_ptr_lo]
  };

  // Helper: availability mask from 3-bit avail (0..4)
  wire [2:0] avail0 = (pack_count_q >= 6'd4) ? 3'd4 : pack_count_q[2:0];
  wire [3:0] amask0 = (avail0 == 3'd4) ? 4'b1111 :
                      (avail0 == 3'd3) ? 4'b0111 :
                      (avail0 == 3'd2) ? 4'b0011 :
                      (avail0 == 3'd1) ? 4'b0001 : 4'b0000;
  wire       wm_ok0 = (pack_count_q >= 6'(StartWatermarkBytes));

  // Column 0 + Start-at-0 parallel EOF decode (shared by col0 and col1-start!)
  wire [3:0] e0_act_v   = eof_win[3:0] & amask0;
  wire       e0_act_hit = |e0_act_v;
  wire [1:0] e0_act_pos = e0_act_v[0] ? 2'd0 : e0_act_v[1] ? 2'd1 : e0_act_v[2] ? 2'd2 : 2'd3;
  wire [1:0] c0_act_em  = frame_mod_q + (e0_act_pos + 2'd1);

  wire [3:0] e0_st_v    = eof_win[3:0];
  wire       e0_st_hit  = |e0_st_v;
  wire [1:0] e0_st_pos  = e0_st_v[0] ? 2'd0 : e0_st_v[1] ? 2'd1 : e0_st_v[2] ? 2'd2 : 2'd3;
  wire [1:0] c0_st_em   = e0_st_pos + 2'd1;

  // Precomputed Start-at-0 outcome (reused verbatim if col0 ends GAP and col1 starts!)
  wire [3:0] st0_mode = !e0_st_hit      ? M_START4  :
                        (e0_st_pos==2'd0) ? M_ST_EOF0 :
                        (e0_st_pos==2'd1) ? M_ST_EOF1 :
                        (e0_st_pos==2'd2) ? M_ST_EOF2 : M_START4;
  wire       st0_act  = !e0_st_hit;
  wire       st0_term = e0_st_hit && (e0_st_pos == 2'd3);
  wire [1:0] st0_mod  = e0_st_hit ? c0_st_em : 2'd0;
  wire [1:0] st0_dic  = e0_st_hit ? dic_lut[c0_st_em] : dic_q;
  wire [3:0] st0_gap  = e0_st_hit ? (ifg_lut[c0_st_em] - {2'b00, (2'd3 - e0_st_pos)}) : 4'd0;
  wire [2:0] st0_cons = e0_st_hit ? ({1'b0, e0_st_pos} + 3'd1) : 3'd4;

  // Flat parallel Column-0 planner (eliminates 5-level nested if/else-if/case -> <15 FO4!)
  wire c0_b_eof = tx_active_q &&  e0_act_hit;
  wire c0_b_udf = tx_active_q && !e0_act_hit && (avail0 < 3'd4);
  wire c0_b_dat = tx_active_q && !e0_act_hit && (avail0 >= 3'd4);
  wire c0_b_gap = !tx_active_q && (gap_left_q != 4'd0);
  wire c0_b_st0 = !tx_active_q && (gap_left_q == 4'd0) && wm_ok0;
  wire c0_b_idl = !tx_active_q && (gap_left_q == 4'd0) && !wm_ok0;

  wire [3:0] c0_eof_mode = (e0_act_pos == 2'd0) ? M_EOF0 :
                           (e0_act_pos == 2'd1) ? M_EOF1 :
                           (e0_act_pos == 2'd2) ? M_EOF2 : M_DATA4;
  wire [3:0] c0_udf_mode = (avail0 == 3'd0) ? M_ERR0 :
                           (avail0 == 3'd1) ? M_ERR1 :
                           (avail0 == 3'd2) ? M_ERR2 : M_ERR3;
  wire [3:0] c0_udf_gap  = 4'd9 + {2'b00, avail0[1:0]};
  wire [3:0] c0_eof_gap  = ifg_lut[c0_act_em] - {2'b00, (2'd3 - e0_act_pos)};
  wire [3:0] c0_dec_gap  = (gap_left_q > 4'd4) ? (gap_left_q - 4'd4) : 4'd0;

  wire [3:0] c0_mode = ({4{c0_b_eof}} & c0_eof_mode) |
                       ({4{c0_b_udf}} & c0_udf_mode) |
                       ({4{c0_b_dat}} & M_DATA4)     |
                       ({4{c0_b_gap}} & (term_pending_q ? M_TERM0 : M_IDLE)) |
                       ({4{c0_b_st0}} & st0_mode);
  wire c0_active = c0_b_dat || (c0_b_st0 && st0_act);
  wire c0_term   = (c0_b_eof && (e0_act_pos == 2'd3)) ||
                   (c0_b_udf && (avail0 == 3'd3))     ||
                   (c0_b_dat && term_pending_q)       |
                   (c0_b_st0 && st0_term)             |
                   (c0_b_idl && term_pending_q);
  wire [1:0] c0_mod = ({2{c0_b_eof}} & c0_act_em) |
                      ({2{c0_b_udf}} & (frame_mod_q + avail0[1:0])) |
                      ({2{c0_b_dat | c0_b_gap | c0_b_idl}} & frame_mod_q) |
                      ({2{c0_b_st0}} & st0_mod);
  wire [1:0] c0_dic = c0_b_eof ? dic_lut[c0_act_em] :
                      c0_b_st0 ? st0_dic            : dic_q;
  wire [3:0] c0_gap = ({4{c0_b_eof}} & c0_eof_gap) |
                      ({4{c0_b_udf}} & c0_udf_gap) |
                      ({4{c0_b_dat}} & gap_left_q) |
                      ({4{c0_b_gap}} & c0_dec_gap) |
                      ({4{c0_b_st0}} & st0_gap);
  wire [2:0] c0_cons= ({3{c0_b_eof}} & ({1'b0, e0_act_pos} + 3'd1)) |
                      ({3{c0_b_udf}} & avail0) |
                      ({3{c0_b_dat}} & 3'd4)   |
                      ({3{c0_b_st0}} & st0_cons);
  wire c0_udf = c0_b_udf;

  // ---- Speculative Column-1 Active Continuation (flat parallel AND-OR!) ----
  wire [5:0] cnt_m4  = pack_count_q - 6'd4;
  wire [2:0] avail1p = (pack_count_q >= 6'd8) ? 3'd4 :
                       (pack_count_q >= 6'd4) ? cnt_m4[2:0] : 3'd0;
  wire [3:0] amask1p = (avail1p == 3'd4) ? 4'b1111 :
                       (avail1p == 3'd3) ? 4'b0111 :
                       (avail1p == 3'd2) ? 4'b0011 :
                       (avail1p == 3'd1) ? 4'b0001 : 4'b0000;
  wire [3:0] e1_v    = eof_win[7:4] & amask1p;
  wire       e1_hit  = |e1_v;
  wire [1:0] e1_pos  = e1_v[0] ? 2'd0 : e1_v[1] ? 2'd1 : e1_v[2] ? 2'd2 : 2'd3;
  wire [1:0] c1_bmod = tx_active_q ? frame_mod_q : 2'd0;
  wire [1:0] c1_em   = c1_bmod + (e1_pos + 2'd1);

  wire a1_b_eof = e1_hit;
  wire a1_b_udf = !e1_hit && (avail1p < 3'd4);
  wire a1_b_dat = !e1_hit && (avail1p >= 3'd4);
  wire [3:0] a1_eof_mode = (e1_pos == 2'd0) ? M_EOF0 :
                           (e1_pos == 2'd1) ? M_EOF1 :
                           (e1_pos == 2'd2) ? M_EOF2 : M_DATA4;
  wire [3:0] a1_udf_mode = (avail1p == 3'd0) ? M_ERR0 :
                           (avail1p == 3'd1) ? M_ERR1 :
                           (avail1p == 3'd2) ? M_ERR2 : M_ERR3;
  wire [3:0] a1_mode   = ({4{a1_b_eof}} & a1_eof_mode) |
                         ({4{a1_b_udf}} & a1_udf_mode) |
                         ({4{a1_b_dat}} & M_DATA4);
  wire       a1_active = a1_b_dat;
  wire       a1_term   = (a1_b_eof && (e1_pos == 2'd3)) || (a1_b_udf && (avail1p == 3'd3));
  wire [1:0] a1_mod    = ({2{a1_b_eof}} & c1_em) |
                         ({2{a1_b_udf}} & (c1_bmod + avail1p[1:0])) |
                         ({2{a1_b_dat}} & c1_bmod);
  wire [1:0] a1_dic    = a1_b_eof ? dic_lut[c1_em] : dic_q;
  wire [3:0] a1_gap    = ({4{a1_b_eof}} & (ifg_lut[c1_em] - {2'b00, (2'd3 - e1_pos)})) |
                         ({4{a1_b_udf}} & (4'd9 + {2'b00, avail1p[1:0]}));
  wire [2:0] a1_cons   = ({3{a1_b_eof}} & ({1'b0, e1_pos} + 3'd1)) |
                         ({3{a1_b_udf}} & avail1p) |
                         ({3{a1_b_dat}} & 3'd4);
  wire       a1_udf    = a1_b_udf;

  // ---- Final shallow 3-way select for Column 1 (zero serial arithmetic!) ----
  wire c1_is_gap   = !c0_active && (c0_gap != 4'd0);
  wire c1_is_start = !c0_active && (c0_gap == 4'd0) && wm_ok0;

  wire [3:0] c1_mode   = c0_active   ? a1_mode   :
                         c1_is_gap   ? (c0_term ? M_TERM0 : M_IDLE) :
                         c1_is_start ? st0_mode  : M_IDLE;
  wire       c1_active = c0_active   ? a1_active :
                         c1_is_gap   ? 1'b0      :
                         c1_is_start ? st0_act   : 1'b0;
  wire       c1_term   = c0_active   ? a1_term   :
                         c1_is_gap   ? 1'b0      :
                         c1_is_start ? st0_term  : c0_term;
  wire [1:0] c1_mod    = c0_active   ? a1_mod    :
                         c1_is_gap   ? c0_mod    :
                         c1_is_start ? st0_mod   : c0_mod;
  wire [1:0] c1_dic    = c0_active   ? a1_dic    :
                         c1_is_gap   ? c0_dic    :
                         c1_is_start ? st0_dic   : c0_dic;
  wire [3:0] c1_gap    = c0_active   ? a1_gap    :
                         c1_is_gap   ? ((c0_gap > 4'd4) ? (c0_gap - 4'd4) : 4'd0) :
                         c1_is_start ? st0_gap   : 4'd0;
  wire [2:0] c1_cons   = c0_active   ? a1_cons   :
                         c1_is_start ? st0_cons  : 3'd0;
  wire       c1_udf    = c0_active   ? a1_udf    : 1'b0;

  // Since c0_cons and c1_cons are only both nonzero when c0_active (c0_cons == 4),
  // total_cons needs no general adder: {1'b0, c0_cons} + {1'b0, c1_cons} reduces
  // to (c0_active ? (4'd4 + {1'b0, a1_cons}) : (c1_is_start ? {1'b0, st0_cons} : {1'b0, c0_cons})).
  wire [3:0] total_cons = c0_active   ? (4'd4 + {1'b0, a1_cons}) :
                          c1_is_start ? {1'b0, st0_cons}         :
                                        {1'b0, c0_cons};

  // ---- Stage 1 (Emit): parallel data lookup + constant 4-lane muxes ----
  logic [3:0] s1_mode0_q, s1_mode1_q;
  logic [4:0] s1_rd0_q, s1_rd1_q;

  function automatic logic [35:0] fmt_col(
    input logic [3:0] mode,
    input logic [7:0] d0, input logic [7:0] d1,
    input logic [7:0] d2, input logic [7:0] d3
  );
    unique case (mode)
      M_TERM0:   fmt_col = {4'b1111, XGMII_IDLE, XGMII_IDLE, XGMII_IDLE, XGMII_TERM};
      M_DATA4:   fmt_col = {4'b0000, d3,         d2,         d1,         d0};
      M_EOF0:    fmt_col = {4'b1110, XGMII_IDLE, XGMII_IDLE, XGMII_TERM, d0};
      M_EOF1:    fmt_col = {4'b1100, XGMII_IDLE, XGMII_TERM, d1,         d0};
      M_EOF2:    fmt_col = {4'b1000, XGMII_TERM, d2,         d1,         d0};
      M_ERR0:    fmt_col = {4'b1111, XGMII_IDLE, XGMII_IDLE, XGMII_TERM, XGMII_ERROR};
      M_ERR1:    fmt_col = {4'b1110, XGMII_IDLE, XGMII_TERM, XGMII_ERROR,d0};
      M_ERR2:    fmt_col = {4'b1100, XGMII_TERM, XGMII_ERROR,d1,         d0};
      M_ERR3:    fmt_col = {4'b1000, XGMII_ERROR,d2,         d1,         d0};
      M_START4:  fmt_col = {4'b0001, d3,         d2,         d1,         XGMII_START};
      M_ST_EOF0: fmt_col = {4'b1111, XGMII_IDLE, XGMII_IDLE, XGMII_TERM, XGMII_START};
      M_ST_EOF1: fmt_col = {4'b1101, XGMII_IDLE, XGMII_TERM, d1,         XGMII_START};
      M_ST_EOF2: fmt_col = {4'b1001, XGMII_TERM, d2,         d1,         XGMII_START};
      default:   fmt_col = {4'b1111, XGMII_IDLE, XGMII_IDLE, XGMII_IDLE, XGMII_IDLE};
    endcase
  endfunction

  wire [35:0] emit0 = fmt_col(s1_mode0_q,
                              pack_data_mem[s1_rd0_q],        pack_data_mem[s1_rd0_q + 5'd1],
                              pack_data_mem[s1_rd0_q + 5'd2], pack_data_mem[s1_rd0_q + 5'd3]);
  wire [35:0] emit1 = fmt_col(s1_mode1_q,
                              pack_data_mem[s1_rd1_q],        pack_data_mem[s1_rd1_q + 5'd1],
                              pack_data_mem[s1_rd1_q + 5'd2], pack_data_mem[s1_rd1_q + 5'd3]);

  logic [63:0] xgmii_txd_q;
  logic [7:0]  xgmii_txc_q;
  assign xgmii_txd_o = xgmii_txd_q;
  assign xgmii_txc_o = xgmii_txc_q;

  always_ff @(posedge xgmii_clk_i or negedge xgmii_rst_ni) begin : p_pack_wr
    if (!xgmii_rst_ni) begin
      pack_wr_ptr_q <= '0;
      protocol_error_q <= 1'b0;
      in_frame_q <= 1'b0;
    end else if (fifo_pop) begin
      for (int lane = 0; lane < 8; lane++) begin
        if (lane < beat_len) begin
          pack_data_mem[pack_wr_ptr_q + 5'(lane)] <= beat_data[lane*8 +: 8];
          pack_eof_mem[pack_wr_ptr_q + 5'(lane)] <= beat_eof && (4'(lane) == (beat_len - 4'd1));
        end
      end
      pack_wr_ptr_q <= pack_wr_ptr_q + {1'b0, beat_len};
      if (beat_len == 0 || (!beat_eof && beat_len != 4'd8)) protocol_error_q <= 1'b1;
      if (beat_sof == in_frame_q) protocol_error_q <= 1'b1;
      if (beat_sof) in_frame_q <= 1'b1;
      if (beat_eof) in_frame_q <= 1'b0;
    end
  end

  always_ff @(posedge xgmii_clk_i or negedge xgmii_rst_ni) begin : p_plan_state
    if (!xgmii_rst_ni) begin
      pack_rd_ptr_q <= '0;
      pack_count_q <= '0;
      tx_active_q <= 1'b0;
      term_pending_q <= 1'b0;
      frame_mod_q <= '0;
      dic_q <= '0;
      gap_left_q <= '0;
      underflow_q <= 1'b0;
      s1_mode0_q <= M_IDLE;
      s1_mode1_q <= M_IDLE;
      s1_rd0_q <= '0;
      s1_rd1_q <= '0;
    end else begin
      pack_rd_ptr_q <= pack_rd_ptr_q + {1'b0, total_cons};
      pack_count_q <= pack_count_q + (fifo_pop ? {2'h0, beat_len} : 6'd0) - {2'h0, total_cons};
      tx_active_q <= c1_active;
      term_pending_q <= c1_term;
      frame_mod_q <= c1_mod;
      dic_q <= c1_dic;
      gap_left_q <= c1_gap;
      if (c0_udf || c1_udf) underflow_q <= 1'b1;
      s1_mode0_q <= c0_mode;
      s1_mode1_q <= c1_mode;
      s1_rd0_q <= pack_rd_ptr_q;
      s1_rd1_q <= c0_active ? (pack_rd_ptr_q + 5'd4) : pack_rd_ptr_q;
    end
  end

  always_ff @(posedge xgmii_clk_i or negedge xgmii_rst_ni) begin : p_emit_out
    if (!xgmii_rst_ni) begin
      xgmii_txd_q <= {8{XGMII_IDLE}};
      xgmii_txc_q <= 8'hff;
    end else begin
      xgmii_txd_q <= {emit1[31:0], emit0[31:0]};
      xgmii_txc_q <= {emit1[35:32], emit0[35:32]};
    end
  end

endmodule

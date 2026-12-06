// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// 2-stage Plan -> Emit lane-aware XGMII transmit adapter
// (ALGORITHMS-EXPERTS Part XII / A118 / A120):
//   - Exploits the IEEE 802.3 10GbE invariant that any EOF in column 0 forces
//     c0_gap >= 6 (putting column 1 in GAP), so column 1 can only experience an
//     EOF when column 0 did NOT modify dic_q. Thus both columns look up
//     (dic_ifg, dic_next) from a single parallel 4-entry LUT off registered dic_q.
//   - Parallel priority-encoded EOF/underflow detection collapses the 11-deep
//     if/else chains into flat mutually exclusive cases.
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

  // ---- Parallel 4-entry DIC LUT off registered dic_q (shared by col0 & col1!) ----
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

  // ---- Stage 0 (Plan): 8-bit parallel EOF window + flat column planners ----
  wire [7:0] eof_win = {
    pack_eof_mem[pack_rd_ptr_q + 5'd7], pack_eof_mem[pack_rd_ptr_q + 5'd6],
    pack_eof_mem[pack_rd_ptr_q + 5'd5], pack_eof_mem[pack_rd_ptr_q + 5'd4],
    pack_eof_mem[pack_rd_ptr_q + 5'd3], pack_eof_mem[pack_rd_ptr_q + 5'd2],
    pack_eof_mem[pack_rd_ptr_q + 5'd1], pack_eof_mem[pack_rd_ptr_q]
  };

  // Column 0 parallel mask & priority decode
  wire [2:0] avail0 = (pack_count_q >= 6'd4) ? 3'd4 : pack_count_q[2:0];
  wire [3:0] amask0 = (avail0 == 3'd4) ? 4'b1111 :
                      (avail0 == 3'd3) ? 4'b0111 :
                      (avail0 == 3'd2) ? 4'b0011 :
                      (avail0 == 3'd1) ? 4'b0001 : 4'b0000;
  wire [3:0] e0_v   = eof_win[3:0] & (tx_active_q ? amask0 : 4'b1111);
  wire       e0_hit = |e0_v;
  wire [1:0] e0_pos = e0_v[0] ? 2'd0 : e0_v[1] ? 2'd1 : e0_v[2] ? 2'd2 : 2'd3;
  wire [1:0] c0_base_mod = tx_active_q ? frame_mod_q : 2'd0;
  wire [1:0] c0_end_mod  = c0_base_mod + (e0_pos + 2'd1);
  wire [3:0] c0_ifg      = ifg_lut[c0_end_mod];
  wire [1:0] c0_dic_eof  = dic_lut[c0_end_mod];
  wire [3:0] c0_eof_gap  = c0_ifg - {2'b00, (2'd3 - e0_pos)};
  wire       c0_start_ok = !tx_active_q && (gap_left_q == 4'd0) && (pack_count_q >= 6'(StartWatermarkBytes));

  logic [3:0] c0_mode;
  logic       c0_active, c0_term, c0_udf;
  logic [1:0] c0_mod, c0_dic;
  logic [3:0] c0_gap;
  logic [2:0] c0_cons;

  always_comb begin : p_col0_plan
    c0_mode   = M_IDLE;
    c0_active = tx_active_q;
    c0_term   = term_pending_q;
    c0_mod    = frame_mod_q;
    c0_dic    = dic_q;
    c0_gap    = gap_left_q;
    c0_cons   = 3'd0;
    c0_udf    = 1'b0;

    if (tx_active_q) begin
      if (e0_hit) begin
        unique case (e0_pos)
          2'd0: c0_mode = M_EOF0;
          2'd1: c0_mode = M_EOF1;
          2'd2: c0_mode = M_EOF2;
          default: c0_mode = M_DATA4;
        endcase
        c0_active = 1'b0;
        c0_term   = (e0_pos == 2'd3);
        c0_mod    = c0_end_mod;
        c0_dic    = c0_dic_eof;
        c0_gap    = c0_eof_gap;
        c0_cons   = {1'b0, e0_pos} + 3'd1;
      end else if (avail0 < 3'd4) begin
        unique case (avail0)
          3'd0: begin c0_mode = M_ERR0; c0_gap = 4'd9;  c0_term = 1'b0; end
          3'd1: begin c0_mode = M_ERR1; c0_gap = 4'd10; c0_term = 1'b0; end
          3'd2: begin c0_mode = M_ERR2; c0_gap = 4'd11; c0_term = 1'b0; end
          default: begin c0_mode = M_ERR3; c0_gap = 4'd12; c0_term = 1'b1; end
        endcase
        c0_udf    = 1'b1;
        c0_active = 1'b0;
        c0_mod    = frame_mod_q + avail0[1:0];
        c0_cons   = avail0;
      end else begin
        c0_mode   = M_DATA4;
        c0_active = 1'b1;
        c0_cons   = 3'd4;
      end
    end else if (gap_left_q != 4'd0) begin
      c0_mode = term_pending_q ? M_TERM0 : M_IDLE;
      c0_term = 1'b0;
      c0_gap  = (gap_left_q > 4'd4) ? (gap_left_q - 4'd4) : 4'd0;
    end else if (c0_start_ok) begin
      if (e0_hit) begin
        unique case (e0_pos)
          2'd0: c0_mode = M_ST_EOF0;
          2'd1: c0_mode = M_ST_EOF1;
          2'd2: c0_mode = M_ST_EOF2;
          default: c0_mode = M_START4;
        endcase
        c0_active = 1'b0;
        c0_term   = (e0_pos == 2'd3);
        c0_mod    = c0_end_mod;
        c0_dic    = c0_dic_eof;
        c0_gap    = c0_eof_gap;
        c0_cons   = {1'b0, e0_pos} + 3'd1;
      end else begin
        c0_mode   = M_START4;
        c0_active = 1'b1;
        c0_mod    = 2'd0;
        c0_cons   = 3'd4;
      end
    end
  end

  // Column 1 parallel mask & priority decode (reuses registered ifg_lut/dic_lut!)
  logic [3:0] e1_raw;
  always_comb begin
    unique case (c0_cons)
      3'd0: e1_raw = eof_win[3:0];
      3'd1: e1_raw = eof_win[4:1];
      3'd2: e1_raw = eof_win[5:2];
      3'd3: e1_raw = eof_win[6:3];
      default: e1_raw = eof_win[7:4];
    endcase
  end
  wire [5:0] c0_cnt_after = pack_count_q - {3'b000, c0_cons};
  wire [2:0] avail1 = (c0_cnt_after >= 6'd4) ? 3'd4 : c0_cnt_after[2:0];
  wire [3:0] amask1 = (avail1 == 3'd4) ? 4'b1111 :
                      (avail1 == 3'd3) ? 4'b0111 :
                      (avail1 == 3'd2) ? 4'b0011 :
                      (avail1 == 3'd1) ? 4'b0001 : 4'b0000;
  wire [3:0] e1_v   = e1_raw & (c0_active ? amask1 : 4'b1111);
  wire       e1_hit = |e1_v;
  wire [1:0] e1_pos = e1_v[0] ? 2'd0 : e1_v[1] ? 2'd1 : e1_v[2] ? 2'd2 : 2'd3;
  wire [1:0] c1_base_mod = c0_active ? c0_mod : 2'd0;
  wire [1:0] c1_end_mod  = c1_base_mod + (e1_pos + 2'd1);
  // IEEE 802.3 invariant: whenever c1 processes an EOF, c0 did not have an EOF
  // (otherwise c0_gap >= 6 forces c1 into GAP), so c0_dic == dic_q!
  wire [3:0] c1_ifg      = ifg_lut[c1_end_mod];
  wire [1:0] c1_dic_eof  = dic_lut[c1_end_mod];
  wire [3:0] c1_eof_gap  = c1_ifg - {2'b00, (2'd3 - e1_pos)};
  wire       c1_start_ok = !c0_active && (c0_gap == 4'd0) && (c0_cnt_after >= 6'(StartWatermarkBytes));

  logic [3:0] c1_mode;
  logic       c1_active, c1_term, c1_udf;
  logic [1:0] c1_mod, c1_dic;
  logic [3:0] c1_gap;
  logic [2:0] c1_cons;

  always_comb begin : p_col1_plan
    c1_mode   = M_IDLE;
    c1_active = c0_active;
    c1_term   = c0_term;
    c1_mod    = c0_mod;
    c1_dic    = c0_dic;
    c1_gap    = c0_gap;
    c1_cons   = 3'd0;
    c1_udf    = 1'b0;

    if (c0_active) begin
      if (e1_hit) begin
        unique case (e1_pos)
          2'd0: c1_mode = M_EOF0;
          2'd1: c1_mode = M_EOF1;
          2'd2: c1_mode = M_EOF2;
          default: c1_mode = M_DATA4;
        endcase
        c1_active = 1'b0;
        c1_term   = (e1_pos == 2'd3);
        c1_mod    = c1_end_mod;
        c1_dic    = c1_dic_eof;
        c1_gap    = c1_eof_gap;
        c1_cons   = {1'b0, e1_pos} + 3'd1;
      end else if (avail1 < 3'd4) begin
        unique case (avail1)
          3'd0: begin c1_mode = M_ERR0; c1_gap = 4'd9;  c1_term = 1'b0; end
          3'd1: begin c1_mode = M_ERR1; c1_gap = 4'd10; c1_term = 1'b0; end
          3'd2: begin c1_mode = M_ERR2; c1_gap = 4'd11; c1_term = 1'b0; end
          default: begin c1_mode = M_ERR3; c1_gap = 4'd12; c1_term = 1'b1; end
        endcase
        c1_udf    = 1'b1;
        c1_active = 1'b0;
        c1_mod    = c0_mod + avail1[1:0];
        c1_cons   = avail1;
      end else begin
        c1_mode   = M_DATA4;
        c1_active = 1'b1;
        c1_cons   = 3'd4;
      end
    end else if (c0_gap != 4'd0) begin
      c1_mode = c0_term ? M_TERM0 : M_IDLE;
      c1_term = 1'b0;
      c1_gap  = (c0_gap > 4'd4) ? (c0_gap - 4'd4) : 4'd0;
    end else if (c1_start_ok) begin
      if (e1_hit) begin
        unique case (e1_pos)
          2'd0: c1_mode = M_ST_EOF0;
          2'd1: c1_mode = M_ST_EOF1;
          2'd2: c1_mode = M_ST_EOF2;
          default: c1_mode = M_START4;
        endcase
        c1_active = 1'b0;
        c1_term   = (e1_pos == 2'd3);
        c1_mod    = c1_end_mod;
        c1_dic    = c1_dic_eof;
        c1_gap    = c1_eof_gap;
        c1_cons   = {1'b0, e1_pos} + 3'd1;
      end else begin
        c1_mode   = M_START4;
        c1_active = 1'b1;
        c1_mod    = 2'd0;
        c1_cons   = 3'd4;
      end
    end
  end

  wire [3:0] total_cons = {1'b0, c0_cons} + {1'b0, c1_cons};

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
      s1_rd1_q <= pack_rd_ptr_q + {2'b00, c0_cons};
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

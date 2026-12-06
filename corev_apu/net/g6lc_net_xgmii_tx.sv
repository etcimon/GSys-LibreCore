// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// 2-stage Plan -> Emit lane-aware XGMII transmit adapter
// (ALGORITHMS-EXPERTS Part XII / A118 / A120):
//   Stage 0 (Plan, narrow control only): reads an 8-bit parallel EOF window
//     at pack_rd_ptr_q, resolves IEEE 802.3 column 0 and column 1 macro-modes
//     and byte consumption (c0_cons, c1_cons) without touching 64-bit data.
//   Stage 1 (Emit, registered output formatter): reads pack_data_mem in
//     parallel off registered s1_rd0_q / s1_rd1_q and formats xgmii_txd_o /
//     xgmii_txc_o through constant 4-lane muxes.
//   Pack buffer headroom (PackDepth - 16) guarantees Stage 1 reads are never
//   overwritten by incoming fifo_pop writes while in flight.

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

  // 4-bit column emit macro-codes (shared between Plan and Emit stages):
  localparam logic [3:0] M_IDLE     = 4'd0;  // I I I I
  localparam logic [3:0] M_TERM0    = 4'd1;  // T I I I
  localparam logic [3:0] M_DATA4    = 4'd2;  // D0 D1 D2 D3
  localparam logic [3:0] M_EOF0     = 4'd3;  // D0 T  I  I
  localparam logic [3:0] M_EOF1     = 4'd4;  // D0 D1 T  I
  localparam logic [3:0] M_EOF2     = 4'd5;  // D0 D1 D2 T
  localparam logic [3:0] M_ERR0     = 4'd6;  // E  T  I  I
  localparam logic [3:0] M_ERR1     = 4'd7;  // D0 E  T  I
  localparam logic [3:0] M_ERR2     = 4'd8;  // D0 D1 E  T
  localparam logic [3:0] M_ERR3     = 4'd9;  // D0 D1 D2 E
  localparam logic [3:0] M_START4   = 4'd10; // S  D1 D2 D3
  localparam logic [3:0] M_ST_EOF0  = 4'd11; // S  T  I  I
  localparam logic [3:0] M_ST_EOF1  = 4'd12; // S  D1 T  I
  localparam logic [3:0] M_ST_EOF2  = 4'd13; // S  D1 D2 T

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

  function automatic logic [3:0] dic_ifg(input logic [1:0] len_mod, input logic [1:0] dic);
    unique case (len_mod)
      2'd0: dic_ifg = 4'd12;
      2'd1: dic_ifg = (dic == 2'd3) ? 4'd15 : 4'd11;
      2'd2: dic_ifg = (dic >= 2'd2) ? 4'd14 : 4'd10;
      default: dic_ifg = (dic == 2'd0) ? 4'd9 : 4'd13;
    endcase
  endfunction

  function automatic logic [1:0] dic_next_value(input logic [1:0] len_mod, input logic [1:0] dic);
    unique case (len_mod)
      2'd0: dic_next_value = dic;
      2'd1: dic_next_value = (dic == 2'd3) ? 2'd0 : dic + 2'd1;
      2'd2: dic_next_value = (dic >= 2'd2) ? dic - 2'd2 : dic + 2'd2;
      default: dic_next_value = (dic == 2'd0) ? 2'd3 : dic - 2'd1;
    endcase
  endfunction

  logic tx_active_q, term_pending_q;
  logic [1:0] frame_mod_q, dic_q;
  logic [3:0] gap_left_q;
  logic underflow_q, protocol_error_q, in_frame_q;

  // Keep 16B headroom (8B incoming beat + 8B in Stage-1 Emit read)
  assign fifo_dst_ready = (pack_count_q <= 6'(PackDepth-16));
  assign underflow_o = underflow_q;
  assign protocol_error_o = protocol_error_q;

  // ---- Stage 0 (Plan): 8-bit parallel EOF window + narrow column control ----
  wire [7:0] eof_win = {
    pack_eof_mem[pack_rd_ptr_q + 5'd7], pack_eof_mem[pack_rd_ptr_q + 5'd6],
    pack_eof_mem[pack_rd_ptr_q + 5'd5], pack_eof_mem[pack_rd_ptr_q + 5'd4],
    pack_eof_mem[pack_rd_ptr_q + 5'd3], pack_eof_mem[pack_rd_ptr_q + 5'd2],
    pack_eof_mem[pack_rd_ptr_q + 5'd1], pack_eof_mem[pack_rd_ptr_q]
  };
  wire [3:0] e0 = eof_win[3:0];

  logic [3:0] c0_mode, c1_mode;
  logic       c0_active, c0_term, c0_udf;
  logic [1:0] c0_mod, c0_dic;
  logic [3:0] c0_gap;
  logic [2:0] c0_cons;

  logic       c1_active, c1_term, c1_udf;
  logic [1:0] c1_mod, c1_dic;
  logic [3:0] c1_gap;
  logic [2:0] c1_cons;

  always_comb begin : p_col0_plan
    logic [2:0] avail0;
    logic [3:0] ifg0;
    logic [1:0] end_mod0;
    c0_mode   = M_IDLE;
    c0_active = tx_active_q;
    c0_term   = term_pending_q;
    c0_mod    = frame_mod_q;
    c0_dic    = dic_q;
    c0_gap    = gap_left_q;
    c0_cons   = 3'd0;
    c0_udf    = 1'b0;
    avail0    = (pack_count_q >= 6'd4) ? 3'd4 : pack_count_q[2:0];
    ifg0      = 4'd12;
    end_mod0  = frame_mod_q;

    if (tx_active_q) begin
      if (avail0 == 3'd0) begin
        c0_mode = M_ERR0; c0_udf = 1'b1; c0_active = 1'b0; c0_term = 1'b0; c0_gap = 4'd9;
      end else if (e0[0]) begin
        end_mod0 = frame_mod_q + 2'd1; ifg0 = dic_ifg(end_mod0, dic_q);
        c0_mode = M_EOF0; c0_dic = dic_next_value(end_mod0, dic_q);
        c0_active = 1'b0; c0_term = 1'b0; c0_mod = end_mod0; c0_gap = ifg0 - 4'd3; c0_cons = 3'd1;
      end else if (avail0 == 3'd1) begin
        c0_mode = M_ERR1; c0_udf = 1'b1; c0_active = 1'b0; c0_term = 1'b0;
        c0_mod = frame_mod_q + 2'd1; c0_gap = 4'd10; c0_cons = 3'd1;
      end else if (e0[1]) begin
        end_mod0 = frame_mod_q + 2'd2; ifg0 = dic_ifg(end_mod0, dic_q);
        c0_mode = M_EOF1; c0_dic = dic_next_value(end_mod0, dic_q);
        c0_active = 1'b0; c0_term = 1'b0; c0_mod = end_mod0; c0_gap = ifg0 - 4'd2; c0_cons = 3'd2;
      end else if (avail0 == 3'd2) begin
        c0_mode = M_ERR2; c0_udf = 1'b1; c0_active = 1'b0; c0_term = 1'b0;
        c0_mod = frame_mod_q + 2'd2; c0_gap = 4'd11; c0_cons = 3'd2;
      end else if (e0[2]) begin
        end_mod0 = frame_mod_q + 2'd3; ifg0 = dic_ifg(end_mod0, dic_q);
        c0_mode = M_EOF2; c0_dic = dic_next_value(end_mod0, dic_q);
        c0_active = 1'b0; c0_term = 1'b0; c0_mod = end_mod0; c0_gap = ifg0 - 4'd1; c0_cons = 3'd3;
      end else if (avail0 == 3'd3) begin
        c0_mode = M_ERR3; c0_udf = 1'b1; c0_active = 1'b0; c0_term = 1'b1;
        c0_mod = frame_mod_q + 2'd3; c0_gap = 4'd12; c0_cons = 3'd3;
      end else if (e0[3]) begin
        ifg0 = dic_ifg(frame_mod_q, dic_q);
        c0_mode = M_DATA4; c0_dic = dic_next_value(frame_mod_q, dic_q);
        c0_active = 1'b0; c0_term = 1'b1; c0_gap = ifg0; c0_cons = 3'd4;
      end else begin
        c0_mode = M_DATA4; c0_active = 1'b1; c0_cons = 3'd4;
      end
    end else if (gap_left_q != 4'd0) begin
      c0_mode = term_pending_q ? M_TERM0 : M_IDLE;
      c0_term = 1'b0;
      c0_gap  = (gap_left_q > 4'd4) ? (gap_left_q - 4'd4) : 4'd0;
    end else if (pack_count_q >= 6'(StartWatermarkBytes)) begin
      if (e0[0]) begin
        ifg0 = dic_ifg(2'd1, dic_q); c0_dic = dic_next_value(2'd1, dic_q);
        c0_mode = M_ST_EOF0; c0_active = 1'b0; c0_term = 1'b0; c0_mod = 2'd1; c0_gap = ifg0 - 4'd3; c0_cons = 3'd1;
      end else if (e0[1]) begin
        ifg0 = dic_ifg(2'd2, dic_q); c0_dic = dic_next_value(2'd2, dic_q);
        c0_mode = M_ST_EOF1; c0_active = 1'b0; c0_term = 1'b0; c0_mod = 2'd2; c0_gap = ifg0 - 4'd2; c0_cons = 3'd2;
      end else if (e0[2]) begin
        ifg0 = dic_ifg(2'd3, dic_q); c0_dic = dic_next_value(2'd3, dic_q);
        c0_mode = M_ST_EOF2; c0_active = 1'b0; c0_term = 1'b0; c0_mod = 2'd3; c0_gap = ifg0 - 4'd1; c0_cons = 3'd3;
      end else if (e0[3]) begin
        ifg0 = dic_ifg(2'd0, dic_q); c0_dic = dic_next_value(2'd0, dic_q);
        c0_mode = M_START4; c0_active = 1'b0; c0_term = 1'b1; c0_mod = 2'd0; c0_gap = ifg0; c0_cons = 3'd4;
      end else begin
        c0_mode = M_START4; c0_active = 1'b1; c0_mod = 2'd0; c0_cons = 3'd4;
      end
    end
  end

  // Constant-offset 5:1 mux selects column-1 4-bit EOF flags from eof_win
  logic [3:0] e1;
  always_comb begin
    unique case (c0_cons)
      3'd0: e1 = eof_win[3:0];
      3'd1: e1 = eof_win[4:1];
      3'd2: e1 = eof_win[5:2];
      3'd3: e1 = eof_win[6:3];
      default: e1 = eof_win[7:4];
    endcase
  end
  wire [5:0] c0_cnt_after = pack_count_q - {3'b000, c0_cons};

  always_comb begin : p_col1_plan
    logic [2:0] avail1;
    logic [3:0] ifg1;
    logic [1:0] end_mod1;
    c1_mode   = M_IDLE;
    c1_active = c0_active;
    c1_term   = c0_term;
    c1_mod    = c0_mod;
    c1_dic    = c0_dic;
    c1_gap    = c0_gap;
    c1_cons   = 3'd0;
    c1_udf    = 1'b0;
    avail1    = (c0_cnt_after >= 6'd4) ? 3'd4 : c0_cnt_after[2:0];
    ifg1      = 4'd12;
    end_mod1  = c0_mod;

    if (c0_active) begin
      if (avail1 == 3'd0) begin
        c1_mode = M_ERR0; c1_udf = 1'b1; c1_active = 1'b0; c1_term = 1'b0; c1_gap = 4'd9;
      end else if (e1[0]) begin
        end_mod1 = c0_mod + 2'd1; ifg1 = dic_ifg(end_mod1, c0_dic);
        c1_mode = M_EOF0; c1_dic = dic_next_value(end_mod1, c0_dic);
        c1_active = 1'b0; c1_term = 1'b0; c1_mod = end_mod1; c1_gap = ifg1 - 4'd3; c1_cons = 3'd1;
      end else if (avail1 == 3'd1) begin
        c1_mode = M_ERR1; c1_udf = 1'b1; c1_active = 1'b0; c1_term = 1'b0;
        c1_mod = c0_mod + 2'd1; c1_gap = 4'd10; c1_cons = 3'd1;
      end else if (e1[1]) begin
        end_mod1 = c0_mod + 2'd2; ifg1 = dic_ifg(end_mod1, c0_dic);
        c1_mode = M_EOF1; c1_dic = dic_next_value(end_mod1, c0_dic);
        c1_active = 1'b0; c1_term = 1'b0; c1_mod = end_mod1; c1_gap = ifg1 - 4'd2; c1_cons = 3'd2;
      end else if (avail1 == 3'd2) begin
        c1_mode = M_ERR2; c1_udf = 1'b1; c1_active = 1'b0; c1_term = 1'b0;
        c1_mod = c0_mod + 2'd2; c1_gap = 4'd11; c1_cons = 3'd2;
      end else if (e1[2]) begin
        end_mod1 = c0_mod + 2'd3; ifg1 = dic_ifg(end_mod1, c0_dic);
        c1_mode = M_EOF2; c1_dic = dic_next_value(end_mod1, c0_dic);
        c1_active = 1'b0; c1_term = 1'b0; c1_mod = end_mod1; c1_gap = ifg1 - 4'd1; c1_cons = 3'd3;
      end else if (avail1 == 3'd3) begin
        c1_mode = M_ERR3; c1_udf = 1'b1; c1_active = 1'b0; c1_term = 1'b1;
        c1_mod = c0_mod + 2'd3; c1_gap = 4'd12; c1_cons = 3'd3;
      end else if (e1[3]) begin
        ifg1 = dic_ifg(c0_mod, c0_dic);
        c1_mode = M_DATA4; c1_dic = dic_next_value(c0_mod, c0_dic);
        c1_active = 1'b0; c1_term = 1'b1; c1_gap = ifg1; c1_cons = 3'd4;
      end else begin
        c1_mode = M_DATA4; c1_active = 1'b1; c1_cons = 3'd4;
      end
    end else if (c0_gap != 4'd0) begin
      c1_mode = c0_term ? M_TERM0 : M_IDLE;
      c1_term = 1'b0;
      c1_gap  = (c0_gap > 4'd4) ? (c0_gap - 4'd4) : 4'd0;
    end else if (c0_cnt_after >= 6'(StartWatermarkBytes)) begin
      if (e1[0]) begin
        ifg1 = dic_ifg(2'd1, c0_dic); c1_dic = dic_next_value(2'd1, c0_dic);
        c1_mode = M_ST_EOF0; c1_active = 1'b0; c1_term = 1'b0; c1_mod = 2'd1; c1_gap = ifg1 - 4'd3; c1_cons = 3'd1;
      end else if (e1[1]) begin
        ifg1 = dic_ifg(2'd2, c0_dic); c1_dic = dic_next_value(2'd2, c0_dic);
        c1_mode = M_ST_EOF1; c1_active = 1'b0; c1_term = 1'b0; c1_mod = 2'd2; c1_gap = ifg1 - 4'd2; c1_cons = 3'd2;
      end else if (e1[2]) begin
        ifg1 = dic_ifg(2'd3, c0_dic); c1_dic = dic_next_value(2'd3, c0_dic);
        c1_mode = M_ST_EOF2; c1_active = 1'b0; c1_term = 1'b0; c1_mod = 2'd3; c1_gap = ifg1 - 4'd1; c1_cons = 3'd3;
      end else if (e1[3]) begin
        ifg1 = dic_ifg(2'd0, c0_dic); c1_dic = dic_next_value(2'd0, c0_dic);
        c1_mode = M_START4; c1_active = 1'b0; c1_term = 1'b1; c1_mod = 2'd0; c1_gap = ifg1; c1_cons = 3'd4;
      end else begin
        c1_mode = M_START4; c1_active = 1'b1; c1_mod = 2'd0; c1_cons = 3'd4;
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
    // returns {txc[3:0], txd[31:0]}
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

  // Separate pack-write, plan-state, and emit-output always_ff domains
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

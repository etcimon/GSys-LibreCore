// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Lane-aware XGMII transmit adapter for the first-party wide wire stream.
// FO4-optimized (Rank-0, A118/Tree 5): exploits the IEEE 802.3 10GbE XGMII
// invariant that START may only begin in lane 0 or lane 4, collapsing the
// 8-step serial lane loop into two parallel 4-lane column blocks (col0, col1)
// with parallel 4-byte lookahead and priority-encoded EOF detection.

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

  assign fifo_dst_ready = (pack_count_q <= 6'(PackDepth-8));
  assign underflow_o = underflow_q;
  assign protocol_error_o = protocol_error_q;

  // Column-0 state -> intermediate state -> Column-1 state -> next registered state.
  // Because START is only legal at lane 0 or lane 4, a 4-lane column never
  // transitions Gap -> Active mid-column and never has >1 START; at most 1 EOF
  // occurs per 4-lane column for any legal Ethernet frame (min 64B + 8B preamble).
  logic [31:0] col0_txd, col1_txd;
  logic [3:0]  col0_txc, col1_txc;
  logic        c0_active, c0_term, c0_udf;
  logic [1:0]  c0_mod, c0_dic;
  logic [3:0]  c0_gap;
  logic [2:0]  c0_cons;

  logic        c1_active, c1_term, c1_udf;
  logic [1:0]  c1_mod, c1_dic;
  logic [3:0]  c1_gap;
  logic [2:0]  c1_cons;

  // Parallel 4-byte lookahead for column 0 (at pack_rd_ptr_q) and column 1 (at pack_rd_ptr_q + c0_cons)
  logic [7:0] d0_0, d0_1, d0_2, d0_3;
  logic [3:0] e0;
  logic [7:0] d1_0, d1_1, d1_2, d1_3;
  logic [3:0] e1;
  wire [4:0] rd1_ptr = pack_rd_ptr_q + {2'b00, c0_cons};
  wire [5:0] c0_cnt_after = pack_count_q - {3'b000, c0_cons};

  assign d0_0 = pack_data_mem[pack_rd_ptr_q];
  assign d0_1 = pack_data_mem[pack_rd_ptr_q + 5'd1];
  assign d0_2 = pack_data_mem[pack_rd_ptr_q + 5'd2];
  assign d0_3 = pack_data_mem[pack_rd_ptr_q + 5'd3];
  assign e0   = {pack_eof_mem[pack_rd_ptr_q + 5'd3], pack_eof_mem[pack_rd_ptr_q + 5'd2],
                 pack_eof_mem[pack_rd_ptr_q + 5'd1], pack_eof_mem[pack_rd_ptr_q]};

  assign d1_0 = pack_data_mem[rd1_ptr];
  assign d1_1 = pack_data_mem[rd1_ptr + 5'd1];
  assign d1_2 = pack_data_mem[rd1_ptr + 5'd2];
  assign d1_3 = pack_data_mem[rd1_ptr + 5'd3];
  assign e1   = {pack_eof_mem[rd1_ptr + 5'd3], pack_eof_mem[rd1_ptr + 5'd2],
                 pack_eof_mem[rd1_ptr + 5'd1], pack_eof_mem[rd1_ptr]};

  // Column 0 (lanes 0..3)
  always_comb begin
    logic [2:0] avail0;
    logic [3:0] ifg0;
    logic [1:0] end_mod0;
    col0_txd = {4{XGMII_IDLE}};
    col0_txc = 4'hf;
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
        col0_txd[7:0] = XGMII_ERROR;
        c0_udf = 1'b1; c0_active = 1'b0; c0_term = 1'b0;
        col0_txd[15:8] = XGMII_TERM;
        c0_gap = 4'd9; // 12 - 3 remaining gap lanes in col0
      end else if (e0[0]) begin
        col0_txd[7:0] = d0_0; col0_txc[0] = 1'b0;
        end_mod0 = frame_mod_q + 2'd1;
        ifg0 = dic_ifg(end_mod0, dic_q);
        c0_dic = dic_next_value(end_mod0, dic_q);
        col0_txd[15:8] = XGMII_TERM;
        c0_active = 1'b0; c0_term = 1'b0; c0_mod = end_mod0;
        c0_gap = ifg0 - 4'd3; c0_cons = 3'd1;
      end else if (avail0 == 3'd1) begin
        col0_txd[7:0] = d0_0; col0_txc[0] = 1'b0;
        col0_txd[15:8] = XGMII_ERROR; col0_txd[23:16] = XGMII_TERM;
        c0_udf = 1'b1; c0_active = 1'b0; c0_term = 1'b0;
        c0_mod = frame_mod_q + 2'd1; c0_gap = 4'd10; c0_cons = 3'd1;
      end else if (e0[1]) begin
        col0_txd[15:0] = {d0_1, d0_0}; col0_txc[1:0] = 2'b00;
        end_mod0 = frame_mod_q + 2'd2;
        ifg0 = dic_ifg(end_mod0, dic_q);
        c0_dic = dic_next_value(end_mod0, dic_q);
        col0_txd[23:16] = XGMII_TERM;
        c0_active = 1'b0; c0_term = 1'b0; c0_mod = end_mod0;
        c0_gap = ifg0 - 4'd2; c0_cons = 3'd2;
      end else if (avail0 == 3'd2) begin
        col0_txd[15:0] = {d0_1, d0_0}; col0_txc[1:0] = 2'b00;
        col0_txd[23:16] = XGMII_ERROR; col0_txd[31:24] = XGMII_TERM;
        c0_udf = 1'b1; c0_active = 1'b0; c0_term = 1'b0;
        c0_mod = frame_mod_q + 2'd2; c0_gap = 4'd11; c0_cons = 3'd2;
      end else if (e0[2]) begin
        col0_txd[23:0] = {d0_2, d0_1, d0_0}; col0_txc[2:0] = 3'b000;
        end_mod0 = frame_mod_q + 2'd3;
        ifg0 = dic_ifg(end_mod0, dic_q);
        c0_dic = dic_next_value(end_mod0, dic_q);
        col0_txd[31:24] = XGMII_TERM;
        c0_active = 1'b0; c0_term = 1'b0; c0_mod = end_mod0;
        c0_gap = ifg0 - 4'd1; c0_cons = 3'd3;
      end else if (avail0 == 3'd3) begin
        col0_txd[23:0] = {d0_2, d0_1, d0_0}; col0_txc[2:0] = 3'b000;
        col0_txd[31:24] = XGMII_ERROR;
        c0_udf = 1'b1; c0_active = 1'b0; c0_term = 1'b1;
        c0_mod = frame_mod_q + 2'd3; c0_gap = 4'd12; c0_cons = 3'd3;
      end else if (e0[3]) begin
        col0_txd = {d0_3, d0_2, d0_1, d0_0}; col0_txc = 4'h0;
        end_mod0 = frame_mod_q; // +4 mod 4 == 0
        ifg0 = dic_ifg(end_mod0, dic_q);
        c0_dic = dic_next_value(end_mod0, dic_q);
        c0_active = 1'b0; c0_term = 1'b1; c0_mod = end_mod0;
        c0_gap = ifg0; c0_cons = 3'd4;
      end else begin
        col0_txd = {d0_3, d0_2, d0_1, d0_0}; col0_txc = 4'h0;
        c0_active = 1'b1; c0_cons = 3'd4;
      end
    end else if (gap_left_q != 4'd0) begin
      if (term_pending_q) col0_txd[7:0] = XGMII_TERM;
      c0_term = 1'b0;
      c0_gap  = (gap_left_q > 4'd4) ? (gap_left_q - 4'd4) : 4'd0;
    end else if (pack_count_q >= 6'(StartWatermarkBytes)) begin
      // Lane 0 START; lanes 1..3 carry frame bytes 1..3 (watermark >= 16 guarantees avail >= 4)
      col0_txd[7:0] = XGMII_START; col0_txc[0] = 1'b1;
      if (e0[0]) begin
        ifg0 = dic_ifg(2'd1, dic_q); c0_dic = dic_next_value(2'd1, dic_q);
        col0_txd[15:8] = XGMII_TERM;
        c0_active = 1'b0; c0_term = 1'b0; c0_mod = 2'd1; c0_gap = ifg0 - 4'd3; c0_cons = 3'd1;
      end else if (e0[1]) begin
        col0_txd[15:8] = d0_1; col0_txc[1] = 1'b0;
        ifg0 = dic_ifg(2'd2, dic_q); c0_dic = dic_next_value(2'd2, dic_q);
        col0_txd[23:16] = XGMII_TERM;
        c0_active = 1'b0; c0_term = 1'b0; c0_mod = 2'd2; c0_gap = ifg0 - 4'd2; c0_cons = 3'd2;
      end else if (e0[2]) begin
        col0_txd[23:8] = {d0_2, d0_1}; col0_txc[2:1] = 2'b00;
        ifg0 = dic_ifg(2'd3, dic_q); c0_dic = dic_next_value(2'd3, dic_q);
        col0_txd[31:24] = XGMII_TERM;
        c0_active = 1'b0; c0_term = 1'b0; c0_mod = 2'd3; c0_gap = ifg0 - 4'd1; c0_cons = 3'd3;
      end else if (e0[3]) begin
        col0_txd[31:8] = {d0_3, d0_2, d0_1}; col0_txc[3:1] = 3'b000;
        ifg0 = dic_ifg(2'd0, dic_q); c0_dic = dic_next_value(2'd0, dic_q);
        c0_active = 1'b0; c0_term = 1'b1; c0_mod = 2'd0; c0_gap = ifg0; c0_cons = 3'd4;
      end else begin
        col0_txd[31:8] = {d0_3, d0_2, d0_1}; col0_txc[3:1] = 3'b000;
        c0_active = 1'b1; c0_mod = 2'd0; c0_cons = 3'd4;
      end
    end
  end

  // Column 1 (lanes 4..7)
  always_comb begin
    logic [2:0] avail1;
    logic [3:0] ifg1;
    logic [1:0] end_mod1;
    col1_txd = {4{XGMII_IDLE}};
    col1_txc = 4'hf;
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
        col1_txd[7:0] = XGMII_ERROR;
        c1_udf = 1'b1; c1_active = 1'b0; c1_term = 1'b0;
        col1_txd[15:8] = XGMII_TERM;
        c1_gap = 4'd9;
      end else if (e1[0]) begin
        col1_txd[7:0] = d1_0; col1_txc[0] = 1'b0;
        end_mod1 = c0_mod + 2'd1;
        ifg1 = dic_ifg(end_mod1, c0_dic);
        c1_dic = dic_next_value(end_mod1, c0_dic);
        col1_txd[15:8] = XGMII_TERM;
        c1_active = 1'b0; c1_term = 1'b0; c1_mod = end_mod1;
        c1_gap = ifg1 - 4'd3; c1_cons = 3'd1;
      end else if (avail1 == 3'd1) begin
        col1_txd[7:0] = d1_0; col1_txc[0] = 1'b0;
        col1_txd[15:8] = XGMII_ERROR; col1_txd[23:16] = XGMII_TERM;
        c1_udf = 1'b1; c1_active = 1'b0; c1_term = 1'b0;
        c1_mod = c0_mod + 2'd1; c1_gap = 4'd10; c1_cons = 3'd1;
      end else if (e1[1]) begin
        col1_txd[15:0] = {d1_1, d1_0}; col1_txc[1:0] = 2'b00;
        end_mod1 = c0_mod + 2'd2;
        ifg1 = dic_ifg(end_mod1, c0_dic);
        c1_dic = dic_next_value(end_mod1, c0_dic);
        col1_txd[23:16] = XGMII_TERM;
        c1_active = 1'b0; c1_term = 1'b0; c1_mod = end_mod1;
        c1_gap = ifg1 - 4'd2; c1_cons = 3'd2;
      end else if (avail1 == 3'd2) begin
        col1_txd[15:0] = {d1_1, d1_0}; col1_txc[1:0] = 2'b00;
        col1_txd[23:16] = XGMII_ERROR; col1_txd[31:24] = XGMII_TERM;
        c1_udf = 1'b1; c1_active = 1'b0; c1_term = 1'b0;
        c1_mod = c0_mod + 2'd2; c1_gap = 4'd11; c1_cons = 3'd2;
      end else if (e1[2]) begin
        col1_txd[23:0] = {d1_2, d1_1, d1_0}; col1_txc[2:0] = 3'b000;
        end_mod1 = c0_mod + 2'd3;
        ifg1 = dic_ifg(end_mod1, c0_dic);
        c1_dic = dic_next_value(end_mod1, c0_dic);
        col1_txd[31:24] = XGMII_TERM;
        c1_active = 1'b0; c1_term = 1'b0; c1_mod = end_mod1;
        c1_gap = ifg1 - 4'd1; c1_cons = 3'd3;
      end else if (avail1 == 3'd3) begin
        col1_txd[23:0] = {d1_2, d1_1, d1_0}; col1_txc[2:0] = 3'b000;
        col1_txd[31:24] = XGMII_ERROR;
        c1_udf = 1'b1; c1_active = 1'b0; c1_term = 1'b1;
        c1_mod = c0_mod + 2'd3; c1_gap = 4'd12; c1_cons = 3'd3;
      end else if (e1[3]) begin
        col1_txd = {d1_3, d1_2, d1_1, d1_0}; col1_txc = 4'h0;
        end_mod1 = c0_mod;
        ifg1 = dic_ifg(end_mod1, c0_dic);
        c1_dic = dic_next_value(end_mod1, c0_dic);
        c1_active = 1'b0; c1_term = 1'b1; c1_mod = end_mod1;
        c1_gap = ifg1; c1_cons = 3'd4;
      end else begin
        col1_txd = {d1_3, d1_2, d1_1, d1_0}; col1_txc = 4'h0;
        c1_active = 1'b1; c1_cons = 3'd4;
      end
    end else if (c0_gap != 4'd0) begin
      if (c0_term) col1_txd[7:0] = XGMII_TERM;
      c1_term = 1'b0;
      c1_gap  = (c0_gap > 4'd4) ? (c0_gap - 4'd4) : 4'd0;
    end else if (c0_cnt_after >= 6'(StartWatermarkBytes)) begin
      col1_txd[7:0] = XGMII_START; col1_txc[0] = 1'b1;
      if (e1[0]) begin
        ifg1 = dic_ifg(2'd1, c0_dic); c1_dic = dic_next_value(2'd1, c0_dic);
        col1_txd[15:8] = XGMII_TERM;
        c1_active = 1'b0; c1_term = 1'b0; c1_mod = 2'd1; c1_gap = ifg1 - 4'd3; c1_cons = 3'd1;
      end else if (e1[1]) begin
        col1_txd[15:8] = d1_1; col1_txc[1] = 1'b0;
        ifg1 = dic_ifg(2'd2, c0_dic); c1_dic = dic_next_value(2'd2, c0_dic);
        col1_txd[23:16] = XGMII_TERM;
        c1_active = 1'b0; c1_term = 1'b0; c1_mod = 2'd2; c1_gap = ifg1 - 4'd2; c1_cons = 3'd2;
      end else if (e1[2]) begin
        col1_txd[23:8] = {d1_2, d1_1}; col1_txc[2:1] = 2'b00;
        ifg1 = dic_ifg(2'd3, c0_dic); c1_dic = dic_next_value(2'd3, c0_dic);
        col1_txd[31:24] = XGMII_TERM;
        c1_active = 1'b0; c1_term = 1'b0; c1_mod = 2'd3; c1_gap = ifg1 - 4'd1; c1_cons = 3'd3;
      end else if (e1[3]) begin
        col1_txd[31:8] = {d1_3, d1_2, d1_1}; col1_txc[3:1] = 3'b000;
        ifg1 = dic_ifg(2'd0, c0_dic); c1_dic = dic_next_value(2'd0, c0_dic);
        c1_active = 1'b0; c1_term = 1'b1; c1_mod = 2'd0; c1_gap = ifg1; c1_cons = 3'd4;
      end else begin
        col1_txd[31:8] = {d1_3, d1_2, d1_1}; col1_txc[3:1] = 3'b000;
        c1_active = 1'b1; c1_mod = 2'd0; c1_cons = 3'd4;
      end
    end
  end

  wire [3:0] total_cons = {1'b0, c0_cons} + {1'b0, c1_cons};
  assign xgmii_txd_o = {col1_txd, col0_txd};
  assign xgmii_txc_o = {col1_txc, col0_txc};

  always_ff @(posedge xgmii_clk_i or negedge xgmii_rst_ni) begin
    if (!xgmii_rst_ni) begin
      pack_wr_ptr_q <= '0;
      pack_rd_ptr_q <= '0;
      pack_count_q <= '0;
      tx_active_q <= 1'b0;
      term_pending_q <= 1'b0;
      frame_mod_q <= '0;
      dic_q <= '0;
      gap_left_q <= '0;
      underflow_q <= 1'b0;
      protocol_error_q <= 1'b0;
      in_frame_q <= 1'b0;
    end else begin
      if (fifo_pop) begin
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

      pack_rd_ptr_q <= pack_rd_ptr_q + {1'b0, total_cons};
      pack_count_q <= pack_count_q + (fifo_pop ? {2'h0, beat_len} : 6'd0) - {2'h0, total_cons};
      tx_active_q <= c1_active;
      term_pending_q <= c1_term;
      frame_mod_q <= c1_mod;
      dic_q <= c1_dic;
      gap_left_q <= c1_gap;
      if (c0_udf || c1_udf) underflow_q <= 1'b1;
    end
  end

endmodule

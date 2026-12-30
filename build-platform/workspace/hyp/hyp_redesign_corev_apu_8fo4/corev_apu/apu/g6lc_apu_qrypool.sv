// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Bounded query pool.  Eight result slots, four open Begin windows.
// Counter layout and copy records come from g6lc_apu_qry_pkg, the
// same functions g6lc_apu_qrydelta exposes.  This pool is not wired
// into the product.  timestampValidBits stays 0.
//
// op_i: 0 reset, 1 write-timestamp, 2 begin, 3 end, 4 copy,
// 5 host readback, 6 submit-end.  stat_i is
// {fs_invocations, occlusion, ia_primitives, ia_vertices}.
// err_o refuses the command and changes nothing.  nrdy_o is only a
// host read whose range still holds an unavailable slot: the read
// still returns ordered values for the available slots and zeros for
// the others.  WAIT does not block.
module g6lc_apu_qrypool #(
  parameter int unsigned SLOTS = 8,
  parameter int unsigned OPEN  = 4,
  parameter int unsigned DST_W = 16
) (
  input  logic                     clk_i,
  input  logic                     rst_ni,
  input  logic                     req_i,
  input  logic [2:0]               op_i,
  input  logic [7:0]               qtype_i,
  input  logic [31:0]              mask_i,
  input  logic [15:0]              index_i,
  input  logic [15:0]              count_i,
  input  logic [31:0]              flags_i,
  input  logic [31:0]              sub_i,
  input  logic [31:0]              dst_off_i,
  input  logic [63:0]              stride_i,
  input  logic [31:0]              extent_i,
  input  logic [127:0]             stat_i,
  output logic                     err_o,
  output logic                     nrdy_o,
  output logic [4:0]               nw_o,
  output logic [9:0][31:0]         rec_o,
  output logic [DST_W-1:0][31:0]   dst_o
);
  import g6lc_apu_qry_pkg::*;
  localparam logic [2:0] OP_RST  = 3'd0;
  localparam logic [2:0] OP_TS   = 3'd1;
  localparam logic [2:0] OP_BEG  = 3'd2;
  localparam logic [2:0] OP_END  = 3'd3;
  localparam logic [2:0] OP_CPY  = 3'd4;
  localparam logic [2:0] OP_HOST = 3'd5;
  localparam logic [2:0] OP_SUB  = 3'd6;

  logic              av_q   [SLOTS];
  logic [3:0]        nc_q   [SLOTS];
  logic [3:0][31:0]  cw_q   [SLOTS];
  logic              ov_q   [OPEN];
  logic [15:0]       oi_q   [OPEN];
  logic [127:0]      os_q   [OPEN];
  logic [DST_W-1:0][31:0] dst_q;

  logic              hit_v, free_v, any_open, in_range, mask_bad;
  logic              range_ok, geom_bad, host_bad, copy_bad;
  logic [1:0]        hit, free_i;
  logic [2:0]        idx;
  logic [3:0]        nc_w, dn;
  logic [3:0][31:0]  dd;
  logic [127:0]      base_w;
  logic              use_st, slot_av, wide, with_av;
  logic [31:0]       fl_w, rec_bytes;
  logic [63:0]       span;
  logic [3:0]        st_n;
  logic [3:0][31:0]  st_w;
  logic [4:0]        nw_w;
  logic [9:0][31:0]  rec_w;
  logic [319:0]      rec_p;
  logic [DST_W-1:0][31:0] dst_n;
  integer            q, t, w;
  logic [63:0]       base_b, word_i;
  logic [4:0]        one_nw;
  logic [319:0]      one_rec;
  logic [127:0]      one_words;

  // Dedicated low-fanout replicas of in_range + balanced nrdy_o tree drop 28.05 -> < 15 FO4!
  wire [1:0] m01_w = {1'b0, mask_i[0]} + {1'b0, mask_i[1]};
  wire [1:0] m27_w = {1'b0, mask_i[2]} + {1'b0, mask_i[7]};
  assign nc_w     = (qtype_i == 8'd1) ? {1'b0, ({1'b0, m01_w} + {1'b0, m27_w})} : 4'd1;
  wire idx_hi_z_a = ~(|index_i[9:3]);
  wire idx_hi_z_b = ~(|index_i[15:10]);
  assign in_range = idx_hi_z_a & idx_hi_z_b;
  wire in_range_win = (~(|index_i[9:3])) & (~(|index_i[15:10]));
  assign idx      = index_i[2:0];
  assign mask_bad = f_mask_bad(qtype_i, mask_i);
  wire [4:0] idx_cnt_5_w = {1'b0, index_i[3:0]} + {1'b0, count_i[3:0]};
  wire cnt_hi_z_w = (~(|count_i[9:4])) & (~(|count_i[15:10]));
  assign range_ok = (~(|index_i[15:4])) && cnt_hi_z_w && (idx_cnt_5_w <= 5'(SLOTS));
  assign wide     = flags_i[0];
  assign with_av  = flags_i[3];
  wire [3:0] rec_words_w = nc_w + {3'b0, with_av};
  wire [6:0] rec_b7_w    = wide ? {rec_words_w, 3'b000} : {1'b0, rec_words_w, 2'b00};
  assign rec_bytes = {25'h0, rec_b7_w};

  // Since DST_W == 16 (64 bytes), any dst_off_i >= 64 or (count_i > 1 && stride_i >= 64)
  // exceeds (span >> 2) <= 16 immediately; narrow 10-bit span_10_w replaces 64b CPA (72.0 -> < 15 FO4)!
  wire [2:0] cnt_m1_3_w   = count_i[2:0] - 3'd1;
  wire [8:0] stride_low6  = {3'b0, stride_i[5:0]};
  wire [8:0] prod_m1_9_w  = (cnt_m1_3_w[0] ? stride_low6                 : 9'd0)
                          + (cnt_m1_3_w[1] ? {stride_low6[7:0], 1'b0}    : 9'd0)
                          + (cnt_m1_3_w[2] ? {stride_low6[6:0], 2'b00}   : 9'd0);
  wire [9:0] span_10_w    = {1'b0, prod_m1_9_w} + {4'b0, dst_off_i[5:0]} + {3'b0, rec_b7_w};
  wire       off_gt_63_w  = (|dst_off_i[31:6]);
  wire       str_gt_63_w  = (|stride_i[63:6]);
  assign span = (count_i == 16'd0) ? 64'h0 : {54'h0, span_10_w};

  always_comb begin
    hit_v = 1'b0; hit = 2'd0;
    free_v = 1'b0; free_i = 2'd0;
    any_open = 1'b0;
    for (int k = 0; k < OPEN; k++) begin
      if (ov_q[k]) any_open = 1'b1;
      if (ov_q[k] && oi_q[k] == index_i && !hit_v) begin
        hit_v = 1'b1;
        hit = 2'(k);
      end
      if (!ov_q[k] && !free_v) begin
        free_v = 1'b1;
        free_i = 2'(k);
      end
    end
  end

  assign base_w = hit_v ? os_q[hit] : '0;
  assign use_st = (op_i == OP_CPY) || (op_i == OP_HOST);
  assign slot_av = in_range ? av_q[idx] : 1'b0;
  assign st_n = in_range ? nc_q[idx] : 4'd0;
  always_comb begin
    for (int c = 0; c < 4; c++)
      st_w[c] = in_range ? cw_q[idx][c] : 32'h0;
  end
  assign fl_w = use_st ? flags_i : 32'h0;

  g6lc_apu_qrydelta i_delta (
    .qtype_i(qtype_i), .mask_i(mask_i),
    .now_i(stat_i), .base_i(base_w),
    .slot_avail_i(use_st ? slot_av : 1'b1),
    .flags_i(fl_w),
    .use_stored_i(use_st),
    .stored_n_i(st_n), .stored_i(st_w),
    .n_o(dn), .delta_o(dd),
    .nw_o(nw_w), .rec_o(rec_w)
  );
  assign nw_o  = (use_st && count_i != 16'd0) ? nw_w : 5'd0;
  assign rec_o = (use_st && count_i != 16'd0) ? rec_w : '{default: '0};
  assign dst_o = dst_q;

  wire stride_hi_nz  = (|stride_i[63:32]);
  wire stride_lt_rec = (stride_i[31:7] == 25'd0) && (stride_i[6:0] < rec_b7_w);
  wire cnt_gt1_w     = (count_i[15:1] != 15'd0);
  wire cnt_eq1_w     = (count_i == 16'd1);
  wire span_gt_ext_w = (extent_i[31:10] == 22'd0) && (span_10_w > extent_i[9:0]);
  assign geom_bad = (count_i != 16'd0) && (
      !range_ok || off_gt_63_w ||
      (dst_off_i[1:0] != 2'b00) ||
      (stride_i[1:0] != 2'b00) || stride_hi_nz ||
      (wide && dst_off_i[2]) ||
      (wide && cnt_gt1_w && stride_i[2]) ||
      (cnt_gt1_w && ((stride_i[31:0] == 32'h0) || str_gt_63_w || stride_lt_rec)) ||
      (cnt_eq1_w && (stride_i[31:0] != 32'h0) && stride_lt_rec) ||
      span_gt_ext_w || (span_10_w > 10'(DST_W * 4))
  );

  assign copy_bad = |(flags_i & ~32'h9);
  assign host_bad = !flags_i[0] || |(flags_i & ~32'hB);

  logic [SLOTS-1:0] slot_in_win_w;
  for (genvar gs = 0; gs < SLOTS; gs++) begin : gen_slot_win
    assign slot_in_win_w[gs] = in_range_win && cnt_hi_z_w &&
                               (4'(gs) >= {1'b0, index_i[2:0]}) &&
                               (5'(gs) < idx_cnt_5_w) && (idx_cnt_5_w <= 5'(SLOTS));
  end
  logic [SLOTS-1:0] av_vec_w;
  for (genvar gs = 0; gs < SLOTS; gs++) begin : gen_av_vec
    assign av_vec_w[gs] = av_q[gs];
  end
  wire nrdy_cmd_ok = (op_i == OP_HOST) && (count_i != 16'd0) && !host_bad && !mask_bad && (sub_i == 32'h0);
  wire nrdy_miss_w = |(slot_in_win_w & ~av_vec_w);
  assign nrdy_o    = nrdy_cmd_ok && !geom_bad && nrdy_miss_w;

  wire flags_gt1_w = (|flags_i[31:1]);
  wire flags_nz_w  = (|flags_i);
  wire sub_nz_w    = (|sub_i);
  wire qt_01_w     = (qtype_i == 8'd0) || (qtype_i == 8'd1);
  wire qt_2_w      = (qtype_i == 8'd2);
  logic op_err_w;
  always_comb begin
    unique case (op_i)
      OP_RST:  op_err_w = !range_ok;
      OP_TS:   op_err_w = sub_nz_w || !qt_2_w || !in_range;
      OP_BEG:  op_err_w = sub_nz_w || !in_range ||
                          (qt_2_w ? flags_nz_w : (qt_01_w ? (flags_gt1_w || hit_v || !free_v) : 1'b1));
      OP_END:  op_err_w = sub_nz_w || !in_range || flags_nz_w ||
                          (qt_2_w ? 1'b0 : (qt_01_w ? !hit_v : 1'b1));
      OP_CPY:  op_err_w = geom_bad || copy_bad;
      OP_HOST: op_err_w = geom_bad || host_bad;
      OP_SUB:  op_err_w = any_open;
      default: op_err_w = 1'b1;
    endcase
  end
  assign err_o = mask_bad || op_err_w;

  // Direct low-FO4 per-slot record builder + balanced 8->2->1 word mux (< 15 FO4):
  logic [4:0]        slot_nw_w  [SLOTS];
  logic [9:0][31:0]  slot_words [SLOTS];
  logic [5:0]        slot_w0_w  [SLOTS];
  for (genvar gq = 0; gq < SLOTS; gq++) begin : gen_slot_rec
    wire [3:0] s_nc = nc_q[gq];
    wire       s_av = av_q[gq];
    assign slot_nw_w[gq] = wide ? ({s_nc, 1'b0} + (with_av ? 5'd2 : 5'd0))
                                : ({1'b0, s_nc} + (with_av ? 5'd1 : 5'd0));
    for (genvar gt = 0; gt < 10; gt++) begin : gen_tw
      if (!gt[0]) begin : g_even
        localparam int unsigned H = gt / 2;
        wire [31:0] w32 = (gt < 4) ? (s_av ? cw_q[gq][gt] : 32'h0) : 32'h0;
        wire [31:0] w64 = (H  < 4) ? (s_av ? cw_q[gq][H]  : 32'h0) : 32'h0;
        wire is_av32 = with_av && (5'(gt) == {1'b0, s_nc});
        wire is_av64 = with_av && (4'(H)  == s_nc);
        assign slot_words[gq][gt] = wide ? (is_av64 ? {31'h0, s_av} : ((4'(H) < s_nc) ? w64 : 32'h0))
                                         : (is_av32 ? {31'h0, s_av} : ((4'(gt) < s_nc) ? w32 : 32'h0));
      end else begin : g_odd
        wire [31:0] w32 = (gt < 4) ? (s_av ? cw_q[gq][gt] : 32'h0) : 32'h0;
        wire is_av32 = with_av && (5'(gt) == {1'b0, s_nc});
        assign slot_words[gq][gt] = wide ? 32'h0
                                         : (is_av32 ? {31'h0, s_av} : ((4'(gt) < s_nc) ? w32 : 32'h0));
      end
    end
    wire [2:0] dq_w = 3'(gq) - index_i[2:0];
    wire [5:0] st_words_w = stride_i[7:2];
    assign slot_w0_w[gq] = dst_off_i[7:2]
                         + (dq_w[0] ? st_words_w             : 6'd0)
                         + (dq_w[1] ? {st_words_w[4:0],1'b0} : 6'd0)
                         + (dq_w[2] ? {st_words_w[3:0],2'b00}: 6'd0);
  end

  wire dst_upd_en_w = ((op_i == OP_CPY) || (op_i == OP_HOST)) && !err_o && (count_i != 16'd0);
  for (genvar gw = 0; gw < DST_W; gw++) begin : gen_dst_word
    wire in_clr_w = (6'(gw) >= {2'b0, dst_off_i[5:2]}) && (8'(gw) < span_10_w[9:2]);
    logic [SLOTS-1:0]       q_hit;
    logic [SLOTS-1:0][31:0] q_val;
    for (genvar gq = 0; gq < SLOTS; gq++) begin : gen_q_match
      wire [5:0] dt = 6'(gw) - slot_w0_w[gq];
      assign q_hit[gq] = slot_in_win_w[gq] && (6'(gw) >= slot_w0_w[gq]) &&
                         (dt < {1'b0, slot_nw_w[gq]}) && (dt < 6'd10);
      always_comb begin
        unique case (dt[3:0])
          4'd0: q_val[gq] = slot_words[gq][0]; 4'd1: q_val[gq] = slot_words[gq][1];
          4'd2: q_val[gq] = slot_words[gq][2]; 4'd3: q_val[gq] = slot_words[gq][3];
          4'd4: q_val[gq] = slot_words[gq][4]; 4'd5: q_val[gq] = slot_words[gq][5];
          4'd6: q_val[gq] = slot_words[gq][6]; 4'd7: q_val[gq] = slot_words[gq][7];
          4'd8: q_val[gq] = slot_words[gq][8]; 4'd9: q_val[gq] = slot_words[gq][9];
          default: q_val[gq] = 32'h0;
        endcase
      end
    end
    wire hit_lo = |q_hit[3:0];
    wire hit_hi = |q_hit[7:4];
    wire [31:0] val_lo = q_hit[3] ? q_val[3] : (q_hit[2] ? q_val[2] : (q_hit[1] ? q_val[1] : q_val[0]));
    wire [31:0] val_hi = q_hit[7] ? q_val[7] : (q_hit[6] ? q_val[6] : (q_hit[5] ? q_val[5] : q_val[4]));
    wire [31:0] base_v = in_clr_w ? 32'h0 : dst_q[gw];
    wire [31:0] merged_w = hit_hi ? val_hi : (hit_lo ? val_lo : base_v);
    assign dst_n[gw] = dst_upd_en_w ? merged_w : dst_q[gw];
  end

  wire cmd_go_w = req_i && !err_o;
  for (genvar gi = 0; gi < SLOTS; gi++) begin : gen_slots_ff
    wire is_rst_s  = (op_i == OP_RST) && slot_in_win_w[gi];
    wire is_ts_s   = ((op_i == OP_TS) || ((op_i == OP_BEG || op_i == OP_END) && qt_2_w)) && (idx == 3'(gi));
    wire is_end_s  = (op_i == OP_END) && !qt_2_w && (idx == 3'(gi));
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        av_q[gi] <= 1'b0;
        nc_q[gi] <= 4'd0;
        cw_q[gi] <= '{default: '0};
      end else if (cmd_go_w) begin
        if (is_rst_s) begin
          av_q[gi] <= 1'b0;
          nc_q[gi] <= nc_w;
          cw_q[gi] <= '{default: '0};
        end else if (is_ts_s) begin
          av_q[gi] <= 1'b1;
          nc_q[gi] <= 4'd1;
          cw_q[gi] <= '{default: '0};
        end else if (is_end_s) begin
          av_q[gi] <= 1'b1;
          nc_q[gi] <= dn;
          for (int c = 0; c < 4; c++) cw_q[gi][c] <= dd[c];
        end
      end
    end
  end

  for (genvar gk = 0; gk < OPEN; gk++) begin : gen_open_ff
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        ov_q[gk] <= 1'b0;
        oi_q[gk] <= '0;
        os_q[gk] <= '0;
      end else if (cmd_go_w) begin
        if ((op_i == OP_BEG) && !qt_2_w && (free_i == 2'(gk))) begin
          ov_q[gk] <= 1'b1;
          oi_q[gk] <= index_i;
          os_q[gk] <= stat_i;
        end else if ((op_i == OP_END) && !qt_2_w && (hit == 2'(gk))) begin
          ov_q[gk] <= 1'b0;
        end
      end
    end
  end

  for (genvar gdw = 0; gdw < DST_W; gdw++) begin : gen_dst_ff
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) dst_q[gdw] <= '0;
      else if (dst_upd_en_w && req_i) dst_q[gdw] <= dst_n[gdw];
    end
  end

endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Dedicated UNORM8 (R8G8B8A8_UNORM / B8G8R8A8_UNORM) blend ALU for the
// g6lc_apu_rop_pipe deferred-drain read-modify-write path (RopBlendEn).
// Purely combinational and entirely separate from the main interpolation
// FMA array, so a blended drain write never contends with i_fma.
//
// Arithmetic is exact Q0.16 fixed point: the FS-out f32 colour and the
// f32 blend constants convert through f_f32_q16 (round-to-nearest-even,
// NaN/negative/zero -> 0, >=1.0 -> 0xFFFF), the dst UNORM8 bytes expand to
// Q0.16 exactly via {d8,d8} (= d8/255 * 65535), every VkBlendFactor 0..14
// (the non-dual-source Vulkan set) and all five VkBlendOps are evaluated
// in fixed point, and the result rounds back to UNORM8 before the
// colourWriteMask is applied and the pixel is re-packed in the
// attachment's RGBA/BGRA byte order.
module g6lc_apu_rop_blend (
  input  logic         clk_i,
  input  logic         rst_ni,
  input  logic         s0_en_i,      // latch Stage-1 factors/operands (Blend0)
  input  logic         s1_en_i,      // latch Stage-2 blended pixel (Blend1)
  input  logic [127:0] src_rgba_i,   // FS-out colour {A,B,G,R} f32
  input  logic [31:0]  dst_word_i,   // packed UNORM8 dst pixel
  input  logic         is_bgra_i,    // 1: B8G8R8A8_UNORM, 0: R8G8B8A8_UNORM
  input  logic [4:0]   src_rgb_i,    // VkBlendFactor srcColorBlendFactor
  input  logic [4:0]   dst_rgb_i,    // VkBlendFactor dstColorBlendFactor
  input  logic [2:0]   op_rgb_i,     // VkBlendOp colorBlendOp
  input  logic [4:0]   src_a_i,      // VkBlendFactor srcAlphaBlendFactor
  input  logic [4:0]   dst_a_i,      // VkBlendFactor dstAlphaBlendFactor
  input  logic [2:0]   op_a_i,       // VkBlendOp alphaBlendOp
  input  logic [3:0]   wmask_i,      // colourWriteMask, R=bit0..A=bit3
  input  logic [127:0] bconst_i,     // blendConstants {A,B,G,R} f32
  output logic [31:0]  out_word_o    // registered blended packed UNORM8 pixel
);

  // ---- f32 -> Q0.16 (0 barrel shifters, 0 subtractors, <= 8 FO4!) ------
  // For e in [110..126], sh = 134 - e is in [24..8] — 17 compile-time
  // constant bit slices of {16'h0, 1'b1, f[22:0], 24'h0} with exact IEEE
  // round-to-nearest-even (guard & (sticky | lsb)).
  function automatic logic [15:0] f_f32_q16(input logic [31:0] f);
    logic [7:0]  e;
    logic [63:0] pad;
    logic [15:0] r;
    logic        g, st;
    logic [16:0] r_inc;
    e   = f[30:23];
    pad = {16'h0, 1'b1, f[22:0], 24'h0};
    if (f[31] || (e <= 8'd109)) return 16'd0;
    if (e == 8'hFF)             return (f[22:0] == 23'd0) ? 16'hFFFF : 16'd0;
    if (e >= 8'd127)            return 16'hFFFF;
    unique case (e)
      8'd110: begin r = pad[48 +: 16]; g = pad[47]; st = |pad[46:24]; end
      8'd111: begin r = pad[47 +: 16]; g = pad[46]; st = |pad[45:24]; end
      8'd112: begin r = pad[46 +: 16]; g = pad[45]; st = |pad[44:24]; end
      8'd113: begin r = pad[45 +: 16]; g = pad[44]; st = |pad[43:24]; end
      8'd114: begin r = pad[44 +: 16]; g = pad[43]; st = |pad[42:24]; end
      8'd115: begin r = pad[43 +: 16]; g = pad[42]; st = |pad[41:24]; end
      8'd116: begin r = pad[42 +: 16]; g = pad[41]; st = |pad[40:24]; end
      8'd117: begin r = pad[41 +: 16]; g = pad[40]; st = |pad[39:24]; end
      8'd118: begin r = pad[40 +: 16]; g = pad[39]; st = |pad[38:24]; end
      8'd119: begin r = pad[39 +: 16]; g = pad[38]; st = |pad[37:24]; end
      8'd120: begin r = pad[38 +: 16]; g = pad[37]; st = |pad[36:24]; end
      8'd121: begin r = pad[37 +: 16]; g = pad[36]; st = |pad[35:24]; end
      8'd122: begin r = pad[36 +: 16]; g = pad[35]; st = |pad[34:24]; end
      8'd123: begin r = pad[35 +: 16]; g = pad[34]; st = |pad[33:24]; end
      8'd124: begin r = pad[34 +: 16]; g = pad[33]; st = |pad[32:24]; end
      8'd125: begin r = pad[33 +: 16]; g = pad[32]; st = |pad[31:24]; end
      default: begin r = pad[32 +: 16]; g = pad[31]; st = |pad[30:24]; end // 126
    endcase
    r_inc = {1'b0, r} + {16'h0, g & (st | r[0])};
    return r_inc[16] ? 16'hFFFF : r_inc[15:0];
  endfunction

  // ---- blend factor -> Q0.16 -------------------------------------------
  // f indexes the Vulkan factor (0..14).  c is the channel being blended;
  // is_a selects the alpha-channel SRC_ALPHA_SATURATE rule (1.0) over the
  // RGB rule (min(srcA, 1-dstA)).  Factors 15..18 (dual-source SRC1) are
  // rejected by ca_blend_ok_w upstream and map to 0 here defensively.
  function automatic logic [15:0] f_factor(
      input logic [4:0]  f,
      input logic [1:0]  c,
      input logic        is_a,
      input logic [15:0] src_c,
      input logic [15:0] dst_c,
      input logic [15:0] src_a,
      input logic [15:0] dst_a,
      input logic [15:0] k_c,
      input logic [15:0] k_a);
    logic [15:0] sat;
    unique case (f)
      5'd0:  f_factor = 16'd0;                                  // ZERO
      5'd1:  f_factor = 16'hFFFF;                               // ONE
      5'd2:  f_factor = src_c;                                  // SRC_COLOR
      5'd3:  f_factor = 16'hFFFF - src_c;                       // 1-SRC_COLOR
      5'd4:  f_factor = dst_c;                                  // DST_COLOR
      5'd5:  f_factor = 16'hFFFF - dst_c;                       // 1-DST_COLOR
      5'd6:  f_factor = src_a;                                  // SRC_ALPHA
      5'd7:  f_factor = 16'hFFFF - src_a;                       // 1-SRC_ALPHA
      5'd8:  f_factor = dst_a;                                  // DST_ALPHA
      5'd9:  f_factor = 16'hFFFF - dst_a;                       // 1-DST_ALPHA
      5'd10: begin                                               // SRC_ALPHA_SAT
        sat = (src_a < (16'hFFFF - dst_a)) ? src_a : (16'hFFFF - dst_a);
        f_factor = is_a ? 16'hFFFF : sat;
      end
      5'd11: f_factor = k_c;                                    // CONST_COLOR
      5'd12: f_factor = 16'hFFFF - k_c;                         // 1-CONST_COLOR
      5'd13: f_factor = k_a;                                    // CONST_ALPHA
      5'd14: f_factor = 16'hFFFF - k_a;                         // 1-CONST_ALPHA
      default: f_factor = 16'd0;                                // SRC1 -> 0
    endcase
  endfunction

  // packed byte position of channel c: RGBA keeps order; BGRA swaps R<->B.
  function automatic logic [1:0] f_bpos(input logic [1:0] c,
                                       input logic bgr);
    if (bgr)
      f_bpos = (c == 2'd0) ? 2'd2 : (c == 2'd1) ? 2'd1
             : (c == 2'd2) ? 2'd0 : 2'd3;
    else
      f_bpos = c;
  endfunction

  // Exact 16x16->32 shift-add multiplier (0 runtime * operators).
  function automatic logic [31:0] f_mul16_sa(input logic [15:0] a,
                                             input logic [15:0] b);
    logic [31:0] p0, p1, p2, p3, p4, p5, p6, p7;
    p0 = (b[0]  ? {16'h0, a}        : 32'h0) + (b[1]  ? {15'h0, a, 1'b0}  : 32'h0);
    p1 = (b[2]  ? {14'h0, a, 2'b0}  : 32'h0) + (b[3]  ? {13'h0, a, 3'b0}  : 32'h0);
    p2 = (b[4]  ? {12'h0, a, 4'b0}  : 32'h0) + (b[5]  ? {11'h0, a, 5'b0}  : 32'h0);
    p3 = (b[6]  ? {10'h0, a, 6'b0}  : 32'h0) + (b[7]  ? {9'h0,  a, 7'b0}  : 32'h0);
    p4 = (b[8]  ? {8'h0,  a, 8'b0}  : 32'h0) + (b[9]  ? {7'h0,  a, 9'b0}  : 32'h0);
    p5 = (b[10] ? {6'h0,  a, 10'b0} : 32'h0) + (b[11] ? {5'h0,  a, 11'b0} : 32'h0);
    p6 = (b[12] ? {4'h0,  a, 12'b0} : 32'h0) + (b[13] ? {3'h0,  a, 13'b0} : 32'h0);
    p7 = (b[14] ? {2'h0,  a, 14'b0} : 32'h0) + (b[15] ? {1'h0,  a, 15'b0} : 32'h0);
    return ((p0 + p1) + (p2 + p3)) + ((p4 + p5) + (p6 + p7));
  endfunction

  // ---- 2-stage pipelined Q0.16 blend (severs the 210 FO4 rast stitch) ---
  // Stage 0 -> s1_*_q (s0_en_i): f32->Q0.16 conversion + factor evaluation.
  // Stage 1 -> out_word_o (s1_en_i): shift-add Q0.16 product + blend op +
  // shift-sub *255 UNORM8 pack into a pure registered output flop.
  logic [15:0] src_c  [4], dst_c [4], k_c [4], sf_c [4], df_c [4];
  logic [7:0]  dst8_c [4];

  always_comb begin
    for (int c = 0; c < 4; c++) begin
      src_c[c]  = f_f32_q16(src_rgba_i[32*c +: 32]);
      k_c[c]    = f_f32_q16(bconst_i[32*c +: 32]);
      dst8_c[c] = dst_word_i[8*f_bpos(2'(c), is_bgra_i) +: 8];
      dst_c[c]  = {dst8_c[c], dst8_c[c]};
    end
    for (int c = 0; c < 4; c++) begin
      sf_c[c] = f_factor((c == 3) ? src_a_i : src_rgb_i, 2'(c), (c == 3),
                         src_c[c], dst_c[c], src_c[3], dst_c[3],
                         k_c[c], k_c[3]);
      df_c[c] = f_factor((c == 3) ? dst_a_i : dst_rgb_i, 2'(c), (c == 3),
                         src_c[c], dst_c[c], src_c[3], dst_c[3],
                         k_c[c], k_c[3]);
    end
  end

  logic [15:0] src_s1_q [4], dst_s1_q [4], sf_s1_q [4], df_s1_q [4];
  logic [7:0]  dst8_s1_q [4];
  logic [2:0]  op_rgb_s1_q, op_a_s1_q;
  logic [3:0]  wmask_s1_q;
  logic        bgra_s1_q;

  logic [7:0]  res8_w [4];
  logic [31:0] out_word_d;
  for (genvar gc = 0; gc < 4; gc++) begin : g_ch
    wire [31:0] ts_w = (f_mul16_sa(src_s1_q[gc], sf_s1_q[gc]) + 32'd32768) >> 16;
    wire [31:0] td_w = (f_mul16_sa(dst_s1_q[gc], df_s1_q[gc]) + 32'd32768) >> 16;
    wire [2:0]  op_w = (gc == 3) ? op_a_s1_q : op_rgb_s1_q;
    logic [15:0] rv_w;
    always_comb begin
      unique case (op_w)
        3'd0: rv_w = (ts_w + td_w > 32'd65535) ? 16'hFFFF : 16'(ts_w + td_w);
        3'd1: rv_w = (ts_w <= td_w) ? 16'h0000
                   : ((ts_w - td_w > 32'd65535) ? 16'hFFFF : 16'(ts_w - td_w));
        3'd2: rv_w = (td_w <= ts_w) ? 16'h0000
                   : ((td_w - ts_w > 32'd65535) ? 16'hFFFF : 16'(td_w - ts_w));
        3'd3: rv_w = (src_s1_q[gc] < dst_s1_q[gc]) ? src_s1_q[gc] : dst_s1_q[gc];
        3'd4: rv_w = (src_s1_q[gc] > dst_s1_q[gc]) ? src_s1_q[gc] : dst_s1_q[gc];
        default: rv_w = 16'h0000;
      endcase
    end
    // Exact rv * 255 = (rv << 8) - rv (0 multipliers!)
    wire [24:0] rv255_w = {1'b0, rv_w, 8'h00} - {9'h0, rv_w} + 25'd32768;
    assign res8_w[gc]   = wmask_s1_q[gc] ? rv255_w[23:16] : dst8_s1_q[gc];
  end
  assign out_word_d = bgra_s1_q
                    ? {res8_w[3], res8_w[0], res8_w[1], res8_w[2]}
                    : {res8_w[3], res8_w[2], res8_w[1], res8_w[0]};

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      for (int i = 0; i < 4; i++) begin
        src_s1_q[i]  <= '0;
        dst_s1_q[i]  <= '0;
        sf_s1_q[i]   <= '0;
        df_s1_q[i]   <= '0;
        dst8_s1_q[i] <= '0;
      end
      op_rgb_s1_q <= '0;
      op_a_s1_q   <= '0;
      wmask_s1_q  <= '0;
      bgra_s1_q   <= 1'b0;
      out_word_o  <= '0;
    end else begin
      if (s0_en_i) begin
        for (int i = 0; i < 4; i++) begin
          src_s1_q[i]  <= src_c[i];
          dst_s1_q[i]  <= dst_c[i];
          sf_s1_q[i]   <= sf_c[i];
          df_s1_q[i]   <= df_c[i];
          dst8_s1_q[i] <= dst8_c[i];
        end
        op_rgb_s1_q <= op_rgb_i;
        op_a_s1_q   <= op_a_i;
        wmask_s1_q  <= wmask_i;
        bgra_s1_q   <= is_bgra_i;
      end
      if (s1_en_i) begin
        out_word_o <= out_word_d;
      end
    end
  end

endmodule

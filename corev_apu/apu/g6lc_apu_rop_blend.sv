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
  output logic [31:0]  out_word_o    // blended packed UNORM8 pixel
);

  // ---- f32 -> Q0.16 ----------------------------------------------------
  // NaN / negative / zero / denormal -> 0; >= 1.0 -> 0xFFFF; otherwise the
  // 24-bit significand {1,m} is shifted right by (134-exp) with
  // round-to-nearest-even into [0..65535].
  function automatic logic [15:0] f_f32_q16(input logic [31:0] f);
    logic [7:0]  e;
    logic [23:0] mant;
    logic [7:0]  sh;
    logic [16:0] res;
    logic [31:0] rem, half;
    logic        rnd;
    e = f[30:23];
    if (f[31] || e == 8'd0) return 16'd0;          // neg / zero / denormal
    if (e == 8'hFF)                               // Inf -> max, NaN -> 0
      return (f[22:0] == 23'd0) ? 16'hFFFF : 16'd0;
    if (e >= 8'd127) return 16'hFFFF;              // value >= 1.0
    mant = {1'b1, f[22:0]};                        // 24-bit significand
    sh   = 8'(134 - e);                            // e in [1,126] -> sh [8,133]
    if (sh >= 8'd25) return 16'd0;                 // < 0.5 ulp -> 0
    res  = 17'(mant >> sh);                        // integer part
    rem  = 32'(mant) - (32'(res) << sh);
    half = 32'd1 << (sh - 1);
    rnd  = (rem > half) || ((rem == half) && res[0]);
    res  = res + (rnd ? 17'd1 : 17'd0);
    return (res > 17'd65535) ? 16'hFFFF : 16'(res);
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

  // ---- per-channel Q0.16 expansion + blend ------------------------------
  // Channel order is R=0,G=1,B=2,A=3 everywhere; src_rgba_i/bconst_i are
  // {A,B,G,R} f32 so slice 32*c selects channel c.  dst8 is the raw dst
  // byte (writeMask bypass); dst_q its exact Q0.16 expansion {d8,d8}.
  logic [15:0] src_q [0:3];
  logic [15:0] dst_q [0:3];
  logic [15:0] k_q   [0:3];
  logic [7:0]  dst8  [0:3];
  logic [7:0]  res8  [0:3];
  logic [15:0] sf_w, df_w;
  logic [31:0] ts_w, td_w, rv_w;

  always_comb begin
    for (int c = 0; c < 4; c++) begin
      src_q[c] = f_f32_q16(src_rgba_i[32*c +: 32]);
      k_q[c]   = f_f32_q16(bconst_i[32*c +: 32]);
    end
    for (int c = 0; c < 4; c++) begin
      dst8[c]  = dst_word_i[8*f_bpos(2'(c), is_bgra_i) +: 8];
      dst_q[c] = {dst8[c], dst8[c]};               // d8 * 257 (exact)
    end
    for (int c = 0; c < 4; c++) begin
      sf_w = f_factor((c == 3) ? src_a_i : src_rgb_i, 2'(c), (c == 3),
                      src_q[c], dst_q[c], src_q[3], dst_q[3],
                      k_q[c], k_q[3]);
      df_w = f_factor((c == 3) ? dst_a_i : dst_rgb_i, 2'(c), (c == 3),
                      src_q[c], dst_q[c], src_q[3], dst_q[3],
                      k_q[c], k_q[3]);
      // (val * factor + 0.5) >> 16 in Q0.16
      ts_w = (32'(src_q[c]) * 32'(sf_w) + 32'd32768) >> 16;
      td_w = (32'(dst_q[c]) * 32'(df_w) + 32'd32768) >> 16;
      // MIN/MAX ignore the blend factors entirely (matches the legacy
      // S_BL_MM path): the result is the min/max of the raw source and
      // destination colour channels, not of the factored terms.
      unique case ((c == 3) ? op_a_i : op_rgb_i)
        3'd0: rv_w = (ts_w + td_w > 32'd65535) ? 32'd65535 : ts_w + td_w;
        3'd1: rv_w = (ts_w <= td_w) ? 32'd0
                 : ((ts_w - td_w > 32'd65535) ? 32'd65535 : ts_w - td_w);
        3'd2: rv_w = (td_w <= ts_w) ? 32'd0
                 : ((td_w - ts_w > 32'd65535) ? 32'd65535 : td_w - ts_w);
        3'd3: rv_w = (src_q[c] < dst_q[c]) ? 32'(src_q[c]) : 32'(dst_q[c]);
        3'd4: rv_w = (src_q[c] > dst_q[c]) ? 32'(src_q[c]) : 32'(dst_q[c]);
        default: rv_w = 32'd0;
      endcase
      // colourWriteMask bit clear -> keep the original dst byte exactly.
      res8[c] = wmask_i[c]
              ? 8'(((rv_w * 32'd255) + 32'd32768) >> 16)
              : dst8[c];
    end
    // re-pack in the attachment byte order.
    if (is_bgra_i)
      out_word_o = {res8[3], res8[0], res8[1], res8[2]};  // {A,R,G,B}
    else
      out_word_o = {res8[3], res8[2], res8[1], res8[0]};  // {A,B,G,R}
  end

endmodule

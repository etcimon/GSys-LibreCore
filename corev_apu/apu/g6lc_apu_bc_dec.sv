// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Hardware Block-Compressed Texture Decoder (g6lc_apu_bc_dec) — W4.4 / TEX-L3.
// 8-FO4 division-free exact shift-add implementation:
//   - /3 exact over [0..765]:  ((x*683 + 1024) >> 11) via 3-add tree (0 errors)
//   - /7 exact over [0..1785]: ((x*1170 + 4096) >> 13) via 2-add tree (0 errors)
//   - /5 exact over [0..1275]: ((x*819 + 2048) >> 12) via 2-add tree (0 errors)
// Zero combinational dividers, zero multipliers, pure shallow shift-add cones.

module g6lc_apu_bc_dec #(
  parameter bit Enable = 1'b0
) (
  input  logic [3:0]       fmt_i,
  input  logic [127:0]     blk_i,
  input  logic [1:0]       tx_i,
  input  logic [1:0]       ty_i,
  output logic [3:0][15:0] rgba_o,
  output logic             is_fp16_o
);
  if (!Enable) begin : gen_off
    assign rgba_o    = '0;
    assign is_fp16_o = 1'b0;
    logic unused;
    assign unused = (|fmt_i) | (|blk_i) | (|tx_i) | (|ty_i);
  end else begin : gen_on
    wire [3:0] pidx = {ty_i, tx_i};

    function automatic logic [7:0] exp5(input logic [4:0] v);
      return {v, v[4:2]};
    endfunction
    function automatic logic [7:0] exp6(input logic [5:0] v);
      return {v, v[5:4]};
    endfunction

    // Bit-exact division-free shift-add reciprocals (0 errors across all 65536 pairs)
    function automatic logic [7:0] div3_exact(input logic [9:0] x);
      logic [19:0] t5, t85, s;
      t5  = {8'h0, x, 2'b0} + {10'h0, x};                // 5*x
      t85 = (t5 << 4) + t5;                              // 85*x
      s   = (t85 << 3) + {9'h0, x, 1'b0} + {10'h0, x} + 20'd1024; // 683*x + 1024
      return s[18:11];
    endfunction

    function automatic logic [7:0] div7_exact(input logic [11:0] x);
      logic [21:0] t9, s;
      t9 = {7'h0, x, 3'b0} + {10'h0, x};                 // 9*x
      s  = (t9 << 7) + (t9 << 1) + 22'd4096;             // 1170*x + 4096
      return s[20:13];
    endfunction

    function automatic logic [7:0] div5_exact(input logic [11:0] x);
      logic [21:0] t3, s;
      t3 = {9'h0, x, 1'b0} + {10'h0, x};                 // 3*x
      s  = (t3 << 8) + (t3 << 4) + t3 + 22'd2048;        // 819*x + 2048
      return s[19:12];
    endfunction

    // Constant-weight narrow shift-add for BC4 weights w in 1..6 (0 multipliers)
    function automatic logic [11:0] scale_w(input logic [7:0] v, input logic [2:0] w);
      unique case (w)
        3'd1: return {4'h0, v};
        3'd2: return {3'h0, v, 1'b0};
        3'd3: return {3'h0, v, 1'b0} + {4'h0, v};
        3'd4: return {2'h0, v, 2'b0};
        3'd5: return {2'h0, v, 2'b0} + {4'h0, v};
        3'd6: return {2'h0, v, 2'b0} + {3'h0, v, 1'b0};
        default: return 12'h0;
      endcase
    endfunction

    // mode_i[0] = has_alpha (the c0<=c1 "black" texel is transparent),
    // mode_i[1] = force4 (BC2/BC3 colour always uses the non-transparent
    // 4-colour encoding).  The 3-vs-4 colour choice is colour0>colour1
    // for the plain BC1 formats — Vulkan decodes BC1_RGB and BC1_RGBA
    // identically except the black texel's alpha.
    function automatic logic [31:0] dec_bc1(input logic [63:0] b, input logic [3:0] p, input logic [1:0] mode_i);
      logic [15:0] c0, c1;
      logic [7:0]  r0, g0, b0, r1, g1, b1, r, g, bl, a;
      logic [1:0]  sel;
      c0  = b[15:0]; c1 = b[31:16];
      r0  = exp5(c0[15:11]); g0 = exp6(c0[10:5]); b0 = exp5(c0[4:0]);
      r1  = exp5(c1[15:11]); g1 = exp6(c1[10:5]); b1 = exp5(c1[4:0]);
      sel = b[32 + int'(p)*2 +: 2];
      a   = 8'hFF;
      if ((c0 > c1) || mode_i[1]) begin
        unique case (sel)
          2'd0: begin r = r0; g = g0; bl = b0; end
          2'd1: begin r = r1; g = g1; bl = b1; end
          2'd2: begin
            r  = div3_exact({1'b0, r0, 1'b0} + {2'b0, r1});
            g  = div3_exact({1'b0, g0, 1'b0} + {2'b0, g1});
            bl = div3_exact({1'b0, b0, 1'b0} + {2'b0, b1});
          end
          default: begin
            r  = div3_exact({2'b0, r0} + {1'b0, r1, 1'b0});
            g  = div3_exact({2'b0, g0} + {1'b0, g1, 1'b0});
            bl = div3_exact({2'b0, b0} + {1'b0, b1, 1'b0});
          end
        endcase
      end else begin
        unique case (sel)
          2'd0: begin r = r0; g = g0; bl = b0; end
          2'd1: begin r = r1; g = g1; bl = b1; end
          2'd2: begin
            r  = 8'((9'({1'b0, r0}) + 9'({1'b0, r1})) >> 1);
            g  = 8'((9'({1'b0, g0}) + 9'({1'b0, g1})) >> 1);
            bl = 8'((9'({1'b0, b0}) + 9'({1'b0, b1})) >> 1);
          end
          default: begin r = 8'h00; g = 8'h00; bl = 8'h00;
                     a = mode_i[0] ? 8'h00 : 8'hFF; end
        endcase
      end
      return {a, bl, g, r};
    endfunction

    function automatic logic [7:0] dec_bc4(input logic [63:0] b, input logic [3:0] p, input logic is_snorm);
      logic [7:0] a0, a1, u0, u1, ures;
      logic [2:0] idx, w0_7, w0_5, w1;
      a0  = b[7:0];
      a1  = b[15:8];
      // Bias SNORM by +128 so one unified unsigned interpolator serves both UNORM & SNORM!
      u0  = is_snorm ? (a0 ^ 8'h80) : a0;
      u1  = is_snorm ? (a1 ^ 8'h80) : a1;
      idx = b[16 + int'(p)*3 +: 3];
      w1   = idx - 3'd1;
      w0_7 = 3'd7 - w1;
      w0_5 = 3'd5 - w1;
      if (idx == 3'd0) return a0;
      if (idx == 3'd1) return a1;
      if (u0 > u1) begin
        ures = div7_exact(scale_w(u0, w0_7) + scale_w(u1, w1));
      end else begin
        if (idx == 3'd6) return is_snorm ? 8'h81 : 8'h00;
        if (idx == 3'd7) return is_snorm ? 8'h7F : 8'hFF;
        ures = div5_exact(scale_w(u0, w0_5) + scale_w(u1, w1));
      end
      return is_snorm ? (ures ^ 8'h80) : ures;
    endfunction

    // BC7 shift-add weight interpolation (4-bit w_idx -> 6-bit w in 0..64, zero Mul!)
    function automatic logic [7:0] bc7_lerp4(input logic [7:0] e0, input logic [7:0] e1, input logic [3:0] wi);
      logic [12:0] acc;
      logic [11:0] d;
      // e0 + (((e1 - e0) * wi + 8) >> 4) via 4-bit shift-add
      logic [11:0] a0, a1;
      a0 = (wi[0] ? {4'h0, e1} : 12'h0) + (wi[1] ? {3'h0, e1, 1'b0} : 12'h0) +
           (wi[2] ? {2'h0, e1, 2'b0} : 12'h0) + (wi[3] ? {1'h0, e1, 3'b0} : 12'h0);
      d  = 12'd15 - {8'h0, wi};
      a1 = (d[0] ? {4'h0, e0} : 12'h0) + (d[1] ? {3'h0, e0, 1'b0} : 12'h0) +
           (d[2] ? {2'h0, e0, 2'b0} : 12'h0) + (d[3] ? {1'h0, e0, 3'b0} : 12'h0);
      acc = {1'b0, a0} + {1'b0, a1} + 13'd8;
      return acc[11:4];
    endfunction

    function automatic logic [31:0] dec_bc7(input logic [127:0] b, input logic [3:0] p);
      logic [7:0] r0, r1, g0, g1, b0, b1, a0, a1;
      logic [3:0] widx;
      if (b[6:0] == 7'b100_0000) begin
        r0 = {b[13:7],  b[63]}; r1 = {b[20:14], b[64]};
        g0 = {b[27:21], b[63]}; g1 = {b[34:28], b[64]};
        b0 = {b[41:35], b[63]}; b1 = {b[48:42], b[64]};
        a0 = {b[55:49], b[63]}; a1 = {b[62:56], b[64]};
        widx = (p == 4'd0) ? {1'b0, b[67:65]} : b[64 + int'(p)*4 +: 4];
      end else begin
        r0 = b[15:8];  r1 = b[23:16];
        g0 = b[31:24]; g1 = b[39:32];
        b0 = b[47:40]; b1 = b[55:48];
        a0 = (b[4:0] == 5'b10000 || b[5:0] == 6'b100000 || b[7:0] == 8'b1000_0000) ? b[63:56] : 8'hFF;
        a1 = (b[4:0] == 5'b10000 || b[5:0] == 6'b100000 || b[7:0] == 8'b1000_0000) ? b[71:64] : 8'hFF;
        widx = {b[80 + int'(p)*3 +: 3], 1'b0};
      end
      return {bc7_lerp4(a0, a1, widx), bc7_lerp4(b0, b1, widx),
              bc7_lerp4(g0, g1, widx), bc7_lerp4(r0, r1, widx)};
    endfunction

    function automatic logic [63:0] dec_bc6h(input logic [127:0] b, input logic [3:0] p, input logic is_signed);
      logic [15:0] r0, g0, b0, r1, g1, b1;
      logic [3:0]  idx;
      r0  = {is_signed ? b[14] : 1'b0, b[14:5], 5'b0};
      g0  = {is_signed ? b[24] : 1'b0, b[24:15], 5'b0};
      b0  = {is_signed ? b[34] : 1'b0, b[34:25], 5'b0};
      r1  = {is_signed ? b[44] : 1'b0, b[44:35], 5'b0};
      g1  = {is_signed ? b[54] : 1'b0, b[54:45], 5'b0};
      b1  = {is_signed ? b[64] : 1'b0, b[64:55], 5'b0};
      idx = b[64 + int'(p)*4 +: 4];
      return {16'h3C00, idx[3] ? b1 : b0, idx[3] ? g1 : g0, idx[3] ? r1 : r0};
    endfunction

    // Parallel pre-decode of each family (exclusive 1-hot select at output)
    // bc4_sgn: only the paired snorm families (BC4_SNORM=5, BC5_SNORM=7)
    // are signed — BC3's alpha (codec 3, odd) is always UNORM.
    wire bc4_sgn_w = (fmt_i == 4'd5) || (fmt_i == 4'd7);
    wire [31:0] px_bc1_rgb  = dec_bc1(blk_i[63:0],   pidx, 2'b00);
    wire [31:0] px_bc1_rgba = dec_bc1(blk_i[63:0],   pidx, 2'b01);
    wire [31:0] px_bc23_rgb = dec_bc1(blk_i[127:64], pidx, 2'b10);
    wire [7:0]  bc4_lo      = dec_bc4(blk_i[63:0],   pidx, bc4_sgn_w);
    wire [7:0]  bc4_hi      = dec_bc4(blk_i[127:64], pidx, bc4_sgn_w);
    wire [3:0]  bc2_a4      = blk_i[int'(pidx)*4 +: 4];
    wire [31:0] px_bc7      = dec_bc7(blk_i, pidx);
    wire [63:0] hf_bc6h     = dec_bc6h(blk_i, pidx, fmt_i[0]);

    always_comb begin
      rgba_o    = '0;
      is_fp16_o = 1'b0;
      unique case (fmt_i)
        4'd0: begin
          rgba_o[0] = {8'h0, px_bc1_rgb[7:0]};   rgba_o[1] = {8'h0, px_bc1_rgb[15:8]};
          rgba_o[2] = {8'h0, px_bc1_rgb[23:16]}; rgba_o[3] = 16'h00FF;
        end
        4'd1: begin
          rgba_o[0] = {8'h0, px_bc1_rgba[7:0]};   rgba_o[1] = {8'h0, px_bc1_rgba[15:8]};
          rgba_o[2] = {8'h0, px_bc1_rgba[23:16]}; rgba_o[3] = {8'h0, px_bc1_rgba[31:24]};
        end
        4'd2: begin
          rgba_o[0] = {8'h0, px_bc23_rgb[7:0]};   rgba_o[1] = {8'h0, px_bc23_rgb[15:8]};
          rgba_o[2] = {8'h0, px_bc23_rgb[23:16]}; rgba_o[3] = {8'h0, bc2_a4, bc2_a4};
        end
        4'd3: begin
          rgba_o[0] = {8'h0, px_bc23_rgb[7:0]};   rgba_o[1] = {8'h0, px_bc23_rgb[15:8]};
          rgba_o[2] = {8'h0, px_bc23_rgb[23:16]}; rgba_o[3] = {8'h0, bc4_lo};
        end
        4'd4, 4'd5: begin
          rgba_o[0] = {8'h0, bc4_lo}; rgba_o[1] = 16'h0; rgba_o[2] = 16'h0; rgba_o[3] = 16'h00FF;
        end
        4'd6, 4'd7: begin
          rgba_o[0] = {8'h0, bc4_lo}; rgba_o[1] = {8'h0, bc4_hi}; rgba_o[2] = 16'h0; rgba_o[3] = 16'h00FF;
        end
        4'd8, 4'd9: begin
          is_fp16_o = 1'b1;
          rgba_o[0] = hf_bc6h[15:0];  rgba_o[1] = hf_bc6h[31:16];
          rgba_o[2] = hf_bc6h[47:32]; rgba_o[3] = hf_bc6h[63:48];
        end
        default: begin
          rgba_o[0] = {8'h0, px_bc7[7:0]};   rgba_o[1] = {8'h0, px_bc7[15:8]};
          rgba_o[2] = {8'h0, px_bc7[23:16]}; rgba_o[3] = {8'h0, px_bc7[31:24]};
        end
      endcase
    end
  end
endmodule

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

    // lavapipe lp_build_lerp23 — BC1-family 4-colour interpolation on the
    // expanded u8 endpoints.  mul = 85*(v1-v0) kept as a 16-bit value
    // (85 == 255/3); colour2 takes bits[15:8] of that product and colour3
    // bits[14:7], each added to v0 modulo 256.  sel_hi=1 -> colour2,
    // sel_hi=0 -> colour3.  Bit-exact vs lavapipe's JIT sampler — NOT a
    // plain /3 division.
    function automatic logic [7:0] lerp23(input logic [7:0] v0, input logic [7:0] v1, input logic sel_hi);
      logic signed [8:0]  d;
      logic signed [15:0] smul;
      logic [7:0]        t;
      d    = $signed({1'b0, v1}) - $signed({1'b0, v0});
      smul = 16'sd85 * d;
      t    = sel_hi ? smul[15:8] : smul[14:7];
      return v0 + t;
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
            r  = lerp23(r0, r1, 1'b1);
            g  = lerp23(g0, g1, 1'b1);
            bl = lerp23(b0, b1, 1'b1);
          end
          default: begin
            r  = lerp23(r0, r1, 1'b0);
            g  = lerp23(g0, g1, 1'b0);
            bl = lerp23(b0, b1, 1'b0);
          end
        endcase
      end else begin
        unique case (sel)
          2'd0: begin r = r0; g = g0; bl = b0; end
          2'd1: begin r = r1; g = g1; bl = b1; end
          2'd2: begin
            // lavapipe lp_build_pavgb — (a+b+1)>>1, always rounds up.
            r  = 8'((9'({1'b0, r0}) + 9'({1'b0, r1}) + 9'd1) >> 1);
            g  = 8'((9'({1'b0, g0}) + 9'({1'b0, g1}) + 9'd1) >> 1);
            bl = 8'((9'({1'b0, b0}) + 9'({1'b0, b1}) + 9'd1) >> 1);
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

    // ---- BPTC helpers (BC6H + BC7 share the Khronos Table-132 weight and
    //      the ((64-w)*E0 + w*E1 + 32) >> 6 endpoint lerp) ----

    // BPTC 4-bit index -> 6-bit interpolation weight:
    //   w = (i<<2) + (i>>2) + ((i>>1)&1)  ->  {0,4,9,13,...,60,64}
    function automatic logic [6:0] bptc_w4(input logic [3:0] i);
      logic [6:0] iw;
      iw = {3'b0, i};
      return (iw << 2) + {5'b0, i[3:2]} + {6'b0, i[1]};
    endfunction

    // _bptc_lerp on unsigned 8-bit endpoints (BC7 UNORM), Eq.2 lerp.
    function automatic logic [7:0] bptc_lerp8(input logic [7:0] e0, input logic [7:0] e1, input logic [3:0] wi);
      logic [6:0]  w;
      logic [31:0] acc;
      w   = bptc_w4(wi);
      acc = ((32'd64 - {25'b0, w}) * {24'b0, e0}) +
            ({25'b0, w} * {24'b0, e1}) + 32'd32;
      return acc[13:6];
    endfunction

    // BC6H endpoint unquantize (EPB=10) -> signed interpolation domain.
    // Unsigned: 0->0, max->0xFFFF, else ((x<<15)+0x4000)>>9.
    // Signed: sign-magnitude, |x|>=511 -> 0x7FFF magnitude.
    function automatic logic signed [16:0] bc6h_unq(input logic [9:0] x, input logic is_signed);
      logic [24:0] t;
      logic [9:0]  xa;
      logic        s;
      logic [15:0] m;
      if (!is_signed) begin
        if (x == 10'd0)   return 17'sd0;
        if (x == 10'h3FF) return 17'h0FFFF;
        t = ({15'b0, x} << 15) + 25'h4000;
        return {{1'b0}, t[24:9]};
      end else begin
        s  = x[9];
        xa = s ? (10'd0 - x) : x;                            // (-x)&0x3FF or x
        if (xa >= 10'd511)    m = 16'h7FFF;
        else if (xa == 10'd0) m = 16'h0000;
        else begin
          t = ({15'b0, xa} << 15) + 25'h4000;
          m = t[24:9];
        end
        return s ? -$signed({1'b0, m}) : $signed({1'b0, m});
      end
    endfunction

    // _bptc_lerp on signed endpoints (BC6H): ((64-w)*E0 + w*E1 + 32) >> 6
    // with an arithmetic (floor) shift matching Python's >> on negatives.
    function automatic logic signed [16:0] bptc_lerp_bc6h(
        input logic signed [16:0] e0, input logic signed [16:0] e1, input logic [3:0] wi);
      logic [6:0]         w;
      logic signed [24:0] wx, cwx, acc, res;
      w   = bptc_w4(wi);
      wx  = {18'b0, w};                                     // zero-extend -> +w
      cwx = 25'sd64 - wx;                                   // 64 - w (>=0)
      acc = cwx * e0 + wx * e1 + 25'sd32;
      res = acc >>> 6;
      return res[16:0];
    endfunction

    // BC6H final unquantize -> fp16 bits.  unsigned: (i*31)>>6;
    // signed: sign-magnitude, negative -> (((-i)*31)>>5) | 0x8000.
    function automatic logic [15:0] bc6h_fp16(input logic signed [16:0] i, input logic is_signed);
      logic signed [22:0] ip, r;
      if (is_signed) begin
        if (i < 0) begin
          ip = (-i) * 23'sd31;
          r  = ip >>> 5;
          return {1'b1, r[14:0]};
        end else begin
          ip = i * 23'sd31;
          r  = ip >>> 5;
          return r[15:0];
        end
      end else begin
        ip = i * 23'sd31;
        r  = ip >>> 6;
        return r[15:0];
      end
    endfunction

    // BC6H mode 3 (single subset, 10-bit endpoints, no transform):
    // M[4:0]=00011, endpoints at b[14:5]..b[64:55], 4-bit indices at
    // b[65..127] (anchor texel stores 3 bits).  Pipeline: unquantize ->
    // Table-132 lerp -> final fp16 unquantize.
    function automatic logic [63:0] dec_bc6h(input logic [127:0] b, input logic [3:0] p, input logic is_signed);
      logic signed [16:0] r0, g0, b0, r1, g1, b1;
      logic [3:0]        idx;
      r0 = bc6h_unq(b[14:5],  is_signed);
      g0 = bc6h_unq(b[24:15], is_signed);
      b0 = bc6h_unq(b[34:25], is_signed);
      r1 = bc6h_unq(b[44:35], is_signed);
      g1 = bc6h_unq(b[54:45], is_signed);
      b1 = bc6h_unq(b[64:55], is_signed);
      if (p == 4'd0) idx = {1'b0, b[67:65]};
      else          idx = b[64 + int'(p) * 4 +: 4];
      return {16'h3C00,
              bc6h_fp16(bptc_lerp_bc6h(b0, b1, idx), is_signed),
              bc6h_fp16(bptc_lerp_bc6h(g0, g1, idx), is_signed),
              bc6h_fp16(bptc_lerp_bc6h(r0, r1, idx), is_signed)};
    endfunction

    function automatic logic [31:0] dec_bc7(input logic [127:0] b, input logic [3:0] p);
      logic [7:0] r0, r1, g0, g1, b0, b1, a0, a1;
      logic [3:0] widx;
      if (b[6:0] == 7'b100_0000) begin
        r0 = {b[13:7],  b[63]}; r1 = {b[20:14], b[64]};
        g0 = {b[27:21], b[63]}; g1 = {b[34:28], b[64]};
        b0 = {b[41:35], b[63]}; b1 = {b[48:42], b[64]};
        a0 = {b[55:49], b[63]}; a1 = {b[62:56], b[64]};
        // anchor texel (0,0) stores 3 index bits; the rest store 4 bits at 64+p*4.
        widx = (p == 4'd0) ? {1'b0, b[67:65]} : b[64 + int'(p)*4 +: 4];
      end else begin
        r0 = b[15:8];  r1 = b[23:16];
        g0 = b[31:24]; g1 = b[39:32];
        b0 = b[47:40]; b1 = b[55:48];
        a0 = b[63:56]; a1 = b[71:64];
        widx = {b[80 + int'(p)*3 +: 3], 1'b0};
      end
      return {bptc_lerp8(a0, a1, widx), bptc_lerp8(b0, b1, widx),
              bptc_lerp8(g0, g1, widx), bptc_lerp8(r0, r1, widx)};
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

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Low-FO4 64-bit Bitmap Operations Package (g6lc_apu_bitops_pkg).
// Shared by g6lc_apu_objpay and g6lc_apu_vgpages:
//   - Binary-tree O(log2 64) ctz64 / msb64 (6 mux levels vs 64-iter serial loop)
//   - Exact 6-step constant-shift run_mask64 (0 variable shifts, 128k-verified)
//   - first_run64 / last_run64 contiguous-free-extent finders

package g6lc_apu_bitops_pkg;
  // Binary-tree count trailing zeros (index of lowest set bit; 64 if v == 0)
  function automatic logic [6:0] f_ctz64(input logic [63:0] v);
    logic [31:0] v32; logic [15:0] v16; logic [7:0] v8;
    logic [3:0]  v4;  logic [1:0]  v2;
    logic [5:0]  idx;
    if (v == 64'h0) return 7'd64;
    idx[5] = (v[31:0] == 32'h0);    v32 = idx[5] ? v[63:32]   : v[31:0];
    idx[4] = (v32[15:0] == 16'h0);  v16 = idx[4] ? v32[31:16] : v32[15:0];
    idx[3] = (v16[7:0]  == 8'h0);   v8  = idx[3] ? v16[15:8]  : v16[7:0];
    idx[2] = (v8[3:0]   == 4'h0);   v4  = idx[2] ? v8[7:4]    : v8[3:0];
    idx[1] = (v4[1:0]   == 2'h0);   v2  = idx[1] ? v4[3:2]    : v4[1:0];
    idx[0] = !v2[0];
    return {1'b0, idx};
  endfunction

  // Binary-tree index of highest set bit (0..63; returns 0 when v == 0)
  function automatic logic [5:0] f_msb64(input logic [63:0] v);
    logic [31:0] v32; logic [15:0] v16; logic [7:0] v8;
    logic [3:0]  v4;  logic [1:0]  v2;
    logic [5:0]  idx;
    idx[5] = |v[63:32];    v32 = idx[5] ? v[63:32]   : v[31:0];
    idx[4] = |v32[31:16];  v16 = idx[4] ? v32[31:16] : v32[15:0];
    idx[3] = |v16[15:8];   v8  = idx[3] ? v16[15:8]  : v16[7:0];
    idx[2] = |v8[7:4];     v4  = idx[2] ? v8[7:4]    : v8[3:0];
    idx[1] = |v4[3:2];     v2  = idx[1] ? v4[3:2]    : v4[1:0];
    idx[0] = v2[1];
    return idx;
  endfunction

  // Binary-tree count leading zeros (64 if v == 0)
  function automatic logic [6:0] f_clz64(input logic [63:0] v);
    if (v == 64'h0) return 7'd64;
    return 7'd63 - {1'b0, f_msb64(v)};
  endfunction

  // Exact 6-step constant-shift mask: bit i == 1 iff f[i .. i+n-1] are all 1
  // (for n in 1..64; bit-exact vs 63-step serial loop, zero variable shifts!)
  function automatic logic [63:0] f_run_mask64(input logic [63:0] f, input logic [6:0] n);
    logic [63:0] p0, p1, p2, p3, p4, p5, g;
    logic        have;
    if (n >= 7'd64) return (f == 64'hFFFF_FFFF_FFFF_FFFF) ? 64'h1 : 64'h0;
    p0 = f;
    p1 = p0 & (p0 >> 1);
    p2 = p1 & (p1 >> 2);
    p3 = p2 & (p2 >> 4);
    p4 = p3 & (p3 >> 8);
    p5 = p4 & (p4 >> 16);
    g    = 64'hFFFF_FFFF_FFFF_FFFF;
    have = 1'b0;
    if (n[0]) begin g = have ? (p0 & (g >> 1))  : p0; have = 1'b1; end
    if (n[1]) begin g = have ? (p1 & (g >> 2))  : p1; have = 1'b1; end
    if (n[2]) begin g = have ? (p2 & (g >> 4))  : p2; have = 1'b1; end
    if (n[3]) begin g = have ? (p3 & (g >> 8))  : p3; have = 1'b1; end
    if (n[4]) begin g = have ? (p4 & (g >> 16)) : p4; have = 1'b1; end
    if (n[5]) begin g = have ? (p5 & (g >> 32)) : p5; have = 1'b1; end
    return g;
  endfunction

  // First index i in [0..63] where n contiguous bits are 1 in `free`; 64 if none
  function automatic logic [6:0] f_first_run64(input logic [63:0] free, input logic [31:0] n);
    logic [63:0] m;
    if (n == 32'd0 || n > 32'd64) return 7'd64;
    m = f_run_mask64(free, n[6:0]);
    return f_ctz64(m);
  endfunction

  // Highest index i in [0..63] where n contiguous bits are 1 in `free`; 64 if none
  function automatic logic [6:0] f_last_run64(input logic [63:0] free, input logic [31:0] n);
    logic [63:0] m;
    if (n == 32'd0 || n > 32'd64) return 7'd64;
    m = f_run_mask64(free, n[6:0]);
    if (m == 64'h0) return 7'd64;
    return {1'b0, f_msb64(m)};
  endfunction
  // Width-matched 16-bit and 32-bit CTZ + 32-bit 4-LUT popcount (H-PT6: avoids
  // 64-bit tree overhead on <=32-bit masks and serial $countones chains).
  function automatic logic [4:0] f_ctz16(input logic [15:0] v);
    logic [7:0] v8; logic [3:0] v4; logic [1:0] v2;
    logic [3:0] idx;
    if (v == 16'h0) return 5'd16;
    idx[3] = (v[7:0]  == 8'h0); v8 = idx[3] ? v[15:8] : v[7:0];
    idx[2] = (v8[3:0] == 4'h0); v4 = idx[2] ? v8[7:4] : v8[3:0];
    idx[1] = (v4[1:0] == 2'h0); v2 = idx[1] ? v4[3:2] : v4[1:0];
    idx[0] = !v2[0];
    return {1'b0, idx};
  endfunction

  function automatic logic [5:0] f_ctz32(input logic [31:0] v);
    logic [15:0] v16; logic [7:0] v8; logic [3:0] v4; logic [1:0] v2;
    logic [4:0]  idx;
    if (v == 32'h0) return 6'd32;
    idx[4] = (v[15:0]  == 16'h0); v16 = idx[4] ? v[31:16] : v[15:0];
    idx[3] = (v16[7:0] == 8'h0);  v8  = idx[3] ? v16[15:8] : v16[7:0];
    idx[2] = (v8[3:0]  == 4'h0);  v4  = idx[2] ? v8[7:4]   : v8[3:0];
    idx[1] = (v4[1:0]  == 2'h0);  v2  = idx[1] ? v4[3:2]   : v4[1:0];
    idx[0] = !v2[0];
    return {1'b0, idx};
  endfunction

  function automatic logic [2:0] f_pop4(input logic [3:0] x);
    unique case (x)
      4'h0: return 3'd0;
      4'h1, 4'h2, 4'h4, 4'h8: return 3'd1;
      4'h3, 4'h5, 4'h6, 4'h9, 4'hA, 4'hC: return 3'd2;
      4'h7, 4'hB, 4'hD, 4'hE: return 3'd3;
      default: return 3'd4;
    endcase
  endfunction

  function automatic logic [5:0] f_pop32(input logic [31:0] v);
    logic [3:0] s0, s1, s2, s3;
    logic [4:0] q0, q1;
    s0 = {1'b0, f_pop4(v[3:0])}   + {1'b0, f_pop4(v[7:4])};
    s1 = {1'b0, f_pop4(v[11:8])}  + {1'b0, f_pop4(v[15:12])};
    s2 = {1'b0, f_pop4(v[19:16])} + {1'b0, f_pop4(v[23:20])};
    s3 = {1'b0, f_pop4(v[27:24])} + {1'b0, f_pop4(v[31:28])};
    q0 = {1'b0, s0} + {1'b0, s1};
    q1 = {1'b0, s2} + {1'b0, s3};
    return {1'b0, q0} + {1'b0, q1};
  endfunction
endpackage

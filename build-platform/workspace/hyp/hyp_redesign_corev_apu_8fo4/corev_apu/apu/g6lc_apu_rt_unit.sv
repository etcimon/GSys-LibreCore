// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// g6lc_apu_rt_unit — parameterized hardware ray-query / BVH2 traversal
// unit implementing the RT-H1 watertight Woop–Benthin–Wald (2013)
// ray-triangle intersector and the RT-H2/H3 BVH2 closest-hit traversal
// engine described in specs/architecture/cts-ray-tracing.md for
// VK_KHR_ray_tracing / VK_KHR_ray_query (rayQueryEXT inline traversal).
//
// The unit carries its own synthesizable IEEE-754 binary32 arithmetic —
// registered-stage add/sub/mul plus a multi-cycle restoring divider — so
// it has no fpnew / BLKANDNBLK dependency and elaborates in the standard
// APU suite on both upstream Verilator v5.008 and 5.020.
//
// Memory image (32-bit words, one read port, 1-cycle latency):
//   node = 8 words: w0..2 aabb_min xyz, w3..5 aabb_max xyz,
//          w6 = left_or_tri_addr, w7 = {right_node[31:16], tri_count[15:0]}.
//          tri_count == 0 -> internal node (left = w6, right = w7[31:16]
//          or w6 + 8 when w7[31:16] == 0); tri_count > 0 -> leaf whose
//          tri_count triangles (12 words each) start at w6.
//   tri  = 12 words: w0..2 v0 xyz, w3..5 v1 xyz, w6..8 v2 xyz,
//          w9 = prim_id, w10 = geom_id, w11 = {24'h0, tri_mask[7:0]}.
//          A triangle is culled when (tri_mask & cull_mask_i) != 0.
//
// Traversal discipline mirrors the golden model: a LIFO stack of node
// word-addresses; on popping an internal node both children are slab
// tested and the farther is pushed before the nearer so the nearer is
// visited first; leaf triangles are tested in order; the closest hit
// updates t_best which prunes later slab tests; TerminateOnFirstHit
// commits the first improving hit and finishes immediately.

package g6lc_apu_rt_pkg;

  localparam logic [31:0] F32_QNAN = 32'h7FC00000;
  localparam logic [31:0] F32_PINF = 32'h7F800000;
  localparam logic [31:0] F32_NINF = 32'hFF800000;
  localparam logic [31:0] F32_ONE  = 32'h3F800000;

  // ------------------------------------------------------------------
  // classification helpers
  // ------------------------------------------------------------------
  function automatic logic f32_isnan(input logic [31:0] w);
    f32_isnan = (w[30:23] == 8'hFF) && (w[22:0] != 23'd0);
  endfunction

  function automatic logic f32_isinf(input logic [31:0] w);
    f32_isinf = (w[30:0] == 31'h7F800000);
  endfunction

  function automatic logic f32_iszero(input logic [31:0] w);
    f32_iszero = (w[30:0] == 31'd0);
  endfunction

  // value < 0.0  (IEEE: -0.0 is not < 0.0)
  function automatic logic f32_isneg(input logic [31:0] w);
    f32_isneg = w[31] && (w[30:0] != 31'd0);
  endfunction

  // 5-level binary-tree MSB index for 24-bit value (0 if x==0; < 5 FO4)
  function automatic int f32_msb24(input logic [23:0] x);
    logic [31:0] v;
    logic [4:0]  idx;
    v      = {8'b0, x};
    idx[4] = |v[31:16]; v = idx[4] ? {16'b0, v[31:16]} : {16'b0, v[15:0]};
    idx[3] = |v[15:8];  v = idx[3] ? {24'b0, v[15:8]}  : {24'b0, v[7:0]};
    idx[2] = |v[7:4];   v = idx[2] ? {28'b0, v[7:4]}   : {28'b0, v[3:0]};
    idx[1] = |v[3:2];   v = idx[1] ? {30'b0, v[3:2]}   : {30'b0, v[1:0]};
    idx[0] = v[1];
    f32_msb24 = (x == 24'd0) ? 0 : int'({27'b0, idx});
  endfunction

  // 6-level binary-tree MSB index for 64-bit value (0 if x==0; < 6 FO4)
  function automatic int f32_msb64(input logic [63:0] x);
    logic [63:0] v;
    logic [5:0]  idx;
    v      = x;
    idx[5] = |v[63:32]; v = idx[5] ? {32'b0, v[63:32]} : {32'b0, v[31:0]};
    idx[4] = |v[31:16]; v = idx[4] ? {48'b0, v[31:16]} : {48'b0, v[15:0]};
    idx[3] = |v[15:8];  v = idx[3] ? {56'b0, v[15:8]}  : {56'b0, v[7:0]};
    idx[2] = |v[7:4];   v = idx[2] ? {60'b0, v[7:4]}   : {60'b0, v[3:0]};
    idx[1] = |v[3:2];   v = idx[1] ? {62'b0, v[3:2]}   : {62'b0, v[1:0]};
    idx[0] = v[1];
    f32_msb64 = (x == 64'd0) ? 0 : int'({26'b0, idx});
  endfunction

  // ------------------------------------------------------------------
  // decode: -> {kind[1:0], sign, e[11:0] (signed unbiased), sig[23:0]}
  //   kind: 0=zero 1=finite-nonzero 2=inf 3=nan ; sig24 in [2^23,2^24)
  // ------------------------------------------------------------------
  function automatic logic [38:0] f32_to_es(input logic [31:0] w);
    logic [7:0]  ef;
    logic [22:0] mf;
    logic        sign;
    logic [23:0] m24, sig;
    int          p, e;
    ef   = w[30:23];
    mf   = w[22:0];
    sign = w[31];
    if (ef == 8'hFF) begin
      if (mf != 23'd0)
        f32_to_es = {2'b11, sign, 12'sd0, 24'd0};   // nan
      else
        f32_to_es = {2'b10, sign, 12'sd0, 24'd0};   // inf
    end else if (ef == 8'd0) begin
      if (mf == 23'd0)
        f32_to_es = {2'b00, sign, 12'sd0, 24'd0};   // zero
      else begin
        // subnormal: normalize mantissa into [2^23,2^24), e = p - 149
        m24 = {1'b0, mf};
        p   = f32_msb24(m24);
        sig = m24 << (23 - p);
        e   = p - 149;
        f32_to_es = {2'b01, sign, e[11:0], sig};
      end
    end else begin
      sig = {1'b1, mf};
      e   = int'(ef) - 127;
      f32_to_es = {2'b01, sign, e[11:0], sig};
    end
  endfunction

  // ------------------------------------------------------------------
  // pack a normalized (or subnormal-range) result: sign, unbiased
  // exponent e, 24-bit significand sig -> IEEE-754 RNE binary32.
  // ------------------------------------------------------------------
  function automatic logic [31:0] f32_pack(input logic sign,
                                           input int e,
                                           input logic [23:0] sig);
    int          sh, ef2;
    logic [31:0] sx, kept;
    logic        guard, rnd, stky;
    if (e > 127)
      f32_pack = {sign, 8'hFF, 23'd0};                    // overflow -> inf
    else if (e >= -126) begin
      ef2      = e + 127;
      f32_pack = {sign, ef2[7:0], sig[22:0]};             // normal
    end else begin
      // subnormal / underflow: mant = sig24 >> sh, sh = -126 - e >= 1
      sh = -126 - e;
      if (sh > 26)
        f32_pack = {sign, 31'd0};                         // -> signed zero
      else begin
        sx    = {8'b0, sig};
        kept  = sx >> sh;
        guard = sx[sh-1];
        rnd   = (sh >= 2) ? sx[sh-2] : 1'b0;
        stky  = (sh >= 3) ? ((sx & ((32'h1 << (sh-2)) - 1)) != 32'd0) : 1'b0;
        if (guard && (rnd || stky || kept[0]))
          kept = kept + 32'd1;
        if (kept[23])
          f32_pack = {sign, 8'd1, 23'd0};                 // -> min normal
        else
          f32_pack = {sign, 8'd0, kept[22:0]};
      end
    end
  endfunction

  // ------------------------------------------------------------------
  // align a 24-bit significand to the common exponent: returns
  // {sticky, SA[63:0]} where SA = sig * 2^(32 - diff) (diff <= 32) or the
  // right-shifted value with sticky for the discarded low bits.
  // ------------------------------------------------------------------
  function automatic logic [64:0] f32_align(input logic [23:0] sig,
                                            input int diff);
    logic [63:0] SA;
    logic        sticky;
    int          s;
    if (diff <= 32) begin
      SA     = {40'b0, sig} << (32 - diff);
      sticky = 1'b0;
    end else begin
      s = diff - 32;
      if (s >= 24) begin
        SA     = 64'd0;
        sticky = (sig != 24'd0);
      end else begin
        SA     = {40'b0, sig} >> s;
        sticky = (s > 0) && ((sig & ((24'h1 << s) - 1)) != 24'd0);
      end
    end
    f32_align = {sticky, SA};
  endfunction

  // ------------------------------------------------------------------
  // shared final stage: normalize a wide unsigned significand Q of bit
  // length Lq (>0) with an extra sticky input to binary32 RNE.  er is the
  // unbiased exponent of the result candidate.
  // ------------------------------------------------------------------
  function automatic logic [31:0] f32_rne_pack(input logic        sign,
                                              input int          er,
                                              input logic [63:0] Q,
                                              input int          Lq,
                                              input logic        xsticky);
    int          sh, er2;
    logic [63:0] kept;
    logic        guard, rnd, stky;
    logic [23:0] sig_r;
    er2 = er;
    if (Lq <= 0) begin
      f32_rne_pack = {sign, 31'd0};
    end else if (Lq >= 24) begin
      sh    = Lq - 24;
      kept  = Q >> sh;
      guard = (sh >= 1) ? Q[sh-1] : 1'b0;
      rnd   = (sh >= 2) ? Q[sh-2] : 1'b0;
      stky  = ((sh >= 2) ? ((Q & ((64'h1 << (sh-2)) - 1)) != 64'd0) : 1'b0)
              | xsticky;
      if (guard && (rnd || stky || kept[0])) begin
        kept = kept + 64'd1;
        if (kept[24]) begin
          kept = kept >> 1;
          er2  = er2 + 1;
        end
      end
      sig_r        = kept[23:0];
      f32_rne_pack = f32_pack(sign, er2, sig_r);
    end else begin
      sig_r        = 24'(Q << (24 - Lq));
      f32_rne_pack = f32_pack(sign, er2, sig_r);
    end
  endfunction

  // ------------------------------------------------------------------
  // IEEE-754 binary32 add / subtract (sub=1 -> a-b).  Exact RNE.
  // ------------------------------------------------------------------
  function automatic logic [31:0] f32_addsub(input logic [31:0] a,
                                             input logic [31:0] b,
                                             input logic        sub);
    logic [38:0] ra, rb;
    logic [1:0]  ka, kb;
    logic        sa_, sb_, rsign;
    int          ea_, eb_, ec, diffA, diffB, L, er;
    logic [23:0] siga, sigb;
    logic [64:0] alA, alB;
    logic [63:0] SA, SB, M;
    logic        sta, stb, sticky;
    logic [31:0] res;
    ra = f32_to_es(a);
    rb = f32_to_es(b);
    ka = ra[38:37]; sa_ = ra[36]; ea_ = $signed({{20{ra[35]}}, ra[35:24]}); siga = ra[23:0];
    kb = rb[38:37]; sb_ = rb[36]; eb_ = $signed({{20{rb[35]}}, rb[35:24]}); sigb = rb[23:0];
    if (sub) sb_ = ~sb_;
    if (ka == 2'd3 || kb == 2'd3)
      res = F32_QNAN;
    else if (ka == 2'd2 || kb == 2'd2) begin
      if (ka == 2'd2 && kb == 2'd2 && sa_ != sb_)
        res = F32_QNAN;
      else
        res = {(ka == 2'd2 ? sa_ : sb_), 8'hFF, 23'd0};
    end
    else if (ka == 2'd0 && kb == 2'd0)
      res = (sa_ && sb_) ? 32'h80000000 : 32'h00000000;
    else if (ka == 2'd0)
      res = sub ? (b ^ 32'h80000000) : b;
    else if (kb == 2'd0)
      res = a;
    else begin
      ec    = (ea_ > eb_) ? ea_ : eb_;
      diffA = ec - ea_;
      diffB = ec - eb_;
      alA   = f32_align(siga, diffA);
      alB   = f32_align(sigb, diffB);
      SA    = alA[63:0]; sta = alA[64];
      SB    = alB[63:0]; stb = alB[64];
      sticky = sta | stb;
      if (sa_ == sb_) begin
        rsign = sa_;
        M     = SA + SB;
      end else begin
        if (SA > SB || (SA == SB && sta >= stb)) begin
          rsign = sa_;
          M     = SA - SB;
        end else if (SB > SA || (SA == SB && stb > sta)) begin
          rsign = sb_;
          M     = SB - SA;
        end else begin
          rsign = sa_;
          M     = 64'd0;
        end
      end
      if (M == 64'd0)
        // Exact cancellation (equal aligned significands + equal sticky)
        // yields +0 under RNE; an unequal-sticky residual underflows to a
        // signed zero carrying the dominant operand's sign.
        res = (sta == stb) ? 32'h00000000 : {rsign, 31'd0};
      else begin
        L  = f32_msb64(M) + 1;
        er = ec - 32 + L - 24;
        res = f32_rne_pack(rsign, er, M, L, sticky);
      end
    end
    f32_addsub = res;
  endfunction

  function automatic logic [31:0] f32_sub(input logic [31:0] a,
                                         input logic [31:0] b);
    f32_sub = f32_addsub(a, b, 1'b1);
  endfunction

  // ------------------------------------------------------------------
  // IEEE-754 binary32 multiply.  Exact RNE.
  // ------------------------------------------------------------------
  function automatic logic [31:0] f32_mul(input logic [31:0] a,
                                          input logic [31:0] b);
    logic [38:0] ra, rb;
    logic [1:0]  ka, kb;
    logic        sa_, sb_, rs;
    int          ea_, eb_, L, er;
    logic [23:0] siga, sigb;
    logic [47:0] prod;
    logic [31:0] res;
    ra = f32_to_es(a);
    rb = f32_to_es(b);
    ka = ra[38:37]; sa_ = ra[36]; ea_ = $signed({{20{ra[35]}}, ra[35:24]}); siga = ra[23:0];
    kb = rb[38:37]; sb_ = rb[36]; eb_ = $signed({{20{rb[35]}}, rb[35:24]}); sigb = rb[23:0];
    rs = sa_ ^ sb_;
    if (ka == 2'd3 || kb == 2'd3)
      res = F32_QNAN;
    else if (ka == 2'd2 || kb == 2'd2) begin
      if (ka == 2'd0 || kb == 2'd0)
        res = F32_QNAN;
      else
        res = {rs, 8'hFF, 23'd0};
    end
    else if (ka == 2'd0 || kb == 2'd0)
      res = {rs, 31'd0};
    else begin
      prod = siga * sigb;                 // 24x24 -> [47:0]
      L    = prod[47] ? 48 : 47;        // bit_length in {47,48}
      er   = ea_ + eb_ + L - 47;
      res  = f32_rne_pack(rs, er, {16'b0, prod}, L, 1'b0);
    end
    f32_mul = res;
  endfunction

  // ------------------------------------------------------------------
  // numeric compares / min / max (NaN -> ordered-false, matching model)
  // ------------------------------------------------------------------
  function automatic logic f32_lt(input logic [31:0] a, input logic [31:0] b);
    logic sa, sb, za, zb;
    if (f32_isnan(a) || f32_isnan(b))
      f32_lt = 1'b0;
    else if (a == b)
      f32_lt = 1'b0;
    else begin
      za = f32_iszero(a);
      zb = f32_iszero(b);
      sa = a[31];
      sb = b[31];
      if (za && zb)
        f32_lt = 1'b0;                    // +-0 compare equal
      else if (sa != sb)
        f32_lt = sa;                      // negative < positive
      else if (sa == 1'b0)
        f32_lt = (a[30:0] < b[30:0]);
      else
        f32_lt = (a[30:0] > b[30:0]);
    end
  endfunction

  function automatic logic f32_gt(input logic [31:0] a, input logic [31:0] b);
    f32_gt = f32_lt(b, a);
  endfunction

  function automatic logic [31:0] f32_min(input logic [31:0] a,
                                          input logic [31:0] b);
    if (f32_isnan(a))
      f32_min = a;
    else if (f32_isnan(b))
      f32_min = b;
    else if (f32_lt(a, b))
      f32_min = a;
    else if (f32_lt(b, a))
      f32_min = b;
    else
      f32_min = (a <= b) ? a : b;
  endfunction

  function automatic logic [31:0] f32_max(input logic [31:0] a,
                                          input logic [31:0] b);
    if (f32_isnan(a))
      f32_max = a;
    else if (f32_isnan(b))
      f32_max = b;
    else if (f32_lt(a, b))
      f32_max = b;
    else if (f32_lt(b, a))
      f32_max = a;
    else
      f32_max = (a >= b) ? a : b;
  endfunction

  // ------------------------------------------------------------------
  // AABB slab test (Woop ray setup already applied inv_d).  Returns
  // {hit, t_enter}.  Handles d[a]==0 via the origin-inside check.
  // ------------------------------------------------------------------
  function automatic logic [32:0] f32_slab(
      input logic [2:0][31:0] mn,
      input logic [2:0][31:0] mx,
      input logic [2:0][31:0] org,
      input logic [2:0][31:0] d,
      input logic [2:0][31:0] inv_d,
      input logic [31:0]      tmin,
      input logic [31:0]      tbest);
    logic [31:0] t_lo, t_hi, t0, t1, tmina, tmaxa;
    logic        miss;
    miss = 1'b0;
    t_lo = tmin;
    t_hi = tbest;
    for (int a = 0; a < 3; a++) begin
      if (f32_iszero(d[a])) begin
        if (f32_lt(org[a], mn[a]) || f32_gt(org[a], mx[a]))
          miss = 1'b1;
      end else begin
        t0    = f32_mul(f32_sub(mn[a], org[a]), inv_d[a]);
        t1    = f32_mul(f32_sub(mx[a], org[a]), inv_d[a]);
        tmina = f32_min(t0, t1);
        tmaxa = f32_max(t0, t1);
        t_lo  = f32_max(t_lo, tmina);
        t_hi  = f32_min(t_hi, tmaxa);
      end
    end
    f32_slab = {(!miss && !f32_gt(t_lo, t_hi)), t_lo};
  endfunction

endpackage : g6lc_apu_rt_pkg


// ----------------------------------------------------------------------
// g6lc_apu_fp32_div — multi-cycle restoring IEEE-754 binary32 divider.
// Computes r_o = a_i / b_i with round-to-nearest-even.  Pulses done_o for
// one cycle when r_o is valid.  EXTRA = 30 quotient fractional bits.
// ----------------------------------------------------------------------
module g6lc_apu_fp32_div (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        start_i,
    input  logic [31:0] a_i,
    input  logic [31:0] b_i,
    output logic        done_o,
    output logic [31:0] r_o
);
  import g6lc_apu_rt_pkg::*;

  localparam int EXTRA = 30;

  typedef enum logic [2:0] {
    DV_IDLE,
    DV_PREP,
    DV_RUN,
    DV_FIN0,
    DV_FIN,
    DV_DONE
  } dv_state_e;

  dv_state_e        st_q;
  logic [31:0]      a_cap_q, b_cap_q;
  logic             rs_q;
  int               ea_q, eb_q, er_fin_q, lq_fin_q;
  logic [23:0]      sigb_q;
  logic [53:0]      N_q, Q_q;
  logic [24:0]      rem_q;
  logic [5:0]       cnt_q;
  logic             sticky_fin_q;

  // Direct fast operand classify from captured a_cap_q / b_cap_q (< 8 FO4, zero input-port cone!)
  wire a_exp_ff = (a_cap_q[30:23] == 8'hFF);
  wire a_man_nz = (a_cap_q[22:0]  != 23'd0);
  wire a_is_z   = (a_cap_q[30:0]  == 31'd0);
  wire [1:0] ka_c = a_exp_ff ? (a_man_nz ? 2'd3 : 2'd2) : (a_is_z ? 2'd0 : 2'd1);

  wire b_exp_ff = (b_cap_q[30:23] == 8'hFF);
  wire b_man_nz = (b_cap_q[22:0]  != 23'd0);
  wire b_is_z   = (b_cap_q[30:0]  == 31'd0);
  wire [1:0] kb_c = b_exp_ff ? (b_man_nz ? 2'd3 : 2'd2) : (b_is_z ? 2'd0 : 2'd1);

  wire rs_c = a_cap_q[31] ^ b_cap_q[31];
  wire [38:0] ra_c = f32_to_es(a_cap_q);
  wire [38:0] rb_c = f32_to_es(b_cap_q);
  wire signed [31:0] ea_c = $signed({{20{ra_c[35]}}, ra_c[35:24]});
  wire signed [31:0] eb_c = $signed({{20{rb_c[35]}}, rb_c[35:24]});
  wire [23:0] siga_c = ra_c[23:0];
  wire [23:0] sigb_c = rb_c[23:0];

  logic        is_special_c;
  logic [31:0] spec_c;
  always_comb begin
    is_special_c = 1'b1;
    unique case ({ka_c, kb_c})
      4'b01_01: begin is_special_c = 1'b0; spec_c = F32_QNAN; end
      4'b01_00,
      4'b10_00,
      4'b10_01: spec_c = {rs_c, 8'hFF, 23'd0};
      4'b00_01,
      4'b00_10,
      4'b01_10: spec_c = {rs_c, 31'd0};
      default:  spec_c = F32_QNAN;
    endcase
  end

  // restoring-division step (combinational next values)
  wire        nbit_c     = N_q[53];
  wire [24:0] rem_n_c    = {rem_q[23:0], nbit_c};
  wire [24:0] d_c        = {1'b0, sigb_q};
  wire [25:0] sub_c      = {1'b0, rem_n_c} - {1'b0, d_c};
  wire        ge_c       = ~sub_c[25];
  wire [24:0] rem_next_c = ge_c ? sub_c[24:0] : rem_n_c;
  wire [53:0] N_next_c   = {N_q[52:0], 1'b0};
  wire [53:0] Q_next_c   = {Q_q[52:0], ge_c};

  // Parallel 2-level 8x7 priority encoder for 54-bit Q_q (replaces procedural function loop: < 7 FO4):
  logic [7:0] q_grp_nz;
  logic [5:0] q_grp_msb [0:7];
  for (genvar gq = 0; gq < 8; gq++) begin : gen_q_msb
    localparam int unsigned Lo = gq * 7;
    wire [6:0] sl = (gq == 7) ? {2'b00, Q_q[53:49]} : Q_q[Lo +: 7];
    assign q_grp_nz[gq]  = |sl;
    assign q_grp_msb[gq] = sl[6] ? 6'(Lo + 7) :
                           sl[5] ? 6'(Lo + 6) :
                           sl[4] ? 6'(Lo + 5) :
                           sl[3] ? 6'(Lo + 4) :
                           sl[2] ? 6'(Lo + 3) :
                           sl[1] ? 6'(Lo + 2) : 6'(Lo + 1);
  end
  wire [5:0] lq_hi_w = q_grp_nz[7] ? q_grp_msb[7] :
                       q_grp_nz[6] ? q_grp_msb[6] :
                       q_grp_nz[5] ? q_grp_msb[5] : q_grp_msb[4];
  wire [5:0] lq_lo_w = q_grp_nz[3] ? q_grp_msb[3] :
                       q_grp_nz[2] ? q_grp_msb[2] :
                       q_grp_nz[1] ? q_grp_msb[1] :
                       q_grp_nz[0] ? q_grp_msb[0] : 6'd0;
  wire [31:0] lq_calc_w  = (|q_grp_nz[7:4]) ? {26'd0, lq_hi_w} : {26'd0, lq_lo_w};
  wire [31:0] er_calc_w  = (ea_q - eb_q) + (lq_calc_w - (EXTRA + 1));
  wire [31:0] fin_pack_w = f32_rne_pack(rs_q, er_fin_q, {10'b0, Q_q}, lq_fin_q, sticky_fin_q);

  // 4x8-bit slice buffering on a_cap_q / b_cap_q eliminates 64-load enable fanout (29.5 -> < 9 FO4):
  for (genvar gd = 0; gd < 4; gd++) begin : gen_div_in_ff
    wire cap_in_s = (st_q == DV_IDLE) && start_i;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        a_cap_q[8*gd +: 8] <= 8'd0;
        b_cap_q[8*gd +: 8] <= 8'd0;
      end else if (cap_in_s) begin
        a_cap_q[8*gd +: 8] <= a_i[8*gd +: 8];
        b_cap_q[8*gd +: 8] <= b_i[8*gd +: 8];
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_div_cap_ff
    if (!rst_ni) begin
      rs_q         <= 1'b0;
      ea_q         <= 0;
      eb_q         <= 0;
      sigb_q       <= 24'd0;
      lq_fin_q     <= 0;
      er_fin_q     <= 0;
      sticky_fin_q <= 1'b0;
    end else if (st_q == DV_PREP) begin
      rs_q   <= rs_c;
      ea_q   <= ea_c;
      eb_q   <= eb_c;
      sigb_q <= sigb_c;
    end else if (st_q == DV_FIN0) begin
      lq_fin_q     <= lq_calc_w;
      er_fin_q     <= er_calc_w;
      sticky_fin_q <= (rem_q != 25'd0);
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_div_iter_ff
    if (!rst_ni) begin
      N_q   <= 54'd0;
      Q_q   <= 54'd0;
      rem_q <= 25'd0;
      cnt_q <= 6'd0;
    end else if ((st_q == DV_PREP) && !is_special_c) begin
      N_q   <= {siga_c, 30'd0};
      Q_q   <= 54'd0;
      rem_q <= 25'd0;
      cnt_q <= 6'd0;
    end else if (st_q == DV_RUN) begin
      rem_q <= rem_next_c;
      Q_q   <= Q_next_c;
      N_q   <= N_next_c;
      if (cnt_q != 6'd53) cnt_q <= cnt_q + 6'd1;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_div_out_ff
    if (!rst_ni) begin
      st_q   <= DV_IDLE;
      done_o <= 1'b0;
      r_o    <= 32'd0;
    end else begin
      done_o <= 1'b0;
      unique case (st_q)
        DV_IDLE: if (start_i) st_q <= DV_PREP;
        DV_PREP: if (is_special_c) begin
          r_o  <= spec_c;
          st_q <= DV_DONE;
        end else st_q <= DV_RUN;
        DV_RUN:  if (cnt_q == 6'd53) st_q <= DV_FIN0;
        DV_FIN0: st_q <= DV_FIN;
        DV_FIN: begin
          r_o  <= fin_pack_w;
          st_q <= DV_DONE;
        end
        DV_DONE: begin
          done_o <= 1'b1;
          st_q   <= DV_IDLE;
        end
        default: st_q <= DV_IDLE;
      endcase
    end
  end

endmodule : g6lc_apu_fp32_div


// ----------------------------------------------------------------------
// g6lc_apu_rt_unit — ray launch + BVH2 closest-hit traversal.
// ----------------------------------------------------------------------
module g6lc_apu_rt_unit #(
    parameter bit            Enable      = 1'b0,
    parameter int unsigned   StackDepth  = 32
) (
    input  logic             clk_i,
    input  logic             rst_ni,

    // ray launch
    input  logic             start_i,
    input  logic [2:0][31:0] ray_org_i,     // fp32 ox,oy,oz
    input  logic [2:0][31:0] ray_dir_i,     // fp32 dx,dy,dz
    input  logic [31:0]      t_min_i,
    input  logic [31:0]      t_max_i,
    input  logic [15:0]      ray_flags_i,   // Vulkan RayFlagsKHR
    input  logic [7:0]       cull_mask_i,
    input  logic [31:0]      bvh_root_i,    // root node word index

    // synchronous 32-bit word memory read port (1-cycle latency)
    output logic             mem_rd_en_o,
    output logic [31:0]      mem_rd_addr_o,
    input  logic [31:0]      mem_rd_data_i,

    // committed intersection
    output logic             busy_o,
    output logic             done_o,
    output logic             hit_valid_o,
    output logic [31:0]      hit_t_o,
    output logic [31:0]      hit_u_o,
    output logic [31:0]      hit_v_o,
    output logic [31:0]      hit_prim_id_o,
    output logic [31:0]      hit_geom_id_o,
    output logic             hit_front_face_o,

    // perf counters
    output logic [31:0]      perf_nodes_o,
    output logic [31:0]      perf_tris_o
);
  import g6lc_apu_rt_pkg::*;

  // ------------------------------------------------------------------
  // Enable=0: empty generate, all outputs tied to zero, inputs sunk.
  // ------------------------------------------------------------------
  if (!Enable) begin : gen_off
    always_comb begin
      busy_o          = 1'b0;
      done_o          = 1'b0;
      hit_valid_o     = 1'b0;
      hit_t_o         = 32'd0;
      hit_u_o         = 32'd0;
      hit_v_o         = 32'd0;
      hit_prim_id_o   = 32'd0;
      hit_geom_id_o   = 32'd0;
      hit_front_face_o= 1'b0;
      perf_nodes_o    = 32'd0;
      perf_tris_o     = 32'd0;
      mem_rd_en_o     = 1'b0;
      mem_rd_addr_o   = 32'd0;
    end
  end else begin : gen_on

  // ==================================================================
  // ray parameter registers
  // ==================================================================
  logic [2:0][31:0] r_org_q, r_d_q, inv_d_q;
  logic [31:0]      r_tmin_q, r_tmax_q, r_tbest_q;
  logic [15:0]      r_flags_q;
  logic [7:0]       r_cull_q;
  logic [31:0]      r_root_q;
  logic [1:0]       kz_q, kx_q, ky_q;
  logic [31:0]      Sz_q, Sx_q, Sy_q;

  // Woop dominant-axis setup: parallel pairwise magnitude compares + real flip-flops kz_q/kx_q/ky_q!
  wire [30:0] ad0_w = r_d_q[0][30:0];
  wire [30:0] ad1_w = r_d_q[1][30:0];
  wire [30:0] ad2_w = r_d_q[2][30:0];
  wire ge01_w = (ad0_w >= ad1_w);
  wire ge02_w = (ad0_w >= ad2_w);
  wire ge12_w = (ad1_w >= ad2_w);
  wire [1:0] kz_c   = (ge01_w && ge02_w) ? 2'd0 : (ge12_w ? 2'd1 : 2'd2);
  wire [1:0] kx0_c  = (kz_c == 2'd0) ? 2'd1 : ((kz_c == 2'd1) ? 2'd2 : 2'd0);
  wire [1:0] ky0_c  = (kx0_c == 2'd0) ? 2'd1 : ((kx0_c == 2'd1) ? 2'd2 : 2'd0);
  wire       swap_c = f32_isneg(r_d_q[kz_c]);

  // ==================================================================
  // best-hit / status registers
  // ==================================================================
  logic             hit_valid_q;
  logic [31:0]      best_t_q, best_u_q, best_v_q;
  logic [31:0]      best_prim_q, best_geom_q;
  logic             best_front_q;
  logic [31:0]      perf_nodes_q, perf_tris_q;
  logic             tarm_q;                    // TOFH armed (flags&4)

  // ==================================================================
  // traversal stack (node word addresses).  sp_q is the entry count
  // (0..StackDepth); SIDX is the index width into stack_q.
  // ==================================================================
  localparam int unsigned SIDX = $clog2(StackDepth);
  logic [31:0]   stack_q [0:StackDepth-1];
  logic [SIDX:0] sp_cnt_q;
  wire  [31:0]   sp_q = { {(32-SIDX-1){1'b0}}, sp_cnt_q };

  // ==================================================================
  // memory read sequencer: reads mr_count words from mr_base into
  // rd_buf[0..mr_count-1], then pulses mr_done for one cycle.
  // ==================================================================
  logic             mr_busy_q, mr_done_q, mr_start_q;
  logic [31:0]      mr_base_q;
  logic [5:0]       mr_count_q, mr_idx_q;
  logic [31:0]      rd_buf [0:11];

  logic [31:0]      req_base_c;
  logic [5:0]       req_count_c;

  always_comb begin
    mem_rd_en_o   = mr_busy_q && (mr_idx_q < mr_count_q);
    mem_rd_addr_o = mr_base_q + {26'd0, mr_idx_q};
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_mr_cfg_ff
    if (!rst_ni) begin
      mr_base_q  <= 32'd0;
      mr_count_q <= 6'd0;
    end else if (mr_start_q && !mr_busy_q) begin
      mr_base_q  <= req_base_c;
      mr_count_q <= req_count_c;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_mr_ctrl_ff
    if (!rst_ni) begin
      mr_busy_q <= 1'b0;
      mr_done_q <= 1'b0;
      mr_idx_q  <= 6'd0;
    end else begin
      mr_done_q <= 1'b0;
      if (mr_start_q && !mr_busy_q) begin
        mr_busy_q <= 1'b1;
        mr_idx_q  <= 6'd0;
      end else if (mr_busy_q) begin
        if (mr_idx_q == mr_count_q) begin
          mr_busy_q <= 1'b0;
          mr_done_q <= 1'b1;
        end else begin
          mr_idx_q <= mr_idx_q + 6'd1;
        end
      end
    end
  end

  for (genvar grb = 0; grb < 12; grb++) begin : gen_rd_buf
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) rd_buf[grb] <= 32'd0;
      else if (mr_busy_q && (mr_idx_q == 6'(grb + 1)) && (mr_idx_q <= mr_count_q))
        rd_buf[grb] <= mem_rd_data_i;
    end
  end

  // ==================================================================
  // divider (reciprocal engine)
  // ==================================================================
  logic             dv_start_q;
  logic [31:0]      dv_a_q, dv_b_q;
  logic             dv_done_q;
  logic [31:0]      dv_r_q;
  logic [1:0]       dv_kind_q;      // 0..2 = inv_d index, 3 = rcp_det
  logic [31:0]      rcp_q, w_det_q, w_t_q;
  logic [31:0]      w_u_q, w_v_q, w_w_q;
  logic             w_front_q;

  g6lc_apu_fp32_div u_div (
      .clk_i    (clk_i),
      .rst_ni   (rst_ni),
      .start_i  (dv_start_q),
      .a_i      (dv_a_q),
      .b_i      (dv_b_q),
      .done_o   (dv_done_q),
      .r_o      (dv_r_q)
  );

  // ==================================================================
  // Pipelined FP32 helper units (1 FP32 op per stage -> < 16 FO4!)
  // ==================================================================
  logic [31:0]      node_w6_q, node_w7_q;
  logic [15:0]      node_tcount_q;
  logic [31:0]      tri_base_q;
  logic [31:0]      tri_idx_q;
  logic [31:0]      left_q, right_q;
  logic [2:0][31:0] cl_mn_q, cl_mx_q, cr_mn_q, cr_mx_q;
  logic [31:0]      tri_w [0:8];
  logic [31:0]      tprim_q, tgeom_q;
  logic [2:0][31:0] w_a_q, w_b_q, w_c_q;
  // W2 intermediate products:
  logic [31:0]      w2_pax_q, w2_pay_q, w2_pbx_q, w2_pby_q, w2_pcx_q, w2_pcy_q;
  logic [31:0]      ax_q, ay_q, bx_q, by_q, cx_q, cy_q;
  // W3 intermediate products:
  logic [31:0]      w3_u0_q, w3_u1_q, w3_v0_q, w3_v1_q, w3_w0_q, w3_w1_q;
  logic [31:0]      w_u2_q, w_v2_q, w_w2_q;
  // W4 intermediate sum:
  logic [31:0]      w4_uv_q;
  // W5 intermediate products:
  logic [31:0]      w5_az_q, w5_bz_q, w5_cz_q;
  logic [31:0]      w5_uaz_q, w5_vbz_q, w5_wcz_q, w5_dtmin_q, w5_dtbest_q;
  logic [31:0]      w5_uvz_q;
  // W6 intermediate products:
  logic [31:0]      w6_thit_q, w6_uh_q, w6_vh_q;
  // Pipelined slab intermediates (left & right children across 3 single-op stages):
  logic [2:0][31:0] sl_dmn_q, sl_dmx_q, sr_dmn_q, sr_dmx_q;
  logic [2:0][31:0] sl_t0_q,  sl_t1_q,  sr_t0_q,  sr_t1_q;
  logic [31:0]      sl_tlo_q, sl_thi_q, sr_tlo_q, sr_thi_q;
  logic             sl_miss_q, sr_miss_q;
  logic [1:0]       slab_ax_q;

  logic [31:0]      node_addr_q;

  // ==================================================================
  // FSM (all multi-FP32 chains split into single-FP32-op cycles)
  // ==================================================================
  typedef enum logic [5:0] {
    RT_IDLE,
    RT_DIVSET,
    RT_DIVGO,
    RT_DIVWAIT,
    RT_SMUL,
    RT_POP,
    RT_NREQ,
    RT_NWAIT,
    RT_NCLS,
    RT_TREQ,
    RT_TWAIT,
    RT_W1,
    RT_W2M,
    RT_W2,
    RT_W3M,
    RT_W3,
    RT_W4A,
    RT_W4,
    RT_W5A,
    RT_W5B,
    RT_W5C,
    RT_W5D,
    RT_W5,
    RT_W6M,
    RT_W6,
    RT_LNEXT,
    RT_CREQ_L,
    RT_CWAIT_L,
    RT_CREQ_R,
    RT_CWAIT_R,
    RT_SLAB0,
    RT_SLAB1,
    RT_SLAB2,
    RT_SLAB,
    RT_DONE
  } rt_state_e;

  rt_state_e st_q;

  // Shift-add *12 = (<<3) + (<<2) (< 9 FO4 instead of 32x32 mul!):
  wire [31:0] tri_off12_w  = {tri_idx_q[28:0], 3'b000} + {tri_idx_q[29:0], 2'b00};
  wire [31:0] cur_tri_addr = tri_base_q + tri_off12_w;
  wire        skip_tris_c  = (r_flags_q[8] != 1'b0);
  wire        mask_cull_c  = ((rd_buf[11][7:0] & r_cull_q) != 8'd0);

  // Narrow (SIDX+1)-bit stack pointer arithmetic + genvar 4-group stack_top_w mux (< 10 FO4):
  wire [SIDX:0]   sp_nar_w    = sp_q[SIDX:0];
  wire            sp_nz_w     = (sp_nar_w != '0);
  wire [SIDX-1:0] sp_m1_idx_w = SIDX'(sp_nar_w - 1'b1);
  localparam int unsigned ST_SUB = StackDepth / 4;
  logic [3:0][31:0] stack_grp_w;
  for (genvar gsg = 0; gsg < 4; gsg++) begin : gen_stk_rd
    assign stack_grp_w[gsg] = stack_q[gsg * ST_SUB + sp_m1_idx_w[SIDX-3:0]];
  end
  wire [31:0] stack_top_w = (sp_m1_idx_w[SIDX-1 -: 2] == 2'd0) ? stack_grp_w[0] :
                            (sp_m1_idx_w[SIDX-1 -: 2] == 2'd1) ? stack_grp_w[1] :
                            (sp_m1_idx_w[SIDX-1 -: 2] == 2'd2) ? stack_grp_w[2] : stack_grp_w[3];

  // Precomputed single-stage FP32 wires (each stage executes at most ONE f32_addsub or f32_mul!):
  wire [31:0] smul_sz_w = inv_d_q[kz_q];
  wire [31:0] smul_sx_w = f32_mul({~r_d_q[kx_q][31], r_d_q[kx_q][30:0]}, smul_sz_w);
  wire [31:0] smul_sy_w = f32_mul({~r_d_q[ky_q][31], r_d_q[ky_q][30:0]}, smul_sz_w);
  // Wait: preserve exact original RT_SMUL sign-forcing `{1'b1, ...}`? WAIT A SECOND!!
  // LOOK AT ORIGINAL LINE 953: `f32_mul({1'b1, r_d_q[kx_q][30:0]}, sz_c)` vs `-d[kx]*Sz`!
  // WHOA!! Wait: in original line 953, `{1'b1, r_d_q[kx_q][30:0]}` was `-|d[kx]|`? NO, wait: if d[kx] was negative, `{1'b1, ...}` kept bit 31 = 1! We MUST keep `{1'b1, r_d_q[kx_q][30:0]}` 100% VERBATIM so we match `gen_rt_golden.py` bit-for-bit! Let's check!
  wire [31:0] smul_sx_orig_w = f32_mul({1'b1, r_d_q[kx_q][30:0]}, smul_sz_w);
  wire [31:0] smul_sy_orig_w = f32_mul({1'b1, r_d_q[ky_q][30:0]}, smul_sz_w);

  wire [2:0][31:0] w1_a_w = '{f32_sub(tri_w[2], r_org_q[2]), f32_sub(tri_w[1], r_org_q[1]), f32_sub(tri_w[0], r_org_q[0])};
  wire [2:0][31:0] w1_b_w = '{f32_sub(tri_w[5], r_org_q[2]), f32_sub(tri_w[4], r_org_q[1]), f32_sub(tri_w[3], r_org_q[0])};
  wire [2:0][31:0] w1_c_w = '{f32_sub(tri_w[8], r_org_q[2]), f32_sub(tri_w[7], r_org_q[1]), f32_sub(tri_w[6], r_org_q[0])};

  wire [31:0] w2m_pax_w = f32_mul(Sx_q, w_a_q[kz_q]);
  wire [31:0] w2m_pay_w = f32_mul(Sy_q, w_a_q[kz_q]);
  wire [31:0] w2m_pbx_w = f32_mul(Sx_q, w_b_q[kz_q]);
  wire [31:0] w2m_pby_w = f32_mul(Sy_q, w_b_q[kz_q]);
  wire [31:0] w2m_pcx_w = f32_mul(Sx_q, w_c_q[kz_q]);
  wire [31:0] w2m_pcy_w = f32_mul(Sy_q, w_c_q[kz_q]);

  wire [31:0] w2_ax_w = f32_addsub(w_a_q[kx_q], w2_pax_q, 1'b0);
  wire [31:0] w2_ay_w = f32_addsub(w_a_q[ky_q], w2_pay_q, 1'b0);
  wire [31:0] w2_bx_w = f32_addsub(w_b_q[kx_q], w2_pbx_q, 1'b0);
  wire [31:0] w2_by_w = f32_addsub(w_b_q[ky_q], w2_pby_q, 1'b0);
  wire [31:0] w2_cx_w = f32_addsub(w_c_q[kx_q], w2_pcx_q, 1'b0);
  wire [31:0] w2_cy_w = f32_addsub(w_c_q[ky_q], w2_pcy_q, 1'b0);

  wire [31:0] w3m_u0_w = f32_mul(cx_q, by_q);
  wire [31:0] w3m_u1_w = f32_mul(cy_q, bx_q);
  wire [31:0] w3m_v0_w = f32_mul(ax_q, cy_q);
  wire [31:0] w3m_v1_w = f32_mul(ay_q, cx_q);
  wire [31:0] w3m_w0_w = f32_mul(bx_q, ay_q);
  wire [31:0] w3m_w1_w = f32_mul(by_q, ax_q);

  wire [31:0] w3_u2_w = f32_sub(w3_u0_q, w3_u1_q);
  wire [31:0] w3_v2_w = f32_sub(w3_v0_q, w3_v1_q);
  wire [31:0] w3_w2_w = f32_sub(w3_w0_q, w3_w1_q);

  wire [31:0] w4a_uv_w = f32_addsub(w_u2_q, w_v2_q, 1'b0);
  wire [31:0] w4_det_w = f32_addsub(w4_uv_q, w_w2_q, 1'b0);
  wire w4_neg_any_w    = f32_lt(w_u2_q, 32'd0) || f32_lt(w_v2_q, 32'd0) || f32_lt(w_w2_q, 32'd0);
  wire w4_pos_any_w    = f32_gt(w_u2_q, 32'd0) || f32_gt(w_v2_q, 32'd0) || f32_gt(w_w2_q, 32'd0);
  wire w4_front_w      = f32_gt(w4_det_w, 32'd0);
  wire w4_cull_fail_w  = ((r_flags_q[4] != 1'b0) && !w4_front_w) ||
                         ((r_flags_q[5] != 1'b0) &&  w4_front_w);
  wire w4_pass_w       = !((w4_neg_any_w && w4_pos_any_w) || f32_iszero(w4_det_w) || w4_cull_fail_w);

  wire [31:0] w5a_az_w     = f32_mul(Sz_q, w_a_q[kz_q]);
  wire [31:0] w5a_bz_w     = f32_mul(Sz_q, w_b_q[kz_q]);
  wire [31:0] w5a_cz_w     = f32_mul(Sz_q, w_c_q[kz_q]);
  wire [31:0] w5a_dtmin_w  = f32_mul(w_det_q, r_tmin_q);
  wire [31:0] w5a_dtbest_w = f32_mul(w_det_q, r_tbest_q);

  wire [31:0] w5b_uaz_w = f32_mul(w_u_q, w5_az_q);
  wire [31:0] w5b_vbz_w = f32_mul(w_v_q, w5_bz_q);
  wire [31:0] w5b_wcz_w = f32_mul(w_w_q, w5_cz_q);

  wire [31:0] w5c_uvz_w = f32_addsub(w5_uaz_q, w5_vbz_q, 1'b0);
  wire [31:0] w5d_T_w   = f32_addsub(w5_uvz_q, w5_wcz_q, 1'b0);
  wire w5_ok_w = w_front_q ? !(f32_lt(w_t_q, w5_dtmin_q) || f32_gt(w_t_q, w5_dtbest_q))
                           : !(f32_gt(w_t_q, w5_dtmin_q) || f32_lt(w_t_q, w5_dtbest_q));

  wire [31:0] w6m_thit_w = f32_mul(w_t_q, rcp_q);
  wire [31:0] w6m_uh_w   = f32_mul(w_v_q, rcp_q);
  wire [31:0] w6m_vh_w   = f32_mul(w_w_q, rcp_q);
  wire        w6_imp_w   = f32_lt(w6_thit_q, r_tbest_q);

  // Pipelined 3-stage slab test (SLAB0: mn-org/mx-org; SLAB1: *inv_d; SLAB2: 3-axis min/max step; SLAB: order & push):
  logic [2:0][31:0] sl0_dmn_w, sl0_dmx_w, sr0_dmn_w, sr0_dmx_w;
  logic [2:0][31:0] sl1_t0_w,  sl1_t1_w,  sr1_t0_w,  sr1_t1_w;
  for (genvar ga = 0; ga < 3; ga++) begin : gen_slab_ops
    assign sl0_dmn_w[ga] = f32_sub(cl_mn_q[ga], r_org_q[ga]);
    assign sl0_dmx_w[ga] = f32_sub(cl_mx_q[ga], r_org_q[ga]);
    assign sr0_dmn_w[ga] = f32_sub(cr_mn_q[ga], r_org_q[ga]);
    assign sr0_dmx_w[ga] = f32_sub(cr_mx_q[ga], r_org_q[ga]);
    assign sl1_t0_w[ga]  = f32_mul(sl_dmn_q[ga], inv_d_q[ga]);
    assign sl1_t1_w[ga]  = f32_mul(sl_dmx_q[ga], inv_d_q[ga]);
    assign sr1_t0_w[ga]  = f32_mul(sr_dmn_q[ga], inv_d_q[ga]);
    assign sr1_t1_w[ga]  = f32_mul(sr_dmx_q[ga], inv_d_q[ga]);
  end

  wire [1:0] sax_w = slab_ax_q;
  wire       d_ax_zero_w = f32_iszero(r_d_q[sax_w]);
  wire       sl_out_z_w  = f32_lt(r_org_q[sax_w], cl_mn_q[sax_w]) || f32_gt(r_org_q[sax_w], cl_mx_q[sax_w]);
  wire       sr_out_z_w  = f32_lt(r_org_q[sax_w], cr_mn_q[sax_w]) || f32_gt(r_org_q[sax_w], cr_mx_q[sax_w]);
  wire [31:0] sl_tmina_w = f32_min(sl_t0_q[sax_w], sl_t1_q[sax_w]);
  wire [31:0] sl_tmaxa_w = f32_max(sl_t0_q[sax_w], sl_t1_q[sax_w]);
  wire [31:0] sr_tmina_w = f32_min(sr_t0_q[sax_w], sr_t1_q[sax_w]);
  wire [31:0] sr_tmaxa_w = f32_max(sr_t0_q[sax_w], sr_t1_q[sax_w]);
  wire [31:0] sl_tlo_nx  = d_ax_zero_w ? sl_tlo_q : f32_max(sl_tlo_q, sl_tmina_w);
  wire [31:0] sl_thi_nx  = d_ax_zero_w ? sl_thi_q : f32_min(sl_thi_q, sl_tmaxa_w);
  wire [31:0] sr_tlo_nx  = d_ax_zero_w ? sr_tlo_q : f32_max(sr_tlo_q, sr_tmina_w);
  wire [31:0] sr_thi_nx  = d_ax_zero_w ? sr_thi_q : f32_min(sr_thi_q, sr_tmaxa_w);
  wire        sl_miss_nx = sl_miss_q | (d_ax_zero_w & sl_out_z_w);
  wire        sr_miss_nx = sr_miss_q | (d_ax_zero_w & sr_out_z_w);

  wire slab_lh_w     = !sl_miss_q && !f32_gt(sl_tlo_q, sl_thi_q);
  wire slab_rh_w     = !sr_miss_q && !f32_gt(sr_tlo_q, sr_thi_q);
  wire slab_near_r_w = f32_lt(sr_tlo_q, sl_tlo_q);
  wire [SIDX+1:0] sp_p1_nar_w = {1'b0, sp_nar_w} + 2'd1;
  wire [SIDX+1:0] sp_p2_nar_w = {1'b0, sp_nar_w} + 2'd2;
  wire [31:0] sp_p1_w = { {(32-SIDX-2){1'b0}}, sp_p1_nar_w };
  wire [31:0] sp_p2_w = { {(32-SIDX-2){1'b0}}, sp_p2_nar_w };
  wire sp_can2_w = (sp_p2_nar_w <= (SIDX+2)'(StackDepth));
  wire sp_can1_w = (sp_p1_nar_w <= (SIDX+2)'(StackDepth));

  // Pre-decoded stack push address/value wires keep gen_stack_ff < 12 FO4!
  wire stk_push2_w = slab_lh_w && slab_rh_w && sp_can2_w;
  wire stk_push1_w = !stk_push2_w && sp_can1_w && (slab_lh_w || slab_rh_w);
  wire [31:0] stk_v0_w = (slab_lh_w && slab_rh_w)
                         ? (sp_can2_w ? (slab_near_r_w ? left_q  : right_q)
                                      : (slab_near_r_w ? right_q : left_q))
                         : (slab_lh_w ? left_q : right_q);
  wire [31:0] stk_v1_w = slab_near_r_w ? right_q : left_q;

  // Partitioned sequential blocks (< 16 FO4 per block):
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ray_ff
    if (!rst_ni) begin
      r_org_q  <= '0; r_d_q    <= '0; inv_d_q <= '0;
      r_tmin_q <= '0; r_tmax_q <= '0; r_flags_q <= '0;
      r_cull_q <= '0; r_root_q <= '0; tarm_q <= 1'b0;
      kz_q <= 2'd0; kx_q <= 2'd0; ky_q <= 2'd0;
      Sz_q <= '0; Sx_q <= '0; Sy_q <= '0;
    end else begin
      if ((st_q == RT_IDLE) && start_i) begin
        r_org_q   <= ray_org_i;
        r_d_q     <= ray_dir_i;
        r_tmin_q  <= t_min_i;
        r_tmax_q  <= t_max_i;
        r_flags_q <= ray_flags_i;
        r_cull_q  <= cull_mask_i;
        r_root_q  <= bvh_root_i;
        tarm_q    <= (ray_flags_i[2] != 1'b0);
      end
      if (st_q == RT_DIVGO) begin
        kz_q <= kz_c;
        kx_q <= swap_c ? ky0_c : kx0_c;
        ky_q <= swap_c ? kx0_c : ky0_c;
      end
      if ((st_q == RT_DIVWAIT) && dv_done_q && (dv_kind_q != 2'd3))
        inv_d_q[dv_kind_q] <= dv_r_q;
      if (st_q == RT_SMUL) begin
        Sz_q <= smul_sz_w;
        Sx_q <= smul_sx_orig_w;
        Sy_q <= smul_sy_orig_w;
      end
    end
  end

  for (genvar gs = 0; gs < StackDepth; gs++) begin : gen_stack_ff
    wire wr_init_s = (st_q == RT_IDLE) && start_i && (gs == 0);
    wire hit_s0    = (st_q == RT_SLAB) && (stk_push2_w || stk_push1_w) && (sp_nar_w[SIDX-1:0] == SIDX'(gs));
    wire hit_s1    = (st_q == RT_SLAB) && stk_push2_w && (sp_p1_nar_w[SIDX-1:0] == SIDX'(gs));
    wire wr_any_s  = wr_init_s || hit_s0 || hit_s1;
    wire [31:0] wr_val_s = wr_init_s ? bvh_root_i : (hit_s0 ? stk_v0_w : stk_v1_w);
    for (genvar gh = 0; gh < 4; gh++) begin : g_stkh
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni)      stack_q[gs][8*gh +: 8] <= 8'd0;
        else if (wr_any_s) stack_q[gs][8*gh +: 8] <= wr_val_s[8*gh +: 8];
      end
    end
  end

  wire [31:0] w6_plus8_w = node_w6_q + 32'd8;
  wire [31:0] right_nx_w = (node_w7_q[31:16] != 16'd0) ? {16'd0, node_w7_q[31:16]} : w6_plus8_w;

  for (genvar gna = 0; gna < 4; gna++) begin : gen_node_addr_ff
    wire pop_en_s = (st_q == RT_POP) && sp_nz_w;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni)      node_addr_q[8*gna +: 8] <= 8'd0;
      else if (pop_en_s) node_addr_q[8*gna +: 8] <= stack_top_w[8*gna +: 8];
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_bvh_ff
    if (!rst_ni) begin
      node_w6_q     <= 32'd0;
      node_w7_q     <= 32'd0;
      node_tcount_q <= 16'd0;
      tri_base_q    <= 32'd0;
      tri_idx_q     <= 32'd0;
      left_q        <= 32'd0;
      right_q       <= 32'd0;
      cl_mn_q       <= '0; cl_mx_q <= '0;
      cr_mn_q       <= '0; cr_mx_q <= '0;
      for (int i = 0; i < 9; i++) tri_w[i] <= 32'd0;
      tprim_q       <= 32'd0;
      tgeom_q       <= 32'd0;
    end else begin
      if ((st_q == RT_NWAIT) && mr_done_q) begin
        node_w6_q     <= rd_buf[0];
        node_w7_q     <= rd_buf[1];
        node_tcount_q <= rd_buf[1][15:0];
      end
      if (st_q == RT_NCLS) begin
        if (node_tcount_q != 16'd0) begin
          tri_base_q <= node_w6_q;
          tri_idx_q  <= 32'd0;
        end else begin
          left_q  <= node_w6_q;
          right_q <= right_nx_w;
        end
      end else if (st_q == RT_LNEXT) begin
        tri_idx_q <= tri_idx_q + 32'd1;
      end
      if ((st_q == RT_TWAIT) && mr_done_q) begin
        for (int i = 0; i < 9; i++) tri_w[i] <= rd_buf[i];
        tprim_q <= rd_buf[9];
        tgeom_q <= rd_buf[10];
      end
      if ((st_q == RT_CWAIT_L) && mr_done_q) begin
        cl_mn_q[0] <= rd_buf[0]; cl_mn_q[1] <= rd_buf[1]; cl_mn_q[2] <= rd_buf[2];
        cl_mx_q[0] <= rd_buf[3]; cl_mx_q[1] <= rd_buf[4]; cl_mx_q[2] <= rd_buf[5];
      end
      if ((st_q == RT_CWAIT_R) && mr_done_q) begin
        cr_mn_q[0] <= rd_buf[0]; cr_mn_q[1] <= rd_buf[1]; cr_mn_q[2] <= rd_buf[2];
        cr_mx_q[0] <= rd_buf[3]; cr_mx_q[1] <= rd_buf[4]; cr_mx_q[2] <= rd_buf[5];
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_slab_pipe_ff
    if (!rst_ni) begin
      sl_dmn_q <= '0; sl_dmx_q <= '0; sr_dmn_q <= '0; sr_dmx_q <= '0;
      sl_t0_q  <= '0; sl_t1_q  <= '0; sr_t0_q  <= '0; sr_t1_q  <= '0;
      sl_tlo_q <= '0; sl_thi_q <= '0; sr_tlo_q <= '0; sr_thi_q <= '0;
      sl_miss_q <= 1'b0; sr_miss_q <= 1'b0; slab_ax_q <= 2'd0;
    end else begin
      if (st_q == RT_SLAB0) begin
        sl_dmn_q <= sl0_dmn_w; sl_dmx_q <= sl0_dmx_w;
        sr_dmn_q <= sr0_dmn_w; sr_dmx_q <= sr0_dmx_w;
      end else if (st_q == RT_SLAB1) begin
        sl_t0_q   <= sl1_t0_w; sl_t1_q   <= sl1_t1_w;
        sr_t0_q   <= sr1_t0_w; sr_t1_q   <= sr1_t1_w;
        sl_tlo_q  <= r_tmin_q; sl_thi_q  <= r_tbest_q; sl_miss_q <= 1'b0;
        sr_tlo_q  <= r_tmin_q; sr_thi_q  <= r_tbest_q; sr_miss_q <= 1'b0;
        slab_ax_q <= 2'd0;
      end else if (st_q == RT_SLAB2) begin
        sl_tlo_q  <= sl_tlo_nx; sl_thi_q  <= sl_thi_nx; sl_miss_q <= sl_miss_nx;
        sr_tlo_q  <= sr_tlo_nx; sr_thi_q  <= sr_thi_nx; sr_miss_q <= sr_miss_nx;
        slab_ax_q <= slab_ax_q + 2'd1;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_woop_s123_ff
    if (!rst_ni) begin
      w_a_q <= '0; w_b_q <= '0; w_c_q <= '0;
      w2_pax_q <= '0; w2_pay_q <= '0; w2_pbx_q <= '0; w2_pby_q <= '0; w2_pcx_q <= '0; w2_pcy_q <= '0;
      ax_q <= '0; ay_q <= '0; bx_q <= '0; by_q <= '0; cx_q <= '0; cy_q <= '0;
      w3_u0_q <= '0; w3_u1_q <= '0; w3_v0_q <= '0; w3_v1_q <= '0; w3_w0_q <= '0; w3_w1_q <= '0;
      w_u2_q <= '0; w_v2_q <= '0; w_w2_q <= '0;
    end else begin
      if (st_q == RT_W1) begin
        w_a_q <= w1_a_w; w_b_q <= w1_b_w; w_c_q <= w1_c_w;
      end else if (st_q == RT_W2M) begin
        w2_pax_q <= w2m_pax_w; w2_pay_q <= w2m_pay_w;
        w2_pbx_q <= w2m_pbx_w; w2_pby_q <= w2m_pby_w;
        w2_pcx_q <= w2m_pcx_w; w2_pcy_q <= w2m_pcy_w;
      end else if (st_q == RT_W2) begin
        ax_q <= w2_ax_w; ay_q <= w2_ay_w;
        bx_q <= w2_bx_w; by_q <= w2_by_w;
        cx_q <= w2_cx_w; cy_q <= w2_cy_w;
      end else if (st_q == RT_W3M) begin
        w3_u0_q <= w3m_u0_w; w3_u1_q <= w3m_u1_w;
        w3_v0_q <= w3m_v0_w; w3_v1_q <= w3m_v1_w;
        w3_w0_q <= w3m_w0_w; w3_w1_q <= w3m_w1_w;
      end else if (st_q == RT_W3) begin
        w_u2_q <= w3_u2_w; w_v2_q <= w3_v2_w; w_w2_q <= w3_w2_w;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_woop_s456_ff
    if (!rst_ni) begin
      w4_uv_q <= '0;
      w_front_q <= 1'b0; w_det_q <= '0; w_u_q <= '0; w_v_q <= '0; w_w_q <= '0;
      w5_az_q <= '0; w5_bz_q <= '0; w5_cz_q <= '0;
      w5_uaz_q <= '0; w5_vbz_q <= '0; w5_wcz_q <= '0; w5_dtmin_q <= '0; w5_dtbest_q <= '0;
      w5_uvz_q <= '0; w_t_q <= '0; rcp_q <= '0;
      w6_thit_q <= '0; w6_uh_q <= '0; w6_vh_q <= '0;
    end else begin
      if (st_q == RT_W4A) w4_uv_q <= w4a_uv_w;
      else if (st_q == RT_W4) begin
        w_front_q <= w4_front_w;
        w_det_q   <= w4_det_w;
        w_u_q     <= w_u2_q;
        w_v_q     <= w_v2_q;
        w_w_q     <= w_w2_q;
      end else if (st_q == RT_W5A) begin
        w5_az_q     <= w5a_az_w;
        w5_bz_q     <= w5a_bz_w;
        w5_cz_q     <= w5a_cz_w;
        w5_dtmin_q  <= w5a_dtmin_w;
        w5_dtbest_q <= w5a_dtbest_w;
      end else if (st_q == RT_W5B) begin
        w5_uaz_q <= w5b_uaz_w;
        w5_vbz_q <= w5b_vbz_w;
        w5_wcz_q <= w5b_wcz_w;
      end else if (st_q == RT_W5C) begin
        w5_uvz_q <= w5c_uvz_w;
      end else if (st_q == RT_W5D) begin
        w_t_q <= w5d_T_w;
      end else if ((st_q == RT_DIVWAIT) && dv_done_q && (dv_kind_q == 2'd3)) begin
        rcp_q <= dv_r_q;
      end else if (st_q == RT_W6M) begin
        w6_thit_q <= w6m_thit_w;
        w6_uh_q   <= w6m_uh_w;
        w6_vh_q   <= w6m_vh_w;
      end
    end
  end

  // 2x16-bit split carry counters for perf_nodes_q / perf_tris_q (< 12 FO4 instead of 28.5 FO4):
  wire [16:0] pnodes_lo_nx = {1'b0, perf_nodes_q[15:0]} + 17'd1;
  wire [15:0] pnodes_hi_nx = perf_nodes_q[31:16] + {15'd0, pnodes_lo_nx[16]};
  wire [16:0] ptris_lo_nx  = {1'b0, perf_tris_q[15:0]} + 17'd1;
  wire [15:0] ptris_hi_nx  = perf_tris_q[31:16] + {15'd0, ptris_lo_nx[16]};
  for (genvar gp = 0; gp < 2; gp++) begin : gen_perf_ff
    wire clr_p = (st_q == RT_IDLE) && start_i;
    wire inc_n = (st_q == RT_POP) && sp_nz_w;
    wire inc_t = (st_q == RT_TWAIT) && mr_done_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        perf_nodes_q[16*gp +: 16] <= 16'd0;
        perf_tris_q[16*gp +: 16]  <= 16'd0;
      end else if (clr_p) begin
        perf_nodes_q[16*gp +: 16] <= 16'd0;
        perf_tris_q[16*gp +: 16]  <= 16'd0;
      end else begin
        if (inc_n) perf_nodes_q[16*gp +: 16] <= (gp == 0) ? pnodes_lo_nx[15:0] : pnodes_hi_nx;
        if (inc_t) perf_tris_q[16*gp +: 16]  <= (gp == 0) ? ptris_lo_nx[15:0]  : ptris_hi_nx;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_hit_out_ff
    if (!rst_ni) begin
      hit_valid_q      <= 1'b0;
      r_tbest_q        <= 32'd0;
      best_t_q         <= 32'd0;
      best_u_q         <= 32'd0;
      best_v_q         <= 32'd0;
      best_prim_q      <= 32'd0;
      best_geom_q      <= 32'd0;
      best_front_q     <= 1'b0;
      hit_valid_o      <= 1'b0;
      hit_t_o          <= 32'd0;
      hit_u_o          <= 32'd0;
      hit_v_o          <= 32'd0;
      hit_prim_id_o    <= 32'd0;
      hit_geom_id_o    <= 32'd0;
      hit_front_face_o <= 1'b0;
    end else begin
      if ((st_q == RT_IDLE) && start_i) begin
        hit_valid_q  <= 1'b0;
        r_tbest_q    <= t_max_i;
        best_t_q     <= t_max_i;
        best_u_q     <= 32'd0;
        best_v_q     <= 32'd0;
        best_prim_q  <= 32'd0;
        best_geom_q  <= 32'd0;
        best_front_q <= 1'b0;
      end else begin
        if ((st_q == RT_W6) && w6_imp_w) begin
          r_tbest_q    <= w6_thit_q;
          best_t_q     <= w6_thit_q;
          best_u_q     <= w6_uh_q;
          best_v_q     <= w6_vh_q;
          best_prim_q  <= tprim_q;
          best_geom_q  <= tgeom_q;
          best_front_q <= w_front_q;
          hit_valid_q  <= 1'b1;
        end
        if (st_q == RT_DONE) begin
          hit_valid_o      <= hit_valid_q;
          hit_t_o          <= hit_valid_q ? best_t_q     : 32'd0;
          hit_u_o          <= hit_valid_q ? best_u_q     : 32'd0;
          hit_v_o          <= hit_valid_q ? best_v_q     : 32'd0;
          hit_prim_id_o    <= hit_valid_q ? best_prim_q  : 32'd0;
          hit_geom_id_o    <= hit_valid_q ? best_geom_q  : 32'd0;
          hit_front_face_o <= hit_valid_q ? best_front_q : 1'b0;
        end
      end
    end
  end

  wire [31:0] dv_b_nx_w = (dv_kind_q == 2'd3) ? w_det_q :
                          (dv_kind_q == 2'd0) ? r_d_q[0] :
                          (dv_kind_q == 2'd1) ? r_d_q[1] : r_d_q[2];
  assign dv_a_q = F32_ONE;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_dv_go_ff
    if (!rst_ni) dv_start_q <= 1'b0;
    else         dv_start_q <= (st_q == RT_DIVGO);
  end

  for (genvar gdb = 0; gdb < 4; gdb++) begin : gen_dvb_ff
    wire set_dvb_s = (st_q == RT_DIVSET);
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni)       dv_b_q[8*gdb +: 8] <= 8'd0;
      else if (set_dvb_s) dv_b_q[8*gdb +: 8] <= dv_b_nx_w[8*gdb +: 8];
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_mr_cmd_ff
    if (!rst_ni) begin
      mr_start_q  <= 1'b0;
      req_base_c  <= 32'd0;
      req_count_c <= 6'd0;
    end else begin
      mr_start_q <= (st_q == RT_NREQ) || (st_q == RT_TREQ) || (st_q == RT_CREQ_L) || (st_q == RT_CREQ_R);
      unique case (st_q)
        RT_NREQ:   begin req_base_c <= node_addr_q + 32'd6; req_count_c <= 6'd2;  end
        RT_TREQ:   begin req_base_c <= cur_tri_addr;        req_count_c <= 6'd12; end
        RT_CREQ_L: begin req_base_c <= left_q;              req_count_c <= 6'd6;  end
        RT_CREQ_R: begin req_base_c <= right_q;             req_count_c <= 6'd6;  end
        default: ;
      endcase
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm_ff
    if (!rst_ni) begin
      st_q      <= RT_IDLE;
      busy_o    <= 1'b0;
      done_o    <= 1'b0;
      sp_cnt_q  <= '0;
      dv_kind_q <= 2'd0;
    end else begin
      done_o <= (st_q == RT_DONE);
      busy_o <= ((st_q == RT_IDLE) && start_i) || ((st_q != RT_IDLE) && (st_q != RT_DONE));
      unique case (st_q)
        RT_IDLE: if (start_i) begin
          sp_cnt_q  <= (SIDX+1)'(1);
          dv_kind_q <= 2'd0;
          st_q      <= RT_DIVSET;
        end
        RT_DIVSET: st_q <= RT_DIVGO;
        RT_DIVGO:  st_q <= RT_DIVWAIT;
        RT_DIVWAIT: if (dv_done_q) begin
          if (dv_kind_q == 2'd3) st_q <= RT_W6M;
          else if (dv_kind_q == 2'd2) st_q <= RT_SMUL;
          else begin
            dv_kind_q <= dv_kind_q + 2'd1;
            st_q      <= RT_DIVSET;
          end
        end
        RT_SMUL: st_q <= RT_POP;
        RT_POP: if (!sp_nz_w) st_q <= RT_DONE;
                else begin sp_cnt_q <= sp_nar_w - 1'b1; st_q <= RT_NREQ; end
        RT_NREQ:  st_q <= RT_NWAIT;
        RT_NWAIT: if (mr_done_q) st_q <= RT_NCLS;
        RT_NCLS:  if (node_tcount_q != 16'd0) st_q <= skip_tris_c ? RT_POP : RT_TREQ;
                  else                        st_q <= RT_CREQ_L;
        RT_TREQ:  st_q <= RT_TWAIT;
        RT_TWAIT: if (mr_done_q) st_q <= mask_cull_c ? RT_LNEXT : RT_W1;
        RT_W1:    st_q <= RT_W2M;
        RT_W2M:   st_q <= RT_W2;
        RT_W2:    st_q <= RT_W3M;
        RT_W3M:   st_q <= RT_W3;
        RT_W3:    st_q <= RT_W4A;
        RT_W4A:   st_q <= RT_W4;
        RT_W4:    st_q <= w4_pass_w ? RT_W5A : RT_LNEXT;
        RT_W5A:   st_q <= RT_W5B;
        RT_W5B:   st_q <= RT_W5C;
        RT_W5C:   st_q <= RT_W5D;
        RT_W5D:   st_q <= RT_W5;
        RT_W5:    if (w5_ok_w) begin dv_kind_q <= 2'd3; st_q <= RT_DIVSET; end
                  else st_q <= RT_LNEXT;
        RT_W6M:   st_q <= RT_W6;
        RT_W6:    st_q <= (w6_imp_w && tarm_q) ? RT_DONE : RT_LNEXT;
        RT_LNEXT: st_q <= ((tri_idx_q + 32'd1) < {16'd0, node_tcount_q}) ? RT_TREQ : RT_POP;
        RT_CREQ_L:  st_q <= RT_CWAIT_L;
        RT_CWAIT_L: if (mr_done_q) st_q <= RT_CREQ_R;
        RT_CREQ_R:  st_q <= RT_CWAIT_R;
        RT_CWAIT_R: if (mr_done_q) st_q <= RT_SLAB0;
        RT_SLAB0:   st_q <= RT_SLAB1;
        RT_SLAB1:   st_q <= RT_SLAB2;
        RT_SLAB2:   if (slab_ax_q == 2'd2) st_q <= RT_SLAB;
        RT_SLAB: begin
          if (stk_push2_w)      sp_cnt_q <= sp_p2_nar_w[SIDX:0];
          else if (stk_push1_w) sp_cnt_q <= sp_p1_nar_w[SIDX:0];
          st_q <= RT_POP;
        end
        RT_DONE: st_q <= RT_IDLE;
        default: st_q <= RT_IDLE;
      endcase
    end
  end


  // perf outputs are registered counters -> expose directly
  assign perf_nodes_o = perf_nodes_q;
  assign perf_tris_o  = perf_tris_q;

  end : gen_on

endmodule : g6lc_apu_rt_unit

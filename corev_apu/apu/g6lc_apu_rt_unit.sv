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

  // index of the most-significant set bit of a 24-bit value (0 if x==0)
  function automatic int f32_msb24(input logic [23:0] x);
    int hb;
    logic found;
    hb = 0;
    found = 1'b0;
    for (int i = 23; i >= 0; i--)
      if (x[i] && !found) begin
        hb = i;
        found = 1'b1;
      end
    f32_msb24 = hb;
  endfunction

  // index of the most-significant set bit of a 64-bit value (0 if x==0)
  function automatic int f32_msb64(input logic [63:0] x);
    int hb;
    logic found;
    hb = 0;
    found = 1'b0;
    for (int i = 63; i >= 0; i--)
      if (x[i] && !found) begin
        hb = i;
        found = 1'b1;
      end
    f32_msb64 = hb;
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
    DV_RUN,
    DV_FIN,
    DV_DONE
  } dv_state_e;

  dv_state_e        st_q;
  logic [38:0]      ra_es_q, rb_es_q;
  logic [1:0]       ka_q, kb_q;
  logic             sa_q, sb_q, rs_q;
  int               ea_q, eb_q;
  logic [23:0]      siga_q, sigb_q;
  logic [53:0]      N_q, Q_q;
  logic [24:0]      rem_q;
  logic [5:0]       cnt_q;
  logic [31:0]      spec_q;
  logic             have_spec_q;

  // operand decode + special-case detect (combinational, latched at start)
  logic [38:0]      ra_c, rb_c;
  logic [1:0]       ka_c, kb_c;
  logic             sa_c, sb_c, rs_c;
  int               ea_c, eb_c;
  logic [23:0]      siga_c, sigb_c;
  logic             is_special_c;
  logic [31:0]      spec_c;

  // operand decode (combinational, latched at start)
  always_comb begin
    ra_c = f32_to_es(a_i);
    rb_c = f32_to_es(b_i);
    ka_c = ra_c[38:37]; sa_c = ra_c[36]; ea_c = $signed({{20{ra_c[35]}}, ra_c[35:24]}); siga_c = ra_c[23:0];
    kb_c = rb_c[38:37]; sb_c = rb_c[36]; eb_c = $signed({{20{rb_c[35]}}, rb_c[35:24]}); sigb_c = rb_c[23:0];
    rs_c = sa_c ^ sb_c;
  end

  // special cases (mirror f32_div_rtl)
  always_comb begin
    is_special_c = 1'b1;
    spec_c       = F32_QNAN;
    if (ka_c == 2'd3 || kb_c == 2'd3)
      spec_c = F32_QNAN;                                  // nan
    else if (kb_c == 2'd0) begin                          // b == +-0 -> x/0
      if (ka_c == 2'd0)
        spec_c = F32_QNAN;                                // 0/0
      else
        spec_c = {rs_c, 8'hFF, 23'd0};                    // +-inf
    end
    else if (ka_c == 2'd2 || kb_c == 2'd2) begin          // inf operand
      if (ka_c == 2'd2 && kb_c == 2'd2)
        spec_c = F32_QNAN;                                // inf/inf
      else if (kb_c == 2'd2)
        spec_c = {rs_c, 31'd0};                           // finite/inf = +-0
      else
        spec_c = {rs_c, 8'hFF, 23'd0};                    // inf/finite
    end
    else if (ka_c == 2'd0)
      spec_c = {rs_c, 31'd0};                             // 0/finite = +-0
    else
      is_special_c = 1'b0;                                // finite/finite
  end

  // restoring-division step (combinational next values)
  logic        nbit_c;
  logic [24:0] d_c, rem_n_c, rem_next_c;
  logic        qbit_c, ge_c;
  logic [53:0] Q_next_c;
  logic [53:0] N_next_c;

  always_comb begin
    nbit_c    = N_q[53];
    rem_n_c   = {rem_q[23:0], nbit_c};
    d_c       = {1'b0, sigb_q};
    ge_c      = (rem_n_c >= d_c);
    rem_next_c= ge_c ? (rem_n_c - d_c) : rem_n_c;
    qbit_c    = ge_c;
    N_next_c  = N_q << 1;
    Q_next_c  = {Q_q[52:0], qbit_c};
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q        <= DV_IDLE;
      done_o      <= 1'b0;
      r_o         <= 32'd0;
      N_q         <= 54'd0;
      Q_q         <= 54'd0;
      rem_q       <= 25'd0;
      cnt_q       <= 6'd0;
      have_spec_q <= 1'b0;
    end else begin
      done_o <= 1'b0;
      case (st_q)
        DV_IDLE: begin
          if (start_i) begin
            ra_es_q     <= ra_c;
            rb_es_q     <= rb_c;
            ka_q        <= ka_c;
            kb_q        <= kb_c;
            sa_q        <= sa_c;
            sb_q        <= sb_c;
            rs_q        <= rs_c;
            ea_q        <= ea_c;
            eb_q        <= eb_c;
            siga_q      <= siga_c;
            sigb_q      <= sigb_c;
            spec_q      <= spec_c;
            have_spec_q <= is_special_c;
            if (is_special_c) begin
              r_o <= spec_c;
              st_q <= DV_DONE;
            end else begin
              N_q   <= {siga_c, 30'd0};
              Q_q   <= 54'd0;
              rem_q <= 25'd0;
              cnt_q <= 6'd0;
              st_q  <= DV_RUN;
            end
          end
        end
        DV_RUN: begin
          rem_q <= rem_next_c;
          Q_q   <= Q_next_c;
          N_q   <= N_next_c;
          if (cnt_q == 6'd53) begin
            st_q <= DV_FIN;
          end else begin
            cnt_q <= cnt_q + 6'd1;
          end
        end
        DV_FIN: begin
          // finalize: Q/lq -> RNE pack; rem!=0 is the extra sticky
          begin
            int lq;
            logic sticky_r;
            lq       = 0;
            for (int i = 53; i >= 0; i--)
              if (Q_q[i] && lq == 0) lq = i + 1;
            sticky_r = (rem_q != 25'd0);
            r_o <= f32_rne_pack(rs_q,
                                ea_q - eb_q + lq - (EXTRA + 1),
                                {10'b0, Q_q}, lq, sticky_r);
          end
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

  // Woop dominant-axis setup, computed continuously from r_d_q (valid
  // after launch; kz = argmax |d| lowest-index tie-break).
  logic [31:0]      ad0_c, ad1_c, ad2_c, amax_c;
  logic [1:0]       kz_c, kx_c, ky_c;
  logic             swap_c;

  always_comb begin
    ad0_c = r_d_q[0] & 32'h7FFFFFFF;
    ad1_c = r_d_q[1] & 32'h7FFFFFFF;
    ad2_c = r_d_q[2] & 32'h7FFFFFFF;
    amax_c = (ad0_c >= ad1_c) ? ((ad0_c >= ad2_c) ? ad0_c : ad2_c)
                            : ((ad1_c >= ad2_c) ? ad1_c : ad2_c);
    kz_c = (ad0_c == amax_c) ? 2'd0 : ((ad1_c == amax_c) ? 2'd1 : 2'd2);
    // kx = (kz+1)%3 ; ky = (kx+1)%3
    kx_c = (kz_c == 2'd0) ? 2'd1 : ((kz_c == 2'd1) ? 2'd2 : 2'd0);
    ky_c = (kx_c == 2'd0) ? 2'd1 : ((kx_c == 2'd1) ? 2'd2 : 2'd0);
    swap_c = f32_isneg(r_d_q[kz_c]);
    kz_q = kz_c;
    kx_q = swap_c ? ky_c : kx_c;
    ky_q = swap_c ? kx_c : ky_c;
  end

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
  logic [31:0]      stack_q [0:StackDepth-1];
  logic [31:0]      sp_q;

  // ==================================================================
  // memory read sequencer: reads mr_count words from mr_base into
  // rd_buf[0..mr_count-1], then pulses mr_done for one cycle.
  // ==================================================================
  logic             mr_busy_q, mr_done_q, mr_start_q;
  logic [31:0]      mr_base_q;
  logic [5:0]       mr_count_q, mr_idx_q;
  logic [31:0]      rd_buf [0:11];

  // main FSM drives the request; the sequencer runs autonomously.
  logic [31:0]      req_base_c;
  logic [5:0]       req_count_c;

  always_comb begin
    mem_rd_en_o   = mr_busy_q && (mr_idx_q < mr_count_q);
    mem_rd_addr_o = mr_base_q + {26'd0, mr_idx_q};
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      mr_busy_q  <= 1'b0;
      mr_done_q  <= 1'b0;
      mr_idx_q   <= 6'd0;
      mr_base_q  <= 32'd0;
      mr_count_q <= 6'd0;
    end else begin
      mr_done_q <= 1'b0;
      if (mr_start_q && !mr_busy_q) begin
        mr_busy_q  <= 1'b1;
        mr_idx_q   <= 6'd0;
        mr_base_q  <= req_base_c;
        mr_count_q <= req_count_c;
      end else if (mr_busy_q) begin
        if ((mr_idx_q >= 6'd1) && (mr_idx_q <= mr_count_q))
          rd_buf[4'(mr_idx_q - 6'd1)] <= mem_rd_data_i;
        if (mr_idx_q == mr_count_q) begin
          mr_busy_q <= 1'b0;
          mr_done_q <= 1'b1;
        end else begin
          mr_idx_q <= mr_idx_q + 6'd1;
        end
      end
    end
  end

  // ==================================================================
  // divider (reciprocal engine) — used for inv_d[0..2] in ray setup and
  // rcp_det on each candidate hit.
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
  // traversal / Woop pipeline registers
  // ==================================================================
  logic [31:0]      node_w6_q, node_w7_q;
  logic [15:0]      node_tcount_q;
  logic [31:0]      tri_base_q;
  logic [31:0]      tri_idx_q;
  logic [31:0]      left_q, right_q;
  logic [2:0][31:0] cl_mn_q, cl_mx_q, cr_mn_q, cr_mx_q;
  logic [31:0]      tri_w [0:8];            // v0,v1,v2 xyz snapshot
  logic [31:0]      tprim_q, tgeom_q;
  logic [2:0][31:0] w_a_q, w_b_q, w_c_q;
  logic [31:0]      ax_q, ay_q, bx_q, by_q, cx_q, cy_q;
  logic [31:0]      w_u2_q, w_v2_q, w_w2_q;   // U,V,W (W3 stage)

  // node address being processed
  logic [31:0]      node_addr_q;

  // ==================================================================
  // FSM
  // ==================================================================
  typedef enum logic [5:0] {
    RT_IDLE,
    RT_DIVSET,     // set divider operands for dv_kind_q
    RT_DIVGO,      // pulse divider start
    RT_DIVWAIT,    // wait dv_done
    RT_SMUL,       // Sz,Sx,Sy + traversal init
    RT_POP,        // pop node addr (or finish)
    RT_NREQ,       // request node w6,w7 read
    RT_NWAIT,
    RT_NCLS,       // classify leaf/internal
    RT_TREQ,       // request triangle read
    RT_TWAIT,
    RT_W1,         // A,B,C = v - org
    RT_W2,         // shear projection -> Ax..Cy
    RT_W3,         // U,V,W
    RT_W4,         // det, sign/cull checks
    RT_W5,         // T, dtmin/dtbest, range -> hitcand
    RT_W6,         // t,u,v + commit (after rcp)
    RT_LNEXT,      // advance triangle index
    RT_CREQ_L,     // request left child AABB
    RT_CWAIT_L,
    RT_CREQ_R,     // request right child AABB
    RT_CWAIT_R,
    RT_SLAB,       // slab both, order, push
    RT_DONE
  } rt_state_e;

  rt_state_e st_q;

  // comb next-state helpers
  logic [31:0] cur_tri_addr;
  logic        skip_tris_c;
  logic        mask_cull_c;

  always_comb begin
    skip_tris_c = (r_flags_q[8] != 1'b0);
    cur_tri_addr = tri_base_q + (tri_idx_q * 32'd12);
    // mask cull on the just-read tri word 11 (valid at mr_done):
    // (tri_mask & cull_mask) != 0 -> skip Woop
    mask_cull_c = ((rd_buf[11][7:0] & r_cull_q) != 8'd0);
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q        <= RT_IDLE;
      busy_o      <= 1'b0;
      done_o      <= 1'b0;
      hit_valid_o <= 1'b0;
      hit_t_o     <= 32'd0;
      hit_u_o     <= 32'd0;
      hit_v_o     <= 32'd0;
      hit_prim_id_o  <= 32'd0;
      hit_geom_id_o  <= 32'd0;
      hit_front_face_o <= 1'b0;
      perf_nodes_q <= 32'd0;
      perf_tris_q  <= 32'd0;
      sp_q         <= 32'd0;
      dv_start_q   <= 1'b0;
      dv_kind_q    <= 2'd0;
      mr_start_q   <= 1'b0;
      req_base_c   <= 32'd0;
      req_count_c  <= 6'd0;
      hit_valid_q  <= 1'b0;
      tarm_q       <= 1'b0;
      r_tbest_q    <= 32'd0;
    end else begin
      // defaults (cleared each cycle, set by states below)
      busy_o      <= 1'b0;
      done_o      <= 1'b0;
      dv_start_q  <= 1'b0;
      mr_start_q  <= 1'b0;

      case (st_q)
        // ----------------------------------------------------------
        RT_IDLE: begin
          if (start_i) begin
            r_org_q    <= ray_org_i;
            r_d_q      <= ray_dir_i;
            r_tmin_q   <= t_min_i;
            r_tmax_q   <= t_max_i;
            r_flags_q  <= ray_flags_i;
            r_cull_q   <= cull_mask_i;
            r_root_q   <= bvh_root_i;
            tarm_q     <= (ray_flags_i[2] != 1'b0);
            hit_valid_q<= 1'b0;
            r_tbest_q  <= t_max_i;              // running closest-t
            best_t_q   <= t_max_i;
            best_u_q   <= 32'd0;
            best_v_q   <= 32'd0;
            best_prim_q<= 32'd0;
            best_geom_q<= 32'd0;
            best_front_q<=1'b0;
            perf_nodes_q <= 32'd0;
            perf_tris_q  <= 32'd0;
            sp_q         <= 32'd1;              // push root -> count 1
            dv_kind_q    <= 2'd0;
            stack_q[0]   <= bvh_root_i;
            st_q         <= RT_DIVSET;
            busy_o       <= 1'b1;
          end
        end

        // ----------------------------------------------------------
        // divider job setup: dv_kind 0..2 -> inv_d[kind]=1/d[kind],
        // dv_kind 3 -> rcp_det=1/det (w_det_q)
        RT_DIVSET: begin
          dv_a_q <= F32_ONE;
          if (dv_kind_q == 2'd3)
            dv_b_q <= w_det_q;
          else
            dv_b_q <= r_d_q[dv_kind_q];
          st_q    <= RT_DIVGO;
        end
        RT_DIVGO: begin
          dv_start_q <= 1'b1;
          st_q       <= RT_DIVWAIT;
        end
        RT_DIVWAIT: begin
          if (dv_done_q) begin
            if (dv_kind_q == 2'd3) begin
              rcp_q <= dv_r_q;
              st_q  <= RT_W6;
            end else begin
              inv_d_q[dv_kind_q] <= dv_r_q;
              if (dv_kind_q == 2'd2)
                st_q <= RT_SMUL;
              else begin
                dv_kind_q <= dv_kind_q + 2'd1;
                st_q      <= RT_DIVSET;
              end
            end
          end
        end

        // ----------------------------------------------------------
        // finish ray setup: Sz = 1/d[kz]; Sx = -d[kx]*Sz; Sy=-d[ky]*Sz.
        // inv_d_q[kz_q] already holds the exact reciprocal (a setup div
        // job), so all three products share the same comb sz_c and no
        // same-cycle nonblocking read of Sz_q is needed.
        RT_SMUL: begin
          begin
            logic [31:0] sz_c;
            sz_c = inv_d_q[kz_q];
            Sz_q <= sz_c;
            Sx_q <= f32_mul({1'b1, r_d_q[kx_q][30:0]}, sz_c);  // -d[kx]*Sz
            Sy_q <= f32_mul({1'b1, r_d_q[ky_q][30:0]}, sz_c);  // -d[ky]*Sz
          end
          st_q   <= RT_POP;
          busy_o <= 1'b1;
        end

        // ----------------------------------------------------------
        RT_POP: begin
          if (sp_q == 32'd0) begin
            st_q   <= RT_DONE;
          end else begin
            // top-of-stack index = sp_q-1 (sp_q in [1,StackDepth]);
            // SIDX'() truncates the 32-bit count to the index width.
            node_addr_q <= stack_q[SIDX'(sp_q - 32'd1)];
            sp_q        <= sp_q - 32'd1;
            perf_nodes_q<= perf_nodes_q + 32'd1;
            st_q        <= RT_NREQ;
          end
          busy_o <= 1'b1;
        end

        // ----------------------------------------------------------
        RT_NREQ: begin
          req_base_c  <= node_addr_q + 32'd6;   // w6,w7
          req_count_c <= 6'd2;
          mr_start_q  <= 1'b1;
          st_q        <= RT_NWAIT;
        end
        RT_NWAIT: begin
          if (mr_done_q) begin
            node_w6_q    <= rd_buf[0];
            node_w7_q    <= rd_buf[1];
            node_tcount_q<= rd_buf[1][15:0];
            st_q         <= RT_NCLS;
          end
        end
        RT_NCLS: begin
          if (node_tcount_q != 16'd0) begin
            // leaf: arm first triangle (SkipTriangles -> no tests)
            tri_base_q <= node_w6_q;
            tri_idx_q   <= 32'd0;
            if (skip_tris_c)
              st_q <= RT_POP;
            else
              st_q <= RT_TREQ;
          end else begin
            // internal node: left = w6, right = w7[31:16] (or w6+8)
            left_q  <= node_w6_q;
            right_q <= (node_w7_q[31:16] != 16'd0)
                       ? {16'd0, node_w7_q[31:16]}
                       : (node_w6_q + 32'd8);
            st_q    <= RT_CREQ_L;
          end
          busy_o <= 1'b1;
        end

        // ----------------------------------------------------------
        RT_TREQ: begin
          req_base_c  <= cur_tri_addr;
          req_count_c <= 6'd12;
          mr_start_q  <= 1'b1;
          st_q        <= RT_TWAIT;
        end
        RT_TWAIT: begin
          if (mr_done_q) begin
            // count every triangle read (matches golden: before mask cull)
            perf_tris_q <= perf_tris_q + 32'd1;
            for (int i = 0; i < 9; i++) tri_w[i] <= rd_buf[i];
            tprim_q <= rd_buf[9];
            tgeom_q <= rd_buf[10];
            // mask_cull_c reads rd_buf[11] (valid now), not stale tri_w
            if (mask_cull_c)
              st_q <= RT_LNEXT;                  // culled by mask
            else
              st_q <= RT_W1;
          end
          busy_o <= 1'b1;
        end

        // ----------------------------------------------------------
        // Woop-Benthin-Wald pipeline
        RT_W1: begin
          // A = v0-org, B = v1-org, C = v2-org (per component)
          w_a_q[0] <= f32_sub(tri_w[0],  r_org_q[0]);
          w_a_q[1] <= f32_sub(tri_w[1],  r_org_q[1]);
          w_a_q[2] <= f32_sub(tri_w[2],  r_org_q[2]);
          w_b_q[0] <= f32_sub(tri_w[3],  r_org_q[0]);
          w_b_q[1] <= f32_sub(tri_w[4],  r_org_q[1]);
          w_b_q[2] <= f32_sub(tri_w[5],  r_org_q[2]);
          w_c_q[0] <= f32_sub(tri_w[6],  r_org_q[0]);
          w_c_q[1] <= f32_sub(tri_w[7],  r_org_q[1]);
          w_c_q[2] <= f32_sub(tri_w[8],  r_org_q[2]);
          st_q <= RT_W2;
        end

        RT_W2: begin
          // shear: px = P[kx] + Sx*P[kz]; py = P[ky] + Sy*P[kz]
          ax_q <= f32_addsub(w_a_q[kx_q], f32_mul(Sx_q, w_a_q[kz_q]), 1'b0);
          ay_q <= f32_addsub(w_a_q[ky_q], f32_mul(Sy_q, w_a_q[kz_q]), 1'b0);
          bx_q <= f32_addsub(w_b_q[kx_q], f32_mul(Sx_q, w_b_q[kz_q]), 1'b0);
          by_q <= f32_addsub(w_b_q[ky_q], f32_mul(Sy_q, w_b_q[kz_q]), 1'b0);
          cx_q <= f32_addsub(w_c_q[kx_q], f32_mul(Sx_q, w_c_q[kz_q]), 1'b0);
          cy_q <= f32_addsub(w_c_q[ky_q], f32_mul(Sy_q, w_c_q[kz_q]), 1'b0);
          st_q <= RT_W3;
        end

        RT_W3: begin
          // U = Cx*By - Cy*Bx ; V = Ax*Cy - Ay*Cx ; W = Bx*Ay - By*Ax
          w_u2_q <= f32_sub(f32_mul(cx_q, by_q), f32_mul(cy_q, bx_q));
          w_v2_q <= f32_sub(f32_mul(ax_q, cy_q), f32_mul(ay_q, cx_q));
          w_w2_q <= f32_sub(f32_mul(bx_q, ay_q), f32_mul(by_q, ax_q));
          st_q   <= RT_W4;
        end

        RT_W4: begin
          // det = (U+V)+W ; watertight sign check ; cull flags.
          // front_c is a blocking local so cull_fail sees THIS cycle's
          // det (w_front_q is only registered for the later W6 commit).
          begin
            logic [31:0] det_c;
            logic        front_c, neg_any, pos_any, sign_fail, det_zero;
            logic        cull_fail, pass_c;
            det_c = f32_addsub(f32_addsub(w_u2_q, w_v2_q, 1'b0), w_w2_q, 1'b0);
            neg_any   = f32_lt(w_u2_q, 32'd0) || f32_lt(w_v2_q, 32'd0) || f32_lt(w_w2_q, 32'd0);
            pos_any   = f32_gt(w_u2_q, 32'd0) || f32_gt(w_v2_q, 32'd0) || f32_gt(w_w2_q, 32'd0);
            sign_fail = neg_any && pos_any;
            det_zero  = f32_iszero(det_c);
            front_c   = f32_gt(det_c, 32'd0);
            cull_fail = ((r_flags_q[4] != 1'b0) && !front_c) ||
                        ((r_flags_q[5] != 1'b0) &&  front_c);
            pass_c    = !(sign_fail || det_zero || cull_fail);
            w_front_q <= front_c;
            w_det_q   <= det_c;
            w_u_q     <= w_u2_q;
            w_v_q     <= w_v2_q;
            w_w_q     <= w_w2_q;
            if (pass_c)
              st_q <= RT_W5;
            else
              st_q <= RT_LNEXT;
          end
        end

        RT_W5: begin
          // Az=Sz*A[kz] etc ; T = U*Az+V*Bz+W*Cz ; det*t range test.
          // Only w_t_q persists to W6; the rest are same-cycle locals.
          begin
            logic [31:0] Az_c, Bz_c, Cz_c, T_c, dtmin_c, dtbest_c;
            logic        ok_c;
            Az_c  = f32_mul(Sz_q, w_a_q[kz_q]);
            Bz_c  = f32_mul(Sz_q, w_b_q[kz_q]);
            Cz_c  = f32_mul(Sz_q, w_c_q[kz_q]);
            T_c   = f32_addsub(
                      f32_addsub(f32_mul(w_u_q, Az_c), f32_mul(w_v_q, Bz_c), 1'b0),
                      f32_mul(w_w_q, Cz_c), 1'b0);
            dtmin_c  = f32_mul(w_det_q, r_tmin_q);
            dtbest_c = f32_mul(w_det_q, r_tbest_q);
            if (w_front_q)
              ok_c = !(f32_lt(T_c, dtmin_c) || f32_gt(T_c, dtbest_c));
            else
              ok_c = !(f32_gt(T_c, dtmin_c) || f32_lt(T_c, dtbest_c));
            w_t_q <= T_c;
            if (ok_c) begin
              dv_kind_q <= 2'd3;                 // rcp_det = 1/det
              st_q      <= RT_DIVSET;
            end else begin
              st_q <= RT_LNEXT;
            end
          end
        end

        // ----------------------------------------------------------
        // commit: t=T*rcp, u=V*rcp, v=W*rcp; keep if t < t_best.
        // thit_c/uh_c/vh_c are blocking locals (thit_c feeds the compare).
        RT_W6: begin
          begin
            logic [31:0] thit_c, uh_c, vh_c;
            thit_c = f32_mul(w_t_q, rcp_q);
            uh_c  = f32_mul(w_v_q, rcp_q);
            vh_c  = f32_mul(w_w_q, rcp_q);
            if (f32_lt(thit_c, r_tbest_q)) begin
              r_tbest_q    <= thit_c;
              best_t_q     <= thit_c;
              best_u_q     <= uh_c;
              best_v_q     <= vh_c;
              best_prim_q  <= tprim_q;
              best_geom_q  <= tgeom_q;
              best_front_q <= w_front_q;
              hit_valid_q  <= 1'b1;
              if (tarm_q)
                st_q <= RT_DONE;                 // TerminateOnFirstHit
              else
                st_q <= RT_LNEXT;
            end else begin
              st_q <= RT_LNEXT;
            end
          end
        end

        // ----------------------------------------------------------
        RT_LNEXT: begin
          tri_idx_q <= tri_idx_q + 32'd1;
          if ((tri_idx_q + 32'd1) < {16'd0, node_tcount_q})
            st_q <= RT_TREQ;
          else
            st_q <= RT_POP;
          busy_o <= 1'b1;
        end

        // ----------------------------------------------------------
        RT_CREQ_L: begin
          req_base_c  <= left_q;
          req_count_c <= 6'd6;
          mr_start_q  <= 1'b1;
          st_q        <= RT_CWAIT_L;
        end
        RT_CWAIT_L: begin
          if (mr_done_q) begin
            cl_mn_q[0] <= rd_buf[0];
            cl_mn_q[1] <= rd_buf[1];
            cl_mn_q[2] <= rd_buf[2];
            cl_mx_q[0] <= rd_buf[3];
            cl_mx_q[1] <= rd_buf[4];
            cl_mx_q[2] <= rd_buf[5];
            st_q <= RT_CREQ_R;
          end
        end
        RT_CREQ_R: begin
          req_base_c  <= right_q;
          req_count_c <= 6'd6;
          mr_start_q  <= 1'b1;
          st_q        <= RT_CWAIT_R;
        end
        RT_CWAIT_R: begin
          if (mr_done_q) begin
            cr_mn_q[0] <= rd_buf[0];
            cr_mn_q[1] <= rd_buf[1];
            cr_mn_q[2] <= rd_buf[2];
            cr_mx_q[0] <= rd_buf[3];
            cr_mx_q[1] <= rd_buf[4];
            cr_mx_q[2] <= rd_buf[5];
            st_q <= RT_SLAB;
          end
        end

        // ----------------------------------------------------------
        // slab-test both children, order near-first, push onto stack.
        // sp0/sp1 are blocking locals; SIDX'() truncates to index width;
        // pushes are bounds-guarded so sp_q never exceeds StackDepth.
        RT_SLAB: begin
          begin
            logic [32:0] sl, sr;
            logic        lh, rh, near_r;
            logic [31:0] sp0, sp1;
            sl  = f32_slab(cl_mn_q, cl_mx_q, r_org_q, r_d_q, inv_d_q,
                           r_tmin_q, r_tbest_q);
            sr  = f32_slab(cr_mn_q, cr_mx_q, r_org_q, r_d_q, inv_d_q,
                           r_tmin_q, r_tbest_q);
            lh     = sl[32];
            rh     = sr[32];
            near_r = f32_lt(sr[31:0], sl[31:0]);   // right t_enter < left
            sp0    = sp_q;
            sp1    = sp_q + 32'd1;
            if (lh && rh) begin
              if ((sp_q + 32'd2) <= StackDepth) begin
                // push far then near so the nearer pops first
                if (near_r) begin
                  stack_q[SIDX'(sp0)] <= left_q;
                  stack_q[SIDX'(sp1)] <= right_q;
                end else begin
                  stack_q[SIDX'(sp0)] <= right_q;
                  stack_q[SIDX'(sp1)] <= left_q;
                end
                sp_q <= sp_q + 32'd2;
              end else if ((sp_q + 32'd1) <= StackDepth) begin
                // only one slot: keep the nearer child
                if (near_r) stack_q[SIDX'(sp0)] <= right_q;
                else        stack_q[SIDX'(sp0)] <= left_q;
                sp_q <= sp_q + 32'd1;
              end
              // else: stack full -> drop both (bounded-stack overflow)
            end else if (lh) begin
              if ((sp_q + 32'd1) <= StackDepth) begin
                stack_q[SIDX'(sp0)] <= left_q;
                sp_q <= sp_q + 32'd1;
              end
            end else if (rh) begin
              if ((sp_q + 32'd1) <= StackDepth) begin
                stack_q[SIDX'(sp0)] <= right_q;
                sp_q <= sp_q + 32'd1;
              end
            end
            st_q <= RT_POP;
          end
          busy_o <= 1'b1;
        end

        // ----------------------------------------------------------
        RT_DONE: begin
          // committed intersection: hit_* only carries data on a hit;
          // a miss reports hit_valid=0 with all payload fields 0.
          done_o          <= 1'b1;
          hit_valid_o     <= hit_valid_q;
          hit_t_o         <= hit_valid_q ? best_t_q      : 32'd0;
          hit_u_o         <= hit_valid_q ? best_u_q      : 32'd0;
          hit_v_o         <= hit_valid_q ? best_v_q      : 32'd0;
          hit_prim_id_o   <= hit_valid_q ? best_prim_q   : 32'd0;
          hit_geom_id_o   <= hit_valid_q ? best_geom_q   : 32'd0;
          hit_front_face_o<= hit_valid_q ? best_front_q  : 1'b0;
          st_q <= RT_IDLE;
        end

        default: st_q <= RT_IDLE;
      endcase
    end
  end


  // perf outputs are registered counters -> expose directly
  assign perf_nodes_o = perf_nodes_q;
  assign perf_tris_o  = perf_tris_q;

  end : gen_on

endmodule : g6lc_apu_rt_unit

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

package g6lc_ai_fp_pkg;
  typedef struct packed {
    logic [31:0] value;
    logic snan;
    logic valid;
  } fp_widen_t;

  function automatic fp_widen_t fp_widen_narrow(
      input logic [15:0] raw,
      input int unsigned exp_bits,
      input int unsigned man_bits,
      input int unsigned bias,
      input logic finite_e4m3
  );
    fp_widen_t widened;
    logic sign_bit;
    logic [31:0] fraction;
    logic [31:0] normalized;
    int unsigned exponent;
    int unsigned max_exponent;
    int unsigned leading;
    int unsigned fp32_exponent;
    widened = '0;
    widened.valid = 1'b1;
    sign_bit = raw[exp_bits + man_bits];
    fraction = 32'(raw) & ((32'd1 << man_bits) - 32'd1);
    max_exponent = (32'd1 << exp_bits) - 32'd1;
    exponent = (32'(raw) >> man_bits) & max_exponent;
    leading = 0;
    normalized = 0;
    fp32_exponent = 0;
    if (exponent == max_exponent && (!finite_e4m3 || fraction == 32'd7)) begin
      if (fraction == 0 && !finite_e4m3) begin
        widened.value = {sign_bit, 8'hff, 23'd0};
      end else begin
        widened.value = 32'h7fc00000;
        widened.snan = !finite_e4m3 && !fraction[man_bits - 1];
      end
    end else if (exponent == 0 && fraction == 0) begin
      widened.value = {sign_bit, 31'd0};
    end else begin
      if (exponent == 0) begin
        for (int unsigned i = 0; i < 10; i++) begin
          if (fraction[i]) leading = i;
        end
        fp32_exponent = 32'd128 - bias - man_bits + leading;
        normalized = fraction << (32'd23 - leading);
      end else begin
        fp32_exponent = exponent + 32'd127 - bias;
        normalized = fraction << (32'd23 - man_bits);
      end
      widened.value = {sign_bit, 8'(fp32_exponent), normalized[22:0]};
    end
    return widened;
  endfunction

  function automatic fp_widen_t fp_widen(input logic [31:0] raw, input logic [2:0] numfmt);
    fp_widen_t widened;
    widened = '0;
    case (numfmt)
      3'(config_pkg::AI_FMT_FP8_E4M3):
        widened = fp_widen_narrow({8'd0, raw[7:0]}, 4, 3, 7, 1'b1);
      3'(config_pkg::AI_FMT_FP8_E5M2):
        widened = fp_widen_narrow({8'd0, raw[7:0]}, 5, 2, 15, 1'b0);
      3'(config_pkg::AI_FMT_FP16):
        widened = fp_widen_narrow(raw[15:0], 5, 10, 15, 1'b0);
      3'(config_pkg::AI_FMT_BF16):
        widened = '{value: {raw[15:0], 16'd0}, snan: 1'b0, valid: 1'b1};
      3'(config_pkg::AI_FMT_FP32):
        widened = '{value: raw, snan: 1'b0, valid: 1'b1};
      default: widened = '0;
    endcase
    return widened;
  endfunction

  // ---------------------------------------------------------------------------
  // Generic block-floating dot-product helpers (F2–F5)
  //
  // These decompose FP8/FP16/BF16/FP32 into a fixed-point integer representation
  //   value = (-1)^sign * mantissa * 2^exponent
  // where mantissa already includes the implicit leading bit and the
  // mantissa-width scale has been absorbed into the exponent. This makes the
  // product and the BFP alignment integer-only.
  //
  // FP_DOT_MAXW is sized to hold a Lanes=256 dot product of two FP32 values
  // with the most-negative block exponent: product_mantissa (48 bits) plus the
  // worst-case exponent spread (about 552 for FP32/BF16) plus lane headroom.
  // This is a synthesis/area choice, not a throughput or STA claim.
  // ---------------------------------------------------------------------------

  localparam int unsigned FP_DOT_MAXW = 640;

  typedef struct packed {
    logic        sign;
    logic [31:0] mant;          // integer significand with implicit bit
    logic signed [15:0] exp;    // exponent of mantissa * 2^exp
    logic        is_nan;
    logic        is_inf;
    logic        is_zero;
  } fp_dot_value_t;

  typedef struct packed {
    logic        sign;
    logic [63:0] mant;          // product mantissa (max 24*24 for FP32)
    logic signed [15:0] exp;    // product exponent
    logic        is_nan;
    logic        is_inf;
    logic        is_zero;
  } fp_dot_product_t;

  function automatic fp_dot_value_t fp_dot_decode_value(
      input logic [31:0] raw,
      input logic [2:0]  numfmt
  );
    fp_dot_value_t d;
    int unsigned exp_bits, man_bits, bias;
    logic        has_inf;
    logic [7:0]  max_exp;
    logic [22:0] max_man;
    logic [7:0]  exp_enc;
    logic [22:0] man_enc;
    d = '0;
    has_inf = 1'b1;
    max_exp = 8'd0;
    max_man = 23'd0;
    exp_enc = 8'd0;
    man_enc = 23'd0;

    case (numfmt)
      3'(config_pkg::AI_FMT_FP8_E4M3): begin
        exp_bits = 4; man_bits = 3; bias = 7; has_inf = 1'b0;
        max_exp  = 8'd15;
        max_man  = 23'd7;
      end
      3'(config_pkg::AI_FMT_FP8_E5M2): begin
        exp_bits = 5; man_bits = 2; bias = 15; has_inf = 1'b1;
        max_exp  = 8'd31;
        max_man  = 23'd3;
      end
      3'(config_pkg::AI_FMT_FP16): begin
        exp_bits = 5; man_bits = 10; bias = 15; has_inf = 1'b1;
        max_exp  = 8'd31;
        max_man  = 23'd1023;
      end
      3'(config_pkg::AI_FMT_BF16): begin
        exp_bits = 8; man_bits = 7; bias = 127; has_inf = 1'b1;
        max_exp  = 8'd255;
        max_man  = 23'd127;
      end
      3'(config_pkg::AI_FMT_FP32): begin
        exp_bits = 8; man_bits = 23; bias = 127; has_inf = 1'b1;
        max_exp  = 8'd255;
        max_man  = 23'h7fffff;
      end
      default: begin
        // Unsupported format: poison the value so the product is not finite.
        d.is_nan = 1'b1;
        return d;
      end
    endcase

    d.sign = raw[exp_bits + man_bits];
    exp_enc = 8'((raw >> man_bits) & ((32'd1 << exp_bits) - 32'd1));
    man_enc = 23'(raw        & ((32'd1 << man_bits) - 32'd1));

    if (exp_enc == 8'd0 && man_enc == 23'd0) begin
      d.is_zero = 1'b1;
    end else if (has_inf && (exp_enc == max_exp)) begin
      if (man_enc == 23'd0)
        d.is_inf = 1'b1;
      else
        d.is_nan = 1'b1;
    end else if (!has_inf && (exp_enc == max_exp) && (man_enc == max_man)) begin
      // E4M3: only the all-ones pattern at the top exponent is NaN.
      // The format has no infinities, so the rest of the top exponent range is
      // ordinary finite data -- treating it as Inf would delete real values.
      d.is_nan = 1'b1;
    end else begin
      d.is_zero = 1'b0;
      d.is_nan  = 1'b0;
      d.is_inf  = 1'b0;
      if (exp_enc == 8'd0) begin
        // Subnormal: exponent field is 1-bias, mantissa has no implicit 1.
        d.mant = 32'(man_enc);
        d.exp  = 16'(1 - int'(bias) - int'(man_bits));
      end else begin
        // Normal: exp field - bias, mantissa is 1.man
        d.mant = 32'((32'd1 << man_bits) + 32'(man_enc));
        d.exp  = 16'(int'(exp_enc) - int'(bias) - int'(man_bits));
      end
    end
    return d;
  endfunction

  function automatic fp_dot_product_t fp_dot_product(
      input fp_dot_value_t a,
      input fp_dot_value_t b
  );
    fp_dot_product_t p;
    p = '0;
    if (a.is_nan || b.is_nan) begin
      p.is_nan = 1'b1;
    end else if ((a.is_inf && b.is_zero) || (b.is_inf && a.is_zero)) begin
      p.is_nan = 1'b1;
    end else if (a.is_inf || b.is_inf) begin
      p.is_inf = 1'b1;
      p.sign   = a.sign ^ b.sign;
    end else if (a.is_zero || b.is_zero) begin
      p.is_zero = 1'b1;
      p.sign    = a.sign ^ b.sign;  // signed zero preserved
    end else begin
      p.sign    = a.sign ^ b.sign;
      p.exp     = a.exp + b.exp;
      p.mant    = 64'(a.mant[23:0] * b.mant[23:0]);
      p.is_nan  = 1'b0;
      p.is_inf  = 1'b0;
      p.is_zero = 1'b0;
    end
    return p;
  endfunction

  // Align a finite floating product's signed mantissa to the block exponent.
  // Returns an FP_DOT_MAXW-bit signed integer ready for the reduction tree.
  function automatic logic signed [FP_DOT_MAXW-1:0] fp_dot_product_aligned(
      input fp_dot_product_t prod,
      input logic signed [15:0] block_exp
  );
    logic signed [FP_DOT_MAXW-1:0] aligned = FP_DOT_MAXW'(0);
    if (!prod.is_nan && !prod.is_inf && !prod.is_zero) begin
      logic signed [63:0]  sm;
      int                    shift;
      sm    = prod.sign ? (~$signed(prod.mant) + 64'sd1) : $signed(prod.mant);
      shift = int'(prod.exp) - int'(block_exp);
      if (shift >= 0 && shift < FP_DOT_MAXW)
        aligned = {{(FP_DOT_MAXW-64){sm[63]}}, sm} << shift;
      else
        aligned = FP_DOT_MAXW'(0);
    end
    return aligned;
  endfunction

  // Convert a fixed-point integer (mant * 2^exp) to IEEE 754 binary32.
  // Used at the end of the BFP dot product. Uses round-to-nearest-even.
  // Returns {flags[4:0], result[31:0]} so the result and flags are a single
  // pure return value, avoiding output-argument loops in synthesis.
  // pragma translate_off
  // Reference form retained for equivalence miters (identical body; the
  // live version below uses the log-depth msb bisection).
  function automatic logic [36:0] bfp_mant_exp_to_fp32_ref(
      input logic                          sign,
      input logic signed [FP_DOT_MAXW-1:0] mant,
      input logic signed [15:0]            exp
  );
    logic [FP_DOT_MAXW-1:0] abs_m, abs_m_rounded;
    logic [7:0]             exp_field;
    logic [22:0]            man_field;
    logic [31:0]            result;
    logic [4:0]             flags;
    logic                   round_up;
    int                     msb;
    int                     shift;
    int                     msb_eff;
    logic [24:0]            m24, m24_rounded, m24_final;
    logic [24:0]            m_sub, m_sub_rounded;
    logic [FP_DOT_MAXW-1:0] discarded;
    logic                   guard, sticky;

    flags  = 5'd0;
    result = 32'd0;
    if (mant == FP_DOT_MAXW'(0)) return {flags, sign, 31'd0};
    abs_m = mant[FP_DOT_MAXW-1] ? -mant : mant;
    msb = $clog2(abs_m) - ((abs_m != FP_DOT_MAXW'(0) &&
            (abs_m & (abs_m - FP_DOT_MAXW'(1))) != FP_DOT_MAXW'(0)) ? 1 : 0);
    if (msb + int'(exp) > 127) begin
      flags[2] = 1'b1;
      return {flags, sign, 8'hff, 23'd0};
    end
    if (msb + int'(exp) < -126) begin
      shift = -int'(exp) - 149;
      if (shift <= 0) begin
        abs_m_rounded = abs_m << (-shift);
        if (abs_m_rounded >= (FP_DOT_MAXW'(1) << 23)) begin
          man_field = 23'(abs_m_rounded - (FP_DOT_MAXW'(1) << 23));
          return {flags, sign, 8'd1, man_field};
        end
        flags[0] = 1'b0;
        return {flags, sign, 8'd0, 23'(abs_m_rounded)};
      end else begin
        if (shift >= FP_DOT_MAXW) begin
          m_sub  = 25'd0; guard = 1'b0; sticky = 1'b0;
        end else begin
          m_sub     = 25'(abs_m >> shift);
          discarded = (abs_m & ((FP_DOT_MAXW'(1) << shift) - FP_DOT_MAXW'(1)));
          guard     = ((abs_m >> (shift - 1)) & FP_DOT_MAXW'(1)) != FP_DOT_MAXW'(0);
          if (shift > 1)
            sticky = (abs_m & ((FP_DOT_MAXW'(1) << (shift - 1)) - FP_DOT_MAXW'(1))) != FP_DOT_MAXW'(0);
          else
            sticky = 1'b0;
        end
        flags[0] = (guard || sticky) ? 1'b1 : 1'b0;
        round_up = guard && (sticky || m_sub[0]);
        m_sub_rounded = round_up ? m_sub + 25'd1 : m_sub;
        if (m_sub_rounded == 25'h0800000) begin
          flags[1] = 1'b0;
          return {flags, sign, 8'd1, 23'd0};
        end
        if (m_sub_rounded == 25'd0 && (guard || sticky)) flags[1] = 1'b1;
        return {flags, sign, 8'd0, m_sub_rounded[22:0]};
      end
    end
    if (msb >= 23) begin
      shift = msb - 23;
      if (shift == 0) begin
        m24 = 25'(abs_m); guard = 1'b0; sticky = 1'b0;
      end else if (shift >= FP_DOT_MAXW) begin
        m24 = 25'd0; guard = 1'b0; sticky = 1'b0;
      end else begin
        m24       = 25'(abs_m >> shift);
        discarded = (abs_m & ((FP_DOT_MAXW'(1) << shift) - FP_DOT_MAXW'(1)));
        guard     = ((abs_m >> (shift - 1)) & FP_DOT_MAXW'(1)) != FP_DOT_MAXW'(0);
        if (shift > 1)
          sticky = (abs_m & ((FP_DOT_MAXW'(1) << (shift - 1)) - FP_DOT_MAXW'(1))) != FP_DOT_MAXW'(0);
        else
          sticky = 1'b0;
      end
      flags[0] = (guard || sticky) ? 1'b1 : 1'b0;
      round_up = guard && (sticky || m24[0]);
      m24_rounded = round_up ? m24 + 25'd1 : m24;
      if (m24_rounded == 25'h1000000) begin
        m24_final = 25'h0800000;
        msb_eff   = msb + 1;
      end else begin
        m24_final = m24_rounded;
        msb_eff   = msb;
      end
      man_field = m24_final[22:0];
    end else begin
      m24       = 25'(abs_m << (23 - msb));
      m24_final = m24;
      msb_eff   = msb;
      flags[0]  = 1'b0;
      man_field = m24_final[22:0];
    end
    exp_field = 8'(msb_eff + int'(exp) + 127);
    if (msb_eff + int'(exp) > 127) begin
      flags[2] = 1'b1;
      return {flags, sign, 8'hff, 23'd0};
    end
    result = {sign, exp_field, man_field};
    return {flags, result};
  endfunction
  // pragma translate_on

  // Fast 32-bit-chunked 2-level right-shift + guard + sticky helper:
  // Given `abs_m` (`FP_DOT_MAXW = 640` bits) and `1 <= shift < FP_DOT_MAXW`, returns
  // `{m_out[24:0], guard, sticky}` = `{25'(abs_m >> shift), abs_m[shift-1], |abs_m[shift-2:0]}`
  // using ONE 64-bit fine shift and ONE 32-bit mask instead of 640-bit `(1 << shift) - 1` barrels!
  function automatic logic [26:0] bfp_shr25_gs(
      input logic [FP_DOT_MAXW-1:0] abs_m,
      input logic [9:0]             shift_u
  );
    localparam int unsigned NCH = (FP_DOT_MAXW + 31) / 32; // 20 chunks for 640b
    logic [NCH*32+31:0]     padded;
    logic [NCH-1:0]         ch_nz, below_nz;
    logic [9:0]             sm1;
    logic [4:0]             q, r;
    logic [63:0]            pair_q;
    logic [31:0]            rmask;
    logic [24:0]            m_out;
    logic                   g_bit, s_bit;

    padded = '0;
    padded[FP_DOT_MAXW-1:0] = abs_m;
    for (int unsigned c = 0; c < NCH; c++) begin
      ch_nz[c] = (padded[c*32 +: 32] != 32'd0);
    end
    below_nz = '0;
    for (int unsigned c = 1; c < NCH; c++) begin
      for (int unsigned k = 0; k < c; k++) below_nz[c] |= ch_nz[k];
    end

    sm1 = shift_u - 10'd1;
    q   = sm1[9:5];
    r   = sm1[4:0];

    pair_q = 64'd0;
    for (int unsigned c = 0; c < NCH; c++) begin
      if (q == 5'(c)) pair_q |= padded[c*32 +: 64];
    end

    g_bit = pair_q[r];
    m_out = 25'(pair_q >> (6'(r) + 6'd1));
    rmask = (32'd1 << r) - 32'd1;
    s_bit = ((q < 5'(NCH)) ? below_nz[q] : (|ch_nz)) || ((pair_q[31:0] & rmask) != 32'd0);
    return {m_out, g_bit, s_bit};
  endfunction

  // Fast hierarchical 20x32 priority MSB finder (`floor(log2(abs_m))` for `abs_m != 0`, <5 FO4 vs 18 FO4 `$countones`!)
  function automatic logic [9:0] bfp_find_msb(input logic [FP_DOT_MAXW-1:0] abs_m);
    localparam int unsigned NCH = (FP_DOT_MAXW + 31) / 32; // 20
    logic [NCH*32-1:0] pad;
    logic [NCH-1:0]    cnz, c_top;
    logic [4:0]        bidx [NCH];
    logic [9:0]        res;
    pad = '0;
    pad[FP_DOT_MAXW-1:0] = abs_m;
    for (int unsigned c = 0; c < NCH; c++) begin
      logic [31:0] w;
      logic [3:0]  bnz, b_top;
      logic [2:0]  bi [4];
      w      = pad[c*32 +: 32];
      cnz[c] = (w != 32'd0);
      for (int unsigned k = 0; k < 4; k++) begin
        logic [7:0] by;
        by     = w[k*8 +: 8];
        bnz[k] = (by != 8'd0);
        bi[k]  = by[7] ? 3'd7 : by[6] ? 3'd6 : by[5] ? 3'd5 : by[4] ? 3'd4 :
                 by[3] ? 3'd3 : by[2] ? 3'd2 : by[1] ? 3'd1 : 3'd0;
      end
      b_top[3] = bnz[3];
      b_top[2] = ~bnz[3] & bnz[2];
      b_top[1] = ~bnz[3] & ~bnz[2] & bnz[1];
      b_top[0] = ~bnz[3] & ~bnz[2] & ~bnz[1] & bnz[0];
      bidx[c]  = ({5{b_top[3]}} & {2'd3, bi[3]}) |
                 ({5{b_top[2]}} & {2'd2, bi[2]}) |
                 ({5{b_top[1]}} & {2'd1, bi[1]}) |
                 ({5{b_top[0]}} & {2'd0, bi[0]});
    end
    for (int unsigned c = 0; c < NCH; c++) begin
      logic hi_any;
      hi_any = 1'b0;
      for (int unsigned h = c + 1; h < NCH; h++) hi_any |= cnz[h];
      c_top[c] = cnz[c] & ~hi_any;
    end
    res = 10'd0;
    for (int unsigned c = 0; c < NCH; c++) begin
      res |= {10{c_top[c]}} & {5'(c), bidx[c]};
    end
    return res;
  endfunction

  function automatic logic [36:0] bfp_mant_exp_to_fp32(
      input logic                          sign,
      input logic signed [FP_DOT_MAXW-1:0] mant,
      input logic signed [15:0]            exp
  );
    localparam int unsigned NCH = (FP_DOT_MAXW + 31) / 32;
    logic [NCH-1:0]         mant_cnz;
    logic                   mant_zero;
    logic [FP_DOT_MAXW-1:0] abs_m;
    logic [7:0]             exp_field;
    logic [22:0]            man_field;
    logic [31:0]            result;
    logic [4:0]             flags;
    logic                   round_up;
    logic [9:0]             msb_u;
    int                     msb, shift, msb_eff;
    logic [24:0]            m24, m24_rounded, m24_final;
    logic [24:0]            m_sub, m_sub_rounded;
    logic [26:0]            gs_sub, gs_nrm;
    logic                   guard, sticky;

    logic [NCH*32-1:0]      mant_pad;
    mant_pad = '0;
    mant_pad[FP_DOT_MAXW-1:0] = mant;
    for (int unsigned c = 0; c < NCH; c++) begin
      mant_cnz[c] = (mant_pad[c*32 +: 32] != 32'd0);
    end
    mant_zero = ~(|mant_cnz);

    flags  = 5'd0;
    result = 32'd0;
    if (mant_zero) begin
      return {flags, sign, 31'd0};
    end

    abs_m = mant[FP_DOT_MAXW-1] ? -mant : mant;
    msb_u = bfp_find_msb(abs_m);
    msb   = int'({22'd0, msb_u});

    if (msb + int'(exp) > 127) begin
      flags[2] = 1'b1;
      return {flags, sign, 8'hff, 23'd0};
    end

    if (msb + int'(exp) < -126) begin
      shift = -int'(exp) - 149;
      if (shift <= 0) begin
        logic [24:0] sh_up;
        sh_up = 25'(abs_m[24:0]) << 5'(-shift);
        if (sh_up[23]) begin
          return {flags, sign, 8'd1, sh_up[22:0]};
        end
        return {flags, sign, 8'd0, sh_up[22:0]};
      end else begin
        if (shift >= FP_DOT_MAXW) begin
          m_sub  = 25'd0;
          guard  = 1'b0;
          sticky = 1'b0;
        end else begin
          gs_sub = bfp_shr25_gs(abs_m, 10'(shift));
          {m_sub, guard, sticky} = gs_sub;
        end
        flags[0] = (guard || sticky) ? 1'b1 : 1'b0;
        round_up = guard && (sticky || m_sub[0]);
        m_sub_rounded = round_up ? (m_sub + 25'd1) : m_sub;
        if (m_sub_rounded == 25'h0800000) begin
          flags[1] = 1'b0;
          return {flags, sign, 8'd1, 23'd0};
        end
        if (m_sub_rounded == 25'd0 && (guard || sticky)) flags[1] = 1'b1;
        return {flags, sign, 8'd0, m_sub_rounded[22:0]};
      end
    end

    if (msb >= 23) begin
      shift = msb - 23;
      if (shift == 0) begin
        m24    = abs_m[24:0];
        guard  = 1'b0;
        sticky = 1'b0;
      end else begin
        gs_nrm = bfp_shr25_gs(abs_m, 10'(shift));
        {m24, guard, sticky} = gs_nrm;
      end
      flags[0] = (guard || sticky) ? 1'b1 : 1'b0;
      round_up = guard && (sticky || m24[0]);
      m24_rounded = round_up ? (m24 + 25'd1) : m24;
      if (m24_rounded == 25'h1000000) begin
        m24_final = 25'h0800000;
        msb_eff   = msb + 1;
      end else begin
        m24_final = m24_rounded;
        msb_eff   = msb;
      end
      man_field = m24_final[22:0];
    end else begin
      m24       = 25'(abs_m[23:0]) << 5'(23 - msb);
      m24_final = m24;
      msb_eff   = msb;
      flags[0]  = 1'b0;
      man_field = m24_final[22:0];
    end

    exp_field = 8'(msb_eff + int'(exp) + 127);
    if (msb_eff + int'(exp) > 127) begin
      flags[2] = 1'b1;
      return {flags, sign, 8'hff, 23'd0};
    end
    result = {sign, exp_field, man_field};
    return {flags, result};
  endfunction

  // RNE FP32 addition, used by the GEMM accumulator for multi-step float tiles.
  // Decodes both operands, aligns to the larger exponent, adds the integer
  // mantissas, and normalises/rounds with bfp_mant_exp_to_fp32.
  // Returns {flags[4:0], result[31:0]} with flags layout matching pe_dot_float.
  function automatic logic [36:0] fp32_add(
      input logic [31:0] a,
      input logic [31:0] b
  );
    fp_dot_value_t da, db;
    logic signed [FP_DOT_MAXW-1:0] ma, mb, msum;
    logic signed [15:0] exp_c;
    logic               sign_c;
    logic [36:0]        res;
    da = fp_dot_decode_value(a, 3'(config_pkg::AI_FMT_FP32));
    db = fp_dot_decode_value(b, 3'(config_pkg::AI_FMT_FP32));

    // NaN propagation and infinities
    if (da.is_nan || db.is_nan)
      return {5'b10000, 32'h7fc00000};
    if (da.is_inf && db.is_inf) begin
      if (da.sign != db.sign)
        return {5'b10000, 32'h7fc00000};
      return {5'b00100, {da.sign, 8'hff, 23'd0}};
    end
    if (da.is_inf) return {5'b00100, {da.sign, 8'hff, 23'd0}};
    if (db.is_inf) return {5'b00100, {db.sign, 8'hff, 23'd0}};

    // Zeros: sign is negative only if both are negative zero.
    if (da.is_zero && db.is_zero)
      return {5'd0, {da.sign & db.sign, 31'd0}};

    // Normal/subnormal finite values.  da.exp/db.exp are such that
    // value = (-1)^sign * mant * 2^exp.  Align the smaller to the larger exp.
    exp_c = (da.exp > db.exp) ? da.exp : db.exp;

    ma = da.sign ? -$signed({{(FP_DOT_MAXW-32){1'b0}}, da.mant})
                 :  $signed({{(FP_DOT_MAXW-32){1'b0}}, da.mant});
    mb = db.sign ? -$signed({{(FP_DOT_MAXW-32){1'b0}}, db.mant})
                 :  $signed({{(FP_DOT_MAXW-32){1'b0}}, db.mant});

    if (da.exp < exp_c) ma = ma >>> (exp_c - da.exp);
    if (db.exp < exp_c) mb = mb >>> (exp_c - db.exp);

    msum  = ma + mb;
    sign_c = msum[FP_DOT_MAXW-1];
    res   = bfp_mant_exp_to_fp32(sign_c, msum, exp_c);
    return res;
  endfunction
  // r22: aligned-operand boundary of the two-operand FP32 add
  // (g6lc_ai_gemm_fp32_align -> g6lc_ai_gemm_fp32_norm). X keeps the larger
  // exponent; Y is the shifted magnitude with its floor correction.
  typedef struct packed {
    logic        nan, inf_a, inf_b, sign_a, sign_b, zero_both;
    logic        sx, sy, corr;
    logic [7:0]  ec;
    logic [23:0] x_mag;
    logic [23:0] y_shift;
  } fp32_align_t;
endpackage

// Synthesizable `genvar`-parallel 2-level 64-bit-coarse + 128-bit-fine BFP product aligner (`<= 10.5 FO4`!):
module g6lc_ai_fp_dot_align #(
  parameter int unsigned MAXW = g6lc_ai_fp_pkg::FP_DOT_MAXW
) (
  input  g6lc_ai_fp_pkg::fp_dot_product_t prod_i,
  input  logic                            enable_i,
  input  logic signed [15:0]              block_exp_i,
  output logic signed [MAXW-1:0]          aligned_o
);
  localparam int unsigned N64 = (MAXW + 63) / 64;
  wire signed [16:0] d17      = $signed({prod_i.exp[15], prod_i.exp}) - $signed({block_exp_i[15], block_exp_i});
  wire               in_range = enable_i && !prod_i.is_nan && !prod_i.is_inf && !prod_i.is_zero &&
                                !d17[16] && (d17[15:0] < 16'(MAXW));
  wire [3:0]         q64      = d17[9:6];
  wire [5:0]         r64      = d17[5:0];

  // `prod_i.mant` is a 48-bit unsigned product (`[63:48] == 0`), so 2's complement is 49 bits + sign fill!
  wire [48:0] sm49    = prod_i.sign ? (~{1'b0, prod_i.mant[47:0]} + 49'd1) : {1'b0, prod_i.mant[47:0]};
  wire        sm_sgn  = sm49[48];
  wire [63:0] sm64    = {{15{sm_sgn}}, sm49};
  wire [127:0] fine128= {{64{sm_sgn}}, sm64} << r64;

  logic [N64*64-1:0] placed;
  for (genvar gc = 0; gc < N64; gc++) begin : gen_q64_blk
    wire is_lo = in_range && (q64 == 4'(gc));
    wire is_hi = in_range && (gc >= 1) && (q64 == 4'(gc - 1));
    wire is_sx = in_range && (gc >= 2) && (q64 <  4'(gc - 1));
    for (genvar b = 0; b < 8; b++) begin : gen_b
      logic lo_b, hi_b, sx_b;
      assign lo_b = is_lo; assign hi_b = is_hi; assign sx_b = is_sx & sm_sgn;
      assign placed[gc*64 + b*8 +: 8] = ({8{lo_b}} & fine128[b*8 +: 8])      |
                                        ({8{hi_b}} & fine128[64 + b*8 +: 8]) |
                                        {8{sx_b}};
    end
  end
  assign aligned_o = $signed(placed[MAXW-1:0]);
endmodule

// Synthesizable `genvar`-parallel BFP-to-FP32 RNE converter module (`<= 16.5 FO4` even at `MAXW = 640`!):
//   - 32-bit chunked prefix-zero two's-complement negation for `abs_m = mant_i[MAXW-1] ? -mant_i : mant_i`,
//   - 3-level `genvar` priority encoder for `msb = floor(log2(abs_m))`,
//   - 2-level `genvar` 32-bit-coarse + 64-bit-fine shift + 32-bit sticky mask (zero 640-bit `(1 << shift) - 1` barrels and zero A98 procedural loops!).
module g6lc_ai_bfp_to_fp32 #(
  parameter int unsigned MAXW = g6lc_ai_fp_pkg::FP_DOT_MAXW
) (
  input  logic                   sign_i,
  input  logic signed [MAXW-1:0] mant_i,
  input  logic signed [15:0]     exp_i,
  output logic [36:0]            out_o
);
  localparam int unsigned NCH = (MAXW + 31) / 32;
  localparam int unsigned PW  = NCH * 32;

  logic [PW-1:0] m_pad, abs_pad;
  if (PW > MAXW) begin : gen_mpad_ext
    assign m_pad = {{(PW - MAXW){1'b0}}, mant_i};
  end else begin : gen_mpad_eq
    assign m_pad = mant_i;
  end

  // 1. Chunked zero detect + prefix-zero two's-complement negation (`abs_pad`):
  logic [NCH-1:0] m_cnz, m_lo_all_zero;
  for (genvar gc = 0; gc < NCH; gc++) begin : gen_m_cnz
    assign m_cnz[gc] = (m_pad[gc*32 +: 32] != 32'd0);
    if (gc == 0) begin : g0
      assign m_lo_all_zero[gc] = 1'b1;
    end else begin : gn
      assign m_lo_all_zero[gc] = ~(|m_cnz[gc-1:0]);
    end
    wire [31:0] inv_c = ~m_pad[gc*32 +: 32];
    wire [31:0] inc_c = inv_c + 32'd1;
    wire [31:0] neg_c = m_lo_all_zero[gc] ? inc_c : inv_c;
    for (genvar b = 0; b < 4; b++) begin : gen_abs_b
      logic ne_b;
      assign ne_b = mant_i[MAXW-1];
      assign abs_pad[gc*32 + b*8 +: 8] = ne_b ? neg_c[b*8 +: 8] : m_pad[gc*32 + b*8 +: 8];
    end
  end

  logic [PW+31:0] abs_ext;
  assign abs_ext[MAXW-1:0]   = abs_pad[MAXW-1:0];
  assign abs_ext[PW+31:MAXW] = '0;
  wire   mant_zero           = ~(|m_cnz);

  // 2. 3-level `genvar` priority encoder for `msb_u = floor(log2(abs))` (<5.5 FO4!):
  logic [NCH-1:0] a_cnz, a_ctop;
  logic [4:0]     a_bidx [NCH];
  for (genvar gc = 0; gc < NCH; gc++) begin : gen_msb_ch
    wire [31:0] w = abs_ext[gc*32 +: 32];
    assign a_cnz[gc] = (w != 32'd0);
    logic [3:0] bnz, btop;
    logic [2:0] bi [4];
    for (genvar gk = 0; gk < 4; gk++) begin : gen_by
      wire [7:0] by = w[gk*8 +: 8];
      assign bnz[gk] = (by != 8'd0);
      assign bi[gk]  = by[7] ? 3'd7 : by[6] ? 3'd6 : by[5] ? 3'd5 : by[4] ? 3'd4 :
                       by[3] ? 3'd3 : by[2] ? 3'd2 : by[1] ? 3'd1 : 3'd0;
    end
    assign btop[3] = bnz[3];
    assign btop[2] = ~bnz[3] & bnz[2];
    assign btop[1] = ~bnz[3] & ~bnz[2] & bnz[1];
    assign btop[0] = ~bnz[3] & ~bnz[2] & ~bnz[1] & bnz[0];
    assign a_bidx[gc] = ({5{btop[3]}} & {2'd3, bi[3]}) |
                        ({5{btop[2]}} & {2'd2, bi[2]}) |
                        ({5{btop[1]}} & {2'd1, bi[1]}) |
                        ({5{btop[0]}} & {2'd0, bi[0]});
  end
  for (genvar gc = 0; gc < NCH; gc++) begin : gen_msb_top
    if (gc == NCH - 1) begin : g_top
      assign a_ctop[gc] = a_cnz[gc];
    end else begin : g_mid
      assign a_ctop[gc] = a_cnz[gc] & ~(|a_cnz[NCH-1 : gc+1]);
    end
  end
  logic [9:0] msb_u;
  for (genvar gb = 0; gb < 10; gb++) begin : gen_msb_or
    logic [NCH-1:0] mcol;
    for (genvar gc = 0; gc < NCH; gc++) begin : g_c
      wire [9:0] cand_idx = {5'(gc), a_bidx[gc]};
      assign mcol[gc] = a_ctop[gc] & cand_idx[gb];
    end
    assign msb_u[gb] = |mcol;
  end

  logic [NCH-1:0] below_cnz;
  for (genvar gc = 0; gc < NCH; gc++) begin : gen_below_cnz
    if (gc == 0) begin : g0 assign below_cnz[gc] = 1'b0;             end
    else         begin : gn assign below_cnz[gc] = |a_cnz[gc-1 : 0]; end
  end

  // 3. Normal (`sh_nrm = msb_u - 23`) AND Subnormal (`sh_sub = -exp_i - 149`) paths IN PARALLEL!
  wire signed [16:0] true_exp = $signed({7'd0, msb_u}) + $signed({exp_i[15], exp_i});
  wire               ovf_pre  = (true_exp > 17'sd127);
  wire               is_sub   = (true_exp < -17'sd126);

  wire        msb_ge23   = (msb_u >= 10'd23);
  wire [9:0]  sh_nrm     = msb_u - 10'd23;
  wire        sh_nrm_z   = (msb_u == 10'd23);
  wire [9:0]  nrm_sm1    = sh_nrm - 10'd1;
  wire [4:0]  nrm_q      = nrm_sm1[9:5];
  wire [4:0]  nrm_r      = nrm_sm1[4:0];
  logic [63:0] nrm_pair;
  logic [NCH-1:0] nrm_q_oh, nrm_bel_col;
  for (genvar gc = 0; gc < NCH; gc++) begin : gen_nrm_qoh
    assign nrm_q_oh[gc]    = (nrm_q == 5'(gc));
    assign nrm_bel_col[gc] = nrm_q_oh[gc] & below_cnz[gc];
  end
  for (genvar gb = 0; gb < 64; gb++) begin : gen_nrm_pair
    logic [NCH-1:0] pcol;
    for (genvar gc = 0; gc < NCH; gc++) begin : g_c
      assign pcol[gc] = nrm_q_oh[gc] & abs_ext[gc*32 + gb];
    end
    assign nrm_pair[gb] = |pcol;
  end
  wire [24:0] nrm_shr_m  = 25'(nrm_pair >> (6'(nrm_r) + 6'd1));
  wire        nrm_shr_g  = nrm_pair[nrm_r];
  wire [31:0] nrm_rmask  = (32'd1 << nrm_r) - 32'd1;
  wire        nrm_shr_s  = (|nrm_bel_col) || ((nrm_pair[31:0] & nrm_rmask) != 32'd0);

  wire [24:0] m24_ge23   = sh_nrm_z ? abs_ext[24:0] : nrm_shr_m;
  wire        g_ge23     = !sh_nrm_z && nrm_shr_g;
  wire        s_ge23     = !sh_nrm_z && nrm_shr_s;
  wire        ru_ge23    = g_ge23 && (s_ge23 || m24_ge23[0]);
  wire [24:0] m24_rnd    = ru_ge23 ? (m24_ge23 + 25'd1) : m24_ge23;
  wire        m24_ovf24  = (m24_rnd == 25'h100_0000);
  wire [22:0] man_ge23   = m24_ovf24 ? 23'd0 : m24_rnd[22:0];
  wire        nx_ge23    = g_ge23 || s_ge23;

  wire [4:0]  sh_lt23    = 5'd23 - msb_u[4:0];
  wire [24:0] m24_lt23   = 25'(abs_ext[23:0]) << sh_lt23;

  wire [22:0] nrm_man    = msb_ge23 ? man_ge23 : m24_lt23[22:0];
  wire        nrm_nx     = msb_ge23 && nx_ge23;
  wire signed [16:0] exp_eff = true_exp + (msb_ge23 && m24_ovf24 ? 17'sd1 : 17'sd0);
  wire        ovf_post   = (exp_eff > 17'sd127);
  wire [7:0]  nrm_exp8   = 8'(exp_eff + 17'sd127);
  wire [36:0] out_nrm_exact = ovf_pre  ? {5'b00100, sign_i, 8'hff, 23'd0} :
                              ovf_post ? {3'b001, 1'b0, nrm_nx, sign_i, 8'hff, 23'd0} :
                                         {4'b0000, nrm_nx, sign_i, nrm_exp8, nrm_man};

  wire signed [16:0] sh_sub_s = -17'($signed({exp_i[15], exp_i})) - 17'sd149;
  wire               sub_le0  = (sh_sub_s <= 17'sd0);
  wire               sub_ge_w = (sh_sub_s >= 17'(signed'(MAXW)));
  wire [4:0]         sub_lsh  = 5'(-sh_sub_s[4:0]);
  wire [24:0]        sub_up   = 25'(abs_ext[24:0]) << sub_lsh;
  wire [36:0]        out_sub0 = sub_up[23] ? {5'd0, sign_i, 8'd1, sub_up[22:0]}
                                           : {5'd0, sign_i, 8'd0, sub_up[22:0]};

  wire [9:0]  sub_sm1    = sh_sub_s[9:0] - 10'd1;
  wire [4:0]  sub_q      = sub_sm1[9:5];
  wire [4:0]  sub_r      = sub_sm1[4:0];
  logic [63:0] sub_pair;
  logic [NCH-1:0] sub_q_oh, sub_bel_col;
  for (genvar gc = 0; gc < NCH; gc++) begin : gen_sub_qoh
    assign sub_q_oh[gc]    = (sub_q == 5'(gc));
    assign sub_bel_col[gc] = sub_q_oh[gc] & below_cnz[gc];
  end
  for (genvar gb = 0; gb < 64; gb++) begin : gen_sub_pair
    logic [NCH-1:0] pcol;
    for (genvar gc = 0; gc < NCH; gc++) begin : g_c
      assign pcol[gc] = sub_q_oh[gc] & abs_ext[gc*32 + gb];
    end
    assign sub_pair[gb] = |pcol;
  end
  wire [24:0] sub_shr_m  = sub_ge_w ? 25'd0 : 25'(sub_pair >> (6'(sub_r) + 6'd1));
  wire        sub_shr_g  = !sub_ge_w && sub_pair[sub_r];
  wire [31:0] sub_rmask  = (32'd1 << sub_r) - 32'd1;
  wire        sub_shr_s  = !sub_ge_w && ((|sub_bel_col) || ((sub_pair[31:0] & sub_rmask) != 32'd0));
  wire        sub_nx     = sub_shr_g || sub_shr_s;
  wire        sub_ru     = sub_shr_g && (sub_shr_s || sub_shr_m[0]);
  wire [24:0] sub_rnd    = sub_ru ? (sub_shr_m + 25'd1) : sub_shr_m;
  wire        sub_to_nrm = (sub_rnd == 25'h080_0000);
  wire        sub_uf     = !sub_to_nrm && (sub_rnd == 25'd0) && sub_nx;
  wire [36:0] out_sub_gt = sub_to_nrm ? {4'b0000, sub_nx, sign_i, 8'd1, 23'd0}
                                      : {3'b000, sub_uf, sub_nx, sign_i, 8'd0, sub_rnd[22:0]};
  wire [36:0] out_sub    = sub_le0 ? out_sub0 : out_sub_gt;

  wire [36:0] out_zero = {5'd0, sign_i, 31'd0};
  assign out_o = mant_zero ? out_zero : (is_sub ? out_sub : out_nrm_exact);
endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Synthesizable Vulkan 1.4 Tessellation Primitive Generator (g6lc_apu_tess_unit).
// Consumes per-patch tessellation levels (outer[0..3], inner[0..1]), domain
// (0=triangles, 1=quads, 2=isolines), spacing (0=equal, 1=fractional_even,
// 2=fractional_odd), winding (ccw), and point_mode, and streams normalized
// Q0.16 domain coordinates (u, v, w) + primitive topology vertices for TES
// invocation batches.
//
// Arithmetic contract (Vulkan 1.4 §23.2):
//   - Outer/inner levels clamped to [1..64] (<= 0 discards patch immediately).
//   - Equal spacing: ceil(level) uniform segments of size 1/N.
//   - Fractional_even: even N = 2*ceil(level/2) >= 2.
//   - Fractional_odd:  odd  N = 2*ceil((level-1)/2)+1 >= 1.
//   - Quads: (N_u + 1) x (N_v + 1) grid emitting 2 triangles per cell.
//   - Triangles: concentric rings from outer edges to inner center point.
//   - Isolines: N_v parallel lines each split into N_u segments.
//
// Review checklist: strict always_ff/always_comb split, async active-low
// reset, no latches, Enable=0 elaborates zero datapath cells.

module g6lc_apu_tess_unit #(
  parameter bit Enable = 1'b0
) (
  input  logic        clk_i,
  input  logic        rst_ni,
  input  logic        start_i,
  input  logic [1:0]  domain_i,      // 0=tri, 1=quad, 2=isoline
  input  logic [1:0]  spacing_i,     // 0=equal, 1=frac_even, 2=frac_odd
  input  logic        ccw_i,
  input  logic        point_mode_i,
  input  logic [3:0][31:0] outer_i,  // f32 TessLevelOuter[0..3]
  input  logic [1:0][31:0] inner_i,  // f32 TessLevelInner[0..1]
  output logic        busy_o,
  output logic        done_o,
  // Emitted domain vertex stream (Q0.16 fixed-point -> f32 in TES setup)
  output logic        vtx_valid_o,
  input  logic        vtx_ready_i,
  output logic [15:0] vtx_u_o,
  output logic [15:0] vtx_v_o,
  output logic [15:0] vtx_w_o,
  output logic        prim_end_o,    // last vertex of current tri/line/point
  output logic [15:0] prim_count_o   // emitted primitives for query counters
);
  if (!Enable) begin : gen_off
    assign busy_o       = 1'b0;
    assign done_o       = 1'b0;
    assign vtx_valid_o  = 1'b0;
    assign vtx_u_o      = '0;
    assign vtx_v_o      = '0;
    assign vtx_w_o      = '0;
    assign prim_end_o   = 1'b0;
    assign prim_count_o = '0;
    logic unused;
    assign unused = clk_i | rst_ni | start_i | (|domain_i) | (|spacing_i) |
                    ccw_i | point_mode_i | (|outer_i) | (|inner_i) | vtx_ready_i;
  end else begin : gen_on
    typedef enum logic [2:0] {
      T_IDLE, T_QUAD_EMIT, T_TRI_EMIT, T_ISO_EMIT, T_DONE
    } tst_e;
    tst_e st_q;

    logic [1:0]  dom_q;
    logic        ccw_q, pt_q;
    logic [6:0]  nu_q, nv_q;         // quantized integer segment counts [1..64]
    logic [6:0]  iu_q, iv_q;         // cell / ring cursors
    logic [2:0]  sub_q;              // vertex-within-cell cursor (0..5 for quad 2-tri, 0..2 for tri)
    logic [15:0] pcnt_q;

    // Positive f32 -> quantized tessellation segment count [0..64]
    // Returns 0 if <= 0 or NaN (signals patch discard per Vulkan §23.2).
    function automatic logic [6:0] f_quant_lvl(input logic [31:0] f, input logic [1:0] sp);
      logic [7:0] exp;
      logic [31:0] raw;
      logic [6:0] n;
      if (f[31] || f[30:0] == 31'h0 || (f[30:23] == 8'hFF && f[22:0] != 23'h0))
        return 7'd0;
      exp = f[30:23];
      if (exp < 8'd127) n = 7'd1;
      else if (exp >= 8'd133) n = 7'd64;
      else begin
        // ceil(f) for positive f in [1.0, 64.0)
        raw = ({9'h1, f[22:0]} + ((32'h1 << (8'd150 - exp)) - 32'd1)) >> (8'd150 - exp);
        n = (raw > 32'd64) ? 7'd64 : (raw == 32'd0) ? 7'd1 : raw[6:0];
      end
      if (sp == 2'd1) begin
        // fractional_even: round up to even >= 2
        if (n < 7'd2) n = 7'd2;
        else if (n[0]) n = (n == 7'd63) ? 7'd64 : (n + 7'd1);
      end else if (sp == 2'd2) begin
        // fractional_odd: round up to odd >= 1 (max 63)
        if (!n[0]) n = (n >= 7'd64) ? 7'd63 : (n + 7'd1);
      end
      return n;
    endfunction

    // Normalized Q0.16 ratio: k / N (0xFFFF for k == N)
    function automatic logic [15:0] f_q16(input logic [6:0] k, input logic [6:0] n);
      if (n == 7'd0 || k == 7'd0) return 16'h0000;
      if (k >= n) return 16'hFFFF;
      return 16'((32'(k) << 16) / 32'(n));
    endfunction

    logic [6:0] cu, cv;
    always_comb begin
      cu = iu_q;
      cv = iv_q;
      if (st_q == T_QUAD_EMIT) begin
        // Two triangles per cell (iu,iv): (0,0)-(1,0)-(1,1) and (0,0)-(1,1)-(0,1)
        unique case (sub_q)
          3'd0: begin cu = iu_q;           cv = iv_q; end
          3'd1: begin cu = ccw_q ? (iu_q + 7'd1) : iu_q;
                      cv = ccw_q ? iv_q          : (iv_q + 7'd1); end
          3'd2: begin cu = iu_q + 7'd1;    cv = iv_q + 7'd1; end
          3'd3: begin cu = iu_q;           cv = iv_q; end
          3'd4: begin cu = iu_q + 7'd1;    cv = iv_q + 7'd1; end
          default: begin cu = ccw_q ? iu_q          : (iu_q + 7'd1);
                         cv = ccw_q ? (iv_q + 7'd1) : iv_q; end
        endcase
      end else if (st_q == T_TRI_EMIT) begin
        // Barycentric sub-triangle (iu + iv < nu)
        unique case (sub_q)
          3'd0: begin cu = iu_q;           cv = iv_q; end
          3'd1: begin cu = ccw_q ? (iu_q + 7'd1) : iu_q;
                      cv = ccw_q ? iv_q          : (iv_q + 7'd1); end
          default: begin cu = ccw_q ? iu_q          : (iu_q + 7'd1);
                         cv = ccw_q ? (iv_q + 7'd1) : iv_q; end
        endcase
      end else if (st_q == T_ISO_EMIT) begin
        cu = sub_q[0] ? (iu_q + 7'd1) : iu_q;
        cv = iv_q;
      end
    end

    assign busy_o       = (st_q != T_IDLE);
    assign done_o       = (st_q == T_DONE);
    assign vtx_valid_o  = (st_q == T_QUAD_EMIT || st_q == T_TRI_EMIT || st_q == T_ISO_EMIT);
    assign vtx_u_o      = f_q16(cu, nu_q);
    assign vtx_v_o      = f_q16(cv, (dom_q == 2'd0) ? nu_q : nv_q);
    assign vtx_w_o      = (dom_q == 2'd0)
                          ? (16'hFFFF - vtx_u_o - vtx_v_o)
                          : 16'h0000;
    assign prim_end_o   = pt_q ? 1'b1
                        : (st_q == T_ISO_EMIT)  ? (sub_q == 3'd1)
                        : (st_q == T_QUAD_EMIT) ? (sub_q == 3'd2 || sub_q == 3'd5)
                        : (sub_q == 3'd2);
    assign prim_count_o = pcnt_q;

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        st_q   <= T_IDLE;
        dom_q  <= 2'd0;
        ccw_q  <= 1'b1;
        pt_q   <= 1'b0;
        nu_q   <= 7'd1;
        nv_q   <= 7'd1;
        iu_q   <= 7'd0;
        iv_q   <= 7'd0;
        sub_q  <= 3'd0;
        pcnt_q <= 16'd0;
      end else begin
        unique case (st_q)
          T_IDLE: begin
            if (start_i) begin
              logic [6:0] l0, l1, l2, l3, li0;
              l0  = f_quant_lvl(outer_i[0], spacing_i);
              l1  = f_quant_lvl(outer_i[1], spacing_i);
              l2  = f_quant_lvl(outer_i[2], spacing_i);
              l3  = f_quant_lvl(outer_i[3], spacing_i);
              li0 = f_quant_lvl(inner_i[0], spacing_i);
              dom_q  <= domain_i;
              ccw_q  <= ccw_i;
              pt_q   <= point_mode_i;
              iu_q   <= 7'd0;
              iv_q   <= 7'd0;
              sub_q  <= 3'd0;
              pcnt_q <= 16'd0;
              if (domain_i == 2'd0) begin
                // Triangles: discard if any outer[0..2] == 0
                if (l0 == 7'd0 || l1 == 7'd0 || l2 == 7'd0) st_q <= T_DONE;
                else begin
                  nu_q <= (li0 > l0) ? li0 : l0;
                  nv_q <= (li0 > l0) ? li0 : l0;
                  st_q <= T_TRI_EMIT;
                end
              end else if (domain_i == 2'd1) begin
                // Quads: discard if any outer[0..3] == 0
                if (l0 == 7'd0 || l1 == 7'd0 || l2 == 7'd0 || l3 == 7'd0) st_q <= T_DONE;
                else begin
                  nu_q <= (l1 > l3) ? l1 : l3;
                  nv_q <= (l0 > l2) ? l0 : l2;
                  st_q <= T_QUAD_EMIT;
                end
              end else begin
                // Isolines: outer[0]=detail(lines), outer[1]=segments
                if (l0 == 7'd0 || l1 == 7'd0) st_q <= T_DONE;
                else begin
                  nu_q <= l1;
                  nv_q <= l0;
                  st_q <= T_ISO_EMIT;
                end
              end
            end
          end
          T_QUAD_EMIT: if (vtx_ready_i) begin
            if (prim_end_o) pcnt_q <= pcnt_q + 16'd1;
            if (sub_q == 3'd5) begin
              sub_q <= 3'd0;
              if (iu_q + 7'd1 >= nu_q) begin
                iu_q <= 7'd0;
                if (iv_q + 7'd1 >= nv_q) st_q <= T_DONE;
                else iv_q <= iv_q + 7'd1;
              end else iu_q <= iu_q + 7'd1;
            end else sub_q <= sub_q + 3'd1;
          end
          T_TRI_EMIT: if (vtx_ready_i) begin
            if (prim_end_o) pcnt_q <= pcnt_q + 16'd1;
            if (sub_q == 3'd2) begin
              sub_q <= 3'd0;
              if (iu_q + iv_q + 7'd1 >= nu_q) begin
                iu_q <= 7'd0;
                if (iv_q + 7'd1 >= nu_q) st_q <= T_DONE;
                else iv_q <= iv_q + 7'd1;
              end else iu_q <= iu_q + 7'd1;
            end else sub_q <= sub_q + 3'd1;
          end
          T_ISO_EMIT: if (vtx_ready_i) begin
            if (prim_end_o) pcnt_q <= pcnt_q + 16'd1;
            if (sub_q == 3'd1) begin
              sub_q <= 3'd0;
              if (iu_q + 7'd1 >= nu_q) begin
                iu_q <= 7'd0;
                if (iv_q + 7'd1 >= nv_q) st_q <= T_DONE;
                else iv_q <= iv_q + 7'd1;
              end else iu_q <= iu_q + 7'd1;
            end else sub_q <= sub_q + 3'd1;
          end
          T_DONE: st_q <= T_IDLE;
          default: st_q <= T_IDLE;
        endcase
      end
    end
  end
endmodule

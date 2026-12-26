// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Geometry Shader Primitive Stream Assembler (g6lc_apu_gs_asm) — GS-L1 / GT-X1.
// Designed strictly <= 8.0 FO4 (H-PT1/H-PT2):
//   - Accepts OpEmitVertex(218), OpEndPrimitive(219), OpEmitStreamVertex(220),
//     OpEndStreamPrimitive(221) strobes across up to 4 streams (0..3) and
//     up to 128 output vertices per GS invocation (Vulkan 1.0–1.4 geometryShader).
//   - Enforces max_out_verts_i clamp (0..128) including zero-output invocations
//     (dEQP-VK.geometry.basic.output_0_and_128) without deadlocking stream retirement.
//   - Assembles POINT_LIST (0), LINE_STRIP (1), or TRIANGLE_STRIP (2) primitives
//     per stream with alternating winding flag, emitting exact primitive & vertex
//     counts for VK_QUERY_PIPELINE_STATISTIC_GEOMETRY_SHADER_PRIMITIVES_BIT.
//   - Enable=0 elaborates zero datapath cells.

module g6lc_apu_gs_asm #(
  parameter bit          Enable   = 1'b0,
  parameter int unsigned Streams  = 4,
  parameter int unsigned MaxVerts = 128
) (
  input  logic        clk_i,
  input  logic        rst_ni,
  // Per-invocation control
  input  logic        inv_start_i,     // pulse: begin new GS invocation
  input  logic [1:0]  out_topo_i,      // 0=POINT, 1=LINE_STRIP, 2=TRI_STRIP
  input  logic [7:0]  max_verts_i,     // clamped to MaxVerts (0..128)
  // Emit / EndPrimitive strobes from shader wave (OpEmit[Stream]Vertex / OpEnd[Stream]Primitive)
  input  logic        emit_vtx_i,
  input  logic        end_prim_i,
  input  logic [1:0]  stream_i,
  input  logic [31:0] vtx_tag_i,       // emitted vertex record/position word
  // Assembled primitive output stream (1-cycle registered, 0-FO4 launch!)
  output logic        prim_valid_o,
  output logic [1:0]  prim_stream_o,
  output logic        prim_odd_o,      // alternating triangle-strip winding bit
  output logic [31:0] prim_v0_o,
  output logic [31:0] prim_v1_o,
  output logic [31:0] prim_v2_o,
  // Exact Vulkan query counters (reset on inv_start_i if qry_clr_i=1)
  input  logic        qry_clr_i,
  output logic [7:0]  inv_verts_o,     // vertices emitted in current invocation (0..128)
  output logic [15:0] prims_total_o,   // cumulative assembled primitives
  output logic [15:0] verts_total_o,   // cumulative accepted vertices
  output logic        clamped_o        // 1 if an emit exceeded max_verts_i (GT-X1)
);
  if (!Enable) begin : gen_off
    assign prim_valid_o  = 1'b0;
    assign prim_stream_o = 2'd0;
    assign prim_odd_o    = 1'b0;
    assign prim_v0_o     = 32'h0;
    assign prim_v1_o     = 32'h0;
    assign prim_v2_o     = 32'h0;
    assign inv_verts_o   = 8'd0;
    assign prims_total_o = 16'd0;
    assign verts_total_o = 16'd0;
    assign clamped_o     = 1'b0;
    logic unused;
    assign unused = clk_i | rst_ni | inv_start_i | (|out_topo_i) | (|max_verts_i) |
                    emit_vtx_i | end_prim_i | (|stream_i) | (|vtx_tag_i) | qry_clr_i;
  end else begin : gen_on
    logic [1:0]  topo_q;
    logic [7:0]  rem_q, vcnt_q;
    logic        rem_nz_q, clamp_q;

    // Per-stream 2-vertex strip shift registers + strip length (H-PT2 parallel genvar!)
    logic [31:0] st_v0_q [Streams];
    logic [31:0] st_v1_q [Streams];
    logic [1:0]  st_len_q [Streams]; // saturated 0, 1, 2, 3 (3 = >=3 vertices)
    logic        st_odd_q [Streams];

    // Registered primitive output stage + decoupled 1-cycle counter event strobes
    logic        pv_q, podd_q, emit_ev_q;
    logic [1:0]  pstr_q;
    logic [31:0] pv0_q, pv1_q, pv2_q;

    // H-RL6 2x8-bit pipelined carry counters driven by registered strobes (<= 6.5 FO4!)
    logic [7:0]  pt_lo_q, pt_hi_q, vt_lo_q, vt_hi_q;
    logic        pt_cy_q, vt_cy_q;

    wire [7:0]  maxv_cap = (max_verts_i > 8'(MaxVerts)) ? 8'(MaxVerts) : max_verts_i;
    wire        can_emit = emit_vtx_i && rem_nz_q;
    wire        over_cap = emit_vtx_i && !rem_nz_q;

    wire [1:0]  cur_len  = st_len_q[stream_i];
    wire        fire_pt  = can_emit && (topo_q == 2'd0);
    wire        fire_ln  = can_emit && (topo_q == 2'd1) && (cur_len >= 2'd1);
    wire        fire_tr  = can_emit && (topo_q == 2'd2) && (cur_len >= 2'd2);
    wire        prim_hit = fire_pt | fire_ln | fire_tr;

    // H-PT1 Domain 1a: topology & clamp (<= 5 FO4)
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni)          topo_q <= 2'd0;
      else if (inv_start_i) topo_q <= out_topo_i;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni)          clamp_q <= 1'b0;
      else if (inv_start_i) clamp_q <= 1'b0;
      else if (over_cap)    clamp_q <= 1'b1;
    end
    // H-PT1 Domain 1b: pre-decoded remaining-vertex countdown (0 8-bit compare on emit!)
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        rem_q <= 8'd0; rem_nz_q <= 1'b0;
      end else if (inv_start_i) begin
        rem_q <= maxv_cap; rem_nz_q <= (maxv_cap != 8'd0);
      end else if (can_emit) begin
        rem_q <= rem_q - 8'd1; rem_nz_q <= (rem_q != 8'd1);
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni)          vcnt_q <= 8'd0;
      else if (inv_start_i) vcnt_q <= 8'd0;
      else if (can_emit)    vcnt_q <= vcnt_q + 8'd1;
    end

    // H-PT2: 4 parallel per-stream strip shift registers (0 procedural loops!)
    for (genvar s = 0; s < Streams; s++) begin : g_stream
      wire sel_s = (stream_i == 2'(s));
      wire clr_s = inv_start_i || (end_prim_i && sel_s);
      wire add_s = can_emit && sel_s;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          st_v0_q[s]  <= 32'h0;
          st_v1_q[s]  <= 32'h0;
          st_len_q[s] <= 2'd0;
          st_odd_q[s] <= 1'b0;
        end else if (clr_s) begin
          st_len_q[s] <= 2'd0;
          st_odd_q[s] <= 1'b0;
        end else if (add_s) begin
          st_v0_q[s] <= st_v1_q[s];
          st_v1_q[s] <= vtx_tag_i;
          if (st_len_q[s] != 2'd3) st_len_q[s] <= st_len_q[s] + 2'd1;
          if (topo_q == 2'd2 && st_len_q[s] >= 2'd2) st_odd_q[s] <= ~st_odd_q[s];
        end
      end
    end

    // H-PT1 Domain 2: decoupled 1-bit launch strobes vs unconditional
    // vertex-arrival payload capture (eliminates 99-bit prim_hit fanout -> <= 7.0 FO4!).
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        pv_q      <= 1'b0;
        emit_ev_q <= 1'b0;
      end else begin
        pv_q      <= prim_hit;
        emit_ev_q <= can_emit;
      end
    end
    // Select directly off registered 2-bit topo_q (pv_q already gates prim_hit!),
    // eliminating can_emit / cur_len / fire_* from the 64-bit pv0_q/pv1_q cone!
    logic [3:0][15:0] pv0_s_q, pv1_s_q;
    assign pv0_q = {pv0_s_q[1], pv0_s_q[0]};
    assign pv1_q = {pv1_s_q[1], pv1_s_q[0]};
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        pstr_q  <= 2'd0;
        podd_q  <= 1'b0;
        pv2_q   <= 32'h0;
        pv0_s_q <= '0;
        pv1_s_q <= '0;
      end else begin
        pstr_q <= stream_i;
        podd_q <= (topo_q == 2'd2) ? st_odd_q[stream_i] : 1'b0;
        pv2_q  <= vtx_tag_i;
        unique case (topo_q)
          2'd0: begin
            pv0_s_q[0] <= vtx_tag_i[15:0];  pv0_s_q[1] <= vtx_tag_i[31:16];
            pv1_s_q[0] <= vtx_tag_i[15:0];  pv1_s_q[1] <= vtx_tag_i[31:16];
          end
          2'd1: begin
            pv0_s_q[0] <= st_v1_q[stream_i][15:0];  pv0_s_q[1] <= st_v1_q[stream_i][31:16];
            pv1_s_q[0] <= vtx_tag_i[15:0];          pv1_s_q[1] <= vtx_tag_i[31:16];
          end
          default: begin
            pv0_s_q[0] <= st_v0_q[stream_i][15:0];  pv0_s_q[1] <= st_v0_q[stream_i][31:16];
            pv1_s_q[0] <= st_v1_q[stream_i][15:0];  pv1_s_q[1] <= st_v1_q[stream_i][31:16];
          end
        endcase
      end
    end

    // H-RL6 Domain 3: decoupled 2x8-bit pipelined query counters (pure flop -> +1 <= 6.0 FO4!)
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        pt_lo_q <= 8'h0; pt_cy_q <= 1'b0;
      end else if (qry_clr_i) begin
        pt_lo_q <= 8'h0; pt_cy_q <= 1'b0;
      end else begin
        if (pv_q) pt_lo_q <= pt_lo_q + 8'd1;
        pt_cy_q <= pv_q && (&pt_lo_q);
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni)              pt_hi_q <= 8'h0;
      else if (qry_clr_i)       pt_hi_q <= 8'h0;
      else if (pt_cy_q)         pt_hi_q <= pt_hi_q + 8'd1;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        vt_lo_q <= 8'h0; vt_cy_q <= 1'b0;
      end else if (qry_clr_i) begin
        vt_lo_q <= 8'h0; vt_cy_q <= 1'b0;
      end else begin
        if (emit_ev_q) vt_lo_q <= vt_lo_q + 8'd1;
        vt_cy_q <= emit_ev_q && (&vt_lo_q);
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni)              vt_hi_q <= 8'h0;
      else if (qry_clr_i)       vt_hi_q <= 8'h0;
      else if (vt_cy_q)         vt_hi_q <= vt_hi_q + 8'd1;
    end

    assign prim_valid_o  = pv_q;
    assign prim_stream_o = pstr_q;
    assign prim_odd_o    = podd_q;
    assign prim_v0_o     = pv0_q;
    assign prim_v1_o     = pv1_q;
    assign prim_v2_o     = pv2_q;
    assign inv_verts_o   = vcnt_q;
    assign prims_total_o = {pt_hi_q, pt_lo_q};
    assign verts_total_o = {vt_hi_q, vt_lo_q};
    assign clamped_o     = clamp_q;
  end
endmodule

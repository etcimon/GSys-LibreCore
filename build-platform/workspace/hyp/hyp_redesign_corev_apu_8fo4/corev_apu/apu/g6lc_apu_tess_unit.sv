// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Synthesizable Vulkan 1.4 Tessellation Primitive Generator (g6lc_apu_tess_unit).
// 8-FO4 structural redesign (H-PT1 lifecycle isolation + constant ROM LUT +
// zero combinational dividers/multipliers/variable-shifts).

module g6lc_apu_tess_unit #(
  parameter bit Enable = 1'b0
) (
  input  logic             clk_i,
  input  logic             rst_ni,
  input  logic             start_i,
  input  logic [1:0]       domain_i,
  input  logic [1:0]       spacing_i,
  input  logic             ccw_i,
  input  logic             point_mode_i,
  input  logic [3:0][31:0] outer_i,
  input  logic [1:0][31:0] inner_i,
  output logic             busy_o,
  output logic             done_o,
  output logic             vtx_valid_o,
  input  logic             vtx_ready_i,
  output logic [15:0]      vtx_u_o,
  output logic [15:0]      vtx_v_o,
  output logic [15:0]      vtx_w_o,
  output logic             prim_end_o,
  output logic [15:0]      prim_count_o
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
    // Constant Q0.16 reciprocal ROM: floor(65536/n), indexed directly (<= 3 FO4, 0 dividers)
    localparam logic [15:0] RCP_LUT [0:64] = '{
      16'hFFFF, 16'hFFFF, 16'h8000, 16'h5555, 16'h4000, 16'h3333, 16'h2AAA, 16'h2492,
      16'h2000, 16'h1C71, 16'h1999, 16'h1745, 16'h1555, 16'h13B1, 16'h1249, 16'h1111,
      16'h1000, 16'h0F0F, 16'h0E38, 16'h0D79, 16'h0CCC, 16'h0C30, 16'h0BA2, 16'h0B21,
      16'h0AAA, 16'h0A3D, 16'h09D8, 16'h097B, 16'h0924, 16'h08D3, 16'h0888, 16'h0842,
      16'h0800, 16'h07C1, 16'h0787, 16'h0750, 16'h071C, 16'h06EB, 16'h06BC, 16'h0690,
      16'h0666, 16'h063E, 16'h0618, 16'h05F4, 16'h05D1, 16'h05B0, 16'h0590, 16'h0572,
      16'h0555, 16'h0539, 16'h051E, 16'h0505, 16'h04EC, 16'h04D4, 16'h04BD, 16'h04A7,
      16'h0492, 16'h047D, 16'h0469, 16'h0456, 16'h0444, 16'h0432, 16'h0421, 16'h0410,
      16'h0400
    };

    typedef enum logic [2:0] {
      T_IDLE, T_NORM0, T_NORM1, T_PREP, T_QUAD_EMIT, T_TRI_EMIT, T_ISO_EMIT, T_DONE
    } tst_e;
    tst_e st_q;

    logic [1:0]      dom_q, sp_q;
    logic            ccw_q, pt_q;
    logic [6:0]      nu_q, nv_q;
    logic [15:0]     step_u_q, step_v_q;
    logic [4:0][31:0] lvl_f_q;
    logic [4:0][6:0]  lvl_n1_q, lvl_q;
    logic [4:0]       lvl_bad_q;

    logic [6:0]  iu_q, iv_q;
    logic [2:0]  sub_q;
    logic [15:0] u_base_q, v_base_q, u_next_q, v_next_q;
    logic [15:0] w_00_q, w_10_q, w_01_q; // precomputed triangle barycentric w = ~u - v (0 sub on output!)
    logic [15:0] pcnt_q;

    // Stage 0 (T_IDLE): register raw FP32 inputs (0-FO4 input-to-reg!)
    // Stage 1 (T_NORM0): decode raw exponent -> clamped integer n1_q (<= 7 FO4)
    // Stage 2 (T_NORM1): apply Vulkan spacing mode (equal/frac_even/frac_odd) -> lvl_q (<= 5 FO4)
    wire [4:0][31:0] lvl_in = '{inner_i[0], outer_i[3], outer_i[2], outer_i[1], outer_i[0]};
    for (genvar k = 0; k < 5; k++) begin : g_qlvl
      wire [31:0] f   = lvl_f_q[k];
      wire        bad = f[31] || (f[30:0] == 31'h0) || (f[30:23] == 8'hFF && f[22:0] != 23'h0);
      logic [6:0] n0;
      always_comb begin
        unique case (f[30:23])
          8'd127:  n0 = 7'd1 + {6'h0, |f[22:0]};
          8'd128:  n0 = {5'h0, 1'b1, f[22]}    + {6'h0, |f[21:0]};
          8'd129:  n0 = {4'h0, 1'b1, f[22:21]} + {6'h0, |f[20:0]};
          8'd130:  n0 = {3'h0, 1'b1, f[22:20]} + {6'h0, |f[19:0]};
          8'd131:  n0 = {2'h0, 1'b1, f[22:19]} + {6'h0, |f[18:0]};
          8'd132:  n0 = {1'h0, 1'b1, f[22:18]} + {6'h0, |f[17:0]};
          default: n0 = (f[30:23] < 8'd127) ? 7'd1 : 7'd64;
        endcase
      end
      wire [6:0] n1_c  = bad ? 7'd0 : (n0 > 7'd64 ? 7'd64 : n0);
      wire [6:0] n1_q  = lvl_n1_q[k];
      wire [6:0] sp_ev = (n1_q < 7'd2) ? 7'd2 : (n1_q[0] ? (n1_q == 7'd63 ? 7'd64 : n1_q + 7'd1) : n1_q);
      wire [6:0] sp_od = (!n1_q[0]) ? (n1_q >= 7'd64 ? 7'd63 : n1_q + 7'd1) : n1_q;
      wire [6:0] sp_o  = lvl_bad_q[k] ? 7'd0
                       : (sp_q == 2'd1) ? sp_ev
                       : (sp_q == 2'd2) ? sp_od : n1_q;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          lvl_f_q[k]   <= 32'h0;
          lvl_n1_q[k]  <= 7'd0;
          lvl_bad_q[k] <= 1'b0;
          lvl_q[k]     <= 7'd0;
        end else begin
          if (st_q == T_IDLE && start_i) lvl_f_q[k] <= lvl_in[k];
          if (st_q == T_NORM0) begin
            lvl_n1_q[k]  <= n1_c;
            lvl_bad_q[k] <= bad;
          end
          if (st_q == T_NORM1) lvl_q[k] <= sp_o;
        end
      end
    end

    wire patch_disc = (dom_q == 2'd0) ? (lvl_q[0] == 7'd0 || lvl_q[1] == 7'd0 || lvl_q[2] == 7'd0)
                    : (dom_q == 2'd1) ? (lvl_q[0] == 7'd0 || lvl_q[1] == 7'd0 || lvl_q[2] == 7'd0 || lvl_q[3] == 7'd0)
                    : (lvl_q[0] == 7'd0 || lvl_q[1] == 7'd0);
    // Evaluate constant reciprocal LUT per normalized level in parallel with
    // the 7-bit max comparisons (A120 / BalanceMux: removes serial max -> 65:1 LUT chain).
    wire [15:0] rcp_lvl_w [5];
    for (genvar k = 0; k < 5; k++) begin : g_rcp_lvl
      assign rcp_lvl_w[k] = RCP_LUT[lvl_q[k]];
    end
    wire        u_gt0_w    = (lvl_q[4] > lvl_q[0]);
    wire        u_gt1_w    = (lvl_q[1] > lvl_q[3]);
    wire        v_gt1_w    = (lvl_q[0] > lvl_q[2]);
    wire [6:0]  nu_cand    = (dom_q == 2'd0) ? (u_gt0_w ? lvl_q[4] : lvl_q[0])
                           : (dom_q == 2'd1) ? (u_gt1_w ? lvl_q[1] : lvl_q[3]) : lvl_q[1];
    wire [6:0]  nv_cand    = (dom_q == 2'd0) ? (u_gt0_w ? lvl_q[4] : lvl_q[0])
                           : (dom_q == 2'd1) ? (v_gt1_w ? lvl_q[0] : lvl_q[2]) : lvl_q[0];
    wire [15:0] step_u_cnd = (dom_q == 2'd0) ? (u_gt0_w ? rcp_lvl_w[4] : rcp_lvl_w[0])
                           : (dom_q == 2'd1) ? (u_gt1_w ? rcp_lvl_w[1] : rcp_lvl_w[3]) : rcp_lvl_w[1];
    wire [15:0] step_v_cnd = (dom_q == 2'd0) ? (u_gt0_w ? rcp_lvl_w[4] : rcp_lvl_w[0])
                           : (dom_q == 2'd1) ? (v_gt1_w ? rcp_lvl_w[0] : rcp_lvl_w[2]) : rcp_lvl_w[0];

    wire emit_st   = (st_q == T_QUAD_EMIT || st_q == T_TRI_EMIT || st_q == T_ISO_EMIT);
    wire emit_fire = emit_st && vtx_ready_i;
    wire cell_end  = (st_q == T_QUAD_EMIT && sub_q == 3'd5) ||
                     (st_q == T_TRI_EMIT  && sub_q == 3'd2) ||
                     (st_q == T_ISO_EMIT  && sub_q == 3'd1);
    wire [6:0] iu_p1 = iu_q + 7'd1;
    wire [6:0] iv_p1 = iv_q + 7'd1;
    wire row_end   = (st_q == T_TRI_EMIT) ? ((iu_p1 + iv_q) >= nu_q) : (iu_p1 >= nu_q);
    wire last_row  = (iv_p1 >= nv_q);

    // Pure 2:1 corner selectors over registered coords (<= 4.5 FO4 reg-to-out, 0 output sub!)
    wire use_u_next = (st_q == T_QUAD_EMIT) ? (sub_q == 3'd2 || sub_q == 3'd4 ||
                                               (sub_q == 3'd1 && ccw_q) || (sub_q == 3'd5 && !ccw_q))
                    : (st_q == T_TRI_EMIT)  ? ((sub_q == 3'd1 && ccw_q) || (sub_q == 3'd2 && !ccw_q))
                    : (st_q == T_ISO_EMIT)  ? sub_q[0] : 1'b0;
    wire use_v_next = (st_q == T_QUAD_EMIT) ? (sub_q == 3'd2 || sub_q == 3'd4 ||
                                               (sub_q == 3'd1 && !ccw_q) || (sub_q == 3'd5 && ccw_q))
                    : (st_q == T_TRI_EMIT)  ? ((sub_q == 3'd1 && !ccw_q) || (sub_q == 3'd2 && ccw_q))
                    : 1'b0;

    assign busy_o       = (st_q != T_IDLE);
    assign done_o       = (st_q == T_DONE);
    assign vtx_valid_o  = emit_st;
    assign vtx_u_o      = use_u_next ? u_next_q : u_base_q;
    assign vtx_v_o      = use_v_next ? v_next_q : v_base_q;
    assign vtx_w_o      = (dom_q != 2'd0) ? 16'h0000
                        : use_u_next ? w_10_q
                        : use_v_next ? w_01_q : w_00_q;
    assign prim_end_o   = pt_q ? 1'b1
                        : (st_q == T_ISO_EMIT)  ? (sub_q == 3'd1)
                        : (st_q == T_QUAD_EMIT) ? (sub_q == 3'd2 || sub_q == 3'd5)
                        : (sub_q == 3'd2);
    assign prim_count_o = pcnt_q;

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) st_q <= T_IDLE;
      else unique case (st_q)
        T_IDLE:  if (start_i) st_q <= T_NORM0;
        T_NORM0: st_q <= T_NORM1;
        T_NORM1: st_q <= T_PREP;
        T_PREP:  st_q <= patch_disc ? T_DONE :
                         (dom_q == 2'd0) ? T_TRI_EMIT :
                         (dom_q == 2'd1) ? T_QUAD_EMIT : T_ISO_EMIT;
        T_QUAD_EMIT, T_TRI_EMIT, T_ISO_EMIT:
          if (emit_fire && cell_end && row_end && last_row) st_q <= T_DONE;
        T_DONE:  st_q <= T_IDLE;
        default: st_q <= T_IDLE;
      endcase
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        dom_q <= '0; sp_q <= '0; ccw_q <= 1'b1; pt_q <= 1'b0;
      end else if (st_q == T_IDLE && start_i) begin
        dom_q <= domain_i; sp_q <= spacing_i; ccw_q <= ccw_i; pt_q <= point_mode_i;
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        nu_q <= 7'd1; nv_q <= 7'd1; step_u_q <= 16'hFFFF; step_v_q <= 16'hFFFF;
      end else if (st_q == T_PREP) begin
        nu_q     <= nu_cand;
        nv_q     <= nv_cand;
        step_u_q <= step_u_cnd;
        step_v_q <= step_v_cnd;
      end
    end

    wire [15:0] prep_un_w = step_u_cnd;
    wire [15:0] prep_vn_w = step_v_cnd;
    wire [15:0] nxt_un_w  = (iu_p1 + 7'd1 >= nu_q) ? 16'hFFFF : (u_next_q + step_u_q);
    wire [15:0] nxt_vn_w  = (iv_p1 + 7'd1 >= nv_q) ? 16'hFFFF : (v_next_q + step_v_q);
    wire [15:0] row_un_w  = (nu_q <= 7'd1) ? 16'hFFFF : step_u_q;

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        iu_q <= '0; iv_q <= '0; sub_q <= '0;
        u_base_q <= '0; v_base_q <= '0; u_next_q <= 16'hFFFF; v_next_q <= 16'hFFFF;
        w_00_q <= 16'hFFFF; w_10_q <= 16'h0; w_01_q <= 16'h0;
      end else if (st_q == T_PREP) begin
        iu_q <= '0; iv_q <= '0; sub_q <= '0;
        u_base_q <= '0; v_base_q <= '0;
        u_next_q <= prep_un_w;
        v_next_q <= prep_vn_w;
        w_00_q   <= 16'hFFFF;
        w_10_q   <= ~prep_un_w;
        w_01_q   <= ~prep_vn_w;
      end else if (emit_fire) begin
        if (cell_end) begin
          sub_q <= 3'd0;
          if (row_end) begin
            iu_q <= 7'd0; u_base_q <= 16'h0; u_next_q <= row_un_w;
            if (!last_row) begin
              iv_q     <= iv_p1;
              v_base_q <= v_next_q;
              v_next_q <= nxt_vn_w;
              w_00_q   <= ~v_next_q;
              w_10_q   <= ~row_un_w - v_next_q;
              w_01_q   <= ~nxt_vn_w;
            end
          end else begin
            iu_q     <= iu_p1;
            u_base_q <= u_next_q;
            u_next_q <= nxt_un_w;
            w_00_q   <= ~u_next_q - v_base_q;
            w_10_q   <= ~nxt_un_w - v_base_q;
            w_01_q   <= ~u_next_q - v_next_q;
          end
        end else begin
          sub_q <= sub_q + 3'd1;
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni)                       pcnt_q <= 16'd0;
      else if (st_q == T_PREP)           pcnt_q <= 16'd0;
      else if (emit_fire && prim_end_o)  pcnt_q <= pcnt_q + 16'd1;
    end
  end
endmodule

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
      T_IDLE, T_PREP, T_QUAD_EMIT, T_TRI_EMIT, T_ISO_EMIT, T_DONE
    } tst_e;
    tst_e st_q;

    logic [1:0]  dom_q, sp_q;
    logic        ccw_q, pt_q;
    logic [6:0]  nu_q, nv_q;
    logic [15:0] step_u_q, step_v_q;
    logic [4:0][6:0] lvl_q;

    logic [6:0]  iu_q, iv_q;
    logic [2:0]  sub_q;
    logic [15:0] u_base_q, v_base_q, u_next_q, v_next_q;
    logic [15:0] pcnt_q;

    // H-PT2: 5 parallel single-level quantizer lanes (each <= 6 FO4, no loop/shared fn)
    wire [4:0][31:0] lvl_in = '{inner_i[0], outer_i[3], outer_i[2], outer_i[1], outer_i[0]};
    logic [4:0][6:0] lvl_raw;
    for (genvar k = 0; k < 5; k++) begin : g_qlvl
      wire [31:0] f   = lvl_in[k];
      wire        bad = f[31] || (f[30:0] == 31'h0) || (f[30:23] == 8'hFF && f[22:0] != 23'h0);
      logic [6:0] n0, n1;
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
        n1 = bad ? 7'd0 : (n0 > 7'd64 ? 7'd64 : n0);
        if (spacing_i == 2'd1 && !bad)
          lvl_raw[k] = (n1 < 7'd2) ? 7'd2 : (n1[0] ? (n1 == 7'd63 ? 7'd64 : n1 + 7'd1) : n1);
        else if (spacing_i == 2'd2 && !bad)
          lvl_raw[k] = (!n1[0]) ? (n1 >= 7'd64 ? 7'd63 : n1 + 7'd1) : n1;
        else
          lvl_raw[k] = n1;
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni)                          lvl_q[k] <= 7'd0;
        else if (st_q == T_IDLE && start_i)   lvl_q[k] <= lvl_raw[k];
      end
    end

    wire patch_disc = (dom_q == 2'd0) ? (lvl_q[0] == 7'd0 || lvl_q[1] == 7'd0 || lvl_q[2] == 7'd0)
                    : (dom_q == 2'd1) ? (lvl_q[0] == 7'd0 || lvl_q[1] == 7'd0 || lvl_q[2] == 7'd0 || lvl_q[3] == 7'd0)
                    : (lvl_q[0] == 7'd0 || lvl_q[1] == 7'd0);
    wire [6:0] nu_cand = (dom_q == 2'd0) ? ((lvl_q[4] > lvl_q[0]) ? lvl_q[4] : lvl_q[0])
                       : (dom_q == 2'd1) ? ((lvl_q[1] > lvl_q[3]) ? lvl_q[1] : lvl_q[3]) : lvl_q[1];
    wire [6:0] nv_cand = (dom_q == 2'd0) ? ((lvl_q[4] > lvl_q[0]) ? lvl_q[4] : lvl_q[0])
                       : (dom_q == 2'd1) ? ((lvl_q[0] > lvl_q[2]) ? lvl_q[0] : lvl_q[2]) : lvl_q[0];

    wire emit_st   = (st_q == T_QUAD_EMIT || st_q == T_TRI_EMIT || st_q == T_ISO_EMIT);
    wire emit_fire = emit_st && vtx_ready_i;
    wire cell_end  = (st_q == T_QUAD_EMIT && sub_q == 3'd5) ||
                     (st_q == T_TRI_EMIT  && sub_q == 3'd2) ||
                     (st_q == T_ISO_EMIT  && sub_q == 3'd1);
    wire [6:0] iu_p1 = iu_q + 7'd1;
    wire [6:0] iv_p1 = iv_q + 7'd1;
    wire row_end   = (st_q == T_TRI_EMIT) ? ((iu_p1 + iv_q) >= nu_q) : (iu_p1 >= nu_q);
    wire last_row  = (iv_p1 >= nv_q);

    // Pure 2:1 mux over registered corner coords (<= 4.5 FO4 reg-to-out!)
    logic [15:0] cur_u, cur_v;
    always_comb begin
      cur_u = u_base_q;
      cur_v = v_base_q;
      if (st_q == T_QUAD_EMIT) begin
        unique case (sub_q)
          3'd0, 3'd3: begin cur_u = u_base_q; cur_v = v_base_q; end
          3'd1:       begin cur_u = ccw_q ? u_next_q : u_base_q; cur_v = ccw_q ? v_base_q : v_next_q; end
          3'd2, 3'd4: begin cur_u = u_next_q; cur_v = v_next_q; end
          default:    begin cur_u = ccw_q ? u_base_q : u_next_q; cur_v = ccw_q ? v_next_q : v_base_q; end
        endcase
      end else if (st_q == T_TRI_EMIT) begin
        unique case (sub_q)
          3'd0:    begin cur_u = u_base_q; cur_v = v_base_q; end
          3'd1:    begin cur_u = ccw_q ? u_next_q : u_base_q; cur_v = ccw_q ? v_base_q : v_next_q; end
          default: begin cur_u = ccw_q ? u_base_q : u_next_q; cur_v = ccw_q ? v_next_q : v_base_q; end
        endcase
      end else if (st_q == T_ISO_EMIT) begin
        cur_u = sub_q[0] ? u_next_q : u_base_q;
        cur_v = v_base_q;
      end
    end

    assign busy_o       = (st_q != T_IDLE);
    assign done_o       = (st_q == T_DONE);
    assign vtx_valid_o  = emit_st;
    assign vtx_u_o      = cur_u;
    assign vtx_v_o      = cur_v;
    assign vtx_w_o      = (dom_q == 2'd0) ? (~cur_u - cur_v) : 16'h0000;
    assign prim_end_o   = pt_q ? 1'b1
                        : (st_q == T_ISO_EMIT)  ? (sub_q == 3'd1)
                        : (st_q == T_QUAD_EMIT) ? (sub_q == 3'd2 || sub_q == 3'd5)
                        : (sub_q == 3'd2);
    assign prim_count_o = pcnt_q;

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) st_q <= T_IDLE;
      else unique case (st_q)
        T_IDLE: if (start_i) st_q <= T_PREP;
        T_PREP: st_q <= patch_disc ? T_DONE :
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
      end else if (st_q == T_PREP && !patch_disc) begin
        nu_q     <= nu_cand;
        nv_q     <= nv_cand;
        step_u_q <= RCP_LUT[nu_cand];
        step_v_q <= RCP_LUT[nv_cand];
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        iu_q <= '0; iv_q <= '0; sub_q <= '0;
        u_base_q <= '0; v_base_q <= '0; u_next_q <= 16'hFFFF; v_next_q <= 16'hFFFF;
      end else if (st_q == T_PREP) begin
        iu_q <= '0; iv_q <= '0; sub_q <= '0;
        u_base_q <= '0; v_base_q <= '0;
        u_next_q <= (nu_cand <= 7'd1) ? 16'hFFFF : RCP_LUT[nu_cand];
        v_next_q <= (nv_cand <= 7'd1) ? 16'hFFFF : RCP_LUT[nv_cand];
      end else if (emit_fire) begin
        if (cell_end) begin
          sub_q <= 3'd0;
          if (row_end) begin
            iu_q <= 7'd0; u_base_q <= 16'h0; u_next_q <= (nu_q <= 7'd1) ? 16'hFFFF : step_u_q;
            if (!last_row) begin
              iv_q     <= iv_p1;
              v_base_q <= v_next_q;
              v_next_q <= (iv_p1 + 7'd1 >= nv_q) ? 16'hFFFF : (v_next_q + step_v_q);
            end
          end else begin
            iu_q     <= iu_p1;
            u_base_q <= u_next_q;
            u_next_q <= (iu_p1 + 7'd1 >= nu_q) ? 16'hFFFF : (u_next_q + step_u_q);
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

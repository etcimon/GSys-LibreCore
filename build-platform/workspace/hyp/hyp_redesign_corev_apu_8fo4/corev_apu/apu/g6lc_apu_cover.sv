// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// One sample, one triangle. +x is right and +y is up. The three weights are
// the integer edge functions and sum to the signed area. A zero-area triangle
// misses. A zero weight is inside only on a top or left edge of the CCW
// winding (horizontal directed left, or vertical directed down). Color is
// copied onto the fragment record and is not a function of the triangle.
// Enable=0 elaborates no datapath. This is not a rasterizer and not a surface.

// CoverSample (cover): One-sample triangle coverage. Default-off. Does not paint, sample, or advertise virgl.
// Interplay: CoverSample (cover) --? FragStore (frag) --? ApuSys. Lab triangle. See AGENTS-impl-interplays.md.
module g6lc_apu_cover
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic req_valid_i,
  output logic req_ready_o,
  input  apu_cover_req_t req_i,
  output logic frag_valid_o,
  input  logic frag_ready_i,
  output apu_cover_frag_t frag_o
);
  if (!Enable) begin : gen_off
    assign req_ready_o = 1'b0;
    assign frag_valid_o = 1'b0;
    assign frag_o = '0;
    logic unused_req;
    assign unused_req = clk_i | rst_ni | req_valid_i | frag_ready_i | (|req_i);
  end else begin : gen_on
    typedef enum logic [2:0] { Idle, Sub, Mul0, Mul1, Edge, Cov, Hold } state_e;
    state_e         state_q;
    apu_cover_req_t req_q;
    logic           covered_q;

    // 4 edge functions: e=0 (area: a->b vs c), e=1 (w0: b->c vs p), e=2 (w1: c->a vs p), e=3 (w2: a->b vs p)
    logic signed [16:0] dx_q [0:3], dy_q [0:3];
    logic [16:0]        adx_q [0:3], ady_q [0:3], arx_q [0:3], ary_q [0:3];
    logic               lsgn_q [0:3], rsgn_q [0:3];
    logic [33:0]        l_p0_q [0:3], l_p1_q [0:3], l_p2_q [0:3];
    logic [33:0]        r_p0_q [0:3], r_p1_q [0:3], r_p2_q [0:3];
    logic [33:0]        lmag_q [0:3], rmag_q [0:3];
    logic signed [47:0] ew_q   [0:3];

    logic signed [15:0] ax_e [0:3], ay_e [0:3], bx_e [0:3], by_e [0:3], px_e [0:3], py_e [0:3];
    assign ax_e[0] = req_q.v0.x; assign ax_e[1] = req_q.v1.x; assign ax_e[2] = req_q.v2.x; assign ax_e[3] = req_q.v0.x;
    assign ay_e[0] = req_q.v0.y; assign ay_e[1] = req_q.v1.y; assign ay_e[2] = req_q.v2.y; assign ay_e[3] = req_q.v0.y;
    assign bx_e[0] = req_q.v1.x; assign bx_e[1] = req_q.v2.x; assign bx_e[2] = req_q.v0.x; assign bx_e[3] = req_q.v1.x;
    assign by_e[0] = req_q.v1.y; assign by_e[1] = req_q.v2.y; assign by_e[2] = req_q.v0.y; assign by_e[3] = req_q.v1.y;
    assign px_e[0] = req_q.v2.x; assign px_e[1] = req_q.sample.x; assign px_e[2] = req_q.sample.x; assign px_e[3] = req_q.sample.x;
    assign py_e[0] = req_q.v2.y; assign py_e[1] = req_q.sample.y; assign py_e[2] = req_q.sample.y; assign py_e[3] = req_q.sample.y;

    for (genvar ge = 0; ge < 4; ge++) begin : gen_edge_pipe
      wire signed [16:0] dx_w = 17'(bx_e[ge]) - 17'(ax_e[ge]);
      wire signed [16:0] dy_w = 17'(by_e[ge]) - 17'(ay_e[ge]);
      wire signed [16:0] rx_w = 17'(px_e[ge]) - 17'(ax_e[ge]);
      wire signed [16:0] ry_w = 17'(py_e[ge]) - 17'(ay_e[ge]);
      wire [16:0] adx_w = dx_w[16] ? -dx_w : dx_w;
      wire [16:0] ady_w = dy_w[16] ? -dy_w : dy_w;
      wire [16:0] arx_w = rx_w[16] ? -rx_w : rx_w;
      wire [16:0] ary_w = ry_w[16] ? -ry_w : ry_w;

      wire [33:0] lx = {17'h0, adx_q[ge]};
      wire [16:0] ly = ary_q[ge];
      wire [33:0] lp0 = ((ly[0] ? lx : 34'h0) + (ly[1] ? (lx << 1) : 34'h0))
                      + ((ly[2] ? (lx << 2) : 34'h0) + (ly[3] ? (lx << 3) : 34'h0))
                      + ((ly[4] ? (lx << 4) : 34'h0) + (ly[5] ? (lx << 5) : 34'h0));
      wire [33:0] lp1 = ((ly[6] ? (lx << 6) : 34'h0) + (ly[7] ? (lx << 7) : 34'h0))
                      + ((ly[8] ? (lx << 8) : 34'h0) + (ly[9] ? (lx << 9) : 34'h0))
                      + ((ly[10]? (lx << 10): 34'h0) + (ly[11]? (lx << 11): 34'h0));
      wire [33:0] lp2 = ((ly[12]? (lx << 12): 34'h0) + (ly[13]? (lx << 13): 34'h0))
                      + ((ly[14]? (lx << 14): 34'h0) + (ly[15]? (lx << 15): 34'h0))
                      + (ly[16] ? (lx << 16): 34'h0);

      wire [33:0] rx_u = {17'h0, ady_q[ge]};
      wire [16:0] ry_u = arx_q[ge];
      wire [33:0] rp0 = ((ry_u[0] ? rx_u : 34'h0) + (ry_u[1] ? (rx_u << 1) : 34'h0))
                      + ((ry_u[2] ? (rx_u << 2) : 34'h0) + (ry_u[3] ? (rx_u << 3) : 34'h0))
                      + ((ry_u[4] ? (rx_u << 4) : 34'h0) + (ry_u[5] ? (rx_u << 5) : 34'h0));
      wire [33:0] rp1 = ((ry_u[6] ? (rx_u << 6) : 34'h0) + (ry_u[7] ? (rx_u << 7) : 34'h0))
                      + ((ry_u[8] ? (rx_u << 8) : 34'h0) + (ry_u[9] ? (rx_u << 9) : 34'h0))
                      + ((ry_u[10]? (rx_u << 10): 34'h0) + (ry_u[11]? (rx_u << 11): 34'h0));
      wire [33:0] rp2 = ((ry_u[12]? (rx_u << 12): 34'h0) + (ry_u[13]? (rx_u << 13): 34'h0))
                      + ((ry_u[14]? (rx_u << 14): 34'h0) + (ry_u[15]? (rx_u << 15): 34'h0))
                      + (ry_u[16] ? (rx_u << 16): 34'h0);

      wire [33:0] lmag_nx = (l_p0_q[ge] + l_p1_q[ge]) + l_p2_q[ge];
      wire [33:0] rmag_nx = (r_p0_q[ge] + r_p1_q[ge]) + r_p2_q[ge];

      wire signed [35:0] l_sgn36 = lsgn_q[ge] ? -$signed({2'b00, lmag_q[ge]}) : $signed({2'b00, lmag_q[ge]});
      wire signed [35:0] r_sgn36 = rsgn_q[ge] ? -$signed({2'b00, rmag_q[ge]}) : $signed({2'b00, rmag_q[ge]});
      wire signed [35:0] ediff36 = l_sgn36 - r_sgn36;
      wire signed [47:0] ew_nx   = {{12{ediff36[35]}}, ediff36};

      always_ff @(posedge clk_i or negedge rst_ni) begin : p_dxy_ff
        if (!rst_ni) begin
          dx_q[ge] <= '0; dy_q[ge] <= '0;
          lsgn_q[ge] <= 1'b0; rsgn_q[ge] <= 1'b0;
        end else if (state_q == Sub) begin
          dx_q[ge] <= dx_w; dy_q[ge] <= dy_w;
          lsgn_q[ge] <= dx_w[16] ^ ry_w[16];
          rsgn_q[ge] <= dy_w[16] ^ rx_w[16];
        end
      end

      for (genvar ga = 0; ga < 2; ga++) begin : g_abs_ff
        localparam int unsigned Lo = ga * 9;
        localparam int unsigned W  = (ga == 1) ? 8 : 9;
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            adx_q[ge][Lo +: W] <= '0; ady_q[ge][Lo +: W] <= '0;
            arx_q[ge][Lo +: W] <= '0; ary_q[ge][Lo +: W] <= '0;
          end else if (state_q == Sub) begin
            adx_q[ge][Lo +: W] <= adx_w[Lo +: W]; ady_q[ge][Lo +: W] <= ady_w[Lo +: W];
            arx_q[ge][Lo +: W] <= arx_w[Lo +: W]; ary_q[ge][Lo +: W] <= ary_w[Lo +: W];
          end
        end
      end

      for (genvar gs = 0; gs < 4; gs++) begin : g_pp_ff
        localparam int unsigned Lo = gs * 9;
        localparam int unsigned W  = (gs == 3) ? 7 : 9;
        always_ff @(posedge clk_i or negedge rst_ni) begin : p_lpp
          if (!rst_ni) begin
            l_p0_q[ge][Lo +: W] <= '0; l_p1_q[ge][Lo +: W] <= '0; l_p2_q[ge][Lo +: W] <= '0;
          end else if (state_q == Mul0) begin
            l_p0_q[ge][Lo +: W] <= lp0[Lo +: W]; l_p1_q[ge][Lo +: W] <= lp1[Lo +: W]; l_p2_q[ge][Lo +: W] <= lp2[Lo +: W];
          end
        end
        always_ff @(posedge clk_i or negedge rst_ni) begin : p_rpp
          if (!rst_ni) begin
            r_p0_q[ge][Lo +: W] <= '0; r_p1_q[ge][Lo +: W] <= '0; r_p2_q[ge][Lo +: W] <= '0;
          end else if (state_q == Mul0) begin
            r_p0_q[ge][Lo +: W] <= rp0[Lo +: W]; r_p1_q[ge][Lo +: W] <= rp1[Lo +: W]; r_p2_q[ge][Lo +: W] <= rp2[Lo +: W];
          end
        end
        always_ff @(posedge clk_i or negedge rst_ni) begin : p_mag
          if (!rst_ni) begin
            lmag_q[ge][Lo +: W] <= '0; rmag_q[ge][Lo +: W] <= '0;
          end else if (state_q == Mul1) begin
            lmag_q[ge][Lo +: W] <= lmag_nx[Lo +: W];
            rmag_q[ge][Lo +: W] <= rmag_nx[Lo +: W];
          end
        end
      end

      for (genvar gw = 0; gw < 6; gw++) begin : g_ew_ff
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) ew_q[ge][8*gw +: 8] <= '0;
          else if (state_q == Edge) ew_q[ge][8*gw +: 8] <= ew_nx[8*gw +: 8];
        end
      end
    end

    logic tl_ccw [1:3], tl_cw [1:3], w_pos [0:3], w_zero [0:3];
    for (genvar gi = 0; gi < 4; gi++) begin : gen_w_flags
      assign w_zero[gi] = (ew_q[gi] == 48'sd0);
      assign w_pos[gi]  = !ew_q[gi][47] && !w_zero[gi];
      if (gi >= 1) begin : g_tl
        wire dx_z = (dx_q[gi] == 17'sd0);
        wire dy_z = (dy_q[gi] == 17'sd0);
        assign tl_ccw[gi] = (dy_z && dx_q[gi][16]) || (dx_z && dy_q[gi][16]);
        assign tl_cw[gi]  = (dy_z && !dx_q[gi][16] && !dx_z) || (dx_z && !dy_q[gi][16] && !dy_z);
      end
    end

    wire acc_ccw_1 = w_pos[1] || (w_zero[1] && tl_ccw[1]);
    wire acc_ccw_2 = w_pos[2] || (w_zero[2] && tl_ccw[2]);
    wire acc_ccw_3 = w_pos[3] || (w_zero[3] && tl_ccw[3]);
    wire acc_cw_1  = ew_q[1][47] || (w_zero[1] && tl_cw[1]);
    wire acc_cw_2  = ew_q[2][47] || (w_zero[2] && tl_cw[2]);
    wire acc_cw_3  = ew_q[3][47] || (w_zero[3] && tl_cw[3]);
    wire cov_res_w = w_pos[0]    ? (acc_ccw_1 && acc_ccw_2 && acc_ccw_3) :
                     ew_q[0][47] ? (acc_cw_1  && acc_cw_2  && acc_cw_3)  : 1'b0;

    assign req_ready_o  = (state_q == Idle) && rst_ni;
    assign frag_valid_o = (state_q == Hold);
    assign frag_o = frag_valid_o ? '{
      covered: covered_q,
      w0:      ew_q[1],
      w1:      ew_q[2],
      w2:      ew_q[3],
      area:    ew_q[0],
      color:   req_q.color
    } : apu_cover_frag_t'('0);

    logic [$bits(apu_cover_req_t)-1:0] req_bits_q;
    assign req_q = apu_cover_req_t'(req_bits_q);
    for (genvar gr = 0; gr < 16; gr++) begin : gen_req_ff
      localparam int unsigned R_W  = $bits(apu_cover_req_t);
      localparam int unsigned Step = (R_W + 15) / 16;
      localparam int unsigned Lo   = gr * Step;
      localparam int unsigned W    = ((Lo + Step) > R_W) ? (R_W - Lo) : Step;
      if (Lo < R_W) begin : g_live
        wire [R_W-1:0] req_in_bits = req_i;
        wire           take_req_s  = (state_q == Idle) && req_valid_i;
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni)       req_bits_q[Lo +: W] <= '0;
          else if (take_req_s) req_bits_q[Lo +: W] <= req_in_bits[Lo +: W];
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_cov_fsm_ff
      if (!rst_ni) begin
        state_q   <= Idle;
        covered_q <= 1'b0;
      end else unique case (state_q)
        Idle: if (req_valid_i) state_q <= Sub;
        Sub:  state_q <= Mul0;
        Mul0: state_q <= Mul1;
        Mul1: state_q <= Edge;
        Edge: state_q <= Cov;
        Cov:  begin covered_q <= cov_res_w; state_q <= Hold; end
        Hold: if (frag_ready_i) state_q <= Idle;
        default: state_q <= Idle;
      endcase
    end

    `ifndef SYNTHESIS
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      frag_valid_o && !frag_ready_i |=> frag_valid_o && $stable(frag_o));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      frag_valid_o |-> !req_ready_o);
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      frag_valid_o |-> frag_o.w0 + frag_o.w1 + frag_o.w2 == frag_o.area);
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      frag_valid_o && frag_o.covered |-> frag_o.area != 0);
    `endif
  end
endmodule

// CoverSample (cover) enable-0 fixture: One-sample triangle coverage. Default-off. Does not paint, sample,.
module g6lc_apu_cover_fixture
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic req_valid_i,
  output logic req_ready_o,
  input  apu_cover_req_t req_i,
  output logic frag_valid_o,
  input  logic frag_ready_i,
  output apu_cover_frag_t frag_o
);
  g6lc_apu_cover #(.Enable(Enable)) i_dut (.*);
endmodule

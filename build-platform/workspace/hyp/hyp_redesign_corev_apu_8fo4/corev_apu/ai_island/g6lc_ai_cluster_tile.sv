// hyp8 provenance: FO4-optimized (H-PT1/H-PT2/H-RL3 + AGENTS.md §0.1)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Fixed-width strip engine for the non-default cluster.
// LANES is the elaborated integer multiplier count. K walks in strips of
// LANES, and the strip sum is registered before the next strip.
// Float codes are refused unless FP_REAL_MODEL is set (simulation reference
// strictly under translate_off). Structured 2:4 is refused in both modes.

module g6lc_ai_cluster_tile
  import g6lc_ai_island_cfg_pkg::*;
#(
    parameter int unsigned CLUSTERS   = 2,
    parameter int unsigned LANES      = AI_THROUGHPUT_LANES,
    parameter int unsigned MAX_DIM    = 4,
    parameter logic [15:0] DTYPE_MASK = AiIslandFastDtypeMask,
    parameter bit          FP_REAL_MODEL = 1'b0
) (
    input  logic                          clk_i,
    input  logic                          rst_ni,
    input  logic                          load_i,
    input  logic                          ab_i,
    input  logic [7:0]                    cluster_i,
    input  logic [$clog2(MAX_DIM)-1:0]    row_i,
    input  logic [$clog2(MAX_DIM)-1:0]    col_i,
    input  logic [31:0]                   elem_i,
    input  logic                          start_i,
    input  logic [2:0]                    fmt_i,
    input  logic [15:0]                   m_i,
    input  logic [15:0]                   n_i,
    input  logic [15:0]                   k_i,
    output logic                          busy_o,
    output logic                          done_o,
    output logic [15:0]                   status_o
);
  localparam logic [15:0] ST_OK      = 16'd0;
  localparam logic [15:0] ST_BAD_FMT = 16'd8;
  localparam int unsigned IDX        = $clog2(MAX_DIM);
  localparam int unsigned DIM_W      = IDX + 1;
  localparam logic [1:0]  S_IDLE     = 2'd0;
  localparam logic [1:0]  S_MAC      = 2'd1;
  localparam logic [1:0]  S_DONE     = 2'd2;

  logic [31:0] a_mem [CLUSTERS][MAX_DIM][MAX_DIM];
  logic [31:0] b_mem [CLUSTERS][MAX_DIM][MAX_DIM];
  logic [31:0] c_mem [CLUSTERS][MAX_DIM][MAX_DIM];

  logic [1:0]       state_q;
  logic [7:0]       cl_q;
  logic [2:0]       fmt_q;
  logic             is_int_q;
  logic [DIM_W-1:0] m_q, n_q, k_q, ii_q, jj_q, kk_q;
  logic [31:0]      acc_q;

  wire fmt_granted = (fmt_i != 3'd2) && DTYPE_MASK[fmt_i] &&
                     (FP_REAL_MODEL || (fmt_i <= 3'd1));

  logic [31:0] strip_acc;

  if (FP_REAL_MODEL) begin : gen_fp_model
    // pragma translate_off
    g6lc_ai_fp_dot i_fp ();
    always_comb begin
      logic [IDX-1:0] kidx;
      strip_acc = acc_q;
      kidx = '0;
      if (state_q == S_MAC) begin
        for (int unsigned lane = 0; lane < LANES; lane++) begin
          kidx = kk_q[IDX-1:0] + lane[IDX-1:0];
          if (({1'b0, kk_q} + (DIM_W+1)'(lane)) < {1'b0, k_q} &&
              ({1'b0, kk_q} + (DIM_W+1)'(lane)) < (DIM_W+1)'(MAX_DIM)) begin
            if (is_int_q)
              strip_acc = strip_acc
                + a_mem[cl_q][ii_q[IDX-1:0]][kidx]
                * b_mem[cl_q][kidx][jj_q[IDX-1:0]];
            else
              strip_acc = gen_fp_model.i_fp.mac(
                32'(fmt_q), strip_acc,
                a_mem[cl_q][ii_q[IDX-1:0]][kidx],
                b_mem[cl_q][kidx][jj_q[IDX-1:0]]);
          end
        end
      end
    end
    // pragma translate_on
  end else begin : gen_int_only
    // H-PT2/H-RL3: parallel genvar signed 8x8 INT8/INT4 lane products +
    // balanced binary adder tree (eliminates serial procedural for-loop).
    localparam int unsigned PAD_LANES = (LANES <= 1) ? 1 : (1 << $clog2(LANES));
    logic signed [31:0] lane_prod [PAD_LANES];
    for (genvar gl = 0; gl < PAD_LANES; gl++) begin : gen_lane_mac
      if (gl < LANES) begin : gen_live_lane
        wire [IDX-1:0] kidx_l = kk_q[IDX-1:0] + IDX'(gl);
        wire lane_en = (state_q == S_MAC) && is_int_q &&
                       (({1'b0, kk_q} + (DIM_W+1)'(gl)) < {1'b0, k_q}) &&
                       (({1'b0, kk_q} + (DIM_W+1)'(gl)) < (DIM_W+1)'(MAX_DIM));
        wire [7:0] a8 = a_mem[cl_q][ii_q[IDX-1:0]][kidx_l][7:0];
        wire [7:0] b8 = b_mem[cl_q][kidx_l][jj_q[IDX-1:0]][7:0];
        wire signed [15:0] prod16 = $signed({{8{a8[7]}}, a8}) * $signed({{8{b8[7]}}, b8});
        assign lane_prod[gl] = lane_en ? {{16{prod16[15]}}, prod16} : 32'sd0;
      end else begin : gen_pad_lane
        assign lane_prod[gl] = 32'sd0;
      end
    end
    if (PAD_LANES == 1) begin : gen_sum1
      assign strip_acc = acc_q + lane_prod[0];
    end else if (PAD_LANES == 2) begin : gen_sum2
      wire signed [31:0] s01 = lane_prod[0] + lane_prod[1];
      assign strip_acc = acc_q + s01;
    end else if (PAD_LANES == 4) begin : gen_sum4
      wire signed [31:0] s01 = lane_prod[0] + lane_prod[1];
      wire signed [31:0] s23 = lane_prod[2] + lane_prod[3];
      assign strip_acc = acc_q + (s01 + s23);
    end else begin : gen_sum8
      wire signed [31:0] s01 = lane_prod[0] + lane_prod[1];
      wire signed [31:0] s23 = lane_prod[2] + lane_prod[3];
      wire signed [31:0] s45 = lane_prod[4] + lane_prod[5];
      wire signed [31:0] s67 = lane_prod[6] + lane_prod[7];
      wire signed [31:0] s03 = s01 + s23;
      wire signed [31:0] s47 = s45 + s67;
      assign strip_acc = acc_q + (s03 + s47);
    end
  end

  assign busy_o = (state_q != S_IDLE);

  wire load_ok = (state_q == S_IDLE) && load_i &&
                 (int'(cluster_i) < CLUSTERS) &&
                 (int'(row_i) < MAX_DIM) && (int'(col_i) < MAX_DIM);
  wire start_bad = (int'(cluster_i) >= CLUSTERS) || !fmt_granted ||
                   (m_i == 16'd0) || (n_i == 16'd0) || (k_i == 16'd0) ||
                   (m_i > 16'(MAX_DIM)) || (n_i > 16'(MAX_DIM)) || (k_i > 16'(MAX_DIM));
  wire strip_last = (state_q == S_MAC) &&
                    (({1'b0, kk_q} + (DIM_W+1)'(LANES)) >= {1'b0, k_q});

  // H-PT1 Domain 1: narrow FSM & tile loop counters
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_tile_fsm
    if (!rst_ni) begin
      state_q  <= S_IDLE;
      done_o   <= 1'b0;
      status_o <= ST_OK;
      acc_q    <= 32'h0;
      ii_q     <= '0;
      jj_q     <= '0;
      kk_q     <= '0;
      cl_q     <= 8'h0;
      fmt_q    <= 3'h0;
      is_int_q <= 1'b1;
      m_q      <= '0;
      n_q      <= '0;
      k_q      <= '0;
    end else begin
      done_o <= 1'b0;
      unique case (state_q)
        S_IDLE: begin
          if (!load_ok && start_i) begin
            if (start_bad) begin
              status_o <= ST_BAD_FMT;
              state_q  <= S_DONE;
            end else begin
              status_o <= ST_OK;
              cl_q     <= cluster_i;
              fmt_q    <= fmt_i;
              is_int_q <= (fmt_i <= 3'd1);
              m_q      <= m_i[DIM_W-1:0];
              n_q      <= n_i[DIM_W-1:0];
              k_q      <= k_i[DIM_W-1:0];
              ii_q     <= '0;
              jj_q     <= '0;
              kk_q     <= '0;
              acc_q    <= 32'h0;
              state_q  <= S_MAC;
            end
          end
        end
        S_MAC: begin
          if (strip_last) begin
            acc_q <= 32'h0;
            kk_q  <= '0;
            if ((jj_q + DIM_W'(1)) == n_q) begin
              jj_q <= '0;
              if ((ii_q + DIM_W'(1)) == m_q) state_q <= S_DONE;
              else ii_q <= ii_q + DIM_W'(1);
            end else begin
              jj_q <= jj_q + DIM_W'(1);
            end
          end else begin
            kk_q  <= kk_q + DIM_W'(LANES);
            acc_q <= strip_acc;
          end
        end
        default: begin
          done_o  <= 1'b1;
          state_q <= S_IDLE;
        end
      endcase
    end
  end

  // H-PT1 Domains 2 & 3: decoupled A/B load memories and C output memory
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ab_mem
    if (!rst_ni) begin
      for (int unsigned c = 0; c < CLUSTERS; c++)
        for (int unsigned r = 0; r < MAX_DIM; r++)
          for (int unsigned col = 0; col < MAX_DIM; col++) begin
            a_mem[c][r][col] <= 32'h0;
            b_mem[c][r][col] <= 32'h0;
          end
    end else if (load_ok) begin
      if (!ab_i) a_mem[cluster_i][row_i][col_i] <= elem_i;
      else       b_mem[cluster_i][row_i][col_i] <= elem_i;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_c_mem
    if (!rst_ni) begin
      for (int unsigned c = 0; c < CLUSTERS; c++)
        for (int unsigned r = 0; r < MAX_DIM; r++)
          for (int unsigned col = 0; col < MAX_DIM; col++)
            c_mem[c][r][col] <= 32'h0;
    end else if (strip_last) begin
      c_mem[cl_q][ii_q[IDX-1:0]][jj_q[IDX-1:0]] <= strip_acc;
    end
  end
endmodule

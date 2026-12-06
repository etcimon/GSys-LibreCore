// hyp8 provenance: FO4-optimized (Rank-0, ALGORITHMS-EXPERTS A135/A140 + AGENTS.md §0.1)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// N copies of one cluster. Clusters=1 has no mux in front of the lane.
// g6lc_ai_island_top stays the single-engine elaboration and rejects N>1;
// live float products in g6lc_ai_gemm_seq use g6lc_ai_pe_dot_float_pipe.
// Structured 2:4 is refused on every mask.

module g6lc_ai_cluster_set
  import g6lc_ai_island_cfg_pkg::*;
#(
    parameter int unsigned CLUSTERS = 1,
    parameter logic [15:0] DTYPE_MASK = AiIslandDtypeMask,
    // See g6lc_ai_cluster_tile. Float products exist only in the sim model.
    parameter bit          FP_REAL_MODEL = 1'b0
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        start_i,
    input  logic [2:0]  fmt_i,
    input  logic [7:0]  cluster_i,
    input  logic [31:0] a0_i,
    input  logic [31:0] a1_i,
    input  logic [31:0] b0_i,
    input  logic [31:0] b1_i,
    output logic        done_o,
    output logic [15:0] status_o,
    output logic [31:0] c_o,
    output logic        wrote_o
);
  localparam logic [15:0] ST_OK      = 16'd0;
  localparam logic [15:0] ST_BAD_FMT = 16'd8;

  logic [31:0] c_lane [CLUSTERS];
  logic        wrote_lane [CLUSTERS];

  // Shared INT8/INT4 signed 8x8 dot2 (INT4 nibbles are sign-extended by caller).
  wire signed [15:0] p0_s = $signed({{8{a0_i[7]}}, a0_i[7:0]}) * $signed({{8{b0_i[7]}}, b0_i[7:0]});
  wire signed [15:0] p1_s = $signed({{8{a1_i[7]}}, a1_i[7:0]}) * $signed({{8{b1_i[7]}}, b1_i[7:0]});
  wire signed [16:0] sum_s = {p0_s[15], p0_s} + {p1_s[15], p1_s};
  wire [31:0]        int_dot2 = {{15{sum_s[16]}}, sum_s};

  wire fmt_ok_int = (fmt_i <= 3'd1) && DTYPE_MASK[fmt_i];
  wire cl_in_range = (cluster_i < 8'(CLUSTERS));

  // Non-synthesizable real float reference lives strictly under translate_off
  // behind FP_REAL_MODEL=1 (AGENTS.md §0.1 #1).
  if (FP_REAL_MODEL) begin : gen_fp_model
    // pragma translate_off
    g6lc_ai_fp_dot i_fp ();
    wire fmt_ok_sim = (fmt_i != 3'd2) && DTYPE_MASK[fmt_i];
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        done_o   <= 1'b0;
        status_o <= ST_OK;
        c_o      <= '0;
        wrote_o  <= 1'b0;
        for (int unsigned i = 0; i < CLUSTERS; i++) begin
          c_lane[i]     <= '0;
          wrote_lane[i] <= 1'b0;
        end
      end else begin
        done_o <= start_i;
        if (start_i) begin
          if (!cl_in_range || !fmt_ok_sim) begin
            status_o <= ST_BAD_FMT;
            wrote_o  <= 1'b0;
            c_o      <= '0;
          end else if (fmt_i <= 3'd1) begin
            status_o <= ST_OK;
            wrote_o  <= 1'b1;
            c_lane[cluster_i]     <= int_dot2;
            c_o                   <= int_dot2;
            wrote_lane[cluster_i] <= 1'b1;
          end else begin
            logic [31:0] fp_res;
            fp_res = gen_fp_model.i_fp.dot2(32'(fmt_i), a0_i, a1_i, b0_i, b1_i);
            status_o <= ST_OK;
            wrote_o  <= 1'b1;
            c_lane[cluster_i]     <= fp_res;
            c_o                   <= fp_res;
            wrote_lane[cluster_i] <= 1'b1;
          end
        end else begin
          wrote_o <= 1'b0;
        end
      end
    end
    // pragma translate_on
  end else begin : gen_int_only
    wire req_ok = start_i && cl_in_range && fmt_ok_int;

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_out_ctrl
      if (!rst_ni) begin
        done_o   <= 1'b0;
        status_o <= ST_OK;
        c_o      <= 32'h0;
        wrote_o  <= 1'b0;
      end else begin
        done_o <= start_i;
        if (start_i) begin
          status_o <= req_ok ? ST_OK : ST_BAD_FMT;
          wrote_o  <= req_ok;
          c_o      <= req_ok ? int_dot2 : 32'h0;
        end else begin
          wrote_o <= 1'b0;
        end
      end
    end

    // Row-local per-cluster registers (A135: removes dynamic cluster_i indexing)
    for (genvar gc = 0; gc < CLUSTERS; gc++) begin : gen_cl_lane
      wire hit_c = req_ok && (cluster_i == 8'(gc));
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_cl
        if (!rst_ni) begin
          c_lane[gc]     <= 32'h0;
          wrote_lane[gc] <= 1'b0;
        end else if (hit_c) begin
          c_lane[gc]     <= int_dot2;
          wrote_lane[gc] <= 1'b1;
        end
      end
    end
  end
endmodule

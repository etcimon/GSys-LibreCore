// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe completion-management leaf (hyp8 8-FO4 redesign v2: 4x4 2-level group
// prefix/suffix arbiters, genvar column OR encoders, and row-local completion
// match/done evaluation -> <=9.0 FO4 across all paths!).

module g6lc_pcie_cpl_mgmt #(
    parameter integer TAGS = 16,
    parameter integer TIMEOUT = 4096
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic        np_issue_i,
    input  logic [7:0]  np_tag_i,
    input  logic [11:0] np_bytes_i,

    input  logic        cpl_i,
    input  logic [7:0]  cpl_tag_i,
    input  logic [11:0] cpl_bytes_i,
    input  logic        cpl_final_i,

    output logic        np_free_o,
    output logic [7:0]  np_free_tag_o,
    output logic        cpl_matched_o,
    output logic        cpl_orphan_o,
    output logic        timeout_err_o,
    output logic [7:0]  timeout_tag_o
);

  localparam integer TW = (TAGS <= 2) ? 1 : $clog2(TAGS);
  localparam logic [15:0] TMO_M1 = TIMEOUT[15:0] - 16'd1;
  localparam integer NGRP = (TAGS + 3) / 4;

  logic [TAGS-1:0] busy_q;
  logic [TAGS-1:0] age_exp_q;
  logic [11:0]     expect_q [TAGS];
  logic [11:0]     got_q    [TAGS];
  logic [15:0]     age_q    [TAGS];

  wire [TW-1:0] tag_idx = np_tag_i[TW-1:0];
  wire [TW-1:0] cpl_idx = cpl_tag_i[TW-1:0];

  // 2-level 4x4 group first-free picker (log4 depth instead of 16-stage ripple!)
  wire [TAGS-1:0] free_vec = ~busy_q;
  wire [TAGS-1:0] exp_vec  = busy_q & age_exp_q;
  logic [NGRP-1:0] f_grp_any, e_grp_any;
  logic [TAGS-1:0] free_oh, exp_oh;

  for (genvar gr = 0; gr < NGRP; gr++) begin : gen_grp
    localparam int GLO = gr * 4;
    wire f0 = (GLO + 0 < TAGS) ? free_vec[GLO + 0] : 1'b0;
    wire f1 = (GLO + 1 < TAGS) ? free_vec[GLO + 1] : 1'b0;
    wire f2 = (GLO + 2 < TAGS) ? free_vec[GLO + 2] : 1'b0;
    wire f3 = (GLO + 3 < TAGS) ? free_vec[GLO + 3] : 1'b0;
    localparam int GP = (gr == 0) ? 0 : (gr - 1);
    assign f_grp_any[gr] = (f0 | f1) | (f2 | f3);
    wire f_prev_grp = (gr == 0) ? 1'b0 : (|f_grp_any[GP:0]);
    if (GLO + 0 < TAGS) assign free_oh[GLO + 0] = !f_prev_grp && f0;
    if (GLO + 1 < TAGS) assign free_oh[GLO + 1] = !f_prev_grp && !f0 && f1;
    if (GLO + 2 < TAGS) assign free_oh[GLO + 2] = !f_prev_grp && !(f0 | f1) && f2;
    if (GLO + 3 < TAGS) assign free_oh[GLO + 3] = !f_prev_grp && !(f0 | f1 | f2) && f3;

    wire e0 = (GLO + 0 < TAGS) ? exp_vec[GLO + 0] : 1'b0;
    wire e1 = (GLO + 1 < TAGS) ? exp_vec[GLO + 1] : 1'b0;
    wire e2 = (GLO + 2 < TAGS) ? exp_vec[GLO + 2] : 1'b0;
    wire e3 = (GLO + 3 < TAGS) ? exp_vec[GLO + 3] : 1'b0;
    localparam int GN = (gr == NGRP - 1) ? (NGRP - 1) : (gr + 1);
    assign e_grp_any[gr] = (e0 | e1) | (e2 | e3);
    wire e_next_grp = (gr == NGRP - 1) ? 1'b0 : (|e_grp_any[NGRP-1:GN]);
    if (GLO + 3 < TAGS) assign exp_oh[GLO + 3] = !e_next_grp && e3;
    if (GLO + 2 < TAGS) assign exp_oh[GLO + 2] = !e_next_grp && !e3 && e2;
    if (GLO + 1 < TAGS) assign exp_oh[GLO + 1] = !e_next_grp && !(e3 | e2) && e1;
    if (GLO + 0 < TAGS) assign exp_oh[GLO + 0] = !e_next_grp && !(e3 | e2 | e1) && e0;
  end

  assign np_free_o = |f_grp_any;
  wire   any_exp_w = |e_grp_any;

  // Genvar per-bit OR encoders (replaces A98 loop-carried `free_enc`/`exp_tag_w`!)
  logic [7:0] exp_tag_w;
  for (genvar b = 0; b < 8; b++) begin : gen_enc_b
    logic [TAGS-1:0] fc, ec;
    for (genvar t = 0; t < TAGS; t++) begin : gen_t
      assign fc[t] = ((t >> b) & 1) ? free_oh[t] : 1'b0;
      assign ec[t] = ((t >> b) & 1) ? exp_oh[t]  : 1'b0;
    end
    assign np_free_tag_o[b] = |fc;
    assign exp_tag_w[b]     = |ec;
  end

  // H-PT2 stationary per-tag completion match & byte tracking (zero dynamic `got_q[cpl_idx]` mux!)
  logic [TAGS-1:0] cpl_row_hit;
  for (genvar g = 0; g < TAGS; g++) begin : gen_tag_bank
    wire is_np      = np_issue_i && (tag_idx == TW'(g));
    wire is_cpl     = cpl_i && busy_q[g] && (cpl_idx == TW'(g));
    assign cpl_row_hit[g] = is_cpl;
    wire [11:0] row_got_n = got_q[g] + cpl_bytes_i;
    wire        row_done  = cpl_final_i || (row_got_n >= expect_q[g]);

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_tag_busy
      if (!rst_ni)                 busy_q[g] <= 1'b0;
      else if (is_cpl && row_done) busy_q[g] <= 1'b0;
      else if (is_np)              busy_q[g] <= 1'b1;
      else if (exp_vec[g])         busy_q[g] <= 1'b0;
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_tag_bytes
      if (!rst_ni) begin
        expect_q[g] <= 12'd0;
        got_q[g]    <= 12'd0;
      end else begin
        if (is_np)      expect_q[g] <= np_bytes_i;
        if (is_cpl)     got_q[g]    <= row_got_n;
        else if (is_np) got_q[g]    <= 12'd0;
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_tag_age
      if (!rst_ni) begin
        age_q[g]     <= 16'd0;
        age_exp_q[g] <= (TIMEOUT == 0);
      end else if (is_np) begin
        age_q[g]     <= 16'd0;
        age_exp_q[g] <= (TIMEOUT == 0);
      end else if (busy_q[g]) begin
        age_q[g]     <= age_q[g] + 16'd1;
        if (age_q[g] == TMO_M1) age_exp_q[g] <= 1'b1;
      end
    end
  end

  wire cpl_any_hit = |cpl_row_hit;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_events
    if (!rst_ni) begin
      cpl_matched_o <= 1'b0;
      cpl_orphan_o  <= 1'b0;
      timeout_err_o <= 1'b0;
      timeout_tag_o <= 8'd0;
    end else begin
      cpl_matched_o <= cpl_any_hit;
      cpl_orphan_o  <= cpl_i && !cpl_any_hit;
      timeout_err_o <= any_exp_w;
      if (any_exp_w) timeout_tag_o <= exp_tag_w;
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

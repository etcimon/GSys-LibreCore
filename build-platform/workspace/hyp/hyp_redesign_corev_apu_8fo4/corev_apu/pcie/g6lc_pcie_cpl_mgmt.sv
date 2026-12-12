// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe completion-management leaf (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Replaces serial TAGS aging/free loops and monolithic always_ff with
// row-local genvar tag banks, A134 precomputed age_exp_q flags, one-hot
// np/cpl strobes, and flat prefix-OR first-free / last-expired encoders
// (H-PT1 / H-PT2 / A134 / A135).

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

  logic [TAGS-1:0] busy_q;
  logic [TAGS-1:0] age_exp_q;
  logic [11:0]     expect_q [TAGS];
  logic [11:0]     got_q    [TAGS];
  logic [15:0]     age_q    [TAGS];

  wire [TW-1:0] tag_idx = np_tag_i[TW-1:0];
  wire [TW-1:0] cpl_idx = cpl_tag_i[TW-1:0];

  // Flat one-hot free-tag isolate via prefix-OR (no serial for-loop)
  wire [TAGS-1:0] free_vec = ~busy_q;
  logic [TAGS-1:0] free_pfx, free_oh;
  for (genvar gf = 0; gf < TAGS; gf++) begin : gen_free_iso
    if (gf == 0) begin : gen_f0
      assign free_pfx[0] = free_vec[0];
      assign free_oh[0]  = free_vec[0];
    end else begin : gen_fn
      assign free_pfx[gf] = free_pfx[gf-1] | free_vec[gf];
      assign free_oh[gf]  = free_vec[gf] & ~free_pfx[gf-1];
    end
  end
  assign np_free_o = |free_vec;

  // Flat one-hot -> binary encoder for np_free_tag_o
  logic [7:0] free_enc;
  always_comb begin
    free_enc = 8'd0;
    for (int fi = 0; fi < TAGS; fi++) begin
      if (free_oh[fi]) free_enc = free_enc | fi[7:0];
    end
  end
  assign np_free_tag_o = free_enc;

  // Pre-decode completion match & remaining check
  wire        cpl_hit    = cpl_i && busy_q[cpl_idx];
  wire [11:0] cpl_got_n  = got_q[cpl_idx] + cpl_bytes_i;
  wire        cpl_done_w = cpl_final_i || (cpl_got_n >= expect_q[cpl_idx]);

  // Row-local per-tag expiry vector (0-FO4 companion flag age_exp_q)
  wire [TAGS-1:0] exp_vec = busy_q & age_exp_q;

  // Highest-index expired tag (matches original ascending for-loop last-winner)
  logic [TAGS-1:0] exp_sfx, exp_oh;
  for (genvar ge = 0; ge < TAGS; ge++) begin : gen_exp_iso
    if (ge == TAGS - 1) begin : gen_el
      assign exp_sfx[TAGS-1] = exp_vec[TAGS-1];
      assign exp_oh[TAGS-1]  = exp_vec[TAGS-1];
    end else begin : gen_en
      assign exp_sfx[ge] = exp_sfx[ge+1] | exp_vec[ge];
      assign exp_oh[ge]  = exp_vec[ge] & ~exp_sfx[ge+1];
    end
  end
  logic [7:0] exp_tag_w;
  always_comb begin
    exp_tag_w = 8'd0;
    for (int ei = 0; ei < TAGS; ei++) begin
      if (exp_oh[ei]) exp_tag_w = exp_tag_w | ei[7:0];
    end
  end

  // Row-local genvar tag banks (H-PT2 / A135)
  for (genvar g = 0; g < TAGS; g++) begin : gen_tag_bank
    wire is_np  = np_issue_i && (tag_idx == TW'(g));
    wire is_cpl = cpl_hit    && (cpl_idx == TW'(g));

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_tag_busy
      if (!rst_ni) begin
        busy_q[g] <= 1'b0;
      end else if (is_cpl && cpl_done_w) begin
        busy_q[g] <= 1'b0;
      end else if (is_np) begin
        busy_q[g] <= 1'b1;
      end else if (exp_vec[g]) begin
        busy_q[g] <= 1'b0;
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_tag_bytes
      if (!rst_ni) begin
        expect_q[g] <= 12'd0;
        got_q[g]    <= 12'd0;
      end else begin
        if (is_np)       expect_q[g] <= np_bytes_i;
        if (is_cpl)      got_q[g]    <= cpl_got_n;
        else if (is_np)  got_q[g]    <= 12'd0;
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

  // Event output pulses
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_events
    if (!rst_ni) begin
      cpl_matched_o <= 1'b0;
      cpl_orphan_o  <= 1'b0;
      timeout_err_o <= 1'b0;
      timeout_tag_o <= 8'd0;
    end else begin
      cpl_matched_o <= cpl_hit;
      cpl_orphan_o  <= cpl_i && !busy_q[cpl_idx];
      timeout_err_o <= |exp_vec;
      if (|exp_vec) timeout_tag_o <= exp_tag_w;
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

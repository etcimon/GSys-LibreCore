// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe completion-management leaf. Non-posted requests (memory/config reads,
// IO, atomic) are tracked by tag until their completion arrives; completions
// may be split across multiple TLPs with byte counts. Leaf scope: a
// parameterized tag table with outstanding/split-progress state, completion
// matching by tag, and completion-timeout expiry indication per the spec's
// timeout requirement.

module g6lc_pcie_cpl_mgmt #(
    parameter integer TAGS = 16,
    parameter integer TIMEOUT = 4096   // scaled cycles at leaf level
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic        np_issue_i,    // a non-posted request was transmitted
    input  logic [7:0]  np_tag_i,
    input  logic [11:0] np_bytes_i,    // total expected payload bytes

    input  logic        cpl_i,         // a completion dword-stream finished
    input  logic [7:0]  cpl_tag_i,
    input  logic [11:0] cpl_bytes_i,   // bytes delivered by this completion
    input  logic        cpl_final_i,   // completion completes the request

    output logic        np_free_o,     // a tag is available
    output logic [7:0]  np_free_tag_o,
    output logic        cpl_matched_o,
    output logic        cpl_orphan_o,  // completion for unknown tag
    output logic        timeout_err_o, // any tag expired
    output logic [7:0]  timeout_tag_o
);

  logic [TAGS-1:0] busy_q;
  logic [11:0] expect_q [TAGS];
  logic [11:0] got_q [TAGS];
  logic [15:0] age_q [TAGS];

  wire [7:0] tag_idx = np_tag_i[$clog2(TAGS)-1:0];
  wire [7:0] cpl_idx = cpl_tag_i[$clog2(TAGS)-1:0];

  // first free tag scan
  integer ti;
  logic found;
  logic [7:0] freetag;
  always_comb begin
    found = 1'b0;
    freetag = 8'd0;
    for (ti = 0; ti < TAGS; ti++) begin
      if (!busy_q[ti] && !found) begin
        found = 1'b1;
        freetag = ti[7:0];
      end
    end
  end
  assign np_free_o = found;
  assign np_free_tag_o = freetag;

  integer i2;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      busy_q <= '0;
      for (i2 = 0; i2 < TAGS; i2++) begin
        expect_q[i2] <= 12'd0;
        got_q[i2] <= 12'd0;
        age_q[i2] <= 16'd0;
      end
      cpl_matched_o <= 1'b0;
      cpl_orphan_o <= 1'b0;
      timeout_err_o <= 1'b0;
      timeout_tag_o <= 8'd0;
    end else begin
      cpl_matched_o <= 1'b0;
      cpl_orphan_o <= 1'b0;
      timeout_err_o <= 1'b0;

      // aging
      for (i2 = 0; i2 < TAGS; i2++) begin
        if (busy_q[i2]) begin
          age_q[i2] <= age_q[i2] + 16'd1;
          if (age_q[i2] >= TIMEOUT[15:0]) begin
            timeout_err_o <= 1'b1;
            timeout_tag_o <= i2[7:0];
            busy_q[i2] <= 1'b0;
          end
        end
      end

      if (np_issue_i) begin
        busy_q[tag_idx] <= 1'b1;
        expect_q[tag_idx] <= np_bytes_i;
        got_q[tag_idx] <= 12'd0;
        age_q[tag_idx] <= 16'd0;
      end

      if (cpl_i) begin
        if (busy_q[cpl_idx]) begin
          cpl_matched_o <= 1'b1;
          got_q[cpl_idx] <= got_q[cpl_idx] + cpl_bytes_i;
          if (cpl_final_i || (got_q[cpl_idx] + cpl_bytes_i >= expect_q[cpl_idx])) begin
            busy_q[cpl_idx] <= 1'b0;
          end
        end else begin
          cpl_orphan_o <= 1'b1;
        end
      end
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Two-client join for the cluster DMA-invalidation sideband. A client whose
// request is accepted may drop valid while waiting for done, so the join
// remembers ownership until the completion pulse.

module g6lc_net_inval_join (
    input  logic        clk_i,
    input  logic        rst_ni,

    input  logic        a_valid_i,
    input  logic [63:0] a_addr_i,
    output logic        a_ready_o,
    output logic        a_done_o,

    input  logic        b_valid_i,
    input  logic [63:0] b_addr_i,
    output logic        b_ready_o,
    output logic        b_done_o,

    output logic        c_valid_o,
    output logic [63:0] c_addr_o,
    input  logic        c_ready_i,
    input  logic        c_done_i
);

  logic owner_valid_q, owner_q, turn_q;
  logic select_a, accept, done_a, done_b;

  assign select_a  = a_valid_i && (!b_valid_i || turn_q);
  assign c_valid_o = !owner_valid_q && (a_valid_i || b_valid_i);
  for (genvar b = 0; b < 8; b++) begin : gen_caddr_b
    logic sa_b;
    assign sa_b = select_a;
    assign c_addr_o[b*8 +: 8] = sa_b ? a_addr_i[b*8 +: 8] : b_addr_i[b*8 +: 8];
  end
  assign accept = c_valid_o && c_ready_i;
  assign done_a = (owner_valid_q && !owner_q && c_done_i) ||
                  (accept && select_a && c_done_i);
  assign done_b = (owner_valid_q && owner_q && c_done_i) ||
                  (accept && !select_a && c_done_i);

  assign a_ready_o = !owner_valid_q && select_a && c_ready_i;
  assign b_ready_o = !owner_valid_q && !select_a && c_ready_i;
  assign a_done_o = done_a;
  assign b_done_o = done_b;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      owner_valid_q <= 1'b0;
      owner_q <= 1'b0;
      turn_q <= 1'b1;
    end else begin
      if (accept) begin
        turn_q <= !select_a;
        if (!c_done_i) begin
          owner_valid_q <= 1'b1;
          owner_q <= !select_a;
        end
      end
      if (owner_valid_q && c_done_i) owner_valid_q <= 1'b0;
    end
  end

endmodule

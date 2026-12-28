// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// USB device register file leaf (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Isolates dctl_q, epen_q, and addr_q into 3 independent always_ff domains (H-PT1).

module g6lc_usbd_regs #(
    parameter integer NUM_EPS = 4
) (
    input  logic             clk_i,
    input  logic             rst_ni,
    input  logic             test_en_i,

    input  logic [7:0]       reg_addr_i,
    input  logic [31:0]      reg_wdata_i,
    input  logic             reg_we_i,
    input  logic             reg_valid_i,
    output logic [31:0]      reg_rdata_o,

    output logic             run_stop_o,
    output logic             connect_o,
    output logic [6:0]       dev_addr_o,
    output logic [NUM_EPS:0] ep_enable_o,
    input  logic             attach_i,
    input  logic             set_addr_i,
    input  logic [6:0]       set_addr_val_i,
    input  logic             configured_i
);

  logic [31:0]      dctl_q;
  logic [NUM_EPS:0] epen_q;
  logic [6:0]       addr_q;

  assign run_stop_o  = dctl_q[0];
  assign connect_o   = dctl_q[1];
  assign dev_addr_o  = addr_q;
  assign ep_enable_o = epen_q | {{NUM_EPS{1'b0}}, 1'b1};

  always_comb begin
    case (reg_addr_i)
      8'h00:   reg_rdata_o = dctl_q;
      8'h04:   reg_rdata_o = {16'd0, 6'd0, configured_i, 1'b0, attach_i, 5'd0, addr_q};
      8'h08:   reg_rdata_o = {{(32-NUM_EPS-1){1'b0}}, epen_q};
      default: reg_rdata_o = 32'd0;
    endcase
  end

  wire wr_en = reg_valid_i && reg_we_i;

  wire dctl_we = wr_en && (reg_addr_i == 8'h00);
  for (genvar b = 0; b < 4; b++) begin : gen_dctl_b
    logic dw_b;
    assign dw_b = dctl_we;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_dc_b
      if (!rst_ni)   dctl_q[b*8 +: 8] <= 8'd0;
      else if (dw_b) dctl_q[b*8 +: 8] <= reg_wdata_i[b*8 +: 8];
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_epen
    if (!rst_ni)                         epen_q <= '0;
    else if (wr_en && reg_addr_i == 8'h08) epen_q <= reg_wdata_i[NUM_EPS:0];
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_addr
    if (!rst_ni)        addr_q <= 7'd0;
    else if (set_addr_i) addr_q <= set_addr_val_i;
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

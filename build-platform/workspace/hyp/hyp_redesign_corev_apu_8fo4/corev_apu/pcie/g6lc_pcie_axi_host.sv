// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe AXI host-bridge leaf (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Splits FSM, request capture, and read response into 3 isolated domains (H-PT1).

module g6lc_pcie_axi_host (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic        awvalid_i,
    input  logic [31:0] awaddr_i,
    input  logic [31:0] wdata_i,
    input  logic        wvalid_i,
    output logic        awready_o,

    input  logic        arvalid_i,
    input  logic [31:0] araddr_i,
    output logic        arready_o,
    output logic [31:0] rdata_o,
    output logic        rvalid_o,

    output logic        host_req_o,
    output logic        host_we_o,
    output logic [31:0] host_addr_o,
    output logic [31:0] host_wdata_o,
    input  logic        host_ready_i,
    input  logic [31:0] host_rdata_i,
    input  logic        host_rvalid_i
);

  typedef enum logic [1:0] {A_IDLE, A_REQ, A_WAIT} ast_e;
  ast_e st_q;
  logic we_q;

  assign awready_o = (st_q == A_IDLE);
  assign arready_o = (st_q == A_IDLE);
  assign host_we_o = we_q;

  wire take_aw = (st_q == A_IDLE) && awvalid_i && wvalid_i;
  wire take_ar = (st_q == A_IDLE) && !take_aw && arvalid_i;
  wire ev_rsp  = (st_q == A_WAIT) && host_rvalid_i;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni) begin
      st_q <= A_IDLE;
    end else begin
      unique case (st_q)
        A_IDLE: if (take_aw || take_ar) st_q <= A_REQ;
        A_REQ:  st_q <= we_q ? A_IDLE : A_WAIT;
        A_WAIT: if (host_rvalid_i)      st_q <= A_IDLE;
        default: st_q <= A_IDLE;
      endcase
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_req
    if (!rst_ni) begin
      we_q         <= 1'b0;
      host_req_o   <= 1'b0;
      host_addr_o  <= 32'd0;
      host_wdata_o <= 32'd0;
    end else if (take_aw) begin
      host_addr_o  <= awaddr_i;
      host_wdata_o <= wdata_i;
      we_q         <= 1'b1;
      host_req_o   <= 1'b1;
    end else if (take_ar) begin
      host_addr_o  <= araddr_i;
      we_q         <= 1'b0;
      host_req_o   <= 1'b1;
    end else if ((st_q == A_IDLE) || (st_q == A_REQ)) begin
      host_req_o   <= 1'b0;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rsp
    if (!rst_ni) begin
      rdata_o  <= 32'd0;
      rvalid_o <= 1'b0;
    end else begin
      rvalid_o <= ev_rsp;
      if (ev_rsp) rdata_o <= host_rdata_i;
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;
  logic unused_ready;
  assign unused_ready = host_ready_i;

endmodule

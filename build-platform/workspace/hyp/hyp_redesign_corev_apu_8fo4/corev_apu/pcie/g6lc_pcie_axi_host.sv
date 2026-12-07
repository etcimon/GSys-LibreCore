// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe AXI host-bridge leaf for the root-complex role: the SoC-facing seam.
// Translates a simplified AXI-style request channel (address/write-data/
// byte-count at leaf granularity) into host requests toward the RC leaf,
// and returns read data on the response channel. The full AXI burst/
// protection/cache-attribute surface is the integration wrapper's
// composition; this leaf carries the single-beat semantics that the
// pci-host-ecam-generic driver path exercises for config and MEM cycles.

module g6lc_pcie_axi_host (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    // simplified single-beat request channel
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

    // toward the RC host interface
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

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q <= A_IDLE;
      we_q <= 1'b0;
      host_req_o <= 1'b0;
      host_addr_o <= 32'd0;
      host_wdata_o <= 32'd0;
      rdata_o <= 32'd0;
      rvalid_o <= 1'b0;
    end else begin
      rvalid_o <= 1'b0;
      case (st_q)
        A_IDLE: begin
          host_req_o <= 1'b0;
          if (awvalid_i && wvalid_i) begin
            host_addr_o <= awaddr_i;
            host_wdata_o <= wdata_i;
            we_q <= 1'b1;
            host_req_o <= 1'b1;
            st_q <= A_REQ;
          end else if (arvalid_i) begin
            host_addr_o <= araddr_i;
            we_q <= 1'b0;
            host_req_o <= 1'b1;
            st_q <= A_REQ;
          end
        end
        A_REQ: begin
          host_req_o <= 1'b0;
          if (we_q) st_q <= A_IDLE;   // posted: done once accepted
          else st_q <= A_WAIT;
        end
        A_WAIT: begin
          if (host_rvalid_i) begin
            rdata_o <= host_rdata_i;
            rvalid_o <= 1'b1;
            st_q <= A_IDLE;
          end
        end
        default: st_q <= A_IDLE;
      endcase
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

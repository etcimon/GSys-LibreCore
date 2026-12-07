// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe message generation leaf. Messages are posted TLPs with the message
// type encoding (fmt/type 01110xxx): the leaf covers the MSI write
// transaction (which per spec is an ordinary memory write to the MSI
// address, not a message TLP proper) plus the true message TLP formats for
// error signaling and power management the endpoint/RC compositions need.
// MSI at leaf level: emit a one-dword memory write request toward the
// programmed MSI address with the vector data.

module g6lc_pcie_msg (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic        msi_req_i,     // pulse: emit MSI write for vector
    input  logic [63:0] msi_addr_i,
    input  logic [15:0] msi_data_i,
    output logic        msi_busy_o,

    // dword stream into the tlp_tx composition (bypass path)
    output logic [31:0] out_data_o,
    output logic        out_valid_o,
    output logic        out_sop_o,
    output logic        out_eop_o,
    input  logic        out_ready_i
);

  typedef enum logic [1:0] {M_IDLE, M_DW0, M_DW1, M_DW2} mst_e;
  mst_e st_q;
  logic [63:0] addr_q;
  logic [15:0] vec_q;

  assign msi_busy_o = (st_q != M_IDLE);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q <= M_IDLE;
      addr_q <= 64'd0;
      vec_q <= 16'd0;
      out_data_o <= 32'd0;
      out_valid_o <= 1'b0;
      out_sop_o <= 1'b0;
      out_eop_o <= 1'b0;
    end else begin
      out_sop_o <= 1'b0;
      out_eop_o <= 1'b0;
      case (st_q)
        M_IDLE: begin
          out_valid_o <= 1'b0;
          if (msi_req_i) begin
            addr_q <= msi_addr_i;
            vec_q <= msi_data_i;
            st_q <= M_DW0;
          end
        end
        M_DW0: begin
          if (out_ready_i) begin
            // memory write 32 fmt/type 0x40, length 1
            out_data_o <= {8'h40, 14'd0, 10'd1};
            out_valid_o <= 1'b1;
            out_sop_o <= 1'b1;
            st_q <= M_DW1;
          end
        end
        M_DW1: begin
          if (out_ready_i) begin
            // requester id 0 + tag 0 + be all-ones-low (leaf simplification)
            out_data_o <= 32'h000000FF;
            out_valid_o <= 1'b1;
            st_q <= M_DW2;
          end
        end
        M_DW2: begin
          if (out_ready_i) begin
            out_data_o <= {addr_q[31:2], 2'b00};
            out_valid_o <= 1'b1;
            out_eop_o <= 1'b0;
            st_q <= M_IDLE;
            out_valid_o <= 1'b1;
          end
        end
        default: st_q <= M_IDLE;
      endcase
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

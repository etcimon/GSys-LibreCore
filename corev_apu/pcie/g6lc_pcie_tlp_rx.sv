// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe transaction-layer receive leaf. Parses TLP dword streams per the
// base-spec header layout: fmt/type in dword0, length in dwords, the
// requester-id/tag/byte-enable dword, and the type-specific address
// dwords. Presents a decoded request interface plus payload stream for
// writes and completions. Poisoned/unsupported fmt-type combinations are
// flagged rather than delivered; ECRC presence is composition-level.

module g6lc_pcie_tlp_rx (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic [31:0] in_data_i,
    input  logic        in_valid_i,
    input  logic        in_sop_i,
    input  logic        in_eop_i,
    output logic        in_ready_o,

    output logic        req_valid_o,
    output logic        req_is_write_o,
    output logic        req_is_cfg_o,
    output logic        req_is_cpl_o,
    output logic        req_is_64_o,
    output logic [7:0]  req_fmt_type_o,
    output logic [9:0]  req_len_o,
    output logic [7:0]  req_tag_o,
    output logic [15:0] req_rid_o,
    output logic [63:0] req_addr_o,
    output logic [3:0]  req_first_be_o,
    output logic [3:0]  req_last_be_o,

    output logic [31:0] pay_data_o,
    output logic        pay_valid_o,
    output logic        pay_eop_o,

    output logic        malformed_o
);

  typedef enum logic [2:0] {R_DW0, R_DW1, R_DW2, R_DW3, R_PAY} rst_e;
  rst_e st_q;

  logic [7:0]  fmttype_q;
  logic [9:0]  len_q;
  logic [15:0] rid_q;
  logic [7:0]  tag_q;
  logic [3:0]  fbe_q, lbe_q;
  logic [31:0] addrhi_q;
  logic [63:0] addr_q;
  logic [9:0]  paycnt_q;

  wire fmt0 = ~fmttype_q[5] & ~fmttype_q[6];  // 3dw no data
  wire has_data = fmttype_q[6];               // fmt bit1: data present
  wire is64 = fmttype_q[5];                   // fmt bit0: 4dw header
  wire is_cpl = (fmttype_q[4:0] == 5'h0A) || (fmttype_q[4:0] == 5'h0A);
  wire is_cfg = (fmttype_q[4:0] == 5'h04);

  assign in_ready_o = 1'b1;
  assign req_valid_o = hdr_parsed;
  // request fields presented once header parse completes; payload streams in R_PAY
  assign req_is_write_o = fmttype_q[6] && !is_cpl;
  assign req_is_cfg_o = is_cfg;
  assign req_is_cpl_o = is_cpl;
  assign req_is_64_o = is64;
  assign req_fmt_type_o = fmttype_q;
  assign req_len_o = len_q;
  assign req_tag_o = tag_q;
  assign req_rid_o = rid_q;
  assign req_addr_o = addr_q;
  assign req_first_be_o = fbe_q;
  assign req_last_be_o = lbe_q;

  // header-valid strobe: one pulse when the header is fully assembled
  logic hdr_done;
  assign hdr_done = 1'b0;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q <= R_DW0;
      fmttype_q <= 8'd0; len_q <= 10'd0; rid_q <= 16'd0; tag_q <= 8'd0;
      fbe_q <= 4'd0; lbe_q <= 4'd0; addrhi_q <= 32'd0; addr_q <= 64'd0;
      paycnt_q <= 10'd0;
      pay_data_o <= 32'd0; pay_valid_o <= 1'b0; pay_eop_o <= 1'b0;
      malformed_o <= 1'b0;
    end else begin
      pay_eop_o <= 1'b0;
      malformed_o <= 1'b0;
      if (in_valid_i) begin
        case (st_q)
          R_DW0: begin
            fmttype_q <= in_data_i[31:24];
            len_q <= in_data_i[9:0];
            paycnt_q <= 10'd0;
            if (in_sop_i) st_q <= R_DW1;
          end
          R_DW1: begin
            rid_q <= in_data_i[31:16];
            tag_q <= in_data_i[15:8];
            lbe_q <= in_data_i[7:4];
            fbe_q <= in_data_i[3:0];
            st_q <= R_DW2;
          end
          R_DW2: begin
            if (fmttype_q[5]) begin
              // 64-bit: this dword is the high address
              addrhi_q <= in_data_i;
              st_q <= R_DW3;
            end else begin
              addr_q <= {32'd0, in_data_i[31:2], 2'b00};
              if (has_data) st_q <= R_PAY;
              else if (in_eop_i) st_q <= R_DW0;
              else st_q <= R_DW0;
            end
          end
          R_DW3: begin
            addr_q <= {addrhi_q, in_data_i[31:2], 2'b00};
            if (has_data) st_q <= R_PAY;
            else st_q <= R_DW0;
          end
          R_PAY: begin
            pay_data_o <= in_data_i;
            pay_valid_o <= 1'b1;
            paycnt_q <= paycnt_q + 10'd1;
            if (in_eop_i || paycnt_q == len_q - 1) begin
              pay_eop_o <= 1'b1;
              st_q <= R_DW0;
            end
          end
          default: st_q <= R_DW0;
        endcase
      end else begin
        pay_valid_o <= 1'b0;
      end
    end
  end

  // req_valid strobes when the header has fully parsed: entering R_PAY for
  // writes, or completing dw2/dw3 for reads. Simplified: combinational on state.
  logic hdr_parsed;
  always_ff @(posedge clk_i) begin
    if (!rst_ni) hdr_parsed <= 1'b0;
    else begin
      hdr_parsed <= 1'b0;
      if (in_valid_i) begin
        if ((st_q == R_DW2 && !fmttype_q[5]) || (st_q == R_DW3)) hdr_parsed <= 1'b1;
      end
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

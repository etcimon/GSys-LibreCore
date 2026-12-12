// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe transaction-layer receive leaf (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Precomputes len_m1_q at R_DW0 (eliminating len_q-1 subtractor on R_PAY),
// restores async active-low reset on hdr_parsed, and isolates 4 always_ff
// domains (H-PT1 / A134).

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
  logic [9:0]  len_m1_q;
  logic [15:0] rid_q;
  logic [7:0]  tag_q;
  logic [3:0]  fbe_q, lbe_q;
  logic [31:0] addrhi_q;
  logic [63:0] addr_q;
  logic [9:0]  paycnt_q;
  logic        hdr_parsed;

  wire has_data = fmttype_q[6];
  wire is64     = fmttype_q[5];
  wire is_cpl   = (fmttype_q[4:0] == 5'h0A);
  wire is_cfg   = (fmttype_q[4:0] == 5'h04);

  assign in_ready_o     = 1'b1;
  assign req_valid_o    = hdr_parsed;
  assign req_is_write_o = has_data && !is_cpl;
  assign req_is_cfg_o   = is_cfg;
  assign req_is_cpl_o   = is_cpl;
  assign req_is_64_o    = is64;
  assign req_fmt_type_o = fmttype_q;
  assign req_len_o      = len_q;
  assign req_tag_o      = tag_q;
  assign req_rid_o      = rid_q;
  assign req_addr_o     = addr_q;
  assign req_first_be_o = fbe_q;
  assign req_last_be_o  = lbe_q;
  assign malformed_o    = 1'b0;

  wire ev_dw0   = in_valid_i && (st_q == R_DW0);
  wire ev_dw1   = in_valid_i && (st_q == R_DW1);
  wire ev_dw2   = in_valid_i && (st_q == R_DW2);
  wire ev_dw3   = in_valid_i && (st_q == R_DW3);
  wire ev_pay   = in_valid_i && (st_q == R_PAY);
  wire pay_last = in_eop_i || (paycnt_q == len_m1_q);

  // Domain 1: FSM state & hdr_parsed strobe
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni) begin
      st_q       <= R_DW0;
      hdr_parsed <= 1'b0;
    end else begin
      hdr_parsed <= (ev_dw2 && !is64) || ev_dw3;
      if (in_valid_i) begin
        unique case (st_q)
          R_DW0: if (in_sop_i) st_q <= R_DW1;
          R_DW1: st_q <= R_DW2;
          R_DW2: st_q <= is64 ? R_DW3 : (has_data ? R_PAY : R_DW0);
          R_DW3: st_q <= has_data ? R_PAY : R_DW0;
          R_PAY: if (pay_last) st_q <= R_DW0;
          default: st_q <= R_DW0;
        endcase
      end
    end
  end

  // Domain 2: Header fields
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_hdr
    if (!rst_ni) begin
      fmttype_q <= 8'd0;
      len_q     <= 10'd0;
      len_m1_q  <= 10'd0;
      rid_q     <= 16'd0;
      tag_q     <= 8'd0;
      fbe_q     <= 4'd0;
      lbe_q     <= 4'd0;
      addrhi_q  <= 32'd0;
      addr_q    <= 64'd0;
    end else begin
      if (ev_dw0) begin
        fmttype_q <= in_data_i[31:24];
        len_q     <= in_data_i[9:0];
        len_m1_q  <= in_data_i[9:0] - 10'd1;
      end
      if (ev_dw1) begin
        rid_q <= in_data_i[31:16];
        tag_q <= in_data_i[15:8];
        lbe_q <= in_data_i[7:4];
        fbe_q <= in_data_i[3:0];
      end
      if (ev_dw2) begin
        if (is64) addrhi_q <= in_data_i;
        else      addr_q   <= {32'd0, in_data_i[31:2], 2'b00};
      end
      if (ev_dw3) begin
        addr_q <= {addrhi_q, in_data_i[31:2], 2'b00};
      end
    end
  end

  // Domain 3: Payload stream & counter
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_pay
    if (!rst_ni) begin
      paycnt_q    <= 10'd0;
      pay_data_o  <= 32'd0;
      pay_valid_o <= 1'b0;
      pay_eop_o   <= 1'b0;
    end else begin
      pay_eop_o <= ev_pay && pay_last;
      if (ev_dw0) begin
        paycnt_q <= 10'd0;
      end else if (ev_pay) begin
        pay_data_o  <= in_data_i;
        pay_valid_o <= 1'b1;
        paycnt_q    <= paycnt_q + 10'd1;
      end else if (!in_valid_i) begin
        pay_valid_o <= 1'b0;
      end
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

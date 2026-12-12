// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe data-link-layer receive leaf (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Adds A134 shadow exp_seq_m1_q (eliminating 12b subtractor on NAK path) and
// isolates 4 independent always_ff domains (H-PT1 / A134).

module g6lc_pcie_dll_rx (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic        link_rst_i,

    input  logic [31:0] in_data_i,
    input  logic        in_valid_i,
    input  logic        in_sop_i,
    input  logic        in_eop_i,
    input  logic        in_is_seq_i,
    input  logic        in_crcerr_i,

    output logic [31:0] tlp_data_o,
    output logic        tlp_valid_o,
    output logic        tlp_sop_o,
    output logic        tlp_eop_o,

    output logic        ack_o,
    output logic        nak_o,
    output logic [11:0] ack_seq_o,
    output logic [11:0] next_exp_o
);

  typedef enum logic [1:0] {R_SEQ, R_BODY} rst_e;
  rst_e        st_q;
  logic [11:0] exp_seq_q;
  logic [11:0] exp_seq_m1_q;
  logic [11:0] cur_seq_q;
  logic        seq_bad_q;

  assign next_exp_o = exp_seq_q;

  wire ev_seq  = !link_rst_i && in_valid_i && in_is_seq_i;
  wire ev_body = !link_rst_i && in_valid_i && !in_is_seq_i && !in_eop_i;
  wire ev_end  = !link_rst_i && in_valid_i && !in_is_seq_i && in_eop_i;
  wire end_bad = ev_end && (in_crcerr_i || seq_bad_q);
  wire end_ok  = ev_end && !in_crcerr_i && !seq_bad_q;

  // Domain 1: FSM state
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni)         st_q <= R_SEQ;
    else if (link_rst_i) st_q <= R_SEQ;
    else if (ev_seq)     st_q <= R_BODY;
    else if (ev_end)     st_q <= R_SEQ;
  end

  // Domain 2: Sequence tracking & A134 exp_seq_m1_q shadow
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_seq
    if (!rst_ni) begin
      exp_seq_q    <= 12'd0;
      exp_seq_m1_q <= 12'hFFF;
      cur_seq_q    <= 12'd0;
      seq_bad_q    <= 1'b0;
    end else if (link_rst_i) begin
      exp_seq_q    <= 12'd0;
      exp_seq_m1_q <= 12'hFFF;
    end else begin
      if (ev_seq) begin
        cur_seq_q <= in_data_i[11:0];
        seq_bad_q <= (in_data_i[11:0] != exp_seq_q);
      end
      if (end_ok) begin
        exp_seq_m1_q <= exp_seq_q;
        exp_seq_q    <= exp_seq_q + 12'd1;
      end
    end
  end

  // Domain 3: TLP output stream
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_tlp
    if (!rst_ni) begin
      tlp_data_o  <= 32'd0;
      tlp_valid_o <= 1'b0;
      tlp_sop_o   <= 1'b0;
      tlp_eop_o   <= 1'b0;
    end else if (link_rst_i) begin
      tlp_valid_o <= 1'b0;
      tlp_sop_o   <= 1'b0;
      tlp_eop_o   <= 1'b0;
    end else begin
      tlp_sop_o <= ev_seq;
      tlp_eop_o <= end_ok;
      if (ev_body) begin
        tlp_data_o  <= in_data_i;
        tlp_valid_o <= !seq_bad_q;
      end else if (!in_valid_i) begin
        tlp_valid_o <= 1'b0;
      end
    end
  end

  // Domain 4: ACK/NAK outputs (0-adder using exp_seq_m1_q)
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ack
    if (!rst_ni) begin
      ack_o     <= 1'b0;
      nak_o     <= 1'b0;
      ack_seq_o <= 12'd0;
    end else begin
      ack_o <= end_ok;
      nak_o <= end_bad;
      if (end_bad)     ack_seq_o <= exp_seq_m1_q;
      else if (end_ok) ack_seq_o <= cur_seq_q;
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i ^ in_sop_i;

endmodule

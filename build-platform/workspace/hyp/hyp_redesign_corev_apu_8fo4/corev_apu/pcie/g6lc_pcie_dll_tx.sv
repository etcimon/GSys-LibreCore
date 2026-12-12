// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe data-link-layer transmit leaf (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Isolates FSM, sequence counter, XOR LCRC accumulator, and output stream into
// 4 independent always_ff domains (H-PT1).

module g6lc_pcie_dll_tx (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic        link_up_i,
    input  logic        link_rst_i,

    input  logic [31:0] tlp_data_i,
    input  logic        tlp_valid_i,
    input  logic        tlp_sop_i,
    input  logic        tlp_eop_i,
    output logic        tlp_ready_o,

    output logic [31:0] out_data_o,
    output logic        out_valid_o,
    output logic        out_sop_o,
    output logic        out_eop_o,
    output logic        out_is_seq_o,
    input  logic        out_ready_i,

    output logic [11:0] rb_seq_o,
    output logic        rb_store_o,
    output logic [11:0] next_seq_o
);

  typedef enum logic [1:0] {T_IDLE, T_SEQ, T_BODY, T_LCRC} tst_e;
  tst_e        st_q;
  logic [11:0] seq_q;
  logic [31:0] crc_acc;

  assign next_seq_o  = seq_q;
  assign tlp_ready_o = (st_q == T_BODY) && out_ready_i;

  wire [31:0] seq_dword = {20'd0, seq_q};

  wire ev_start = !link_rst_i && (st_q == T_IDLE) && tlp_valid_i && tlp_sop_i && link_up_i;
  wire ev_seq   = !link_rst_i && (st_q == T_SEQ)  && out_ready_i;
  wire ev_body  = !link_rst_i && (st_q == T_BODY) && tlp_valid_i && out_ready_i;
  wire ev_lcrc  = !link_rst_i && (st_q == T_LCRC) && out_ready_i;

  // Domain 1: FSM state
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni)         st_q <= T_IDLE;
    else if (link_rst_i) st_q <= T_IDLE;
    else begin
      unique case (st_q)
        T_IDLE: if (ev_start)            st_q <= T_SEQ;
        T_SEQ:  if (out_ready_i)         st_q <= T_BODY;
        T_BODY: if (ev_body && tlp_eop_i) st_q <= T_LCRC;
        T_LCRC: if (out_ready_i)         st_q <= T_IDLE;
        default: st_q <= T_IDLE;
      endcase
    end
  end

  // Domain 2: Sequence counter & replay store pulse
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_seq
    if (!rst_ni) begin
      seq_q      <= 12'd0;
      rb_seq_o   <= 12'd0;
      rb_store_o <= 1'b0;
    end else if (link_rst_i) begin
      seq_q      <= 12'd0;
      rb_store_o <= 1'b0;
    end else begin
      rb_store_o <= ev_lcrc;
      if (ev_lcrc) begin
        rb_seq_o <= seq_q;
        seq_q    <= seq_q + 12'd1;
      end
    end
  end

  // Domain 3: LCRC accumulator
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_crc
    if (!rst_ni)       crc_acc <= 32'd0;
    else if (ev_start) crc_acc <= 32'hFFFFFFFF;
    else if (ev_seq)   crc_acc <= crc_acc ^ seq_dword;
    else if (ev_body)  crc_acc <= crc_acc ^ tlp_data_i;
  end

  // Domain 4: Framed output stream
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_out
    if (!rst_ni) begin
      out_data_o   <= 32'd0;
      out_valid_o  <= 1'b0;
      out_sop_o    <= 1'b0;
      out_eop_o    <= 1'b0;
      out_is_seq_o <= 1'b0;
    end else if (link_rst_i) begin
      out_valid_o  <= 1'b0;
      out_sop_o    <= 1'b0;
      out_eop_o    <= 1'b0;
      out_is_seq_o <= 1'b0;
    end else begin
      out_sop_o    <= ev_seq;
      out_is_seq_o <= ev_seq;
      out_eop_o    <= ev_lcrc;
      if (ev_seq) begin
        out_data_o  <= seq_dword;
        out_valid_o <= 1'b1;
      end else if (ev_body) begin
        out_data_o  <= tlp_data_i;
        out_valid_o <= 1'b1;
      end else if (ev_lcrc) begin
        out_data_o  <= crc_acc;
        out_valid_o <= 1'b1;
      end else if ((st_q == T_IDLE) || ((st_q == T_BODY) && !tlp_valid_i)) begin
        out_valid_o <= 1'b0;
      end
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

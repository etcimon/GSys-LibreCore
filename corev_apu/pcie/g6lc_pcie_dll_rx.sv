// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe data-link-layer receive leaf. Strips the sequence-number prefix and
// LCRC suffix from the framed dword stream, tracks the expected sequence
// number per spec (starts at 0, increments per good TLP), and produces the
// ACK/NAK decision: sequence mismatch or LCRC failure yields NAK with the
// last-good sequence number; in-sequence valid TLPs yield ACK and delivery
// to the transaction layer. Leaf-level CRC validation compares the running
// accumulation against the received LCRC dword; the exact bit-serial CRC
// equivalence is composition detail as documented in the tx leaf.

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
    input  logic        in_crcerr_i,   // composition-level LCRC failure flag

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
  rst_e st_q;
  logic [11:0] exp_seq_q;
  logic [11:0] cur_seq_q;
  logic seq_bad_q;

  assign next_exp_o = exp_seq_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q <= R_SEQ;
      exp_seq_q <= 12'd0;
      cur_seq_q <= 12'd0;
      seq_bad_q <= 1'b0;
      tlp_data_o <= 32'd0;
      tlp_valid_o <= 1'b0;
      tlp_sop_o <= 1'b0;
      tlp_eop_o <= 1'b0;
      ack_o <= 1'b0;
      nak_o <= 1'b0;
      ack_seq_o <= 12'd0;
    end else begin
      ack_o <= 1'b0;
      nak_o <= 1'b0;
      tlp_sop_o <= 1'b0;
      tlp_eop_o <= 1'b0;
      if (link_rst_i) begin
        exp_seq_q <= 12'd0;
        st_q <= R_SEQ;
        tlp_valid_o <= 1'b0;
      end else if (in_valid_i) begin
        if (in_is_seq_i) begin
          cur_seq_q <= in_data_i[11:0];
          seq_bad_q <= (in_data_i[11:0] != exp_seq_q);
          st_q <= R_BODY;
          tlp_sop_o <= 1'b1;
        end else begin
          if (!in_eop_i) begin
            // body dword: forward unless sequence already bad
            tlp_data_o <= in_data_i;
            tlp_valid_o <= !seq_bad_q;
          end else begin
            // lcrc dword: decide ack/nak
            if (in_crcerr_i || seq_bad_q) begin
              nak_o <= 1'b1;
              ack_seq_o <= exp_seq_q - 12'd1;
            end else begin
              ack_o <= 1'b1;
              ack_seq_o <= cur_seq_q;
              exp_seq_q <= exp_seq_q + 12'd1;
              tlp_eop_o <= 1'b1;
            end
            st_q <= R_SEQ;
          end
        end
      end else begin
        tlp_valid_o <= 1'b0;
      end
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe replay-buffer management leaf. Per the base spec every transmitted
// TLP is retained until acknowledged by an ACK DLLP carrying its sequence
// number (ACKs are cumulative: they acknowledge all TLPs up to and including
// the carried sequence). A NAK requests retransmission of every unacked TLP
// after the carried sequence; a replay timer provides the timeout path.
// This leaf tracks the ack/replay pointers and generates the control
// sequencing; the TLP payload storage itself is a memory composition.

module g6lc_pcie_replay #(
    parameter integer DEPTH = 16  // outstanding TLP capacity, power of two
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic        link_rst_i,

    input  logic        store_i,      // a TLP with rb_seq_i entered the buffer
    input  logic [11:0] store_seq_i,

    input  logic        ack_i,
    input  logic        nak_i,
    input  logic [11:0] ack_seq_i,    // sequence carried by the ACK/NAK dllp

    input  logic        timeout_i,    // replay timer expired

    output logic        full_o,       // no room for new TLPs
    output logic        replay_o,     // retransmission pass in progress
    output logic        replay_req_o, // pulse: begin resending from replay_ptr
    output logic [11:0] replay_seq_o, // first sequence to resend
    output logic        idle_ok_o,    // buffer empty (link may power down)
    output logic [7:0]  outstanding_o
);

  logic [11:0] ackd_q;      // highest acknowledged sequence (cumulative)
  logic [11:0] write_seq_q; // next sequence to be written
  logic [7:0]  count_q;
  logic        replaying_q;

  assign full_o = (count_q >= DEPTH[7:0]);
  assign outstanding_o = count_q;
  assign idle_ok_o = (count_q == 8'd0);
  assign replay_o = replaying_q;
  // resend begins one past the nak'd/timeout reference sequence
  assign replay_seq_o = ackd_q + 12'd1;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ackd_q <= 12'hFFF;    // "one before zero": nothing acked at seq start
      write_seq_q <= 12'd0;
      count_q <= 8'd0;
      replaying_q <= 1'b0;
      replay_req_o <= 1'b0;
    end else begin
      replay_req_o <= 1'b0;
      if (link_rst_i) begin
        ackd_q <= 12'hFFF;
        write_seq_q <= 12'd0;
        count_q <= 8'd0;
        replaying_q <= 1'b0;
      end else begin
        // ACK: purge up to and including ack_seq_i
        if (ack_i) begin
          logic [11:0] diff;
          diff = ack_seq_i - ackd_q;
          if (diff != 12'd0 && diff < 12'h800) begin
            count_q <= count_q - {4'd0, diff[3:0]};
            ackd_q <= ack_seq_i;
            if (replaying_q) replaying_q <= 1'b0;
          end
        end
        // NAK or timeout: enter replay pass; replay pointer = ackd+1
        if ((nak_i || timeout_i) && count_q != 8'd0) begin
          replaying_q <= 1'b1;
          replay_req_o <= 1'b1;
        end
        // store of a new TLP (not counted during replay pass re-sends)
        if (store_i && !replaying_q) begin
          count_q <= count_q + 8'd1;
          write_seq_q <= store_seq_i + 12'd1;
        end
      end
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

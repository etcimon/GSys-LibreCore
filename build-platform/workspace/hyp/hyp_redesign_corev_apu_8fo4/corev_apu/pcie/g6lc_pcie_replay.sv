// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe replay-buffer management leaf (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Hoists ack_diff / ack_valid outside always_ff and isolates 4 independent
// always_ff domains (H-PT1 / H-RL3).

module g6lc_pcie_replay #(
    parameter integer DEPTH = 16
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic        link_rst_i,

    input  logic        store_i,
    input  logic [11:0] store_seq_i,

    input  logic        ack_i,
    input  logic        nak_i,
    input  logic [11:0] ack_seq_i,

    input  logic        timeout_i,

    output logic        full_o,
    output logic        replay_o,
    output logic        replay_req_o,
    output logic [11:0] replay_seq_o,
    output logic        idle_ok_o,
    output logic [7:0]  outstanding_o
);

  logic [11:0] ackd_q;
  logic [11:0] write_seq_q;
  logic [7:0]  count_q;
  logic        replaying_q;

  assign full_o        = (count_q >= DEPTH[7:0]);
  assign outstanding_o = count_q;
  assign idle_ok_o     = (count_q == 8'd0);
  assign replay_o      = replaying_q;
  assign replay_seq_o  = ackd_q + 12'd1;

  wire [11:0] ack_diff  = ack_seq_i - ackd_q;
  wire        ack_valid = !link_rst_i && ack_i && (|ack_diff) && !ack_diff[11];
  wire        nak_fire  = !link_rst_i && (nak_i || timeout_i) && (|count_q);
  wire        store_ok  = !link_rst_i && store_i && !replaying_q;

  // Domain 1: Cumulative ack sequence
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ackd
    if (!rst_ni)        ackd_q <= 12'hFFF;
    else if (link_rst_i) ackd_q <= 12'hFFF;
    else if (ack_valid)  ackd_q <= ack_seq_i;
  end

  // Domain 2: Write sequence tracker
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_wseq
    if (!rst_ni)         write_seq_q <= 12'd0;
    else if (link_rst_i) write_seq_q <= 12'd0;
    else if (store_ok)   write_seq_q <= store_seq_i + 12'd1;
  end

  // Domain 3: Outstanding count (exact priority: store_ok overrides ack_valid as in original)
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_count
    if (!rst_ni)         count_q <= 8'd0;
    else if (link_rst_i) count_q <= 8'd0;
    else if (store_ok)   count_q <= count_q + 8'd1;
    else if (ack_valid)  count_q <= count_q - {4'd0, ack_diff[3:0]};
  end

  // Domain 4: Replay state & request pulse
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_replay
    if (!rst_ni) begin
      replaying_q  <= 1'b0;
      replay_req_o <= 1'b0;
    end else if (link_rst_i) begin
      replaying_q  <= 1'b0;
      replay_req_o <= 1'b0;
    end else begin
      replay_req_o <= nak_fire;
      if (nak_fire)       replaying_q <= 1'b1;
      else if (ack_valid) replaying_q <= 1'b0;
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

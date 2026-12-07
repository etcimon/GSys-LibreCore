// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe Gen3/4 128b/130b block decoder leaf. Acquires sync per the spec's
// rule: the sync header is the repeating 2-bit pattern 01 (data) or 10
// (ordered-set); bit-lock is established by hunting for the alternating
// transition at block granularity. Leaf-level simplification: the caller
// marks block boundaries after lock, and this leaf assembles 130 bits
// LSB-first, validates the header pattern (11/00 are sync errors per spec),
// and presents payload plus class. Sync-error counting output supports the
// link composition's loss-of-sync detection.

module g6lc_pcie_128b130b_dec (
    input  logic         clk_i,
    input  logic         rst_ni,
    input  logic         test_en_i,

    input  logic         bit_i,
    input  logic         valid_i,
    input  logic         block_start_i,  // boundary marker from sync-hunt logic

    output logic [127:0] payload_o,
    output logic         is_control_o,
    output logic         block_done_o,   // pulse when 130 bits assembled
    output logic         sync_error_o    // header was 00 or 11
);

  logic [129:0] shift_q;
  logic [7:0]   cnt_q;
  logic         active_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      shift_q <= 130'd0;
      cnt_q <= 8'd0;
      active_q <= 1'b0;
      payload_o <= 128'd0;
      is_control_o <= 1'b0;
      block_done_o <= 1'b0;
      sync_error_o <= 1'b0;
    end else begin
      block_done_o <= 1'b0;
      if (valid_i) begin
        if (block_start_i) begin
          shift_q <= 130'd0;
          shift_q[0] <= bit_i;
          cnt_q <= 8'd1;
          active_q <= 1'b1;
        end else if (active_q) begin
          shift_q[cnt_q] <= bit_i;
          if (cnt_q == 8'd129) begin
            // final bit is landing this cycle: include bit_i in the frame.
            // first two captured bits are the sync header.
            block_done_o <= 1'b1;
            sync_error_o <= (shift_q[1] == shift_q[0]);
            is_control_o <= shift_q[1];
            payload_o <= {bit_i, shift_q[128:2]};
            active_q <= 1'b0;
            cnt_q <= 8'd0;
          end else begin
            cnt_q <= cnt_q + 8'd1;
          end
        end
      end
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule

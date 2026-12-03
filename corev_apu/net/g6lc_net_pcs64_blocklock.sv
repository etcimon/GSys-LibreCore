// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Clause-49-style 64B/66B block-lock monitor for a block-aligned receive
// stream. Lock is acquired after 64 consecutive legal synchronization
// headers (01 or 10) and lost when 16 invalid headers occur in a sliding
// 64-header window. The aligned leaf cannot itself skip serial bit
// positions; slip_o is exposed as the realignment request for the future
// gearbox/bit-alignment layer.

module g6lc_net_pcs64_blocklock (
  input  logic       clk_i,
  input  logic       rst_ni,
  input  logic [1:0] hdr_i,
  input  logic       test_en_i,
  output logic       block_lock_o,
  output logic       slip_o,
  output logic [6:0] invalid_window_count_o
);

  localparam int WindowHeaders = 64;
  localparam int LockValidHeaders = 64;
  localparam int UnlockInvalidHeaders = 16;

  logic hdr_valid;
  logic [WindowHeaders-1:0] valid_window_q;
  logic [6:0] header_count_q;
  logic [6:0] valid_count_q;
  logic [6:0] invalid_count_q;
  logic oldest_invalid;
  logic enter_invalid;
  logic [6:0] invalid_count_v;

  assign hdr_valid = (hdr_i == 2'b01) || (hdr_i == 2'b10);
  assign enter_invalid = !hdr_valid;
  assign oldest_invalid = (header_count_q == 7'(WindowHeaders)) && !valid_window_q[WindowHeaders-1];

  always_comb begin
    invalid_count_v = invalid_count_q;
    if (enter_invalid && !oldest_invalid) begin
      invalid_count_v = invalid_count_q + 7'd1;
    end else if (!enter_invalid && oldest_invalid) begin
      invalid_count_v = invalid_count_q - 7'd1;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      valid_window_q <= '0;
      header_count_q <= '0;
      valid_count_q <= '0;
      invalid_count_q <= '0;
      block_lock_o <= 1'b0;
      slip_o <= 1'b0;
    end else if (test_en_i) begin
      valid_window_q <= {valid_window_q[WindowHeaders-2:0], hdr_valid};
      if (header_count_q != 7'(WindowHeaders)) begin
        header_count_q <= header_count_q + 7'd1;
      end
      invalid_count_q <= invalid_count_v;
      slip_o <= 1'b0;

      if (!block_lock_o) begin
        if (hdr_valid) begin
          if (valid_count_q == 7'(LockValidHeaders-1)) begin
            block_lock_o <= 1'b1;
            valid_count_q <= 7'(LockValidHeaders);
          end else begin
            valid_count_q <= valid_count_q + 7'd1;
          end
        end else begin
          valid_count_q <= '0;
          if (invalid_count_q == 7'(UnlockInvalidHeaders-1)) begin
            slip_o <= 1'b1;
            valid_window_q <= '0;
            header_count_q <= '0;
            invalid_count_q <= '0;
          end
        end
      end else begin
        valid_count_q <= 7'(LockValidHeaders);
        if (invalid_count_v >= 7'(UnlockInvalidHeaders)) begin
          block_lock_o <= 1'b0;
          valid_count_q <= '0;
          slip_o <= 1'b1;
          valid_window_q <= '0;
          header_count_q <= '0;
          invalid_count_q <= '0;
        end
      end
    end else begin
      slip_o <= 1'b0;
    end
  end

  assign invalid_window_count_o = invalid_count_q;

endmodule

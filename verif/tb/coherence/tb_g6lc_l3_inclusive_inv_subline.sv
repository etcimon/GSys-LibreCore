// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Isolated Verilator --assert test verifying g6lc_l3_inclusive_inv walks all
// VICTIM_LINE_BYTES / LINE_BYTES L1 sub-lines (64B L2/L3 victim -> 4x 16B L1
// lines) across all cores before asserting drain_done_o, while preserving
// single-line identity when VICTIM_LINE_BYTES == LINE_BYTES (i_cmo_bcast).

module tb_g6lc_l3_inclusive_inv_subline;
  import g6lc_coherence_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #5 clk = ~clk;

  logic ev_v, ev_rdy, busy, ddone;
  logic [63:0] ev_a;
  coh_inval_t [1:0] inv;
  logic [1:0] inv_rdy;

  g6lc_l3_inclusive_inv #(
      .InclusiveEn      (1'b1),
      .NR_CORES         (2),
      .LINE_BYTES       (16),
      .VICTIM_LINE_BYTES(64),
      .AXI_ADDR_WIDTH   (64)
  ) dut (
      .clk_i        (clk),
      .rst_ni       (rst_n),
      .evict_valid_i(ev_v),
      .evict_addr_i (ev_a),
      .inv_ready_i  (inv_rdy),
      .inv_o        (inv),
      .inv_busy_o   (busy),
      .evict_ready_o(ev_rdy),
      .drain_done_o (ddone)
  );

  logic [3:0] c0_seen, c1_seen;
  int cyc, dones;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ev_v    <= 1'b0;
      ev_a    <= 64'h8040_2000;
      c0_seen <= 4'b0;
      c1_seen <= 4'b0;
      inv_rdy <= 2'b01;
      cyc     <= 0;
      dones   <= 0;
    end else begin
      cyc        <= cyc + 1;
      inv_rdy[0] <= (cyc % 3) != 0;
      inv_rdy[1] <= (cyc % 2) == 0;
      if (cyc == 2) ev_v <= 1'b1;
      else if (ev_v && ev_rdy) ev_v <= 1'b0;
      if (ddone) dones <= dones + 1;
      if (inv[0].valid && inv_rdy[0]) begin
        assert (inv[0].line_addr[55:2] == 54'(64'h8040_2000 >> 6))
          else $fatal(1, "C0 bad victim block %h", inv[0].line_addr);
        c0_seen[inv[0].line_addr[1:0]] <= 1'b1;
      end
      if (inv[1].valid && inv_rdy[1]) begin
        assert (inv[1].line_addr[55:2] == 54'(64'h8040_2000 >> 6))
          else $fatal(1, "C1 bad victim block %h", inv[1].line_addr);
        c1_seen[inv[1].line_addr[1:0]] <= 1'b1;
      end
    end
  end

  initial begin
    repeat (3) @(posedge clk);
    rst_n = 1'b1;
    repeat (60) @(posedge clk);
    assert (dones == 1)
      else $fatal(1, "BAD DONE COUNT %0d", dones);
    assert (c0_seen == 4'b1111 && c1_seen == 4'b1111)
      else $fatal(1, "INCLUSION VIOLATION: c0=%b c1=%b", c0_seen, c1_seen);
    $display("PASS tb_g6lc_l3_inclusive_inv_subline dones=%0d c0=%b c1=%b", dones, c0_seen, c1_seen);
    $finish;
  end
endmodule

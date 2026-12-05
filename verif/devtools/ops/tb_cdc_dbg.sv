// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps

module tb_g6lc_net_inval_cdc;
  always_ff @(posedge dst_clk) $display("%0t DST busy=%b valid=%b rdy=%b reqsync=%b reqprev=%b reqedge=%b ack=%b", $time, dut.dst_busy_q, dst_valid, dst_ready, dut.dst_req_sync_q, dut.dst_req_prev_q, dut.dst_req_edge, dut.dst_ack_tog_q);
  always_ff @(posedge src_clk) if (src_valid && src_ready) $display("%0t SRC_ACCEPT addr=%h", $time, src_addr);
  logic src_clk = 1'b0;
  logic dst_clk = 1'b0;
  logic src_rst_n = 1'b0;
  logic dst_rst_n = 1'b0;
  logic src_valid = 1'b0;
  logic [63:0] src_addr = '0;
  logic src_ready, src_done;
  logic dst_valid, dst_ready;
  logic [63:0] dst_addr;

  always #5 src_clk = ~src_clk;
  always #7 dst_clk = ~dst_clk;

  g6lc_net_inval_cdc dut (
    .src_clk_i(src_clk), .src_rst_ni(src_rst_n),
    .src_valid_i(src_valid), .src_addr_i(src_addr),
    .src_ready_o(src_ready), .src_done_o(src_done),
    .dst_clk_i(dst_clk), .dst_rst_ni(dst_rst_n),
    .dst_valid_o(dst_valid), .dst_addr_o(dst_addr),
    .dst_ready_i(dst_ready)
  );

  int unsigned accepts = 0;
  int unsigned dones = 0;
  logic [63:0] accepted_addr [0:1];

  always_ff @(posedge dst_clk) begin
    if (dst_valid && dst_ready) begin
      accepted_addr[accepts] <= dst_addr;
      accepts <= accepts + 1;
    end
  end

  always_ff @(posedge src_clk) begin
    if (src_done) dones <= dones + 1;
  end

  task automatic do_inval(input logic [63:0] addr);
    begin
      @(posedge src_clk);
      src_addr <= addr;
      src_valid <= 1'b1;
      while (!src_ready) @(posedge src_clk);
      @(posedge src_clk);
      src_valid <= 1'b0;
    end
  endtask

  initial begin
    dst_ready = 1'b0;
    repeat (4) @(posedge src_clk);
    repeat (2) @(posedge dst_clk);
    src_rst_n = 1'b1;
    dst_rst_n = 1'b1;

    fork
      begin
        repeat (3) @(posedge dst_clk);
        dst_ready = 1'b1;
      end
      begin
        do_inval(64'h0000_0000_8000_1040);
      end
    join

    repeat (80) @(posedge src_clk);
    if (accepts != 1 || dones != 1) begin
      $display("FAIL first inval accepts=%0d dones=%0d", accepts, dones);
      $finish(1);
    end
    if (accepted_addr[0] != 64'h0000_0000_8000_1040) begin
      $display("FAIL first inval addr %h", accepted_addr[0]);
      $finish(1);
    end

    dst_ready = 1'b0;
    repeat (4) @(posedge dst_clk);
    fork
      begin
        repeat (5) @(posedge dst_clk);
        dst_ready = 1'b1;
      end
      begin
        do_inval(64'h0000_0000_8000_2080);
      end
    join

    repeat (90) @(posedge src_clk);
    if (accepts != 2 || dones != 2) begin
      $display("FAIL second inval accepts=%0d dones=%0d", accepts, dones);
      $finish(1);
    end
    if (accepted_addr[1] != 64'h0000_0000_8000_2080) begin
      $display("FAIL second inval addr %h", accepted_addr[1]);
      $finish(1);
    end

    $display("PASS tb_g6lc_net_inval_cdc");
    $finish(0);
  end
endmodule

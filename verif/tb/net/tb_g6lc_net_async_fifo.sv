// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps

module tb_g6lc_net_async_fifo;
  logic src_clk = 1'b0;
  logic dst_clk = 1'b0;
  logic src_rst_n = 1'b0;
  logic dst_rst_n = 1'b0;
  logic [7:0] src_data = '0;
  logic src_valid = 1'b0;
  logic src_ready;
  logic [7:0] dst_data;
  logic dst_valid;
  logic dst_ready = 1'b0;
  logic [4:0] level;

  always #5 src_clk = ~src_clk;
  always #7 dst_clk = ~dst_clk;

  g6lc_net_async_fifo #(.Width(8), .LogDepth(4), .SyncStages(2)) dut (
    .src_clk_i(src_clk), .src_rst_ni(src_rst_n),
    .src_data_i(src_data), .src_valid_i(src_valid), .src_ready_o(src_ready),
    .dst_clk_i(dst_clk), .dst_rst_ni(dst_rst_n),
    .dst_data_o(dst_data), .dst_valid_o(dst_valid),
    .dst_ready_i(dst_ready), .dst_level_o(level), .src_level_o()
  );

  localparam integer N = 220;
  integer write_i = 0;
  integer read_i = 0;
  integer errors = 0;

  always_ff @(posedge dst_clk) begin
    if (dst_valid && dst_ready) begin
      if (dst_data != read_i[7:0]) begin
        $display("FAIL fifo order read=%0d data=%h expected=%h", read_i, dst_data, read_i[7:0]);
        errors <= errors + 1;
      end
      read_i <= read_i + 1;
    end
  end

  task automatic write_byte(input logic [7:0] value);
    begin
      @(negedge src_clk);
      src_data = value;
      src_valid = 1'b1;
      @(posedge src_clk);
      while (!src_ready) @(posedge src_clk);
      @(negedge src_clk);
      src_valid = 1'b0;
      if (($urandom & 3) == 0) @(negedge src_clk);
    end
  endtask

  initial begin
    repeat (4) @(posedge src_clk);
    repeat (2) @(posedge dst_clk);
    src_rst_n = 1'b1;
    dst_rst_n = 1'b1;

    fork
      begin
        for (write_i = 0; write_i < N; write_i++) write_byte(write_i[7:0]);
      end
      begin
        forever begin
          @(negedge dst_clk);
          dst_ready = (($urandom & 7) != 0);
        end
      end
    join_any

    wait (read_i == N);
    repeat (8) @(posedge dst_clk);
    if (errors != 0) begin
      $display("FAIL tb_g6lc_net_async_fifo errors=%0d", errors);
      $finish(1);
    end
    $display("PASS tb_g6lc_net_async_fifo");
    $finish(0);
  end

  initial begin
    #200000;
    $display("FAIL tb_g6lc_net_async_fifo timeout read=%0d", read_i);
    $finish(1);
  end
endmodule

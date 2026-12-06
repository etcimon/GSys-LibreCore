// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Isolated regression test for g6lc_net_port_mem_arb (OutPipeEn=1) read/write
// response-routing invariance: a write arriving while an older read is in
// flight must not enter the output pipe and set wr_count_q!=0 ahead of the
// read response (which previously misrouted the read response as write_rsp).

`timescale 1ns/1ps
module tb_g6lc_net_port_mem_arb_rw_pipe;
  logic clk = 1'b0, rst_n = 1'b0;
  always #5 clk = ~clk;

  logic [1:0]   req_v = '0, req_rdy, req_w = '0, rsp_v;
  logic [127:0] addr = '0, wdata = '0, rsp_data;
  logic [5:0]   len = '0;
  logic [15:0]  wstrb = '0;

  logic        arb_v, arb_rdy, arb_w, arb_rsp_v;
  logic [63:0] arb_a, arb_wd, arb_rd;
  logic [2:0]  arb_l;
  logic [7:0]  arb_ws;

  g6lc_net_port_mem_arb #(
      .NumPorts (2),
      .OutPipeEn(1'b1)
  ) dut (
      .clk_i          (clk),
      .rst_ni         (rst_n),
      .req_valid_i    (req_v),
      .req_ready_o    (req_rdy),
      .req_write_i    (req_w),
      .addr_i         (addr),
      .len_i          (len),
      .wdata_i        (wdata),
      .wstrb_i        (wstrb),
      .rsp_valid_o    (rsp_v),
      .rsp_data_o     (rsp_data),
      .mem_req_valid_o(arb_v),
      .mem_req_ready_i(arb_rdy),
      .mem_req_write_o(arb_w),
      .mem_addr_o     (arb_a),
      .mem_len_o      (arb_l),
      .mem_wdata_o    (arb_wd),
      .mem_wstrb_o    (arb_ws),
      .mem_rsp_valid_i(arb_rsp_v),
      .mem_rdata_i    (arb_rd)
  );

  // Downstream DMA barrier model (mirrors g6lc_net_dma64 + g6lc_net_dma_axi).
  int rd_lat = 0, wr_lat = 0;
  assign arb_rdy = arb_w ? (rd_lat == 0 && wr_lat == 0) : (wr_lat == 0 && rd_lat == 0);
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rd_lat    <= 0;
      wr_lat    <= 0;
      arb_rsp_v <= 1'b0;
      arb_rd    <= 64'h0;
    end else begin
      arb_rsp_v <= 1'b0;
      if (arb_v && arb_rdy) begin
        if (arb_w) wr_lat <= 4;
        else       rd_lat <= 3;
      end
      if (rd_lat > 1) rd_lat <= rd_lat - 1;
      else if (rd_lat == 1) begin
        rd_lat    <= 0;
        arb_rsp_v <= 1'b1;
        arb_rd    <= 64'hCAFE_BABE_1234_5678;
      end
      if (wr_lat > 1) wr_lat <= wr_lat - 1;
      else if (wr_lat == 1) begin
        wr_lat    <= 0;
        arb_rsp_v <= 1'b1;
        arb_rd    <= 64'h0;
      end
    end
  end

  int p0_rsps = 0, p1_rsps = 0;
  logic [63:0] p1_data = 64'h0;
  always @(posedge clk) if (rst_n) begin
    if (rsp_v[0]) begin
      p0_rsps++;
      if (p1_rsps == 0) begin
        $display("MISROUTE BUG: Port 0 got premature write_rsp while Port 1 read was in flight!");
        $fatal(1, "PORT0_PREMATURE_WRITE_RSP");
      end
    end
    if (rsp_v[1]) begin
      p1_rsps++;
      p1_data = rsp_data[127:64];
    end
  end

  initial begin
    repeat (3) @(posedge clk);
    rst_n = 1'b1;
    // Cycle 0: Port 1 issues a READ
    @(negedge clk);
    req_v = 2'b10; req_w = 2'b00; addr[127:64] = 64'h8000_0100;
    @(posedge clk);
    // Cycle 1: Port 0 issues a WRITE while Port 1's READ is in flight
    @(negedge clk);
    req_v = 2'b01; req_w = 2'b01; addr[63:0] = 64'h8000_0200;
    wdata[63:0] = 64'h1122_3344_5566_7788; wstrb[7:0] = 8'hFF;
    for (int i = 0; i < 40; i++) begin
      @(posedge clk);
      if (req_v[0] && req_rdy[0]) begin
        @(negedge clk);
        req_v[0] = 1'b0;
      end
    end
    if (p0_rsps != 1 || p1_rsps != 1 || p1_data !== 64'hCAFE_BABE_1234_5678) begin
      $display("FAIL p0_rsps=%0d p1_rsps=%0d p1_data=%h", p0_rsps, p1_rsps, p1_data);
      $fatal(1, "RW_PIPE_MISMATCH");
    end
    $display("PASS tb_g6lc_net_port_mem_arb_rw_pipe p0_rsps=%0d p1_rsps=%0d p1_data=%h",
             p0_rsps, p1_rsps, p1_data);
    $finish;
  end
endmodule

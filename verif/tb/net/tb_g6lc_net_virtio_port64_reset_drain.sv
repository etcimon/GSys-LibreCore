// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Isolated regression test for g6lc_net_virtio_port64 reset-while-inflight:
// when a device/queue reset occurs while a DMA read is still in flight
// downstream and the queue is immediately re-enabled, the orphaned pre-reset
// response must be drained rather than delivered to the newly enabled queue.

`timescale 1ns/1ps
module tb_g6lc_net_virtio_port64_reset_drain;
  logic clk = 1'b0, rst_n = 1'b0;
  always #5 clk = ~clk;

  logic        req = 1'b0, we = 1'b0, rvalid, error, irq;
  logic [15:0] addr = 16'h0;
  logic [31:0] wdata = 32'h0, rdata;
  logic [3:0]  wstrb = 4'hf;

  logic        mrv, mrr = 1'b1, mrw, msrv = 1'b0;
  logic [63:0] ma, mwd, mrd = 64'h0;
  logic [2:0]  ml;
  logic [7:0]  mws;

  logic        txv, txsof, txeof, rxr, rx_ue, tx_ue;
  logic [63:0] txd;
  logic [3:0]  txl;

  g6lc_net_virtio_port64 dut (
      .clk_i(clk), .rst_ni(rst_n), .testmode_i(1'b0), .link_up_i(1'b1),
      .req_i(req), .we_i(we), .addr_i(addr), .wdata_i(wdata), .wstrb_i(wstrb),
      .rdata_o(rdata), .rvalid_o(rvalid), .error_o(error), .irq_o(irq),
      .rx_used_event_o(rx_ue), .tx_used_event_o(tx_ue),
      .mem_req_valid_o(mrv), .mem_req_ready_i(mrr), .mem_req_write_o(mrw),
      .mem_addr_o(ma), .mem_len_o(ml), .mem_wdata_o(mwd), .mem_wstrb_o(mws),
      .mem_rsp_valid_i(msrv), .mem_rdata_i(mrd),
      .eth_tx_valid_o(txv), .eth_tx_ready_i(1'b1), .eth_tx_data_o(txd),
      .eth_tx_len_o(txl), .eth_tx_sof_o(txsof), .eth_tx_eof_o(txeof),
      .eth_rx_valid_i(1'b0), .eth_rx_ready_o(rxr), .eth_rx_data_i(64'h0),
      .eth_rx_len_i(4'h0), .eth_rx_sof_i(1'b0), .eth_rx_eof_i(1'b0)
  );

  // Pipelined 12-cycle latency memory model so an in-flight read survives across
  // a fast VREG_STATUS=0 reset -> re-enable sequence!
  parameter int LAT = 37;
  logic        pipe_v [LAT];
  logic [63:0] pipe_d [LAT];
  int req_cnt = 0;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < LAT; i++) begin pipe_v[i] <= 1'b0; pipe_d[i] <= 64'h0; end
      msrv <= 1'b0; mrd <= 64'h0; req_cnt <= 0;
    end else begin
      msrv <= pipe_v[LAT-1];
      mrd  <= pipe_d[LAT-1];
      for (int i = LAT-1; i > 0; i--) begin
        pipe_v[i] <= pipe_v[i-1];
        pipe_d[i] <= pipe_d[i-1];
      end
      pipe_v[0] <= mrv && mrr;
      if (mrv && mrr) begin
        req_cnt <= req_cnt + 1;
        // Pre-reset old avail ring at 0x1100 returns avail_idx=1 and OOB desc=0xBEEF!
        // Post-reset new avail ring at 0x2100 has avail_idx=0 (empty -> no TX fault!).
        if (ma >= 64'h1100 && ma < 64'h1200)
          pipe_d[0] <= (ma == 64'h1102) ? 64'h0000_0000_0000_0001 : 64'h0000_0000_0000_BEEF;
        else
          pipe_d[0] <= 64'h0;
      end else begin
        pipe_d[0] <= 64'h0;
      end
    end
  end

  task automatic mmio_wr(input logic [15:0] a, input logic [31:0] d);
    @(negedge clk);
    req = 1'b1; we = 1'b1; addr = a; wdata = d; wstrb = 4'hf;
    @(posedge clk);
    @(negedge clk);
    req = 1'b0; we = 1'b0;
  endtask

  task automatic bringup_txq(input logic [31:0] base);
    mmio_wr(16'h070, 32'h0);   // STATUS = 0 (reset)
    mmio_wr(16'h070, 32'h1);   // ACK
    mmio_wr(16'h070, 32'h3);   // DRIVER
    mmio_wr(16'h024, 32'h0);   // DRIVER_FEAT_SEL = 0
    mmio_wr(16'h020, 32'h0);   // DRIVER_FEATURES[31:0] = 0
    mmio_wr(16'h024, 32'h1);   // DRIVER_FEAT_SEL = 1
    mmio_wr(16'h020, 32'h1);   // DRIVER_FEATURES[32] = VIRTIO_F_VERSION_1
    mmio_wr(16'h070, 32'hb);   // FEATURES_OK
    mmio_wr(16'h030, 32'h1);   // QUEUE_SEL = 1 (TX)
    mmio_wr(16'h038, 32'h8);   // QUEUE_NUM = 8
    mmio_wr(16'h080, base);            // DESC_LO
    mmio_wr(16'h090, base + 32'h100);  // AVAIL_LO
    mmio_wr(16'h0a0, base + 32'h200);  // USED_LO
    mmio_wr(16'h044, 32'h1);   // QUEUE_READY = 1
    mmio_wr(16'h070, 32'hf);   // DRIVER_OK
    mmio_wr(16'h050, 32'h1);   // QUEUE_NOTIFY = 1
  endtask

  initial begin
    repeat (3) @(posedge clk);
    rst_n = 1'b1;

    // 1) Bring up TXQ on old ring 0x1000 and wait until 2 DMA reads enter 18-cyc pipe
    bringup_txq(32'h1000);
    for (int w = 0; w < 50 && req_cnt < 2; w++) @(posedge clk);
    if (req_cnt < 1) $fatal(1, "NO_INITIAL_DMA_REQ");

    // 2) Immediately reset & re-enable TXQ on clean empty ring 0x2000 while old reads are in flight!
    bringup_txq(32'h2000);

    repeat (60) @(posedge clk);
    if (dut.tx_fault) begin
      $display("ORPHAN LEAK BUG: pre-reset DMA response leaked into re-enabled TXQ and triggered tx_fault!");
      $fatal(1, "ORPHAN_DMA_RESPONSE_LEAK");
    end
    $display("PASS tb_g6lc_net_virtio_port64_reset_drain req_cnt=%0d tx_fault=%0d", req_cnt, dut.tx_fault);
    $finish;
  end
endmodule

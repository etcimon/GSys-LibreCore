// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// PCIe milestone capstone: root complex <-> endpoint loopback over the
// simulation serial seam. RC issues a memory write into the endpoint BAR0
// window, then a memory read; the endpoint completion must return the
// written data, proving end-to-end TLP formatting, parsing, BAR targeting,
// and completion routing across the two roles.
module tb_g6lc_pcie_loopback;
  logic clk = 0; logic rst_n = 0; int errors = 0;
  always #5 clk = ~clk;

  // RC host side
  logic hreq = 0, hwe = 0;
  logic [31:0] haddr = 0, hwdata = 0;
  logic hrdy;
  logic [31:0] hrdata;
  logic hrvld;

  // serial seam: rc.tx -> ep.rx, ep.tx -> rc.rx
  logic [31:0] rc_txd; logic rc_txv, rc_txs, rc_txe;
  logic [31:0] ep_txd; logic ep_txv, ep_txs, ep_txe;

  g6lc_pcie_rc rc(.clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .host_req_i(hreq), .host_we_i(hwe), .host_cfg_i(1'b0), .host_addr_i(haddr), .host_wdata_i(hwdata),
    .host_ready_o(hrdy), .host_rdata_o(hrdata), .host_rvalid_o(hrvld),
    .tx_data_o(rc_txd), .tx_valid_o(rc_txv), .tx_sop_o(rc_txs), .tx_eop_o(rc_txe),
    .rx_data_i(ep_txd), .rx_valid_i(ep_txv), .rx_sop_i(ep_txs), .rx_eop_i(ep_txe));

  logic epready = 1;
  g6lc_pcie_ep #(.BAR0_BASE(32'h0000_0000), .MEM_WORDS(64)) ep(
    .clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .rx_data_i(rc_txd), .rx_valid_i(rc_txv), .rx_sop_i(rc_txs), .rx_eop_i(rc_txe),
    .tx_data_o(ep_txd), .tx_valid_o(ep_txv), .tx_sop_o(ep_txs), .tx_eop_o(ep_txe),
    .tx_ready_i(epready));

  logic rd_seen = 0;
  logic [31:0] rd_val = 0;
  // read-outstanding tracking: the host port now also acknowledges writes
  // (posted semantics, no data), so an unqualified hrvld capture would
  // mistake the write ack for the read completion. Only a response while a
  // read is outstanding carries read data.
  logic rd_pend = 0;
  always @(posedge clk) begin
    if (hreq && !hwe && hrdy) rd_pend <= 1'b1;
    if (hrvld && rd_pend) begin
      rd_pend <= 1'b0;
      rd_seen <= 1'b1;
      rd_val <= hrdata;
    end
  end

  task automatic host_write(input logic [31:0] a, input logic [31:0] d);
    begin
      while (!hrdy) @(negedge clk);
      @(negedge clk);
      haddr = a; hwdata = d; hwe = 1; hreq = 1;
      @(negedge clk);
      hreq = 0; hwe = 0;
      repeat (10) @(negedge clk);
    end
  endtask
  task automatic host_read(input logic [31:0] a);
    begin
      while (!hrdy) @(negedge clk);
      @(negedge clk);
      haddr = a; hwe = 0; hreq = 1;
      @(negedge clk);
      hreq = 0;
    end
  endtask

  initial begin
    repeat (4) @(negedge clk); rst_n = 1; repeat (2) @(negedge clk);

    // write 0xCAFEBABE into BAR0 word 2 (byte offset 8)
    host_write(32'h0000_0008, 32'hCAFE_BABE);

    // read it back
    host_read(32'h0000_0008);
    begin integer w; w = 0; while (!rd_seen && w < 100) begin @(negedge clk); w = w + 1; end end
    if (!rd_seen) begin
      $display("FAIL loopback: read completion never returned"); errors++;
    end else if (rd_val !== 32'hCAFE_BABE) begin
      $display("FAIL loopback: readback %h != CAFEBABE", rd_val); errors++;
    end

    // second location round-trip with different data
    rd_seen = 0;
    host_write(32'h0000_0010, 32'h1234_5678);
    host_read(32'h0000_0010);
    begin integer w; w = 0; while (!rd_seen && w < 100) begin @(negedge clk); w = w + 1; end end
    if (!rd_seen || rd_val !== 32'h1234_5678) begin
      $display("FAIL loopback: second roundtrip seen=%0d val=%h", rd_seen, rd_val); errors++;
    end

    if (errors == 0) $display("PASS tb_g6lc_pcie_loopback");
    else $fatal(1, "FAIL tb_g6lc_pcie_loopback errors=%0d", errors);
    $finish;
  end
endmodule

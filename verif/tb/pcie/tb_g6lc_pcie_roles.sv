// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// PCIe roles bench: axi_host bridge translating a read/write pair through
// the RC host interface, and msi_irq doorbell decode/clear.
module tb_g6lc_pcie_roles;
  logic clk = 0; logic rst_n = 0; int errors = 0;
  always #5 clk = ~clk;

  // axi host bridge + rc loopback into ep (reuse capstone wiring at small scale)
  logic awv = 0; logic [31:0] awa = 0, wd = 0; logic wv = 0;
  logic awrdy;
  logic arv = 0; logic [31:0] ara = 0; logic arrdy;
  logic [31:0] rdata; logic rvld;
  logic hreq, hwe; logic [31:0] haddr, hwdata;
  logic hrdy; logic [31:0] hrdata; logic hrvld_in;

  g6lc_pcie_axi_host ah(.clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .awvalid_i(awv), .awaddr_i(awa), .wdata_i(wd), .wvalid_i(wv), .awready_o(awrdy),
    .arvalid_i(arv), .araddr_i(ara), .arready_o(arrdy), .rdata_o(rdata), .rvalid_o(rvld),
    .host_req_o(hreq), .host_we_o(hwe), .host_addr_o(haddr), .host_wdata_o(hwdata),
    .host_ready_i(hrdy), .host_rdata_i(hrdata), .host_rvalid_i(hrvld_in));

  logic [31:0] rc_txd; logic rc_txv, rc_txs, rc_txe;
  logic [31:0] ep_txd; logic ep_txv, ep_txs, ep_txe;
  g6lc_pcie_rc rc(.clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .host_req_i(hreq), .host_we_i(hwe), .host_cfg_i(1'b0), .host_addr_i(haddr), .host_wdata_i(hwdata),
    .host_ready_o(hrdy), .host_rdata_o(hrdata), .host_rvalid_o(hrvld_in),
    .tx_data_o(rc_txd), .tx_valid_o(rc_txv), .tx_sop_o(rc_txs), .tx_eop_o(rc_txe),
    .rx_data_i(ep_txd), .rx_valid_i(ep_txv), .rx_sop_i(ep_txs), .rx_eop_i(ep_txe));
  g6lc_pcie_ep #(.BAR0_BASE(32'h0), .MEM_WORDS(64)) ep(
    .clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .rx_data_i(rc_txd), .rx_valid_i(rc_txv), .rx_sop_i(rc_txs), .rx_eop_i(rc_txe),
    .tx_data_o(ep_txd), .tx_valid_o(ep_txv), .tx_sop_o(ep_txs), .tx_eop_o(ep_txe),
    .tx_ready_i(1'b1));

  // msi gateway
  logic mwr = 0; logic [31:0] mwaddr = 0, mwdata = 0;
  logic [15:0] clr = 0, irq;
  g6lc_pcie_msi_irq #(.VECTORS(16)) msi(.clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .wr_valid_i(mwr), .wr_addr_i(mwaddr), .wr_data_i(mwdata), .clr_i(clr), .irq_o(irq));

  logic rvld_seen = 0; logic [31:0] rval_seen = 0;
  always @(posedge clk) if (rvld) begin rvld_seen <= 1'b1; rval_seen <= rdata; end

  initial begin
    repeat (4) @(negedge clk); rst_n = 1; repeat (2) @(negedge clk);

    // axi write through the full path into ep memory
    @(negedge clk);
    awa = 32'h20; wd = 32'hABCD_EF01; awv = 1; wv = 1;
    @(negedge clk);
    awv = 0; wv = 0;
    repeat (15) @(negedge clk);

    // axi read back
    @(negedge clk);
    ara = 32'h20; arv = 1;
    @(negedge clk);
    arv = 0;
    begin integer w; w = 0; while (!rvld_seen && w < 120) begin @(negedge clk); w = w + 1; end end
    if (!rvld_seen) begin $display("FAIL roles: axi read never returned"); errors++; end
    else if (rval_seen !== 32'hABCD_EF01) begin
      $display("FAIL roles: axi readback %h", rval_seen); errors++;
    end

    // msi doorbell hit vector 5
    @(negedge clk);
    mwr = 1; mwaddr = 32'h6000_8000; mwdata = 32'd5;
    @(negedge clk);
    mwr = 0;
    repeat (2) @(negedge clk);
    if (!irq[5]) begin $display("FAIL roles: msi vector5 not raised irq=%h", irq); errors++; end
    if (|irq[4:0]) begin $display("FAIL roles: wrong vectors raised %h", irq); errors++; end
    // clear
    clr = 16'h20;
    @(negedge clk);
    clr = 0;
    repeat (2) @(negedge clk);
    if (irq[5]) begin $display("FAIL roles: msi not cleared"); errors++; end

    if (errors == 0) $display("PASS tb_g6lc_pcie_roles");
    else $fatal(1, "FAIL tb_g6lc_pcie_roles errors=%0d", errors);
    $finish;
  end
endmodule

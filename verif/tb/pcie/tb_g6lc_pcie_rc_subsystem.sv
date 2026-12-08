// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// RC subsystem bench: window decode (ECAM / aperture / MSI), host-request
// translation through the rc leaf toward a looped-back endpoint, and MSI
// doorbell irq raising.
module tb_g6lc_pcie_rc_subsystem;
  logic clk = 0; logic rst_n = 0; int errors = 0;
  always #5 clk = ~clk;

  logic req = 0, we = 0;
  logic [27:0] addr = 0;
  logic [31:0] wd = 0, rd;
  logic rvld, err;
  logic [7:0] msi_irq;

  // serial seam loopback through the endpoint leaf
  logic [31:0] txd; logic txv, txs, txe;
  logic [31:0] rxd; logic rxv, rxs, rxe;
  logic [31:0] ep_txd; logic ep_txv, ep_txs, ep_txe;
  logic ep_txready = 1;

  g6lc_pcie_rc_subsystem #(.ECAM_BITS(20), .WIN_BITS(28), .MSI_VECTORS(8)) dut(
    .clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .req_i(req), .we_i(we), .addr_i(addr), .wdata_i(wd),
    .rdata_o(rd), .rvalid_o(rvld), .error_o(err),
    .msi_irq_o(msi_irq),
    .tx_data_o(txd), .tx_valid_o(txv), .tx_sop_o(txs), .tx_eop_o(txe),
    .rx_data_i(ep_txd), .rx_valid_i(ep_txv), .rx_sop_i(ep_txs), .rx_eop_i(ep_txe)
  );

  g6lc_pcie_ep #(.BAR0_BASE(32'h0), .MEM_WORDS(64)) ep (
    .clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .rx_data_i(txd), .rx_valid_i(txv), .rx_sop_i(txs), .rx_eop_i(txe),
    .tx_data_o(ep_txd), .tx_valid_o(ep_txv), .tx_sop_o(ep_txs),
    .tx_eop_o(ep_txe), .tx_ready_i(ep_txready)
  );

  task automatic wrreg(input logic [27:0] a, input logic [31:0] d);
    begin
      @(negedge clk); addr = a; wd = d; req = 1; we = 1;
      @(negedge clk); req = 0; we = 0;
      // writes must terminate with a response at the host port (posted
      // semantics: completion when the TLP is emitted). The bench originally
      // dropped write requests unchecked, which masked the missing write
      // completion that wedged the in-system axi window bridge.
      begin integer w; w = 0; while (!rvld && w < 300) begin @(negedge clk); w = w + 1; end end
      if (!rvld) begin
        $display("FAIL rcsub: write to %h never completed at host port", a); errors++;
      end
    end
  endtask
  task automatic rdreg(input logic [27:0] a, output logic [31:0] d);
    begin
      @(negedge clk); addr = a; req = 1; we = 0;
      @(negedge clk); req = 0;
      begin integer w; w = 0; while (!rvld && w < 300) begin @(negedge clk); w = w + 1; end end
      d = rd;
    end
  endtask

  localparam logic [27:0] ECAM_BASE = 28'h0;
  localparam logic [27:0] APER_BASE = 28'h010_0000;  // ECAM_TOP at 1MiB
  localparam logic [27:0] MSI_BASE  = 28'hFFF_F000;

  logic [31:0] rd32;
  initial begin
    repeat (4) @(negedge clk); rst_n = 1; repeat (2) @(negedge clk);

    // aperture write then read round trip through rc->ep composition
    wrreg(APER_BASE + 28'h40, 32'hCAFE_F00D);
    repeat (60) @(negedge clk);
    rdreg(APER_BASE + 28'h40, rd32);
    if (rd32 !== 32'hCAFE_F00D) begin
      $display("FAIL rcsub: aperture roundtrip got %h", rd32); errors++;
    end

    // ECAM write then readback: bus0/dev0/fn0/reg0x10 (dword 4, writable
    // config store) round-trips as a CfgWr0/CfgRd0 pair.
    wrreg(ECAM_BASE + 28'h40, 32'hAAAA_0000);
    repeat (60) @(negedge clk);
    rdreg(ECAM_BASE + 28'h40, rd32);
    if (rd32 !== 32'hAAAA_0000) begin
      $display("FAIL rcsub: ecam cfg roundtrip got %h", rd32); errors++;
    end
    // vendor/device id at dword0 is the leaf constant
    rdreg(ECAM_BASE + 28'h0, rd32);
    if (rd32 !== 32'h6016_1E57) begin
      $display("FAIL rcsub: cfg dword0 got %h", rd32); errors++;
    end

    // MSI doorbell: write vector 3 into the MSI window
    wrreg(MSI_BASE, 32'd3);
    repeat (4) @(negedge clk);
    if (!msi_irq[3]) begin $display("FAIL rcsub: msi vector 3 not raised"); errors++; end
    if (msi_irq[2] || msi_irq[4]) begin $display("FAIL rcsub: wrong vectors %b", msi_irq); errors++; end

    // MSI window read returns vector state
    rdreg(MSI_BASE, rd32);
    if (rd32[3] !== 1'b1) begin $display("FAIL rcsub: msi readback %h", rd32); errors++; end

    if (errors == 0) $display("PASS tb_g6lc_pcie_rc_subsystem");
    else $fatal(1, "FAIL tb_g6lc_pcie_rc_subsystem errors=%0d", errors);
    $finish;
  end
endmodule

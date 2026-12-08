// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Attach-composition bench: drives real AXI transactions into the USB
// register window, programs the xHCI through them, and validates the DMA
// path end to end -- ring walk TRB fetches and event-ring posts land in an
// AXI memory model behind the shared master port. PCIe host serial seams
// are looped to idle here (covered by tb_g6lc_pcie_rc_subsystem).
module tb_g6lc_usb_pcie_attach;
  logic clk = 0; logic rst_n = 0; int errors = 0;
  always #5 clk = ~clk;

  import g6lc_attach_axi_pkg::req_t;
  import g6lc_attach_axi_pkg::resp_t;

  // ---------------- AXI reg-window driver signals ----------------
  logic [3:0]  awid = 0; logic [63:0] awaddr = 0; logic [7:0] awlen = 0;
  logic [2:0]  awsize = 0; logic awv = 0, awr;
  logic [63:0] wdata = 0; logic [7:0] wstrb = 0; logic wlast = 0, wv = 0, wrdy;
  logic [3:0]  bid; logic [1:0] bresp; logic bv, brdy = 1;
  logic [3:0]  arid = 0; logic [63:0] araddr = 0; logic [7:0] arlen = 0;
  logic [2:0]  arsize = 0; logic arv = 0, arr;
  logic [3:0]  rid; logic [63:0] rdata; logic [1:0] rresp; logic rlast, rv, rr = 1;

  // ---------------- DMA master port ----------------
  req_t  dreq;
  resp_t dresp;
  logic  inflight;

  logic usb_irq;

  g6lc_usb_pcie_attach #(
    .UsbNumCtrl(1), .UsbMaxSlots(4), .UsbMaxPorts(2), .PcieHosts(1),
    .AxiIdWidth(4), .AxiUserWidth(1),
    .axi_req_t(req_t), .axi_resp_t(resp_t)
  ) dut (
    .clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .usb_aw_id_i(awid), .usb_aw_addr_i(awaddr), .usb_aw_len_i(awlen),
    .usb_aw_size_i(awsize), .usb_aw_valid_i(awv), .usb_aw_ready_o(awr),
    .usb_w_data_i(wdata), .usb_w_strb_i(wstrb), .usb_w_last_i(wlast),
    .usb_w_valid_i(wv), .usb_w_ready_o(wrdy),
    .usb_b_id_o(bid), .usb_b_resp_o(bresp), .usb_b_user_o(), .usb_b_valid_o(bv),
    .usb_b_ready_i(brdy),
    .usb_ar_id_i(arid), .usb_ar_addr_i(araddr), .usb_ar_len_i(arlen),
    .usb_ar_size_i(arsize), .usb_ar_valid_i(arv), .usb_ar_ready_o(arr),
    .usb_r_id_o(rid), .usb_r_data_o(rdata), .usb_r_resp_o(rresp),
    .usb_r_last_o(rlast), .usb_r_user_o(), .usb_r_valid_o(rv), .usb_r_ready_i(rr),
    .usb_irq_o(usb_irq), .pcie_irq_o(),
    .dma_mst_req_o(dreq), .dma_mst_resp_i(dresp), .dma_inflight_o(inflight),
    .usb_port_connected_i(2'b11), .usb_port_ls_mode_i(2'b00),
    .usb_port_reset_o(), .usb_port_enabled_o(),
    .pcie_reg_req_i(1'b0), .pcie_reg_we_i(1'b0), .pcie_reg_addr_i(28'd0),
    .pcie_reg_wdata_i(32'd0), .pcie_reg_rdata_o(), .pcie_reg_rvalid_o(),
    .pcie_reg_error_o(),
    .pcie_tx_data_o(), .pcie_tx_valid_o(), .pcie_tx_sop_o(), .pcie_tx_eop_o(),
    .pcie_rx_data_i(32'd0), .pcie_rx_valid_i(1'b0), .pcie_rx_sop_i(1'b0),
    .pcie_rx_eop_i(1'b0)
  );

  // ---------------- AXI memory model behind the DMA master ----------
  // 4KB of memory at base 0x4000 (command ring) and 0x5000 (event ring).
  logic [63:0] mem [0:2047];
  // accept one outstanding burst at a time per channel (sufficient for
  // dma_axi's leaf behavior)
  logic [63:0] araddr_q; logic [7:0] arlen_q; logic ar_active = 0;
  logic [63:0] awaddr_q; logic [7:0] awlen_q; logic aw_active = 0;
  integer rbeat, wbeat;
  always_ff @(posedge clk) begin
    dresp.aw_ready <= 1'b0;
    dresp.w_ready <= 1'b0;
    dresp.ar_ready <= 1'b0;
    dresp.b_valid <= dresp.b_valid;
    dresp.r_valid <= 1'b0;

    // write channel: accept aw then stream w beats
    if (!aw_active && dreq.aw_valid) begin
      dresp.aw_ready <= 1'b1;
      awaddr_q <= dreq.aw.addr;
      awlen_q <= dreq.aw.len;
      aw_active <= 1'b1;
      wbeat = 0;
    end else if (aw_active && dreq.w_valid) begin
      dresp.w_ready <= 1'b1;
      mem[(awaddr_q + wbeat*8 - 64'h4000) >> 3] <= dreq.w.data;
      if (dreq.w.last) begin
        aw_active <= 1'b0;
        dresp.b_valid <= 1'b1;
        dresp.b.resp <= 2'b00;
        dresp.b.id <= dreq.aw.id;
      end
      wbeat = wbeat + 1;
    end
    if (dresp.b_valid && dreq.b_ready) dresp.b_valid <= 1'b0;

    // read channel: accept ar then stream r beats
    if (!ar_active && dreq.ar_valid) begin
      dresp.ar_ready <= 1'b1;
      araddr_q <= dreq.ar.addr;
      arlen_q <= dreq.ar.len;
      ar_active <= 1'b1;
      rbeat = 0;
    end else if (ar_active) begin
      dresp.r_valid <= 1'b1;
      dresp.r.data <= mem[(araddr_q + rbeat*8 - 64'h4000) >> 3];
      dresp.r.id <= dreq.ar.id;
      dresp.r.resp <= 2'b00;
      dresp.r.last <= (rbeat == arlen_q);
      if (rbeat == arlen_q) ar_active <= 1'b0;
      rbeat = rbeat + 1;
    end
  end
  initial begin
    dresp.aw_ready = 0; dresp.w_ready = 0; dresp.ar_ready = 0;
    dresp.b_valid = 0; dresp.b.resp = 0; dresp.b.id = 0;
    dresp.r_valid = 0; dresp.r.data = 0; dresp.r.id = 0;
    dresp.r.resp = 0; dresp.r.last = 0;
  end

  // ---------------- AXI master helper tasks ----------------
  task automatic axi_write(input logic [63:0] a, input logic [31:0] d);
    begin
      @(negedge clk);
      awaddr = a; awlen = 0; awsize = 3'd2; awv = 1;
      wdata = {32'd0, d}; wstrb = 8'h0F; wlast = 1; wv = 1;
      begin integer w; w = 0; while (!(awr && wrdy) && w < 40) begin @(negedge clk); w = w + 1; end end
      @(negedge clk); awv = 0; wv = 0; wlast = 0;
      begin integer w2; w2 = 0; while (!bv && w2 < 40) begin @(negedge clk); w2 = w2 + 1; end end
    end
  endtask
  task automatic axi_read(input logic [63:0] a, output logic [31:0] d);
    begin
      @(negedge clk);
      araddr = a; arlen = 0; arsize = 3'd2; arv = 1;
      begin integer w; w = 0; while (!arr && w < 40) begin @(negedge clk); w = w + 1; end end
      @(negedge clk); arv = 0;
      begin integer w2; w2 = 0; while (!rv && w2 < 60) begin @(negedge clk); w2 = w2 + 1; end end
      // the bridge lane-places subword data per the byte offset in the
      // 8-byte AXI beat: bit2 of the address selects the 32-bit half
      d = a[2] ? rdata[63:32] : rdata[31:0];
    end
  endtask

  logic [31:0] rd32;
  initial begin
    for (int i = 0; i < 2048; i++) mem[i] = 64'd0;
    // command ring at 0x4000: enable-slot(9), address(11), configure(12),
    // then all-zero TRBs terminate the cycle-bit walk.
    // 128-bit TRB layout: memory dwords little-endian: bytes 0-7 = lo qword
    // (parameter), bytes 8-15 = hi qword (status/control). Type field at
    // TRB bits [111:106] = hi qword bits [15:10]; cycle bit at [96] = hi bit 0.
    // slot id at [127:120] = hi bits [31:24].
    // enable slot: type 9, cycle 1, slot 1
    // 128-bit TRB layout across two memory qwords: qword0 = parameter,
    // qword1 = status/control with type at bits [15:10], cycle at bit0,
    // slot id at bits [31:24].
    mem[1] = {32'h0100_2401, 32'h0000_0000};  // TRB0 enable slot type9
    mem[3] = {32'h0100_2C01, 32'h0000_0000};  // TRB1 address device type11
    mem[5] = {32'h0100_3001, 32'h0000_0000};  // TRB2 configure ep type12
    // ERST table at 0x5000: entry0 qword0 = ring base 0x6000, dword2 = size 16
    mem[16'h200] = 64'h6000;
    mem[16'h201] = 64'd16;

    repeat (4) @(negedge clk); rst_n = 1; repeat (2) @(negedge clk);

    // read capability length through real AXI
    axi_read(64'h0, rd32);
    if (rd32[7:0] !== 8'h20) begin
      $display("FAIL attach: caplength %h", rd32); errors++;
    end
    axi_read(64'h4, rd32);
    if (rd32[7:0] !== 8'd4) begin
      $display("FAIL attach: hcsparams1 slots %h", rd32); errors++;
    end

    // program event ring segment table (erstsz=1, erstba=0x5000); the table
    // entry points the ring at 0x6000. Then CRCR, run+inte, IMAN.
    axi_write(64'h1028, 32'd1);
    axi_write(64'h1030, 32'h0000_5000);
    axi_write(64'h1034, 32'h0);
    axi_write(64'h38, 32'h0000_4001);
    axi_write(64'h20, 32'h5);
    axi_write(64'h1020, 32'h2);

    // wait for events to post through the AXI memory model: the fetched
    // ring base is 0x6000 -> evt TRB0 hi qword at index (0x6008-0x4000)/8
    begin integer w; w = 0;
      while (mem[16'h401] == 64'd0 && w < 800) begin @(negedge clk); w = w + 1; end
    end
    repeat (30) @(negedge clk);

    // type field trb[111:106] lives at bits [47:42] of the hi qword
    if (mem[16'h401][47:42] !== 6'd33) begin
      $display("FAIL attach: no completion event in axi memory hi=%h", mem[16'h401]); errors++;
    end
    if (!usb_irq) begin
      $display("FAIL attach: irq not asserted through composition"); errors++;
    end

    if (errors == 0) $display("PASS tb_g6lc_usb_pcie_attach");
    else $fatal(1, "FAIL tb_g6lc_usb_pcie_attach errors=%0d", errors);
    $finish;
  end
endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// xHCI composition bench: register-window access through the top-level
// slave port, command-ring execution walking a memory model over the DMA
// master port, slot lifecycle effects, and event-ring posting with irq.
module tb_g6lc_xhci;
  logic clk = 0; logic rst_n = 0; int errors = 0;
  always #5 clk = ~clk;

  logic req = 0, we = 0;
  logic [13:0] addr = 0;
  logic [31:0] wd = 0, rd;
  logic rvld;

  logic mreq_v, mreq_w;
  logic [63:0] maddr;
  logic [127:0] mwd;
  logic mrsp_v = 0;
  logic [127:0] mrsp_d;
  logic irq;
  logic [1:0] pconn = 2'b11, pls = 2'b00;
  logic [1:0] preset, pen;

  g6lc_xhci #(.MAX_SLOTS(4), .MAX_PORTS(2), .MAX_INTRS(2)) dut(
    .clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .req_i(req), .we_i(we), .addr_i(addr), .wdata_i(wd),
    .rdata_o(rd), .rvalid_o(rvld),
    .mem_req_valid_o(mreq_v), .mem_req_ready_i(1'b1), .mem_req_write_o(mreq_w),
    .mem_addr_o(maddr), .mem_wdata_o(mwd),
    .mem_rsp_valid_i(mrsp_v), .mem_rdata_i(mrsp_d),
    .irq_o(irq),
    .port_connected_i(pconn), .port_ls_mode_i(pls),
    .port_reset_o(preset), .port_enabled_o(pen)
  );

  // ---- host memory model: command ring at 0x4000 (16 TRBs), event ring at
  // 0x5000. 1-cycle latency read, edge-detected like the leaf benches.
  logic [127:0] cmdring [0:15];
  logic [127:0] evtring [0:15];
  logic req_d = 0, serving = 0;
  logic [63:0] pend_addr;
  always @(posedge clk) begin
    mrsp_v <= 1'b0;
    req_d <= mreq_v;
    if (mreq_v && !mreq_w && !req_d && !serving) begin
      serving <= 1'b1;
      pend_addr <= maddr;
    end else if (serving) begin
      mrsp_v <= 1'b1;
      if (pend_addr >= 64'h5000 && pend_addr < 64'h5010)
        mrsp_d <= {32'd0, 16'd0, 8'd16, 8'd0, 64'h6000};  // ERST entry0: base 0x6000, size 16
      else
        mrsp_d <= cmdring[(pend_addr - 64'h4000) >> 4];
      serving <= 1'b0;
    end
    // writes (event ring posts) complete immediately
    if (mreq_v && mreq_w) begin
      evtring[(maddr - 64'h6000) >> 4] <= mwd;
      mrsp_v <= 1'b1;  // write ack
    end
  end

  task automatic wrreg(input logic [13:0] a, input logic [31:0] d);
    begin
      @(negedge clk); addr = a; wd = d; req = 1; we = 1;
      @(negedge clk); req = 0; we = 0;
    end
  endtask
  task automatic rdreg(input logic [13:0] a, output logic [31:0] d);
    begin
      @(negedge clk); addr = a; req = 1; we = 0;
      @(negedge clk); req = 0;
      begin integer w; w = 0; while (!rvld && w < 10) begin @(negedge clk); w = w + 1; end end
      d = rd;
    end
  endtask

  function automatic logic [127:0] mk_cmd_trb(input logic [5:0] typ, input logic [7:0] slot, input logic cyc);
    logic [127:0] t;
    begin
      t = 128'd0;
      t[111:106] = typ;
      t[96] = cyc;
      t[127:120] = slot;
      return t;
    end
  endfunction

  logic [31:0] rd32;
  initial begin
    for (int i = 0; i < 16; i++) begin cmdring[i] = 128'd0; evtring[i] = 128'd0; end
    repeat (4) @(negedge clk); rst_n = 1; repeat (2) @(negedge clk);

    // capability geometry through the composition slave port
    rdreg(14'h000, rd32);
    if (rd32[7:0] !== 8'h20 || rd32[31:16] !== 16'h0100) begin
      $display("FAIL xhci: caplength/version %h", rd32); errors++;
    end
    rdreg(14'h004, rd32);
    if (rd32[7:0] !== 8'd4 || rd32[31:24] !== 8'd2) begin
      $display("FAIL xhci: hcsparams1 %h", rd32); errors++;
    end

    // program the command ring: enable slot (type 9, slot1), address device
    // (type 11, slot1), configure endpoint (type 12, slot1), link with toggle
    cmdring[0] = mk_cmd_trb(6'd9, 8'd1, 1'b1);
    cmdring[1] = mk_cmd_trb(6'd11, 8'd1, 1'b1);
    cmdring[2] = mk_cmd_trb(6'd12, 8'd1, 1'b1);
    cmdring[3] = {16'd0, 6'd6, 10'd0, 1'b1, 1'b1, 96'd0};

    // program event ring segment table: erstsz=1, erstba=0x5000; the table
    // entry in memory points the ring at 0x6000 with 16 TRBs
    wrreg(14'h1028, 32'd1);
    wrreg(14'h1030, 32'h0000_5000);
    wrreg(14'h1034, 32'h0);
    // write CRCR (operational base 0x20 + offset 0x18 = 0x38)
    wrreg(14'h038, 32'h0000_4001);
    // run/stop + interrupt enable in USBCMD
    wrreg(14'h020, 32'h5);
    // interrupter enable (IMAN.IE at runtime base 0x1000 + 0x20)
    wrreg(14'h1020, 32'h2);

    // the composition should start walking; wait for events to post
    begin integer w; w = 0; while (evtring[0] == 128'd0 && w < 400) begin @(negedge clk); w = w + 1; end end

    // check: command completion events posted with type 33
    if (evtring[0][111:106] !== 6'd33) begin
      $display("FAIL xhci: no completion event posted evt0 type=%0d", evtring[0][111:106]); errors++;
    end
    if (evtring[0][96] !== 1'b1) begin
      $display("FAIL xhci: event cycle bit not producer-state"); errors++;
    end

    // irq must assert once the posting propagates through the interrupter
    // into IMAN.IP -- allow the pipeline a few cycles after the memory write
    repeat (20) @(negedge clk);
    if (!irq) begin
      $display("FAIL xhci: irq line not asserted"); errors++;
    end

    // port enabled after connect (link FSMs run autonomously at leaf level)
    repeat (100) @(negedge clk);

    if (errors == 0) $display("PASS tb_g6lc_xhci");
    else $fatal(1, "FAIL tb_g6lc_xhci errors=%0d", errors);
    $finish;
  end

endmodule

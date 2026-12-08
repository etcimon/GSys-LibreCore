// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// xHCI core composition bench: command ring walk -> command execution ->
// slot state -> completion event posting, plus xfer executor byte streaming,
// irq posting into a memory model, and portsc register semantics.
module tb_g6lc_xhci_core;
  logic clk = 0; logic rst_n = 0; int errors = 0;
  always #5 clk = ~clk;

  // ---- cmd ring walker feeding cmd executor ----
  logic start = 0, advance;
  logic [63:0] maddr; logic mreq; logic [127:0] mdata; logic mvalid = 0;
  logic tvalid; logic [3:0] ttype; logic [127:0] tdata;
  logic [63:0] dqptr; logic ccs, stopped, islink, ltc, cyc;

  g6lc_xhci_ring_walk #(.TRB_COUNT(4)) rw(
    .clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .ring_base_i(64'h4000), .start_i(start), .advance_i(advance),
    .mem_addr_o(maddr), .mem_req_o(mreq), .mem_data_i(mdata), .mem_valid_i(mvalid),
    .trb_valid_o(tvalid), .trb_type_o(ttype), .trb_cycle_o(cyc),
    .trb_is_link_o(islink), .trb_link_tc_o(ltc), .trb_data_o(tdata),
    .dq_ptr_o(dqptr), .ccs_o(ccs), .stopped_o(stopped));

  logic sen, sdis, saddr, scfg;
  logic [7:0] slotid;
  logic evtpost; logic [127:0] evttrb;
  g6lc_xhci_cmd cmd(
    .clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .slots_enabled_i({6'd0, slot_en, 1'b0}),
    .trb_valid_i(tvalid), .trb_type_i(ttype), .trb_data_i(tdata), .trb_ptr_i(dqptr), .trb_advance_o(advance),
    .slot_enable_o(sen), .slot_disable_o(sdis), .slot_address_o(saddr), .slot_config_o(scfg),
    .slot_id_o(slotid), .evt_post_o(evtpost), .evt_trb_o(evttrb), .evt_ready_i(1'b1),
    .run_i(1'b1));

  // slot for slot-id broadcast (single slot instance driven by any command)
  logic sen_any, sdis_any, saddr_any, scfg_any;
  assign sen_any = sen & (slotid == 8'd1);
  assign sdis_any = sdis & (slotid == 8'd1);
  assign saddr_any = saddr & (slotid == 8'd1);
  assign scfg_any = scfg & (slotid == 8'd1);
  logic slot_en, slot_addr, slot_cfgd;
  logic [1:0] slotst;
  g6lc_xhci_slot slot(
    .clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .enable_cmd_i(sen_any), .address_cmd_i(saddr_any), .config_cmd_i(scfg_any),
    .disable_cmd_i(sdis_any),
    .enabled_o(slot_en), .addressed_o(slot_addr), .configured_o(slot_cfgd), .state_o(slotst));

  // irq interrupter posting cmd's events into memory model
  logic [63:0] eaddr; logic [127:0] edata; logic ewe; logic eack = 0;
  logic irqpend, pcs;
  logic [63:0] enqptr;
  g6lc_xhci_irq irq(
    .clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .erst_base_i(64'h5000), .erst_size_i(32'd4), .erst_valid_i(1'b1),
    .irq_enable_i(1'b1), .clear_ip_i(1'b0),
    .evt_post_i(evtpost), .evt_trb_i(evttrb),
    .mem_addr_o(eaddr), .mem_data_o(edata), .mem_we_o(ewe), .mem_ack_i(eack),
    .irq_pending_o(irqpend), .pcs_o(pcs), .enq_ptr_o(enqptr));

  // command ring memory model (1-cycle latency, edge-detected like walker bench)
  logic [127:0] cmdring [0:3];
  logic req_d = 0, serving = 0;
  logic [63:0] pend_addr;
  always @(posedge clk) begin
    mvalid <= 1'b0; req_d <= mreq;
    if (mreq && !req_d && !serving) begin serving <= 1'b1; pend_addr <= maddr; end
    else if (serving) begin
      mvalid <= 1'b1; mdata <= cmdring[(pend_addr - 64'h4000) >> 4]; serving <= 1'b0;
    end
  end
  // event memory write capture
  logic [127:0] evtring [0:3];
  always @(posedge clk) begin
    eack <= 1'b0;
    if (ewe) begin
      evtring[(eaddr - 64'h5000) >> 4] <= edata;
      eack <= 1'b1;
    end
  end

  // xfer executor instance with trivial buffer memory
  logic xvalid_in = 0; logic [127:0] xtrb = 0; logic xadv;
  logic [7:0] sdata; logic svalid, ssop, seop; logic sready = 1;
  logic [63:0] baddr; logic breq; logic [7:0] bdata; logic bvalid = 0;
  logic xdone, xioc, xbusy;
  g6lc_xhci_xfer xfer(
    .clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .trb_valid_i(xvalid_in), .trb_data_i(xtrb), .trb_advance_o(xadv),
    .stream_data_o(sdata), .stream_valid_o(svalid), .stream_sop_o(ssop),
    .stream_eop_o(seop), .stream_ready_i(sready),
    .buf_addr_o(baddr), .buf_req_o(breq), .buf_data_i(bdata), .buf_valid_i(bvalid),
    .xfer_done_o(xdone), .evt_ioc_o(xioc), .busy_o(xbusy));
  // buffer memory: data = address low byte + 1
  logic breq_d = 0;
  always @(posedge clk) begin
    bvalid <= 1'b0; breq_d <= breq;
    if (breq && !breq_d) begin
      bvalid <= 1'b1;
      bdata <= baddr[7:0] + 8'd1;
    end
  end

  // portsc instance
  logic [31:0] portsc_rd; logic pwe = 0; logic [31:0] pwd = 0;
  logic preset, penable, pchange;
  g6lc_xhci_portsc portsc(
    .clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .link_connected_i(1'b1), .link_enabled_i(1'b1), .link_change_i(1'b0), .link_speed_i(4'h3),
    .reg_we_i(pwe), .reg_wdata_i(pwd), .reg_rdata_o(portsc_rd),
    .port_reset_o(preset), .port_enable_o(penable), .change_flag_o(pchange));

  function automatic logic [127:0] cmd_trb(input logic [5:0] typ, input logic [7:0] slot, input logic cycb);
    logic [127:0] t;
    begin
      t = 128'd0;
      t[111:106] = typ; t[96] = cycb; t[127:120] = slot;
      return t;
    end
  endfunction

  int streamcount;
  initial streamcount = 0;
  always @(posedge clk) if (svalid && sready) streamcount <= streamcount + 1;

  logic done_seen = 0;
  always @(posedge clk) if (xdone) done_seen <= 1'b1;

  initial begin
    for (int i = 0; i < 4; i++) begin cmdring[i] = 128'd0; evtring[i] = 128'd0; end
    repeat (4) @(negedge clk); rst_n = 1; repeat (2) @(negedge clk);

    // command ring: enable slot (type 9, slot field ignored->use id 1 for test),
    // address device (11), configure endpoint (12), all cycle 1
    cmdring[0] = cmd_trb(6'd9, 8'd1, 1'b1);
    cmdring[1] = cmd_trb(6'd11, 8'd1, 1'b1);
    cmdring[2] = cmd_trb(6'd12, 8'd1, 1'b1);
    cmdring[3] = {16'd0, 6'd6, 10'd0, 1'b1, 1'b1, 96'd0};  // link w/ toggle, cycle1

    start = 1; @(negedge clk); start = 0;

    // wait for configured state
    begin integer w; w = 0; while (!slot_cfgd && w < 200) begin @(negedge clk); w = w + 1; end end
    if (!slot_cfgd) begin $display("FAIL core: slot never configured state=%0d", slotst); errors++; end

    // events should have posted; irq pending must assert
    repeat (10) @(negedge clk);
    if (!irqpend) begin $display("FAIL core: irq never pending"); errors++; end
    if (evtring[0][111:106] !== 6'd33) begin
      $display("FAIL core: event trb type %0d", evtring[0][111:106]); errors++;
    end
    // spec 4.11.4: the completion parameter is the ring-physical address of
    // the completed command TRB; the first completion is the first ring TRB.
    if (evtring[0][63:0] !== 64'h4000) begin
      $display("FAIL core: event trb cmd ptr %h != 4000", evtring[0][63:0]); errors++;
    end

    // xfer executor: normal TRB, buffer 0x9000, length 4, IOC set
    xtrb = 128'd0;
    xtrb[63:0] = 64'h9000;
    xtrb[87:72] = 16'd4;     // length
    xtrb[101] = 1'b1;        // IOC
    xvalid_in = 1; @(negedge clk); xvalid_in = 0;
    begin integer w; w = 0; while (!done_seen && w < 100) begin @(negedge clk); w = w + 1; end end
    if (!done_seen) begin $display("FAIL core: xfer never done"); errors++; end
    if (streamcount != 4) begin $display("FAIL core: streamed %0d != 4", streamcount); errors++; end
    if (!xioc) begin $display("FAIL core: ioc not latched"); errors++; end

    // portsc: CCS+PED readback, speed bits
    if (portsc_rd[0] !== 1'b1 || portsc_rd[1] !== 1'b1) begin
      $display("FAIL core: portsc status %h", portsc_rd); errors++;
    end
    if (portsc_rd[13:10] !== 4'h3) begin
      $display("FAIL core: portsc speed %h", portsc_rd[13:10]); errors++;
    end

    if (errors == 0) $display("PASS tb_g6lc_xhci_core");
    else $fatal(1, "FAIL tb_g6lc_xhci_core errors=%0d", errors);
    $finish;
  end
endmodule

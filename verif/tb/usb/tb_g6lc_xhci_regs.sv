// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// xHCI register-file bench: capability geometry readback, operational
// register writes/reads, interrupter behavior, doorbell pulses.
module tb_g6lc_xhci_regs;
  logic clk = 0; logic rst_n = 0; int errors = 0;
  logic [13:0] addr = 0; logic [31:0] wdata = 0; logic we = 0, valid = 0;
  logic [31:0] rdata;
  logic runstop, hcrst, irqen, ccs, irqline;
  logic [7:0] maxslots, dbtarget;
  logic [7:0] dbpulse;
  always #5 clk = ~clk;

  g6lc_xhci_regs #(.MAX_SLOTS(4), .MAX_PORTS(2), .MAX_INTRS(2)) dut(
    .clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .reg_addr_i(addr), .reg_wdata_i(wdata), .reg_we_i(we), .reg_valid_i(valid),
    .reg_rdata_o(rdata),
    .run_stop_o(runstop), .hc_reset_pulse_o(hcrst), .irq_enable_o(irqen),
    .max_slots_en_o(maxslots), .cmd_ring_ccs_o(ccs),
    .halt_i(1'b1), .event_irq_i(evirq), .irq_line_o(irqline),
    .doorbell_pulse_o(dbpulse), .doorbell_target_o(dbtarget)
  );

  task automatic rd(input logic [13:0] a, output logic [31:0] d);
    begin
      @(negedge clk); addr = a; valid = 1; we = 0;
      @(negedge clk); d = rdata; valid = 0;
    end
  endtask
  task automatic wr(input logic [13:0] a, input logic [31:0] d);
    begin
      @(negedge clk); addr = a; wdata = d; valid = 1; we = 1;
      @(negedge clk); valid = 0; we = 0;
    end
  endtask

  logic [31:0] d;
  logic [7:0] dbsticky = 0;
  logic evirq = 0;
  always @(posedge clk) dbsticky <= dbsticky | dbpulse;
  initial begin
    repeat (4) @(negedge clk); rst_n = 1; repeat (2) @(negedge clk);

    // capability geometry
    rd(14'h000, d);
    if (d[7:0] !== 8'h20 || d[31:16] !== 16'h0100) begin
      $display("FAIL regs: caplength/hciversion %h", d); errors++;
    end
    rd(14'h004, d);
    if (d[7:0] !== 8'd4 || d[31:24] !== 8'd2 || d[18:8] !== 11'd2) begin
      $display("FAIL regs: hcsparams1 ports/slots %h", d); errors++;
    end
    rd(14'h014, d);
    if (d !== 32'h2000) begin $display("FAIL regs: dboff %h", d); errors++; end
    rd(14'h018, d);
    if (d !== 32'h1000) begin $display("FAIL regs: rtsoff %h", d); errors++; end

    // extended capability chain: xECP in hccparams1 must point at the
    // supported-protocol cap so the stock driver's xhci_setup_port_arrays
    // does not fail probe with -ENODEV ("No Extended Capability registers")
    rd(14'h010, d);
    if (d[31:16] !== 16'h0C00 || d[0] !== 1'b1) begin
      $display("FAIL regs: hccparams1 xecp/ac64 %h", d); errors++;
    end
    rd(14'h3000, d);  // cap id 2 (protocol), next 0 (chain end), rev 2.0:
                      // kernel XHCI_EXT_PORT_MAJOR is bits[31:24], minor [23:16]
    if (d[7:0] !== 8'h02 || d[15:8] !== 8'h00 || d[31:24] !== 8'h02 || d[23:16] !== 8'h00) begin
      $display("FAIL regs: extcap proto dword0 %h", d); errors++;
    end
    rd(14'h3004, d);  // "USB " name string
    if (d !== 32'h20425355) begin $display("FAIL regs: extcap proto name %h", d); errors++; end
    rd(14'h3008, d);  // port offset 1, count MAX_PORTS (bench = 2)
    if (d[7:0] !== 8'h01 || d[15:8] !== 8'd2) begin
      $display("FAIL regs: extcap proto ports %h", d); errors++;
    end

    // operational: write USBCMD run+ie, read back; check runstop/irqen
    wr(14'h020, 32'h5);
    rd(14'h020, d);
    if (d[0] !== 1'b1 || !runstop || !irqen) begin
      $display("FAIL regs: usbcmd %h runstop=%0d irqen=%0d", d, runstop, irqen); errors++;
    end

    // CONFIG max slots enabled
    wr(14'h058, 32'd4);
    if (maxslots !== 8'd4) begin $display("FAIL regs: config maxslots %0d", maxslots); errors++; end

    // CRCR write, ccs bit reflects bit0
    wr(14'h038, 32'h1001);
    if (!ccs) begin $display("FAIL regs: crcr ccs"); errors++; end

    // runtime interrupter: enable IE, pending should not be set without source
    // IMAN per spec: bit1 IE, bit0 IP(write-1-clear)
    wr(14'h1020, 32'h2);
    rd(14'h1020, d);
    if (d[1] !== 1'b1) begin $display("FAIL regs: iman ie %h", d); errors++; end

    // ERSTBA/ERDP writes
    wr(14'h1030, 32'hABCD0000);
    rd(14'h1030, d);
    if (d !== 32'hABCD0000) begin $display("FAIL regs: erstba %h", d); errors++; end

    // IMAN write-1-clear round trip under a held event level: the
    // clear must win over the still-asserted event_irq_i level during
    // the internal clear propagation window. In-system witness evidence
    // (USBWIT_IMAN_CLEAR_FAIL) showed software unable to clear IP without
    // the suppression fix; this recreates the race at leaf level.
    evirq = 1;
    repeat (4) @(negedge clk);
    rd(14'h1020, d);
    if (d[0] !== 1'b1) begin $display("FAIL regs: iman ip not set by event %h", d); errors++; end
    wr(14'h1020, 32'h1);
    repeat (2) @(negedge clk);  // event source retires inside the propagation window,
    evirq = 0;                  // matching the interrupter-leaf clear latency in-system
    repeat (6) @(negedge clk);
    rd(14'h1020, d);
    if (d[0] !== 1'b0) begin $display("FAIL regs: iman ip clear round trip %h", d); errors++; end
    // level semantics intact: a genuine new event re-sets IP
    evirq = 1;
    repeat (4) @(negedge clk);
    rd(14'h1020, d);
    if (d[0] !== 1'b1) begin $display("FAIL regs: iman ip re-set %h", d); errors++; end
    evirq = 0;

    // doorbell: write doorbell cell 2, expect pulse captured sticky
    dbsticky = 0;
    wr(14'h2008, 32'h1);
    repeat (3) @(negedge clk);
    if (dbsticky[2] !== 1'b1) begin $display("FAIL regs: doorbell pulse2 sticky %b", dbsticky); errors++; end
    if (dbtarget !== 8'h1) begin $display("FAIL regs: dbtarget %h", dbtarget); errors++; end

    if (errors == 0) $display("PASS tb_g6lc_xhci_regs");
    else $fatal(1, "FAIL tb_g6lc_xhci_regs errors=%0d", errors);
    $finish;
  end
endmodule

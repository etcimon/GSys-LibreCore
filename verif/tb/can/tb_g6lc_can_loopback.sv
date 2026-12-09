// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Loopback smoke bench: a single controller in self-test mode transmits
// standard and extended frames; its own receiver must parse them back
// bit-exact. Validates the full path: register core -> tx serializer ->
// bit timing -> rx parser -> acceptance filter -> rx FIFO -> readback.

module tb_g6lc_can_loopback;
  logic clk = 0;
  logic rst_n = 0;
  logic req = 0, we = 0;
  logic [7:0] addr = 0;
  logic [31:0] wdata = 0, rdata;
  logic canrx = 1'b1, cantx, irq;
  int errors = 0;

  always #5 clk = ~clk;

  g6lc_can dut(
    .clk_i(clk), .rst_ni(rst_n),
    .reg_req_i(req), .reg_we_i(we), .reg_addr_i(addr),
    .reg_wdata_i(wdata), .reg_rdata_o(rdata),
    .can_rx_i(canrx), .can_tx_o(cantx), .irq_o(irq)
  );

  task automatic wreg(input logic [7:0] a, input logic [31:0] d);
    begin
      @(negedge clk);
      req = 1; we = 1; addr = a; wdata = d;
      @(negedge clk);
      req = 0; we = 0;
    end
  endtask

  task automatic rreg(input logic [7:0] a, output logic [31:0] d);
    begin
      @(negedge clk);
      req = 1; we = 0; addr = a;
      #1 d = rdata;
      @(negedge clk);
      req = 0;
    end
  endtask

  // bit timing: brp=1 (2 clocks/tq), tseg1=5+1=6? use small: tq=2clk,
  // tseg1+1=4, tseg2+1=2 -> bit = 1+4+2 = 7 tq = 14 clocks per bit.
  // a max-size frame ~130 bits ~ 1820 clocks; leave margin.

  task automatic send(input logic [28:0] id, input logic ide, input logic [3:0] dlc,
                      input logic [63:0] data);
    logic [31:0] st;
    int timeout;
    begin
      wreg(8'h10, {3'd0, id});
      wreg(8'h14, {24'd0, dlc, 2'd0, 1'b0, ide});
      wreg(8'h18, data[63:32]);
      wreg(8'h1c, data[31:0]);
      wreg(8'h20, 32'd1);
      // wait for busy to rise then fall: transmission completes
      timeout = 0;
      st = 32'h0;
      while (st[0] != 1'b1 && timeout < 3000) begin
        rreg(8'h04, st);
        timeout++;
      end
      if (timeout >= 3000) begin
        $display("FAIL tx never became busy");
        errors++;
      end
      timeout = 0;
      while (st[0] == 1'b1 && timeout < 3000) begin
        rreg(8'h04, st);
        timeout++;
      end
      if (timeout >= 3000) begin
        $display("FAIL tx never completed");
        errors++;
      end
      // tx done sets irq status bit1
      rreg(8'h0c, st);
      if (!st[1]) begin
        $display("FAIL tx done irq not set, irqst=%08x", st);
        errors++;
      end
    end
  endtask

  task automatic expect_rx(input logic [28:0] id, input logic ide, input logic [3:0] dlc,
                           input logic [63:0] data);
    logic [31:0] rxid, rxfmt, d0, d1;
    logic [63:0] got;
    begin
      rreg(8'h24, rxid);
      rreg(8'h28, rxfmt);
      rreg(8'h2c, d0);
      rreg(8'h30, d1);
      got = {d0, d1};
      if (rxid[28:0] !== id) begin
        $display("FAIL rx id %x expected %x", rxid[28:0], id);
        errors++;
      end
      if (rxfmt[0] !== ide) begin
        $display("FAIL rx ide %b expected %b", rxfmt[0], ide);
        errors++;
      end
      if (rxfmt[7:4] !== dlc) begin
        $display("FAIL rx dlc %x expected %x", rxfmt[7:4], dlc);
        errors++;
      end
      if (dlc != 0 && dlc <= 8 &&
          (got >> ((8-dlc)*8)) !== (data >> ((8-dlc)*8))) begin
        $display("FAIL rx data %x expected %x", got, data);
        errors++;
      end
      // pop
      wreg(8'h34, 32'd1);
    end
  endtask

  initial begin
    repeat (8) @(negedge clk);
    rst_n = 1;
    repeat (4) @(negedge clk);

    // configure: bit timing brp=1, tseg1-1=3 (4 tq), tseg2-1=1 (2 tq)
    wreg(8'h08, {17'd0, 3'd1, 4'd3, 8'd1});
    // ctrl: enable + loopback
    wreg(8'h00, 32'h3);
    // irq enable all
    wreg(8'h0c, 32'h000f0000);

    repeat (20) @(negedge clk);

    // standard frame, 8 bytes
    send(29'h155, 1'b0, 4'd8, 64'hDEADBEEF12345678);
    repeat (50) @(negedge clk);
    expect_rx(29'h155, 1'b0, 4'd8, 64'hDEADBEEF12345678);

    // standard frame, 1 byte, id with long recessive runs (stuff stress)
    send(29'h7ff, 1'b0, 4'd1, 64'hff00000000000000);
    repeat (50) @(negedge clk);
    expect_rx(29'h7ff, 1'b0, 4'd1, 64'hff00000000000000);

    // extended frame, 4 bytes
    send(29'h18E0C421, 1'b1, 4'd4, 64'hcafe000000000000);
    repeat (50) @(negedge clk);
    expect_rx(29'h18E0C421, 1'b1, 4'd4, 64'hcafe000000000000);

    if (errors == 0) $display("PASS tb_g6lc_can_loopback");
    else $display("FAIL tb_g6lc_can_loopback errors=%0d", errors);
    $finish;
  end

  initial begin
    #2000000;
    $display("FAIL tb_g6lc_can_loopback timeout");
    $finish;
  end

endmodule

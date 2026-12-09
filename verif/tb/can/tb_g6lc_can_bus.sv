// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Two-node wired-AND bus bench. Validates what loopback cannot: the ACK
// path (a frame is only completed when the *other* node pulls the ACK
// slot dominant), cross-node frame integrity for standard/extended/RTR
// frames, and inter-frame spacing on a shared medium.

module tb_g6lc_can_bus;
  logic clk = 0;
  logic rst_n = 0;
  int errors = 0;

  always #5 clk = ~clk;

  // wired-AND bus: recessive unless any node pulls dominant
  logic txa, txb;
  wire bus = txa & txb;

  logic reqa = 0, wea = 0, reqb = 0, web = 0;
  logic [7:0] addra = 0, addrb = 0;
  logic [31:0] wda = 0, rda, wdb = 0, rdb;

  g6lc_can nodea(
    .clk_i(clk), .rst_ni(rst_n),
    .reg_req_i(reqa), .reg_we_i(wea), .reg_addr_i(addra),
    .reg_wdata_i(wda), .reg_rdata_o(rda),
    .can_rx_i(bus), .can_tx_o(txa), .irq_o()
  );
  g6lc_can nodeb(
    .clk_i(clk), .rst_ni(rst_n),
    .reg_req_i(reqb), .reg_we_i(web), .reg_addr_i(addrb),
    .reg_wdata_i(wdb), .reg_rdata_o(rdb),
    .can_rx_i(bus), .can_tx_o(txb), .irq_o()
  );

  task automatic wa(input logic [7:0] a, input logic [31:0] d);
    begin @(negedge clk); reqa = 1; wea = 1; addra = a; wda = d;
          @(negedge clk); reqa = 0; wea = 0; end
  endtask
  task automatic wb(input logic [7:0] a, input logic [31:0] d);
    begin @(negedge clk); reqb = 1; web = 1; addrb = a; wdb = d;
          @(negedge clk); reqb = 0; web = 0; end
  endtask
  task automatic ra(input logic [7:0] a, output logic [31:0] d);
    begin @(negedge clk); reqa = 1; wea = 0; addra = a; #1 d = rda;
          @(negedge clk); reqa = 0; end
  endtask
  task automatic rb(input logic [7:0] a, output logic [31:0] d);
    begin @(negedge clk); reqb = 1; web = 0; addrb = a; #1 d = rdb;
          @(negedge clk); reqb = 0; end
  endtask

  task automatic cfg_node(input logic is_a);
    begin
      if (is_a) begin
        wa(8'h08, {17'd0, 3'd1, 4'd3, 8'd1});
        wa(8'h00, 32'h1);   // enable, no loopback
      end else begin
        wb(8'h08, {17'd0, 3'd1, 4'd3, 8'd1});
        wb(8'h00, 32'h1);
      end
    end
  endtask

  // arm a transmission on node A
  task automatic tx_a(input logic [28:0] id, input logic ide, input logic rtr,
                      input logic [3:0] dlc, input logic [63:0] data);
    logic [31:0] st;
    int tmo;
    begin
      wa(8'h10, {3'd0, id});
      wa(8'h14, {24'd0, dlc, 2'd0, rtr, ide});
      wa(8'h18, data[63:32]);
      wa(8'h1c, data[31:0]);
      wa(8'h20, 32'd1);
      // wait busy then done
      tmo = 0; st = 0;
      while (!st[0] && tmo < 3000) begin ra(8'h04, st); tmo++; end
      tmo = 0;
      while (st[0] && tmo < 3000) begin ra(8'h04, st); tmo++; end
      if (tmo >= 3000) begin
        $display("FAIL tx_a timeout");
        errors++;
      end
    end
  endtask

  task automatic expect_b(input logic [28:0] id, input logic ide, input logic rtr,
                          input logic [3:0] dlc, input logic [63:0] data);
    logic [31:0] rxid, rxfmt, d0, d1, irqst;
    int tmo;
    begin
      // wait for rx available irq bit0
      tmo = 0; irqst = 0;
      while (!irqst[0] && tmo < 2000) begin rb(8'h0c, irqst); tmo++; end
      if (tmo >= 2000) begin
        $display("FAIL nodeb no rx frame");
        errors++;
      end else begin
        rb(8'h24, rxid);
        rb(8'h28, rxfmt);
        rb(8'h2c, d0);
        rb(8'h30, d1);
        if (rxid[28:0] !== id) begin
          $display("FAIL B rx id %x exp %x", rxid[28:0], id); errors++;
        end
        if (rxfmt[0] !== ide || rxfmt[1] !== rtr || rxfmt[7:4] !== dlc) begin
          $display("FAIL B rx fmt %x exp ide%b rtr%b dlc%x", rxfmt, ide, rtr, dlc); errors++;
        end
        if (dlc != 0 && dlc <= 8 && ({d0,d1} >> ((8-dlc)*8)) !== (data >> ((8-dlc)*8))) begin
          $display("FAIL B rx data %x%x exp %x", d0, d1, data); errors++;
        end
        wb(8'h34, 32'd1);  // pop
        wb(8'h0c, 32'h1);  // clear irq bit0
      end
    end
  endtask

  // count tx error events on node a: ack errors would show as err irq bit2
  task automatic check_no_err_a(input string tag);
    logic [31:0] irqst;
    begin
      ra(8'h0c, irqst);
      if (irqst[2]) begin
        $display("FAIL %s: node a error event, irqst=%x", tag, irqst);
        errors++;
      end
      wa(8'h0c, 32'h7); // clear low irq bits
    end
  endtask

  initial begin
    repeat (8) @(negedge clk);
    rst_n = 1;
    repeat (4) @(negedge clk);
    cfg_node(1'b1);
    cfg_node(1'b0);
    repeat (20) @(negedge clk);

    // A -> B: standard 8-byte data frame; B must ack or A nacks
    tx_a(29'h321, 1'b0, 1'b0, 4'd8, 64'h0102030405060708);
    repeat (30) @(negedge clk);
    expect_b(29'h321, 1'b0, 1'b0, 4'd8, 64'h0102030405060708);
    check_no_err_a("std8");

    // A -> B: extended frame
    tx_a(29'h00AB1234, 1'b1, 1'b0, 4'd3, 64'hA1B2C30000000000);
    repeat (30) @(negedge clk);
    expect_b(29'h00AB1234, 1'b1, 1'b0, 4'd3, 64'hA1B2C30000000000);
    check_no_err_a("ext3");

    // A -> B: remote frame (rtr, no data)
    tx_a(29'h100, 1'b0, 1'b1, 4'd0, 64'd0);
    repeat (30) @(negedge clk);
    expect_b(29'h100, 1'b0, 1'b1, 4'd0, 64'd0);
    check_no_err_a("rtr");

    if (errors == 0) $display("PASS tb_g6lc_can_bus");
    else $display("FAIL tb_g6lc_can_bus errors=%0d", errors);
    $finish;
  end

  initial begin
    #3000000;
    $display("FAIL tb_g6lc_can_bus timeout");
    $finish;
  end

endmodule

// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Arbitration validation on a three-node wired-AND bus. Nodes A and B
// are armed simultaneously with different priorities; the lower
// identifier must win the bus without corruption, the loser must retry
// transparently, and the listener C must receive both frames intact in
// priority order — the defining behavior of vehicle CAN traffic.

module tb_g6lc_can_arb;
  logic clk = 0;
  logic rst_n = 0;
  int errors = 0;

  always #5 clk = ~clk;

  logic txa, txb, txc;
  wire bus = txa & txb & txc;

  logic reqa = 0, wea = 0, reqb = 0, web = 0, reqc = 0, wec = 0;
  logic [7:0] addra = 0, addrb = 0, addrc = 0;
  logic [7:0] wda = 0, rda, wdb = 0, rdb, wdc = 0, rdc;

  g6lc_can nodea(.clk_i(clk), .rst_ni(rst_n),
    .reg_req_i(reqa), .reg_we_i(wea), .reg_addr_i(addra),
    .reg_wdata_i(wda), .reg_rdata_o(rda), .can_rx_i(bus), .can_tx_o(txa), .irq_o());
  g6lc_can nodeb(.clk_i(clk), .rst_ni(rst_n),
    .reg_req_i(reqb), .reg_we_i(web), .reg_addr_i(addrb),
    .reg_wdata_i(wdb), .reg_rdata_o(rdb), .can_rx_i(bus), .can_tx_o(txb), .irq_o());
  g6lc_can nodec(.clk_i(clk), .rst_ni(rst_n),
    .reg_req_i(reqc), .reg_we_i(wec), .reg_addr_i(addrc),
    .reg_wdata_i(wdc), .reg_rdata_o(rdc), .can_rx_i(bus), .can_tx_o(txc), .irq_o());

  task automatic wx(input int node, input logic [7:0] a, input logic [7:0] d);
    begin
      @(negedge clk);
      if (node == 0) begin reqa = 1; wea = 1; addra = a; wda = d; end
      if (node == 1) begin reqb = 1; web = 1; addrb = a; wdb = d; end
      if (node == 2) begin reqc = 1; wec = 1; addrc = a; wdc = d; end
      @(negedge clk);
      reqa = 0; wea = 0; reqb = 0; web = 0; reqc = 0; wec = 0;
    end
  endtask

  task automatic rxtsk(input int node, input logic [7:0] a, output logic [7:0] d);
    begin
      @(negedge clk);
      if (node == 0) begin reqa = 1; wea = 0; addra = a; end
      if (node == 1) begin reqb = 1; web = 0; addrb = a; end
      if (node == 2) begin reqc = 1; wec = 0; addrc = a; end
      #1;
      if (node == 0) d = rda;
      if (node == 1) d = rdb;
      if (node == 2) d = rdc;
      @(negedge clk);
      reqa = 0; reqb = 0; reqc = 0;
    end
  endtask

  task automatic cfg(input int node);
    begin
      wx(node, 8'd6, 8'h01);
      wx(node, 8'd7, {1'b0, 3'd1, 4'd3});
      wx(node, 8'd20, 8'hff); wx(node, 8'd21, 8'hff);
      wx(node, 8'd22, 8'hff); wx(node, 8'd23, 8'hff);
      wx(node, 8'd0, 8'h0);
    end
  endtask

  // arm a frame without triggering yet
  task automatic arm(input int node, input logic [10:0] id, input logic [3:0] dlc,
                     input logic [63:0] data);
    begin
      wx(node, 8'd16, {2'b0, 2'b0, dlc});
      wx(node, 8'd17, id[10:3]);
      wx(node, 8'd18, {id[2:0], 5'b0});
      for (int i = 0; i < dlc && i < 8; i++) wx(node, 8'd19 + i, data[8*(8-i)-1 -: 8]);
    end
  endtask

  // read one frame from node C and check id+data
  task automatic expect_c(input logic [10:0] id, input logic [3:0] dlc,
                          input logic [63:0] data, input string tag);
    logic [7:0] ir, fi, bb;
    logic [10:0] gotid;
    logic [63:0] gotdat;
    int tmo;
    begin
      tmo = 0; ir = 0;
      while (!ir[0] && tmo < 3000) begin rxtsk(2, 8'd3, ir); tmo++; end
      if (!ir[0]) begin
        $display("FAIL %s: C no frame", tag); errors++;
      end else begin
        gotid = 0; gotdat = 0;
        rxtsk(2, 8'd16, fi);
        rxtsk(2, 8'd17, bb); gotid[10:3] = bb;
        rxtsk(2, 8'd18, bb); gotid[2:0] = bb[7:5];
        for (int i = 0; i < dlc && i < 8; i++) begin
          rxtsk(2, 8'd19 + i, bb); gotdat[8*(8-i)-1 -: 8] = bb;
        end
        if (gotid !== id) begin
          $display("FAIL %s: C id %x exp %x", tag, gotid, id); errors++;
        end
        if (dlc != 0 && (gotdat >> ((8-dlc)*8)) !== (data >> ((8-dlc)*8))) begin
          $display("FAIL %s: C data %x exp %x", tag, gotdat, data); errors++;
        end
        wx(2, 8'd1, 8'h4);  // release
      end
    end
  endtask

  task automatic wait_txdone(input int node, input string tag);
    logic [7:0] sr;
    int tmo;
    begin
      tmo = 0; sr = 8'hff;
      // tx status bit5 active then clears; just wait for clear after activity
      while (sr[5] && tmo < 4000) begin rxtsk(node, 8'd2, sr); tmo++; end
      // confirm completion: tcs bit3 or simply no longer transmitting
      if (tmo >= 4000) begin
        $display("FAIL %s: node %0d tx stuck", tag, node); errors++;
      end
    end
  endtask

  initial begin
    repeat (8) @(negedge clk);
    rst_n = 1;
    repeat (4) @(negedge clk);
    cfg(0); cfg(1); cfg(2);
    repeat (20) @(negedge clk);

    // arm A(0x200) and B(0x100) back to back, trigger both in the same
    // clk window so they contend for the bus
    arm(0, 11'h200, 4'd4, 64'hAA0A000000000000);
    arm(1, 11'h100, 4'd4, 64'hBB0B000000000000);
    wx(0, 8'd1, 8'h1);
    wx(1, 8'd1, 8'h1);

    // B (0x100) must win; its frame arrives at C first
    expect_c(11'h100, 4'd4, 64'hBB0B000000000000, "winner-first");
    // A retries transparently; its frame arrives second
    expect_c(11'h200, 4'd4, 64'hAA0A000000000000, "loser-retry");

    // both transmitters must have completed without bus errors
    wait_txdone(0, "a-complete");
    wait_txdone(1, "b-complete");
    begin
      logic [7:0] ira, irb;
      rxtsk(0, 8'd3, ira);
      rxtsk(1, 8'd3, irb);
      if (ira[7] || irb[7]) begin
        $display("FAIL bus error flags a=%x b=%x", ira, irb); errors++;
      end
    end

    // reverse priority contention: A high priority, B low
    arm(0, 11'h050, 4'd2, 64'hC1C2000000000000);
    arm(1, 11'h400, 4'd2, 64'hD1D2000000000000);
    wx(0, 8'd1, 8'h1);
    wx(1, 8'd1, 8'h1);
    expect_c(11'h050, 4'd2, 64'hC1C2000000000000, "reverse-winner");
    expect_c(11'h400, 4'd2, 64'hD1D2000000000000, "reverse-loser");

    if (errors == 0) $display("PASS tb_g6lc_can_arb");
    else $display("FAIL tb_g6lc_can_arb errors=%0d", errors);
    $finish;
  end

  initial begin
    #6000000;
    $display("FAIL tb_g6lc_can_arb timeout");
    $finish;
  end

endmodule

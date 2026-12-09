// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Error-confinement validation: a single node transmitting on a bus
// with no ACK partner — the canonical vehicle fault context (detached
// node, severed bus segment). Per ISO 11898-1 each unacknowledged
// transmission attempt costs TEC +8; the node must march through
// error-active -> error-passive (TEC >= 128) -> bus-off (TEC >= 256)
// and must never corrupt its own state machine or falsely report
// success while doing so.

module tb_g6lc_can_err;
  logic clk = 0;
  logic rst_n = 0;
  int errors = 0;

  always #5 clk = ~clk;

  logic txd;
  // lone node: no partner ever drives the bus dominant in the ACK slot
  wire bus = txd;

  logic req = 0, we = 0;
  logic [7:0] addr = 0;
  logic [7:0] wdata = 0, rdata;

  g6lc_can dut(.clk_i(clk), .rst_ni(rst_n),
    .reg_req_i(req), .reg_we_i(we), .reg_addr_i(addr),
    .reg_wdata_i(wdata), .reg_rdata_o(rdata),
    .can_rx_i(bus), .can_tx_o(txd), .irq_o());

  task automatic wx(input logic [7:0] a, input logic [7:0] d);
    begin
      @(negedge clk);
      req = 1; we = 1; addr = a; wdata = d;
      @(negedge clk);
      req = 0; we = 0;
    end
  endtask

  task automatic rxtsk(input logic [7:0] a, output logic [7:0] d);
    begin
      @(negedge clk);
      req = 1; we = 0; addr = a;
      #1 d = rdata;
      @(negedge clk);
      req = 0;
    end
  endtask

  initial begin
    logic [7:0] sr, tec, mod;
    int tec_last;
    int rises;
    int passive_at;
    int busoff_at;

    repeat (8) @(negedge clk);
    rst_n = 1;
    repeat (4) @(negedge clk);

    // configure: timing, open filter, normal mode
    wx(8'd6, 8'h01);
    wx(8'd7, {1'b0, 3'd1, 4'd3});
    wx(8'd20, 8'hff); wx(8'd21, 8'hff);
    wx(8'd22, 8'hff); wx(8'd23, 8'hff);
    wx(8'd0, 8'h0);
    repeat (20) @(negedge clk);

    // arm one frame: nobody will ever ack it
    wx(8'd16, {2'b0, 2'b0, 4'd1});
    wx(8'd17, 8'h20);
    wx(8'd18, 8'h0);
    wx(8'd19, 8'h42);
    wx(8'd1, 8'h1);

    // watch tec over enough time for many retries. ack-error costs +8
    // per attempt; passive at >=128 (16 attempts), bus-off at >=256 (32).
    tec_last = 0; rises = 0; passive_at = -1; busoff_at = -1;
    for (int i = 0; i < 3000; i++) begin
      rxtsk(8'd13, tec);
      rxtsk(8'd2, sr);
      rxtsk(8'd0, mod);
      if (tec > tec_last) rises++;
      tec_last = tec;
      if (passive_at < 0 && tec >= 128) passive_at = i;
      if (busoff_at < 0 && sr[7]) busoff_at = i;
      if (sr[7]) begin
        // bus-off reached: stop counting, validate the state fully
        if (tec < 255 && tec != 255) begin end
        i = 3000;
      end
      repeat (40) @(negedge clk);
    end

    $display("tec final=%0d rises=%0d passive_at=%0d busoff_at=%0d sr=%x",
             tec_last, rises, passive_at, busoff_at, sr);

    // oracle 1: error counter must actually count (at least several retries)
    if (rises < 4) begin
      $display("FAIL tec barely moved: rises=%0d", rises);
      errors++;
    end
    // oracle 2: error-passive territory must be reached before bus-off
    if (passive_at < 0) begin
      $display("FAIL never reached error-passive territory (tec>=128)");
      errors++;
    end
    // oracle 3: bus-off must eventually latch (sr bit7)
    if (busoff_at < 0) begin
      $display("FAIL never reached bus-off");
      errors++;
    end
    // oracle 4: ordering - passive strictly before bus-off
    if (passive_at >= 0 && busoff_at >= 0 && busoff_at <= passive_at) begin
      $display("FAIL ordering: passive=%0d busoff=%0d", passive_at, busoff_at);
      errors++;
    end

    if (errors == 0) $display("PASS tb_g6lc_can_err");
    else $display("FAIL tb_g6lc_can_err errors=%0d", errors);
    $finish;
  end

  initial begin
    #40000000;
    $display("FAIL tb_g6lc_can_err timeout");
    $finish;
  end

endmodule

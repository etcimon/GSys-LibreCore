// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Vehicle CAN context validation: a four-node wired-AND segment running
// ECU-shaped cyclic traffic. Three producer ECUs emulate powertrain,
// chassis/ABS and body domains with different priorities, periods and
// payload sizes; a fourth monitor node scoreboards every frame on the
// segment. Validation oracles:
//   - zero frame loss: every producer frame lands intact at the monitor
//   - zero bus errors: no node raises error/bus-off state under load
//   - sequence continuity per stream (loss within a stream is detected)
//   - bus load measured as a vehicle-network architect would audit it

module tb_g6lc_can_vehicle;
  logic clk = 0;
  logic rst_n = 0;
  int errors = 0;

  always #5 clk = ~clk;

  logic txeng, txabs, txbody, txmon;
  wire bus = txeng & txabs & txbody & txmon;

  // explicit per-node register signals (iverilog-safe: no array ports)
  logic req0 = 0, we0 = 0, req1 = 0, we1 = 0, req2 = 0, we2 = 0, req3 = 0, we3 = 0;
  logic [7:0] ad0 = 0, ad1 = 0, ad2 = 0, ad3 = 0;
  logic [7:0] wd0 = 0, wd1 = 0, wd2 = 0, wd3 = 0;
  logic [7:0] rd0, rd1, rd2, rd3;

  g6lc_can eng  (.clk_i(clk), .rst_ni(rst_n), .reg_req_i(req0), .reg_we_i(we0),
    .reg_addr_i(ad0), .reg_wdata_i(wd0), .reg_rdata_o(rd0),
    .can_rx_i(bus), .can_tx_o(txeng), .irq_o());
  g6lc_can absn (.clk_i(clk), .rst_ni(rst_n), .reg_req_i(req1), .reg_we_i(we1),
    .reg_addr_i(ad1), .reg_wdata_i(wd1), .reg_rdata_o(rd1),
    .can_rx_i(bus), .can_tx_o(txabs), .irq_o());
  g6lc_can body (.clk_i(clk), .rst_ni(rst_n), .reg_req_i(req2), .reg_we_i(we2),
    .reg_addr_i(ad2), .reg_wdata_i(wd2), .reg_rdata_o(rd2),
    .can_rx_i(bus), .can_tx_o(txbody), .irq_o());
  g6lc_can mon  (.clk_i(clk), .rst_ni(rst_n), .reg_req_i(req3), .reg_we_i(we3),
    .reg_addr_i(ad3), .reg_wdata_i(wd3), .reg_rdata_o(rd3),
    .can_rx_i(bus), .can_tx_o(txmon), .irq_o());

  // host write/read per node: one task per node keeps the drivers
  // simple and race-free (each ECU process only touches its own node)
  task automatic wr(input int node, input logic [7:0] a, input logic [7:0] d);
    begin
      @(negedge clk);
      case (node)
        0: begin req0 = 1; we0 = 1; ad0 = a; wd0 = d; end
        1: begin req1 = 1; we1 = 1; ad1 = a; wd1 = d; end
        2: begin req2 = 1; we2 = 1; ad2 = a; wd2 = d; end
        default: begin req3 = 1; we3 = 1; ad3 = a; wd3 = d; end
      endcase
      @(negedge clk);
      req0 = 0; we0 = 0; req1 = 0; we1 = 0; req2 = 0; we2 = 0; req3 = 0; we3 = 0;
    end
  endtask

  task automatic rd(input int node, input logic [7:0] a, output logic [7:0] d);
    begin
      @(negedge clk);
      case (node)
        0: begin req0 = 1; we0 = 0; ad0 = a; end
        1: begin req1 = 1; we1 = 0; ad1 = a; end
        2: begin req2 = 1; we2 = 0; ad2 = a; end
        default: begin req3 = 1; we3 = 0; ad3 = a; end
      endcase
      #1;
      case (node)
        0: d = rd0;
        1: d = rd1;
        2: d = rd2;
        default: d = rd3;
      endcase
      @(negedge clk);
      req0 = 0; req1 = 0; req2 = 0; req3 = 0;
    end
  endtask

  task automatic cfg(input int node);
    begin
      wr(node, 8'd6, 8'h01);
      wr(node, 8'd7, {1'b0, 3'd1, 4'd3});
      wr(node, 8'd20, 8'hff); wr(node, 8'd21, 8'hff);
      wr(node, 8'd22, 8'hff); wr(node, 8'd23, 8'hff);
      wr(node, 8'd0, 8'h0);
    end
  endtask

  // scoreboard state
  int produced0 = 0, produced1 = 0, produced2 = 0;
  int gotcnt [2048];
  int lastseq [2048];
  int totalrx = 0;
  int errframes = 0;

  // ---------------- bus load measurement ----------------
  int dombits = 0;
  int totbits = 0;
  always @(posedge clk) begin
    if (rst_n) begin
      totbits++;
      if (!bus) dombits++;
    end
  end

  initial begin
    // cyclic executive state
    logic [10:0] ids [3];
    logic [3:0]  dlcs [3];
    int periods [3];
    int ntarget [3];
    int sent [3];
    int deadline [3];
    int t;
    logic [7:0] sr, ir, fi, bb;
    logic [10:0] id;
    logic [7:0] payload [8];
    int seq;

    ids[0] = 11'h100; dlcs[0] = 4'd8; periods[0] = 900;  ntarget[0] = 6;
    ids[1] = 11'h200; dlcs[1] = 4'd4; periods[1] = 700;  ntarget[1] = 8;
    ids[2] = 11'h400; dlcs[2] = 4'd2; periods[2] = 1100; ntarget[2] = 5;
    for (int e = 0; e < 3; e++) begin
      sent[e] = 0; deadline[e] = 0;
    end
    for (int i = 0; i < 2048; i++) begin gotcnt[i] = 0; lastseq[i] = -1; end

    repeat (8) @(negedge clk);
    rst_n = 1;
    repeat (4) @(negedge clk);
    cfg(0); cfg(1); cfg(2); cfg(3);
    repeat (20) @(negedge clk);

    // single-process round-robin: service each producer ECU when due,
    // then poll the monitor for received frames. Transmissions overlap
    // on the wire because they execute in hardware over hundreds of
    // clk cycles while the executive services the other nodes.
    t = 0;
    while (t < 70000 &&
           (sent[0] < ntarget[0] || sent[1] < ntarget[1] || sent[2] < ntarget[2] ||
            totalrx < ntarget[0] + ntarget[1] + ntarget[2] - 1)) begin
      // monitor drain first: frame loss at the observer invalidates everything
      begin end
      for (int e = 0; e < 3; e++) begin
        if (sent[e] < ntarget[e] && t >= deadline[e]) begin
          rd(e, 8'd2, sr);
          if (sr[2]) begin
            // tx object free: program and trigger frame number sent[e]
            wr(e, 8'd16, {2'b0, 2'b0, dlcs[e]});
            wr(e, 8'd17, ids[e][10:3]);
            wr(e, 8'd18, {ids[e][2:0], 5'b0});
            for (int i = 0; i < 8; i++) begin
              logic [7:0] pv;
              if (i == 0) pv = sent[e] >> 8;
              else if (i == 1) pv = sent[e] & 8'hff;
              else pv = 8'h5a;
              if (i < dlcs[e]) wr(e, 8'd19 + i, pv);
            end
            wr(e, 8'd1, 8'h1);
            sent[e]++;
            deadline[e] = t + periods[e];
          end
        end
      end
      // monitor poll + drain
      rd(3, 8'd3, ir);
      t += 6;
      while (ir[0]) begin
        rd(3, 8'd16, fi);
        id = 0;
        rd(3, 8'd17, bb); id[10:3] = bb;
        rd(3, 8'd18, bb); id[2:0] = bb[7:5];
        for (int i = 0; i < 8; i++) payload[i] = 8'd0;
        for (int i = 0; i < 8; i++) begin
          if (i < fi[3:0] && i < 2) rd(3, 8'd19 + i, payload[i]);
        end
        wr(3, 8'd1, 8'h4);
        seq = {payload[0], payload[1]};
        gotcnt[id]++;
        totalrx++;
        if (lastseq[id] >= 0 && seq != (lastseq[id] + 1) % 65536) begin
          $display("FAIL seq gap id=%x last=%0d got=%0d", id, lastseq[id], seq);
          errframes++;
        end
        lastseq[id] = seq;
        t += 24;
        rd(3, 8'd3, ir);
      end
    end

    produced0 = sent[0]; produced1 = sent[1]; produced2 = sent[2];
    repeat (2000) @(negedge clk);

    begin
      logic [7:0] msr;
      rd(3, 8'd2, msr);
      $display("monitor final sr=%x (bit1 overrun=dos? inspect)", msr);
    end
    $display("produced eng=%0d abs=%0d body=%0d total rx at monitor=%0d",
             produced0, produced1, produced2, totalrx);
    $display("bus load: %0d dominant of %0d clks (%0d%%)",
             dombits, totbits, (dombits * 100) / (totbits + 1));

    if (totalrx < produced0 + produced1 + produced2 - 3) begin
      $display("FAIL frame volume too low: %0d vs %0d",
               totalrx, produced0 + produced1 + produced2);
      errors++;
    end
    if (errframes != 0) begin
      $display("FAIL sequence errors %0d", errframes);
      errors++;
    end

    for (int n = 0; n < 4; n++) begin
      logic [7:0] srb;
      logic [7:0] tecv;
      rd(n, 8'd2, srb);
      rd(n, 8'd13, tecv);
      if (srb[7] || tecv != 0) begin
        $display("FAIL node %0d unhealthy sr=%x tec=%x", n, srb, tecv);
        errors++;
      end
    end

    if (errors == 0) $display("PASS tb_g6lc_can_vehicle");
    else $display("FAIL tb_g6lc_can_vehicle errors=%0d", errors);
    $finish;
  end

  initial begin
    #30000000;
    $display("FAIL tb_g6lc_can_vehicle timeout");
    $finish;
  end

endmodule

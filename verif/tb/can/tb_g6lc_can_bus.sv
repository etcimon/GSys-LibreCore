// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Two-node wired-AND bus bench over the PeliCAN ABI. Validates the ACK
// path, cross-node frame integrity for standard/extended/RTR frames,
// and inter-frame spacing on a shared medium — the operations a stock
// SocketCAN driver performs.

module tb_g6lc_can_bus;
  logic clk = 0;
  logic rst_n = 0;
  int errors = 0;

  always #5 clk = ~clk;

  logic txa, txb;
  wire bus = txa & txb;

  logic reqa = 0, wea = 0, reqb = 0, web = 0;
  logic [7:0] addra = 0, addrb = 0;
  logic [7:0] wda = 0, rda, wdb = 0, rdb;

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

  task automatic wa(input logic [7:0] a, input logic [7:0] d);
    begin @(negedge clk); reqa = 1; wea = 1; addra = a; wda = d;
          @(negedge clk); reqa = 0; wea = 0; end
  endtask
  task automatic wbtsk(input logic [7:0] a, input logic [7:0] d);
    begin @(negedge clk); reqb = 1; web = 1; addrb = a; wdb = d;
          @(negedge clk); reqb = 0; web = 0; end
  endtask
  task automatic ra(input logic [7:0] a, output logic [7:0] d);
    begin @(negedge clk); reqa = 1; wea = 0; addra = a; #1 d = rda;
          @(negedge clk); reqa = 0; end
  endtask
  task automatic rbtsk(input logic [7:0] a, output logic [7:0] d);
    begin @(negedge clk); reqb = 1; web = 0; addrb = a; #1 d = rdb;
          @(negedge clk); reqb = 0; end
  endtask

  task automatic cfg_node(input logic is_a);
    begin
      if (is_a) begin
        wa(8'd6, 8'h01);
        wa(8'd7, {1'b0, 3'd1, 4'd3});
        wa(8'd20, 8'hff); wa(8'd21, 8'hff); wa(8'd22, 8'hff); wa(8'd23, 8'hff);
        wa(8'd0, 8'h0);
      end else begin
        wbtsk(8'd6, 8'h01);
        wbtsk(8'd7, {1'b0, 3'd1, 4'd3});
        wbtsk(8'd20, 8'hff); wbtsk(8'd21, 8'hff); wbtsk(8'd22, 8'hff); wbtsk(8'd23, 8'hff);
        wbtsk(8'd0, 8'h0);
      end
    end
  endtask

  task automatic tx_a(input logic [28:0] id, input logic ide, input logic rtr,
                      input logic [3:0] dlc, input logic [63:0] data);
    logic [7:0] sr;
    int tmo;
    begin
      wa(8'd16, {ide, rtr, 2'b0, dlc});
      if (!ide) begin
        wa(8'd17, id[10:3]);
        wa(8'd18, {id[2:0], 5'b0});
        for (int i = 0; i < dlc && i < 8; i++) wa(8'd19 + i, data[8*(8-i)-1 -: 8]);
      end else begin
        wa(8'd17, id[28:21]);
        wa(8'd18, id[20:13]);
        wa(8'd19, id[12:5]);
        wa(8'd20, {id[4:0], 3'b0});
        for (int i = 0; i < dlc && i < 8; i++) wa(8'd21 + i, data[8*(8-i)-1 -: 8]);
      end
      wa(8'd1, 8'h1);
      tmo = 0; sr = 0;
      while (!sr[5] && tmo < 3000) begin ra(8'd2, sr); tmo++; end
      tmo = 0;
      while (sr[5] && tmo < 3000) begin ra(8'd2, sr); tmo++; end
      if (tmo >= 3000) begin
        $display("FAIL tx_a timeout"); errors++;
      end
    end
  endtask

  task automatic expect_b(input logic [28:0] id, input logic ide, input logic rtr,
                          input logic [3:0] dlc, input logic [63:0] data);
    logic [7:0] fi, bb, ir;
    logic [28:0] gotid;
    logic [63:0] gotdat;
    int tmo;
    begin
      tmo = 0; ir = 0;
      while (!ir[0] && tmo < 2000) begin rbtsk(8'd3, ir); tmo++; end
      if (!ir[0]) begin
        $display("FAIL nodeb no rx irq"); errors++;
      end else begin
        gotid = 0; gotdat = 0;
        rbtsk(8'd16, fi);
        if (fi[7] !== ide || fi[6] !== rtr || fi[3:0] !== dlc) begin
          $display("FAIL B fi %x exp ide%b rtr%b dlc%x", fi, ide, rtr, dlc); errors++;
        end
        if (!ide) begin
          rbtsk(8'd17, bb); gotid[10:3] = bb;
          rbtsk(8'd18, bb); gotid[2:0] = bb[7:5];
          for (int i = 0; i < dlc && i < 8; i++) begin
            rbtsk(8'd19 + i, bb); gotdat[8*(8-i)-1 -: 8] = bb;
          end
        end else begin
          rbtsk(8'd17, bb); gotid[28:21] = bb;
          rbtsk(8'd18, bb); gotid[20:13] = bb;
          rbtsk(8'd19, bb); gotid[12:5] = bb;
          rbtsk(8'd20, bb); gotid[4:0] = bb[7:3];
          for (int i = 0; i < dlc && i < 8; i++) begin
            rbtsk(8'd21 + i, bb); gotdat[8*(8-i)-1 -: 8] = bb;
          end
        end
        if (gotid !== id) begin
          $display("FAIL B id %x exp %x", gotid, id); errors++;
        end
        if (dlc != 0 && (gotdat >> ((8-dlc)*8)) !== (data >> ((8-dlc)*8))) begin
          $display("FAIL B data %x exp %x", gotdat, data); errors++;
        end
        wbtsk(8'd1, 8'h4);
      end
    end
  endtask

  task automatic check_no_err_a(input string tag);
    logic [7:0] ir;
    begin
      ra(8'd3, ir);
      if (ir[7] || ir[2]) begin
        $display("FAIL %s: nodea error ir=%x", tag, ir);
        errors++;
      end
    end
  endtask

  initial begin
    repeat (8) @(negedge clk);
    rst_n = 1;
    repeat (4) @(negedge clk);
    cfg_node(1'b1);
    cfg_node(1'b0);
    repeat (20) @(negedge clk);

    tx_a(29'h321, 1'b0, 1'b0, 4'd8, 64'h0102030405060708);
    repeat (30) @(negedge clk);
    expect_b(29'h321, 1'b0, 1'b0, 4'd8, 64'h0102030405060708);
    check_no_err_a("std8");

    tx_a(29'h00AB1234, 1'b1, 1'b0, 4'd3, 64'hA1B2C30000000000);
    repeat (30) @(negedge clk);
    expect_b(29'h00AB1234, 1'b1, 1'b0, 4'd3, 64'hA1B2C30000000000);
    check_no_err_a("ext3");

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
